//! 让助手用的 Amai Agent 读得到个人记忆。
//!
//! 对 Hub 来说它是一个外部 Agent（`external:mcp:amai-agent`）：能读什么由授权决定，令牌说明它是谁，都与其他外部 Agent 相同，
//! 只是连接由这里替用户设好。授权在 Hub 上，对连接它的所有设备生效。

use std::collections::BTreeMap;
use std::net::UdpSocket;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_contract::hub::{self, PrivacyLevel};
use amai_contract::node as pb;
use connectrpc::ErrorCode;
use tokio::sync::watch;

use super::agent::ChosenAgent;
use super::agent::problem::Failure;
use crate::agent::AgentError;
use crate::agent::types::{AmaiChange, SettingsChange};
use crate::hub::endpoint::{HostPort, RemoteHubAddress};
use crate::hub::errors::HubError;
use crate::hub::mcp_tokens::McpTokens;
use crate::hub::ready_sync::ReadySync;
use crate::hub::ready_sync::network_access::{Listening, NetworkAccess};
use crate::hub::{HubClient, Priority};

/// 它作为 MCP 客户端的名称，与它在授权表里的主体。
const CLIENT: &str = "amai-agent";
const PRINCIPAL: &str = "external:mcp:amai-agent";
/// 0.5.0 及之前的内置助手。用户给过它的授权用作第一次的建议。
const FORMER_PRINCIPAL: &str = "assistant";

/// 可以授权的范围：六个记忆主题、活动记录、感知数据。
const SCOPES: [&str; 8] = [
    "memory:general",
    "memory:work",
    "memory:goals",
    "memory:social",
    "memory:health",
    "memory:finance",
    "activity",
    "observation",
];

/// 打开这台设备上的 Hub 的网络访问之后，等它真的在监听的上限。
const LISTENING_LIMIT: Duration = Duration::from_secs(15);

/// 记在 [`Connection::hub`](super::agent::connection::Connection::hub) 里：本机的 Agent 经 `amai-mcp` 连接，没有地址。
const BY_COMMAND: &str = "amai-mcp";

/// 每个范围的等级上限。没有出现的范围禁止访问。
#[derive(Clone, Debug, Default, PartialEq)]
pub struct MemoryCeilings(BTreeMap<&'static str, PrivacyLevel>);

impl MemoryCeilings {
    /// 不是助手的范围忽略；高于 L2 的按 L2，L3 与 L4 不对任何 Agent 开放。不认识的等级当作禁止访问。
    fn new<'a>(ceilings: impl IntoIterator<Item = (&'a str, Option<PrivacyLevel>)>) -> Self {
        let known = ceilings.into_iter().filter_map(|(scope, level)| {
            let scope = SCOPES.into_iter().find(|known| *known == scope)?;
            let level = match level? {
                PrivacyLevel::PRIVACY_LEVEL_UNSPECIFIED => return None,
                level @ (PrivacyLevel::L0 | PrivacyLevel::L1) => level,
                _ => PrivacyLevel::L2,
            };
            Some((scope, level))
        });
        Self(known.collect())
    }

    /// 综合、工作、目标、活动记录与感知数据开放到 L1；社交、健康、财务不开放。
    fn suggested() -> Self {
        let scopes = ["memory:general", "memory:work", "memory:goals", "activity", "observation"];
        Self::new(scopes.map(|scope| (scope, Some(PrivacyLevel::L1))))
    }

    fn granted_to(principal: &str, grants: &[hub::AccessGrant]) -> Self {
        let own = grants.iter().filter(|grant| grant.principal == principal);
        Self::new(own.map(|grant| (grant.scope.as_str(), grant.max_level.as_known())))
    }

    pub fn from_messages(ceilings: &[pb::MemoryCeiling]) -> Self {
        Self::new(ceilings.iter().map(|ceiling| (ceiling.scope.as_str(), ceiling.level.as_known())))
    }

    pub fn messages(&self) -> Vec<pb::MemoryCeiling> {
        let ceilings = self.0.iter().map(|(scope, level)| pb::MemoryCeiling {
            scope: (*scope).to_owned(),
            level: (*level).into(),
            ..Default::default()
        });
        ceilings.collect()
    }
}

pub struct AgentAccessOptions {
    pub chosen: Arc<ChosenAgent>,
    pub hub: HubClient,
    pub tokens: Arc<McpTokens>,
    /// 用的是别的设备上的 Hub 时，它的地址。
    pub remote: Option<RemoteHubAddress>,
    /// 这台设备管理着自己的 Hub 时才有。
    pub network: Option<Arc<NetworkAccess>>,
    pub ready: Arc<ReadySync>,
    /// 启动 `amai-mcp` 的命令，不含 `--client`。`None`：没有附带它。
    pub forwarder: Option<Vec<String>>,
}

pub struct AgentAccess {
    options: AgentAccessOptions,
    state: Mutex<State>,
    version: watch::Sender<u64>,
}

#[derive(Default)]
struct State {
    link: Link,
    is_working: bool,
    problem: Option<pb::AgentProblem>,
}

/// Agent 与 Amai 的连接。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
enum Link {
    /// 连着 Agent 时才知道。
    #[default]
    Unknown,
    /// 还没有由这里连接。
    Off,
    /// 它用自己的配置连着，这里的授权对它不起作用。
    Own,
    Connected {
        tools: usize,
    },
    /// Agent 说的原因。
    Failed(String),
}

impl AgentAccess {
    pub fn new(options: AgentAccessOptions) -> Arc<Self> {
        Arc::new(Self { options, state: Mutex::default(), version: watch::Sender::new(0) })
    }

    pub fn subscribe(&self) -> watch::Receiver<u64> {
        self.version.subscribe()
    }

    pub fn message(&self) -> pb::MemoryLink {
        use pb::MemoryLinkStatus as Status;
        let state = self.state.lock().unwrap();
        let (status, tools, error) = match &state.link {
            Link::Unknown => (Status::Unspecified, 0, ""),
            Link::Off => (Status::Off, 0, ""),
            Link::Own => (Status::Own, 0, ""),
            Link::Connected { tools } => (Status::Connected, *tools, ""),
            Link::Failed(error) => (Status::Failed, 0, error.as_str()),
        };
        pb::MemoryLink {
            status: status.into(),
            tools: i32::try_from(tools).unwrap_or(i32::MAX),
            error: error.to_owned(),
            working: state.is_working,
            problem: state.problem.clone().into(),
            opens_network: self.opens_network(),
            ..Default::default()
        }
    }

    /// 要让另一台机器上的 Agent 读到这台设备上的记忆，这台设备得接受来自网络的连接。
    fn opens_network(&self) -> bool {
        let is_elsewhere = self.options.chosen.connection().is_some_and(|connection| connection.remote.is_some());
        is_elsewhere && self.options.network.as_ref().is_some_and(|network| !network.is_enabled())
    }

    fn update<T>(&self, change: impl FnOnce(&mut State) -> T) -> T {
        let result = change(&mut self.state.lock().unwrap());
        self.version.send_modify(|version| *version += 1);
        result
    }

    // MARK: 授权

    /// 现在的授权，与还没有授权过时建议的一份。
    pub async fn ceilings(&self) -> Result<(MemoryCeilings, MemoryCeilings), HubError> {
        let grants = self.grants().await?;
        let former = MemoryCeilings::granted_to(FORMER_PRINCIPAL, &grants);
        let suggestion = if former.0.is_empty() { MemoryCeilings::suggested() } else { former };
        Ok((MemoryCeilings::granted_to(PRINCIPAL, &grants), suggestion))
    }

    async fn grants(&self) -> Result<Vec<hub::AccessGrant>, HubError> {
        let reply = self.privacy().list_grants(hub::ListGrantsRequest::default()).await?;
        Ok(reply.into_owned().grants)
    }

    fn privacy(&self) -> hub::PrivacyServiceClient<HubClient> {
        self.hub().service(hub::PrivacyServiceClient::new)
    }

    /// 用户正等着结果。
    fn hub(&self) -> HubClient {
        self.options.hub.with_priority(Priority::Interactive)
    }

    /// 保存授权，再让 Agent 连过来。L2 与打开网络由界面先取得确认。
    pub async fn apply(self: &Arc<Self>, new: MemoryCeilings) -> Result<(), pb::AgentProblem> {
        let this = self.clone();
        self.work(async move {
            let old = MemoryCeilings::granted_to(PRINCIPAL, &this.grants().await?);
            this.options.tokens.enable_mcp().await?;
            // 先有令牌再写授权（`McpTokens::before_grant`）。
            this.options.tokens.ensure_shared(CLIENT).await?;
            for scope in SCOPES {
                match (new.0.get(scope), old.0.get(scope)) {
                    (new, old) if new == old => {}
                    (Some(level), _) => this.set_grant(scope, *level).await?,
                    (None, _) => this.remove_grant(scope).await?,
                }
            }
            let link = this.current_link().await;
            let is_connected = matches!(link, Link::Connected { .. });
            this.update(|state| state.link = link);
            if is_connected { Ok(()) } else { this.connect().await }
        })
        .await
    }

    async fn set_grant(&self, scope: &str, level: PrivacyLevel) -> Result<(), HubError> {
        let request = hub::SetGrantRequest {
            principal: PRINCIPAL.to_owned(),
            scope: scope.to_owned(),
            max_level: level.into(),
            sensitive_confirmed: level == PrivacyLevel::L2,
            allows_images: false,
            ..Default::default()
        };
        self.privacy().set_grant(request).await?;
        Ok(())
    }

    async fn remove_grant(&self, scope: &str) -> Result<(), HubError> {
        let request = hub::RemoveGrantRequest {
            principal: PRINCIPAL.to_owned(),
            scope: scope.to_owned(),
            ..Default::default()
        };
        self.privacy().remove_grant(request).await?;
        Ok(())
    }

    /// 再告诉 Agent 一次怎样连过来：令牌或地址变了之后。
    pub async fn reconnect(self: &Arc<Self>) -> Result<(), pb::AgentProblem> {
        let this = self.clone();
        self.work(async move {
            this.options.tokens.enable_mcp().await?;
            this.connect().await
        })
        .await
    }

    /// 不再使用这个 Agent：收回它读取记忆、操作设备的权限与令牌，再断开。别的设备上的应用也在用它时，权限留着。
    pub async fn forget_agent(self: &Arc<Self>) {
        let this = self.clone();
        // 没有收回的说明已经在状态里；Agent 照样移除。
        let forgetting = tokio::spawn(async move {
            let _ = this.revoke_all().await;
            this.options.chosen.forget().await;
        });
        let _ = forgetting.await;
    }

    async fn revoke_all(self: &Arc<Self>) -> Result<(), pb::AgentProblem> {
        let this = self.clone();
        self.work(async move {
            let (tokens, chosen) = (&this.options.tokens, &this.options.chosen);
            if tokens.is_used_elsewhere(CLIENT).await? {
                return Ok(());
            }
            let is_told = chosen.connection().is_some_and(|connection| connection.hub.is_some());
            if is_told && chosen.agent().is_connected() {
                // 它正在执行时会拒绝。授权与令牌照样收回，它就连不上了。
                let off = AmaiChange { enabled: false, ..AmaiChange::default() };
                let _ = chosen.agent().change(&SettingsChange { amai: Some(off), ..SettingsChange::default() }).await;
            }
            let grants = this.grants().await?;
            for grant in grants.iter().filter(|grant| grant.principal == PRINCIPAL) {
                this.remove_grant(&grant.scope).await?;
            }
            this.revoke_devices().await?;
            tokens.revoke_all(PRINCIPAL).await?;
            this.update(|state| state.link = Link::Unknown);
            Ok(())
        })
        .await
    }

    /// 操作设备的授权（ADR-0031）。
    async fn revoke_devices(&self) -> Result<(), HubError> {
        let control = self.hub().service(hub::DeviceControlServiceClient::new);
        let grants = match control.get_device_control(hub::GetDeviceControlRequest::default()).await {
            Ok(reply) => reply.into_owned().grants,
            // 这个 Hub 还没有设备操控。
            Err(error) if error.code == ErrorCode::Unimplemented => return Ok(()),
            Err(error) => return Err(error.into()),
        };
        for grant in grants.into_iter().filter(|grant| grant.principal == PRINCIPAL) {
            let nothing = hub::DeviceGrant { mode: hub::DeviceGrantMode::default().into(), ..grant };
            let request = hub::SetDeviceGrantRequest { grant: Some(nothing).into(), ..Default::default() };
            match control.set_device_grant(request).await {
                // 撤销「查看」时「输入」跟着一起撤销了。
                Err(error) if error.code != ErrorCode::NotFound => return Err(error.into()),
                _ => {}
            }
        }
        Ok(())
    }

    /// 同一时刻只做一件。界面不再等的时候照样做完。
    async fn work(
        self: &Arc<Self>,
        body: impl Future<Output = Result<(), Failure>> + Send + 'static,
    ) -> Result<(), pb::AgentProblem> {
        let has_started = self.update(|state| {
            let may_start = !state.is_working;
            if may_start {
                (state.is_working, state.problem) = (true, None);
            }
            may_start
        });
        if !has_started {
            return Err(Failure::InProgress.message());
        }
        let this = self.clone();
        let working = tokio::spawn(async move {
            let result = body.await.map_err(|error| {
                tracing::error!(target: "agent", %error, "connecting the agent to the hub failed");
                error.message()
            });
            this.update(|state| (state.is_working, state.problem) = (false, result.clone().err()));
            result
        });
        working.await.unwrap_or_else(|_| Err(pb::AgentProblem::default()))
    }

    // MARK: 告诉 Agent 怎样连过来

    async fn connect(&self) -> Result<(), Failure> {
        let chosen = &self.options.chosen;
        if chosen.agent().client().is_none() {
            return Err(AgentError::NotConnected.into());
        }
        let route = self.route().await?;
        let hub = route.url.clone().unwrap_or_else(|| BY_COMMAND.to_owned());
        chosen.agent().change(&SettingsChange { amai: Some(route), ..SettingsChange::default() }).await?;
        chosen.remember_hub(&hub)?;
        let link = self.current_link().await;
        self.update(|state| state.link = link);
        Ok(())
    }

    /// 本机的 Agent 与其他外部 Agent 一样经 `amai-mcp`：Hub 在哪里、连不连得上都由它处理。另一台机器上的直接连 Hub 的 MCP 地址。
    async fn route(&self) -> Result<AmaiChange, Failure> {
        let token = self.options.tokens.ensure_shared(CLIENT).await?;
        if self.options.chosen.is_local() {
            let mut command = self.options.forwarder.clone().ok_or(Failure::NoForwarder)?;
            command.extend(["--client", CLIENT].map(str::to_owned));
            return Ok(AmaiChange { enabled: true, command: Some(command), ..AmaiChange::default() });
        }
        let (url, fingerprint) = match (&self.options.remote, &self.options.network) {
            (Some(hub), _) => (format!("https://{}/mcp", hub.address), hub.fingerprint.to_string()),
            (None, Some(network)) => {
                let listening = self.listening(network).await?;
                let url = self.own_url(network, &listening).await.ok_or(Failure::NoNetwork)?;
                (url, listening.fingerprint)
            }
            (None, None) => return Err(Failure::NoNetwork),
        };
        let fingerprint = Some(fingerprint);
        Ok(AmaiChange { enabled: true, url: Some(url), fingerprint, token: Some(token), ..AmaiChange::default() })
    }

    /// 让这台设备上的 Hub 接受来自网络的连接，等到它真的在监听。
    async fn listening(&self, network: &NetworkAccess) -> Result<Listening, Failure> {
        if !network.is_enabled() {
            network.set(Some(true), None)?;
            self.options.ready.rerun(NetworkAccess::STEP);
        }
        // 端口暂时被占用时会一直重试：看它真的开始监听，不看第一次的结果。
        let mut listening = network.listening();
        let _ = tokio::time::timeout(LISTENING_LIMIT, listening.wait_for(|listening| *listening)).await;
        network.endpoint().ok_or(Failure::NoNetwork)
    }

    /// 这台设备上的 Hub 对 Agent 那台机器来说的 MCP 地址。没有指定监听哪个网络时，用与 Agent 说话时这台设备自己的那个地址。
    async fn own_url(&self, network: &NetworkAccess, listening: &Listening) -> Option<String> {
        let port = listening.address.rsplit_once(':')?.1.to_owned();
        let fixed = network.current().host;
        let host = if fixed.is_empty() {
            let agent = self.options.chosen.connection()?.remote?.address().ok()?.address;
            tokio::task::spawn_blocking(move || address_facing(&agent)).await.ok()??
        } else {
            fixed
        };
        let host = if host.contains(':') { format!("[{host}]") } else { host };
        Some(format!("https://{host}:{port}/mcp"))
    }

    // MARK: 现在连得上吗

    /// Agent 连着的时候跟着它，直到取消：每次连上都看一次；这台设备换了网络、地址变了的话，它记着的是旧的，替它改过来。
    pub async fn run(self: Arc<Self>) {
        let agent = self.options.chosen.agent();
        let mut versions = agent.subscribe();
        // 自己的 Hub 刚开始监听（换了网络、重新启动之后）时也看一次。
        let mut listening = match &self.options.network {
            Some(network) => network.listening(),
            None => watch::channel(false).1,
        };
        let mut seen = None;
        loop {
            let now = (agent.connections(), *listening.borrow_and_update());
            if agent.is_connected() && seen != Some(now) {
                seen = Some(now);
                self.refresh().await;
            }
            tokio::select! {
                changed = versions.changed() => if changed.is_err() { return },
                Ok(()) = listening.changed() => {}
            }
        }
    }

    /// 让 Agent 现在连一次 Amai，看连不连得上；它记着的地址已经不是这台设备的，就先改过来。
    pub async fn refresh(self: &Arc<Self>) {
        if self.is_moved().await {
            // 没有成功的原因已经在状态里。
            let _ = self.reconnect().await;
        } else if !self.state.lock().unwrap().is_working {
            let link = self.current_link().await;
            self.update(|state| {
                // 等的时候开始做别的了：以那边的为准。
                if !state.is_working {
                    state.link = link;
                }
            });
        }
    }

    async fn is_moved(&self) -> bool {
        let Some(network) = &self.options.network else { return false };
        let known = self.options.chosen.connection().and_then(|connection| connection.hub);
        let used = self.options.chosen.agent().settings().and_then(|settings| settings.amai.url);
        // 用户自己给它配置了别的地址时不动。
        let (Some(known), Some(listening)) = (known.filter(|known| used.as_ref() == Some(known)), network.endpoint())
        else {
            return false;
        };
        self.own_url(network, &listening).await.is_some_and(|url| url != known)
    }

    async fn current_link(&self) -> Link {
        let (agent, connection) = (self.options.chosen.agent(), self.options.chosen.connection());
        let (Some(client), Some(settings)) = (agent.client().filter(|_| agent.is_connected()), agent.settings()) else {
            return Link::Unknown;
        };
        if !settings.amai.enabled {
            return Link::Off;
        }
        if connection.is_none_or(|connection| connection.hub.is_none()) {
            return Link::Own;
        }
        match client.amai().await {
            Ok(status) => match status.error.filter(|error| !error.is_empty()) {
                Some(error) => Link::Failed(error),
                None => Link::Connected { tools: status.tools.len() },
            },
            Err(_) => Link::Unknown,
        }
    }
}

/// 与 `peer` 说话时这台设备用的地址。不发出任何东西：连接一个 UDP 套接字只是让系统选好路由。
fn address_facing(peer: &HostPort) -> Option<String> {
    use std::net::ToSocketAddrs;
    let peer = (peer.host(), peer.port()).to_socket_addrs().ok()?.next()?;
    let socket = UdpSocket::bind(if peer.is_ipv4() { "0.0.0.0:0" } else { "[::]:0" }).ok()?;
    socket.connect(peer).ok()?;
    Some(socket.local_addr().ok()?.ip().to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn grant(principal: &str, scope: &str, level: PrivacyLevel) -> hub::AccessGrant {
        let (principal, scope) = (principal.to_owned(), scope.to_owned());
        hub::AccessGrant { principal, scope, max_level: level.into(), ..Default::default() }
    }

    #[test]
    fn only_the_scopes_of_the_assistant_can_be_granted_up_to_l2() {
        let grants = [
            grant(PRINCIPAL, "memory:work", PrivacyLevel::L3),
            grant(PRINCIPAL, "activity", PrivacyLevel::L0),
            grant(PRINCIPAL, "observation", PrivacyLevel::default()),
            grant(PRINCIPAL, "engine", PrivacyLevel::L1),
            grant("external:mcp:codex", "memory:health", PrivacyLevel::L1),
        ];
        let ceilings = MemoryCeilings::granted_to(PRINCIPAL, &grants);
        let expected = [("activity", PrivacyLevel::L0), ("memory:work", PrivacyLevel::L2)];
        assert_eq!(ceilings, MemoryCeilings(expected.into()));
        assert_eq!(MemoryCeilings::from_messages(&ceilings.messages()), ceilings);
        let suggested = MemoryCeilings::suggested();
        let scopes: Vec<_> = suggested.0.keys().copied().collect();
        assert_eq!(scopes, ["activity", "memory:general", "memory:goals", "memory:work", "observation"]);
        assert!(suggested.0.values().all(|level| *level == PrivacyLevel::L1));
    }

    #[test]
    fn the_address_facing_a_peer_is_one_of_this_device() {
        assert_eq!(address_facing(&"127.0.0.1:9".parse().unwrap()).as_deref(), Some("127.0.0.1"));
        assert_eq!(address_facing(&"no-such-host.invalid:9".parse().unwrap()), None);
    }
}
