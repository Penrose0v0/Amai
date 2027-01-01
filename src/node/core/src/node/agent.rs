//! 这个应用用的 Amai Agent（ADR-0030）：装在这台设备上的，或另一台机器上的。助手由它驱动；没有启用时，记录与记忆照常。
//!
//! [`crate::agent`] 只管怎样与一个 Agent 说话；用哪一个、怎样安装与配对、记在哪里在这里。给界面的是
//! [`ChosenAgent::state`] 与 [`ChosenAgent::subscribe`]。

use std::sync::{Arc, Mutex};

use amai_contract::node as pb;
use tokio::sync::watch;

use crate::agent::types::{Choice, Models, Settings, SettingsChange};
use crate::agent::{Agent, AgentClient, AgentEndpoint, AgentError, AgentStatus, DEFAULT_PORT, LocalAgent, Token};
use crate::hub::endpoint::HostPort;
use crate::hub::ready_sync::network_access::LocalAddresses;
use crate::node::shell::Shell;
use crate::platform::SecretStore;
use crate::preferences::{Preference, PreferenceStore, keys};
use backend::BackendSetup;
use connection::Connection;
use pairing::Pairing;
use problem::{Failure, agent_error};

mod backend;
pub mod connection;
mod pairing;
pub mod problem;

pub struct ChosenAgentOptions {
    /// 装在这台设备上的那一份在哪里。`None`：这个平台不支持，只能用别的机器上的。
    pub local: Option<LocalAgent>,
    pub preferences: Arc<dyn PreferenceStore>,
    pub secrets: Arc<dyn SecretStore>,
    /// 令牌在凭据存储里的服务名，账户是 Agent 证书的指纹。
    pub secret_service: String,
    /// 配对时对方看到的名称。
    pub device_name: String,
    pub local_addresses: LocalAddresses,
    pub shell: Arc<dyn Shell>,
}

pub struct ChosenAgent {
    agent: Agent,
    options: ChosenAgentOptions,
    state: Mutex<State>,
    version: watch::Sender<u64>,
}

#[derive(Default)]
struct State {
    connection: Option<Connection>,
    /// 正在安装、启动、停止或移除。
    is_working: bool,
    /// 上一件事没有做成的原因。
    problem: Option<pb::AgentProblem>,
    /// 已经交给 Agent、还没有生效的修改。
    changing: Option<pb::AgentSettingsChange>,
    pairing: Option<Pairing>,
    backend_setup: Option<BackendSetup>,
    /// 在面板里选过的，新的对话沿用。
    choice: Choice,
    /// 应用正在退出：迟到的令牌不再用来连接。
    is_stopped: bool,
}

impl ChosenAgent {
    /// 读出上次用的是哪一个，还不连接。
    pub fn new(agent: Agent, options: ChosenAgentOptions) -> Arc<Self> {
        let choice = options.preferences.data(keys::AGENT_CHOICE);
        let choice: Choice = choice.and_then(|data| serde_json::from_slice(&data).ok()).unwrap_or_default();
        agent.prepare(choice.clone());
        let state = State { connection: Connection::load(&*options.preferences), choice, ..State::default() };
        Arc::new(Self { agent, options, state: Mutex::new(state), version: watch::Sender::new(0) })
    }

    pub fn agent(&self) -> &Agent {
        &self.agent
    }

    /// [`state`](Self::state) 里的内容变了；经 [`Agent::subscribe`] 来的不算在内。
    pub fn subscribe(&self) -> watch::Receiver<u64> {
        self.version.subscribe()
    }

    pub fn connection(&self) -> Option<Connection> {
        self.state.lock().unwrap().connection.clone()
    }

    pub fn is_local(&self) -> bool {
        self.connection().is_some_and(|connection| connection.remote.is_none())
    }

    fn update<T>(&self, change: impl FnOnce(&mut State) -> T) -> T {
        let result = change(&mut self.state.lock().unwrap());
        self.version.send_modify(|version| *version += 1);
        result
    }

    /// 先写进偏好：没有写成时，下次启动用的还是原来的，这里也照旧。
    fn set_connection(&self, connection: Option<Connection>) -> Result<(), Failure> {
        Connection::save(connection.as_ref(), &*self.options.preferences)?;
        self.update(|state| state.connection = connection);
        Ok(())
    }

    /// 由这里告诉过 Agent 怎样连到 Amai：MCP 地址，或 `amai-mcp`。
    pub fn remember_hub(&self, hub: &str) -> Result<(), Failure> {
        let connection = self.connection().map(|connection| Connection { hub: Some(hub.to_owned()), ..connection });
        self.set_connection(connection)
    }

    // MARK: 连接

    /// 应用启动时：连上，再把装在这台设备上的换成附带的版本。
    pub fn start(self: &Arc<Self>) {
        let Some(connection) = self.connection().filter(|connection| connection.is_enabled) else { return };
        self.connect();
        if connection.remote.is_none()
            && let Some(local) = self.options.local.clone()
        {
            tokio::spawn(async move {
                if let Err(error) = local.update().await {
                    tracing::error!(target: "agent", %error, "the local agent was not updated");
                }
            });
        }
    }

    /// 应用退出时。正在执行的一轮属于 Agent，照常执行。
    pub fn stop(&self) {
        let mut state = self.state.lock().unwrap();
        state.is_stopped = true;
        (state.pairing, state.backend_setup) = (None, None);
        drop(state);
        self.agent.use_endpoint(None);
    }

    fn connect(self: &Arc<Self>) {
        let connection = self.connection().filter(|connection| connection.is_enabled);
        let Some(connection) = connection else { return self.agent.use_endpoint(None) };
        let Some(remote) = &connection.remote else {
            return self.agent.use_endpoint(self.options.local.as_ref().map(LocalAgent::endpoint));
        };
        let Ok(address) = remote.address() else {
            return tracing::error!(target: "agent", "the saved address of the agent is not valid");
        };
        let (this, account) = (self.clone(), remote.fingerprint.clone());
        tokio::spawn(async move {
            // 换过签名的构建读钥匙串时系统会先问用户，可能要等很久。没有令牌也去连：由 Agent 的答复说明要重新配对。
            let token = this.secret(move |secrets, service| secrets.get(service, &account)).await;
            let token = token.unwrap_or_else(|error| {
                tracing::error!(target: "agent", %error, "the agent token could not be read");
                None
            });
            let token = Token::new(String::from_utf8(token.unwrap_or_default()).unwrap_or_default());
            // 等的时候可能已经换了别的，或者正在退出。
            let state = this.state.lock().unwrap();
            if state.connection.as_ref() == Some(&connection) && !state.is_stopped {
                this.agent.use_endpoint(Some(AgentEndpoint::Remote { address, token }));
            }
        });
    }

    async fn secret<T: Send + 'static>(
        &self,
        access: impl FnOnce(&dyn SecretStore, &str) -> Result<T, crate::platform::SecretStoreError> + Send + 'static,
    ) -> Result<T, Failure> {
        let (secrets, service) = (self.options.secrets.clone(), self.options.secret_service.clone());
        let done = tokio::task::spawn_blocking(move || access(&*secrets, &service)).await;
        Ok(done.map_err(|_| Failure::Storage(std::io::ErrorKind::Other))??)
    }

    // MARK: 安装、启用与移除

    /// 在这台设备上安装并启动；已经有一个在运行（用户自己安装的）就直接用它。
    pub async fn install(self: &Arc<Self>) {
        let this = self.clone();
        self.work(|state| state.connection.is_none(), async move {
            let local = this.local()?;
            let running = !local.is_installed() && AgentClient::new(local.endpoint()).settings().await.is_ok();
            if !running {
                local.install().await?;
            }
            this.set_connection(Some(Connection::local()))?;
            this.connect();
            Ok(())
        })
        .await;
    }

    fn local(&self) -> Result<&LocalAgent, Failure> {
        self.options.local.as_ref().ok_or(crate::agent::LocalAgentError::NotBundled.into())
    }

    /// 停用由应用安装在这台设备上的时，它的后台服务也停下；别的机器上的、用户自己安装的只是断开。
    pub async fn set_enabled(self: &Arc<Self>, enabled: bool) {
        let this = self.clone();
        self.work(
            move |state| state.connection.as_ref().is_some_and(|connection| connection.is_enabled != enabled),
            async move {
                let Some(connection) = this.connection() else { return Ok(()) };
                if let Some(local) = this.installed_here(&connection) {
                    if enabled { local.install().await? } else { local.stop().await? }
                }
                this.set_connection(Some(Connection { is_enabled: enabled, ..connection }))?;
                this.connect();
                Ok(())
            },
        )
        .await;
    }

    fn installed_here(&self, connection: &Connection) -> Option<&LocalAgent> {
        self.options.local.as_ref().filter(|local| connection.remote.is_none() && local.is_installed())
    }

    /// 不再使用这个 Agent。它自己的对话与记忆都留在原处，以后可以再连。
    pub async fn forget(self: &Arc<Self>) {
        let this = self.clone();
        self.work(|state| state.connection.is_some(), async move {
            let Some(old) = this.connection() else { return Ok(()) };
            if let Some(local) = this.installed_here(&old).filter(|_| old.is_enabled) {
                local.stop().await?;
            }
            let client = this.agent.client().filter(|_| this.agent.is_connected());
            if let (Some(remote), Some(client)) = (&old.remote, client) {
                // 让那台机器不再接受这台设备。没有做成就算了：令牌随后删掉，那里留下的只是一条记录。
                let _ = client.remove_client(&remote.client).await;
            }
            this.set_connection(None)?;
            this.connect();
            if let Some(remote) = old.remote {
                let delete =
                    move |secrets: &dyn SecretStore, service: &str| secrets.delete(service, &remote.fingerprint);
                if let Err(error) = this.secret(delete).await {
                    tracing::warn!(target: "agent", %error, "the agent token was not deleted");
                }
            }
            Ok(())
        })
        .await;
    }

    /// 同一时刻只做一件，不能做时不做任何事。界面不再等的时候（页面重新加载）照样做完。
    async fn work(
        self: &Arc<Self>,
        may_start: impl FnOnce(&State) -> bool,
        body: impl Future<Output = Result<(), Failure>> + Send + 'static,
    ) {
        let has_started = self.update(|state| {
            let may_start = !state.is_working && may_start(state);
            if may_start {
                (state.is_working, state.problem) = (true, None);
            }
            may_start
        });
        if !has_started {
            return;
        }
        let this = self.clone();
        let working = tokio::spawn(async move {
            let result = body.await;
            if let Err(error) = &result {
                tracing::error!(target: "agent", %error, "an operation on the agent failed");
            }
            this.update(|state| {
                (state.is_working, state.problem) = (false, result.err().map(|error| error.message()));
            });
        });
        let _ = working.await;
    }

    // MARK: Agent 的设置

    /// 改设置，等它以新的设置重新开始。有另一个修改还没有生效时不改。
    pub async fn change_settings(self: &Arc<Self>, change: pb::AgentSettingsChange) -> Result<(), pb::AgentProblem> {
        let request = settings_change(&change);
        let has_started = self.update(|state| {
            let may_start = state.changing.is_none();
            if may_start {
                (state.changing, state.problem) = (Some(change), None);
            }
            may_start
        });
        if !has_started {
            return Err(Failure::InProgress.message());
        }
        let this = self.clone();
        let changing = tokio::spawn(async move {
            let result = this.agent.change(&request).await.map_err(|error| agent_error(&error));
            if result.is_ok() {
                this.follow_settings(&request);
            }
            this.update(|state| (state.changing, state.problem) = (None, result.clone().err()));
            result
        });
        changing.await.unwrap_or_else(|_| Err(pb::AgentProblem::default()))
    }

    // MARK: 由谁回答

    /// 换成新的对话，由上次选的回答。
    pub fn start_new(&self) {
        self.agent.start_new();
        self.agent.prepare(self.state.lock().unwrap().choice.clone());
    }

    /// 换由谁回答、问到什么程度，从下一个问题起；以后新的对话也用它。「全部直接允许」只用于这一段。
    pub async fn choose(&self, mut choice: Choice) -> Result<(), pb::AgentProblem> {
        if choice.effort.is_some() && choice.backend.is_none() {
            // 强度是对着现在的模型选的：一起记下。
            let answering = self.agent.chat().answering;
            (choice.backend, choice.model) = (Some(answering.backend), Some(answering.model));
        }
        self.agent.choose(choice.clone()).await.map_err(|error| agent_error(&error))?;
        let permissions = choice.permissions.filter(|permissions| permissions != ALLOW_ALL);
        self.remember(|remembered| remembered.merge(Choice { permissions, ..choice }));
        Ok(())
    }

    /// 刚在设置里改过的，新的对话照设置来。
    fn follow_settings(&self, change: &SettingsChange) {
        self.remember(|choice| {
            if change.default_backend.is_some() || change.models.is_some() {
                (choice.backend, choice.model, choice.effort) = (None, None, None);
            }
            if change.permissions.is_some() {
                choice.permissions = None;
            }
        });
        self.agent.prepare(self.state.lock().unwrap().choice.clone());
    }

    fn remember(&self, change: impl FnOnce(&mut Choice)) {
        let mut state = self.state.lock().unwrap();
        change(&mut state.choice);
        let data = serde_json::to_vec(&state.choice).expect("a choice as JSON");
        if let Err(error) = self.options.preferences.set(keys::AGENT_CHOICE, Preference::Data(data)) {
            tracing::warn!(target: "agent", %error, "the choice of model and permissions was not saved");
        }
    }

    pub async fn models(&self, backend: &str) -> Result<Models, pb::AgentProblem> {
        let client = self.agent.client().ok_or_else(|| agent_error(&AgentError::NotConnected))?;
        client.models(backend).await.map_err(|error| agent_error(&error))
    }

    // MARK: 给界面的

    /// 除了 `memory`（[`super::agent_access`]）以外的全部。
    pub fn state(&self) -> pb::AgentState {
        let settings = self.agent.settings();
        let state = self.state.lock().unwrap();
        let connection = state.connection.as_ref();
        let (status, status_problem) = self.status(connection);
        let is_local = connection.is_some_and(|connection| connection.remote.is_none());
        let reported = settings.as_ref().map(|settings| settings.machine.clone());
        pb::AgentState {
            status: status.into(),
            status_problem: status_problem.into(),
            local: is_local,
            place: connection.map(|connection| place(connection, reported)).unwrap_or_default(),
            enabled: connection.is_some_and(|connection| connection.is_enabled),
            can_install: self.options.local.as_ref().is_some_and(LocalAgent::is_bundled),
            platform_supported: self.options.local.is_some(),
            reachable_addresses: match &settings {
                Some(settings) if is_local => reachable(&settings.remote, &self.options.local_addresses),
                _ => Vec::new(),
            },
            settings: settings.as_ref().filter(|_| connection.is_some()).map(settings_message).into(),
            working: state.is_working,
            problem: state.problem.clone().into(),
            changing: state.changing.clone().into(),
            pairing: state.pairing.as_ref().map(Pairing::message).into(),
            backend_setup: state.backend_setup.as_ref().map(BackendSetup::message).into(),
            ..Default::default()
        }
    }

    fn status(&self, connection: Option<&Connection>) -> (pb::AgentStatus, Option<pb::AgentProblem>) {
        let Some(connection) = connection else { return (pb::AgentStatus::NotSetUp, None) };
        if !connection.is_enabled {
            return (pb::AgentStatus::Disabled, None);
        }
        match self.agent.status() {
            AgentStatus::Connected => (pb::AgentStatus::Connected, None),
            AgentStatus::Stopped | AgentStatus::Connecting { failure: None } => (pb::AgentStatus::Connecting, None),
            AgentStatus::Connecting { failure: Some(error) } => {
                let status =
                    if error.needs_pairing() { pb::AgentStatus::NeedsPairing } else { pb::AgentStatus::Offline };
                (status, Some(agent_error(&error)))
            }
        }
    }

    /// 现在不能提问的原因。暂时连不上不算：对话照样能看，恢复之后接着用。
    pub fn cannot_ask(&self) -> Option<pb::AgentProblem> {
        if !self.connection().is_some_and(|connection| connection.is_enabled) {
            return Some(agent_error(&AgentError::NotConnected));
        }
        let settings = self.agent.settings()?;
        let answering = self.agent.chat().answering.backend;
        let backend = settings.backends.iter().find(|backend| backend.name == answering);
        let code = match backend {
            Some(backend) if backend.installed && backend.login != NO_LOGIN => return None,
            Some(backend) if backend.installed => "login_required",
            _ => "not_installed",
        };
        Some(problem::refused(&crate::agent::types::Problem::new(code, "")))
    }

    /// Agent 在哪台机器上，给用户看的。
    pub fn machine(&self) -> String {
        let reported = self.agent.settings().map(|settings| settings.machine);
        self.connection().map(|connection| place(&connection, reported)).unwrap_or_default()
    }
}

/// 做任何事之前都不问。
const ALLOW_ALL: &str = "approve-all";
/// 没有发现可以用的登录。
const NO_LOGIN: &str = "none";

fn place(connection: &Connection, reported: Option<String>) -> String {
    let address = connection.remote.as_ref().map(|remote| remote.address.clone());
    let names = [reported, Some(connection.machine.clone()), address];
    names.into_iter().flatten().find(|name| !name.is_empty()).unwrap_or_default()
}

/// `remote` 是它给其他设备的监听地址。返回在别的设备上可以输入的：缺省端口不写。
fn reachable(remote: &str, local: &LocalAddresses) -> Vec<String> {
    let Some((host, port)) = remote.rsplit_once(':') else { return Vec::new() };
    let host = host.trim_start_matches('[').trim_end_matches(']');
    let is_any = host.is_empty() || host.parse::<std::net::IpAddr>().is_ok_and(|address| address.is_unspecified());
    let hosts = if is_any { local() } else { vec![host.to_owned()] };
    let typed = hosts.into_iter().map(|host| {
        let port = port.parse().unwrap_or(DEFAULT_PORT);
        HostPort::from_typed_or(&host, port).map_or(host, |address| address.short_text_or(DEFAULT_PORT))
    });
    typed.collect()
}

fn settings_change(change: &pb::AgentSettingsChange) -> SettingsChange {
    let open = |is_open| if is_open { format!("0.0.0.0:{DEFAULT_PORT}") } else { String::new() };
    SettingsChange {
        default_backend: change.default_backend.clone(),
        permissions: change.permissions.clone(),
        models: change.model.clone().map(|model| [(change.model_backend.clone(), model)].into()),
        remote: change.open_to_network.map(open),
        amai: None,
    }
}

fn settings_message(settings: &Settings) -> pb::AgentSettings {
    let backends = settings.backends.iter().map(|backend| pb::AgentBackend {
        name: backend.name.clone(),
        installed: backend.installed,
        login: match backend.login.as_str() {
            "own" => pb::BackendLogin::Own,
            "shared" => pb::BackendLogin::Shared,
            NO_LOGIN => pb::BackendLogin::None,
            _ => pb::BackendLogin::Unspecified,
        }
        .into(),
        model: backend.model.clone().unwrap_or_default(),
        judges: backend.auto.unwrap_or_default(),
        ..Default::default()
    });
    pb::AgentSettings {
        version: settings.version.clone(),
        machine: settings.machine.clone(),
        default_backend: settings.default_backend.clone(),
        permissions: settings.permissions.clone(),
        backends: backends.collect(),
        open_to_network: !settings.remote.is_empty(),
        selectable: settings.is_selectable(),
        ..Default::default()
    }
}
