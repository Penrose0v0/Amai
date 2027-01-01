//! 组合根：一台设备上的 Node 由哪些部分组成、按什么顺序启停，以及它对界面与外壳给出的状态。

use std::sync::{Arc, OnceLock};
use std::time::Duration;

use amai_contract::node as pb;
use connectrpc::ConnectError;
use jiff::tz::TimeZone;
use tokio::sync::watch;
use tokio::task::JoinSet;

use crate::agent::{Agent, LocalAgent, Timing};
use crate::clock::Clock;
use crate::config::{self, ConfigFile, Configuration, Language, Loaded, RegionalFormat};
use crate::control::{DeviceControl, DeviceControlOptions};
use crate::hub::auth::{
    DeviceDescription, DeviceKeyAuthenticator, Enrollment, HubAuthenticator, LocalTokenAuthenticator,
};
use crate::hub::client::ClientInfo;
use crate::hub::keys::DeviceKeyStore;
use crate::hub::location::{HubLocation, LocationInputs, uses_local_token};
use crate::hub::mcp_tokens::McpTokens;
use crate::hub::monitor::ConnectionMonitor;
use crate::hub::pairing::{HubJoin, JoinContext, PairingPrompt, PairingRequestWatcher};
use crate::hub::ready_sync::network_access::{LocalAddresses, NetworkAccess};
use crate::hub::ready_sync::secrets_import::SecretsImport;
use crate::hub::ready_sync::{ReadySync, Step};
use crate::hub::remote::RemoteHubSettings;
use crate::hub::settings_mirror::SettingsMirror;
use crate::hub::supervisor::{HubProgram, HubSupervisor, SupervisorConfig};
use crate::hub::{HubClient, HubEndpoint};
use crate::instance::{BaseDirectories, Environment, Instance, NodePaths};
use crate::leftovers::Leftovers;
use crate::outbox::IngestPipeline;
use crate::perception::coordinator::Coordinator;
use crate::perception::live::{LiveContext, LiveSources, TargetApp};
use crate::perception::privacy::ExclusionRules;
use crate::platform::Platform;
use crate::preferences::{self, ImagePolicy, Preference, PreferenceStore};
use crate::rules::{L4Rules, PrivacyRules};
use crate::seal::egress::EgressGate;
use crate::service::agent::AgentApi;
use crate::service::assistant::AssistantApi;
use crate::service::devices::DevicesApi;
use crate::service::export::ExportApi;
use crate::service::intercept::Intercepted;
use crate::service::node::NodeApi;
use crate::service::{Api, Services};
use agent::{ChosenAgent, ChosenAgentOptions};
use agent_access::{AgentAccess, AgentAccessOptions};
use approvals::Approvals;
use assistant::{Assistant, AssistantOptions, PanelOptions};
use changes::ChangeFeed;
use connection::{HubChange, HubConnection, HubSource};
use recording::{Recording, RecordingOptions};
use screen_context::ScreenReader;
use settings::{DeviceSettings, DeviceSettingsOptions, Folders};
use shell::{Navigator, Shell, Updater};
use status::{Status, StatusBoard, StatusInputs};

pub mod agent;
pub mod agent_access;
pub mod approvals;
pub mod assistant;
mod capture;
pub mod changes;
pub mod connection;
mod hub_link;
pub mod recording;
pub mod screen_context;
pub mod sealing;
pub mod settings;
pub mod shell;
pub mod status;
#[cfg(test)]
mod tests;
pub mod updates;
mod upkeep;

/// 启动之后才有的部分（采集、发件箱）。
///
/// 界面的服务在启动之前就建立好；这些部分没能启动时，记忆、设置与设备照常可用，只有用到它们的操作报错。
pub struct Started<T>(Arc<OnceLock<Arc<T>>>);

impl<T> Started<T> {
    /// 启动好了。只有第一次有效：一次运行里不会启动两次。
    pub fn set(&self, part: Arc<T>) {
        let _ = self.0.set(part);
    }

    pub fn get(&self) -> Result<Arc<T>, ConnectError> {
        self.0.get().cloned().ok_or_else(|| ConnectError::failed_precondition("this part of the node has not started"))
    }
}

impl<T> Clone for Started<T> {
    fn clone(&self) -> Self {
        Self(self.0.clone())
    }
}

impl<T> Default for Started<T> {
    fn default() -> Self {
        Self(Arc::default())
    }
}

/// 这台设备的情况，由平台取得。
#[derive(Clone)]
pub struct Device {
    /// 电脑的名称。配对时对方看到它。
    pub name: String,
    /// 系统的首选语言，从最想要的开始。
    pub languages: Vec<String>,
    /// 系统的地区与时制，显示日期与数字用。
    pub regional_format: RegionalFormat,
    pub time_zone: TimeZone,
    /// 当前用户的编号，只在 macOS 上有意义。
    pub uid: u32,
    /// 在别的设备上可以输入的地址与名称。
    pub local_addresses: LocalAddresses,
}

/// 建立一个 Node 所需的一切。
pub struct NodeOptions<'a> {
    pub instance: Instance,
    pub base: BaseDirectories,
    pub paths: NodePaths,
    pub environment: Environment<'a>,
    pub platform: Platform,
    pub device: Device,
    pub preferences: Arc<dyn PreferenceStore>,
    pub shell: Arc<dyn Shell>,
    pub updater: Arc<dyn Updater>,
    pub clock: Arc<dyn Clock>,
    pub app_version: String,
    /// 这个应用自己的标识（macOS 是 bundle id，Windows 是可执行文件名）：它的窗口从不采集。
    pub own_app_ids: Vec<String>,
    pub hub_program: HubProgram,
    /// 装在这台设备上的 Amai Agent（[`LocalAgent::of_instance`]）。`None`：这个平台不支持，助手只能用别的机器上的。
    pub local_agent: Option<LocalAgent>,
    /// 启动附带的 `amai-mcp` 的命令。没有附带时是 `None`。
    pub mcp_forwarder: Option<Vec<String>>,
}

/// 一台设备上的 Node。释放即停止，但不等收尾：正常退出要先 [`stop`](Self::stop)。
pub struct Node {
    parts: Parts,
    api: Api,
    /// 一直在后台运行的。停止之后是 `None`。
    tasks: tokio::sync::Mutex<Option<JoinSet<()>>>,
}

/// 互相配合的各部分。建立之后不再换。
struct Parts {
    platform: Platform,
    clock: Arc<dyn Clock>,
    paths: NodePaths,
    instance: Instance,
    configuration: Configuration,
    device: Device,
    app_version: String,
    hub_program: HubProgram,
    /// 数据目录没有建成时的原因。
    directories: std::io::Result<()>,

    location: HubLocation,
    hub: HubClient,
    /// 用设备身份登录时才有。
    identity: Option<Arc<DeviceKeyAuthenticator>>,
    connection: Arc<HubConnection>,
    ready: Arc<ReadySync>,
    mirror: Arc<SettingsMirror>,
    changes: ChangeFeed,
    requests: Arc<PairingRequestWatcher>,

    exclusions: ExclusionRules,
    privacy: PrivacyRules,
    target: Arc<TargetApp>,
    live: Arc<LiveContext>,
    capture: Started<Coordinator>,
    ingest: Started<IngestPipeline>,

    board: Arc<StatusBoard>,
    settings: Arc<DeviceSettings>,
    recording: Arc<Recording>,
    navigator: Arc<Navigator>,
    assistant: Arc<Assistant>,
    control: Arc<DeviceControl>,
    chosen: Arc<ChosenAgent>,
    access: Arc<AgentAccess>,
    approvals: Arc<Approvals>,
}

/// 问了一句、Agent 还没有连上时，最多等多久。刚从睡眠中醒来时几秒就好。
const AGENT_PATIENCE: Duration = Duration::from_secs(8);

impl Node {
    /// 建立各部分，还不启动：界面立即可用，要等启动的部分先报"还没有启动"。
    ///
    /// 只读一个小的配置文件，不会失败；数据目录建不出来等问题在 [`start`](Self::start) 时写进状态。在 tokio 运行时里调用。
    pub fn new(options: NodeOptions) -> Self {
        let NodeOptions {
            instance,
            base,
            paths,
            environment,
            platform,
            device,
            preferences,
            shell,
            updater,
            clock,
            app_version,
            own_app_ids,
            hub_program,
            local_agent,
            mcp_forwarder,
        } = options;

        let directories = paths.create();
        let config = ConfigFile::new(paths.config(), &instance, paths.os(), Language::initial(&device.languages));
        let Loaded { configuration, problems, exclusions_intact } = config.load();
        let memory = configuration.memory.directory(&base);

        // 到 Hub 的连接。
        let inputs = LocationInputs {
            preferences: preferences.clone(),
            environment,
            instance: &instance,
            base: &base,
            paths: &paths,
            uid: device.uid,
        };
        let location = HubLocation::find(&inputs);
        let hub_data = location.data_directory(&paths);
        let description = DeviceDescription { name: device.name.clone(), platform: platform.name };
        let key_service = instance.hub_device_key_service();
        let identity = (!uses_local_token(&inputs) || location.is_remote()).then(|| {
            let keys = |account: String| DeviceKeyStore::new(platform.secrets.clone(), &key_service, account);
            let (keys, enrollment) = match &location {
                HubLocation::Remote(remote) => {
                    (keys(remote.address.fingerprint.to_string()).only_for(&remote.device_id), Enrollment::None)
                }
                HubLocation::Managed(layout) => (keys(layout.device_key_account()), local_enrollment(&hub_data)),
                HubLocation::External { endpoint, .. } => {
                    (keys(endpoint.as_os_str().to_string_lossy().into_owned()), local_enrollment(&hub_data))
                }
            };
            Arc::new(DeviceKeyAuthenticator::new(keys, enrollment, description.clone(), clock.clone()))
        });
        let authenticator: Arc<dyn HubAuthenticator> = match &identity {
            Some(identity) => identity.clone(),
            None => Arc::new(LocalTokenAuthenticator::new(&hub_data)),
        };
        let endpoint = match &location {
            HubLocation::Remote(remote) => remote.endpoint(),
            HubLocation::Managed(layout) => HubEndpoint::local(&layout.endpoint, &platform),
            HubLocation::External { endpoint, .. } => HubEndpoint::local(endpoint, &platform),
        };
        let hub = HubClient::new(endpoint, authenticator);
        let admin = Arc::new(hub.clone());
        let remote = match &location {
            HubLocation::Remote(remote) => Some(remote),
            _ => None,
        };

        // Hub 每次就绪之后要做一遍的事。
        let images = ImagePolicy::new(remote.map(|remote| remote.address.fingerprint.key()).as_deref());
        let mirror = Arc::new(SettingsMirror::new(hub.clone(), preferences.clone(), images));
        let tokens = McpTokens::new(admin.clone(), &hub_data, remote.map(|remote| remote.device_id.clone()));
        let tokens = Arc::new(tokens);
        let mut steps: Vec<Step> = vec![mirror.step(), tokens.step(hub.clone())];
        let network = matches!(location, HubLocation::Managed(_)).then(|| {
            let port = instance.hub_network_port();
            let addresses = device.local_addresses.clone();
            Arc::new(NetworkAccess::new(admin.clone(), preferences.clone(), port, addresses))
        });
        if let Some(network) = &network {
            let secrets = SecretsImport {
                hub: admin.clone(),
                secrets: platform.secrets.clone(),
                preferences: preferences.clone(),
                service_prefix: instance.secret_service_prefix(),
                hub_data_directory: hub_data,
            };
            steps.extend([secrets.step(), network.step()]);
        }
        let ready = Arc::new(ReadySync::new(steps));

        let connection = Arc::new(HubConnection::new(&location));
        // 只有这两种情况下才会出现配对请求：连着远程的 Hub，或者自己的 Hub 正在接受其他设备。
        let may_receive = match &network {
            Some(network) => network.listening(),
            None if location.is_remote() => connection.connected(),
            None => watch::channel(false).1,
        };
        let requests = Arc::new(PairingRequestWatcher::start(&hub, !location.is_remote(), may_receive));
        let changes = ChangeFeed::new();

        // 助手与采集共用的部分。
        let exclusions = ExclusionRules::configured(&configuration.exclusions, &own_app_ids);
        let privacy = PrivacyRules::new(L4Rules::default());
        let target = Arc::new(TargetApp::follow(&*platform.frontmost, std::process::id()));
        let sources = LiveSources::new(&platform, clock.clone());
        let live = Arc::new(LiveContext::new(sources, target.clone(), exclusions.clone()));
        let reader = ScreenReader {
            live: live.clone(),
            gate: EgressGate::new(privacy.clone()),
            recognizer: platform.recognizer.clone(),
            clock: clock.clone(),
        };
        let control = Arc::new(DeviceControl::new(DeviceControlOptions {
            hub: hub.clone(),
            platform: &platform,
            live: live.clone(),
            reader: reader.clone(),
            shell: shell.clone(),
            preferences: preferences.clone(),
            clock: clock.clone(),
            home: base.home.clone(),
        }));
        let chosen = ChosenAgent::new(
            Agent::new(Timing::default(), AGENT_PATIENCE),
            ChosenAgentOptions {
                local: local_agent,
                preferences: preferences.clone(),
                secrets: platform.secrets.clone(),
                secret_service: format!("{}.agent", instance.secret_service_prefix()),
                device_name: device.name.clone(),
                local_addresses: device.local_addresses.clone(),
                shell: shell.clone(),
            },
        );
        let access = AgentAccess::new(AgentAccessOptions {
            chosen: chosen.clone(),
            hub: hub.clone(),
            tokens: tokens.clone(),
            remote: remote.map(|remote| remote.address.clone()),
            network: network.clone(),
            ready: ready.clone(),
            forwarder: mcp_forwarder,
        });
        let assistant = Assistant::new(AssistantOptions {
            reader,
            panel: panel_options(&*preferences),
            chosen: chosen.clone(),
            hub: admin.clone(),
            screens_input: Box::new({
                let mirror = mirror.clone();
                move || mirror.screens_user_input()
            }),
        });
        let approvals = Approvals::new(chosen.clone(), assistant.clone(), hub.clone(), shell.clone());

        // 界面用的服务。
        let (capture, ingest) = (Started::default(), Started::default());
        let recording = Arc::new(Recording::new(RecordingOptions {
            preferences: preferences.clone(),
            permissions: platform.permissions.clone(),
            shell: shell.clone(),
            capture: Started::clone(&capture),
            ingest: Started::clone(&ingest),
            exclusions_intact,
        }));
        let settings = Arc::new(DeviceSettings::new(DeviceSettingsOptions {
            config,
            configuration: configuration.clone(),
            folders: Folders { data: paths.root().to_owned(), memory: memory.clone() },
            os: paths.os(),
            preferences: preferences.clone(),
            shell: shell.clone(),
            apps: platform.apps.clone(),
            system_languages: device.languages.clone(),
            regional_format: device.regional_format.clone(),
        }));
        if !*recording.needs_onboarding().borrow() {
            settings.enable_hot_key();
        }
        let navigator = Navigator::new(shell.clone());
        let board = Arc::new(StatusBoard::new(StatusInputs {
            config_problems: problems.iter().map(|item| config::problem(item)).collect(),
            hub: connection.state().borrow().clone(),
            onboarding_required: *recording.needs_onboarding().borrow(),
            platform: contract_platform(paths.os()),
            app_version: app_version.clone(),
            device_id: remote.map(|remote| remote.device_id.clone()).unwrap_or_default(),
            device_control: control.status().borrow().clone(),
            ..Default::default()
        }));
        let services = Services {
            node: NodeApi {
                status: board.subscribe(),
                navigator: navigator.clone(),
                recording: recording.clone(),
                settings: settings.clone(),
                leftovers: Arc::new(Leftovers::new(&paths, &memory)),
                apps: platform.apps.clone(),
                shell: shell.clone(),
                updater,
                connection: connection.clone(),
                control: control.clone(),
            },
            agent: AgentApi { chosen: chosen.clone(), access: access.clone() },
            assistant: AssistantApi {
                chosen: chosen.clone(),
                approvals: approvals.clone(),
                assistant: assistant.clone(),
                shell: shell.clone(),
                navigator: navigator.clone(),
                save_options: Box::new({
                    let preferences = preferences.clone();
                    move |options| save_panel_options(&*preferences, options)
                }),
            },
            devices: DevicesApi {
                join: HubJoin::new(JoinContext {
                    device: description,
                    secrets: platform.secrets.clone(),
                    key_service,
                    settings: RemoteHubSettings::new(preferences.clone()),
                }),
                remote: RemoteHubSettings::new(preferences),
                network,
                ready: ready.clone(),
                requests: requests.clone(),
                tokens: tokens.clone(),
                ingest: ingest.clone(),
                shell: shell.clone(),
            },
            export: ExportApi::new(admin.clone(), shell, clock.clone(), memory),
            intercepted: Intercepted { hub: hub.clone(), ingest: ingest.clone(), tokens, changes: changes.clone() },
        };
        let api = Api::new(services.router(), admin).with_agent(chosen.agent().clone());

        let parts = Parts {
            platform,
            clock,
            paths,
            instance,
            configuration,
            device,
            app_version,
            hub_program,
            directories,
            location,
            hub,
            identity,
            connection,
            ready,
            mirror,
            changes,
            requests,
            exclusions,
            privacy,
            target,
            live,
            capture,
            ingest,
            board,
            settings,
            recording,
            navigator,
            assistant,
            control,
            chosen,
            access,
            approvals,
        };
        Self { parts, api, tasks: tokio::sync::Mutex::new(Some(JoinSet::new())) }
    }

    // MARK: 给界面与外壳的

    /// 界面调用的入口。
    pub fn api(&self) -> Api {
        self.api.clone()
    }

    pub fn status(&self) -> watch::Receiver<Status> {
        self.parts.board.subscribe()
    }

    pub fn settings(&self) -> &DeviceSettings {
        &self.parts.settings
    }

    pub fn navigator(&self) -> &Navigator {
        &self.parts.navigator
    }

    pub fn assistant(&self) -> &Arc<Assistant> {
        &self.parts.assistant
    }

    /// 要请用户确认的配对请求。
    pub fn pairing(&self) -> watch::Receiver<Option<PairingPrompt>> {
        self.parts.requests.subscribe()
    }

    pub fn dismiss_pairing(&self, request_id: &str) {
        self.parts.requests.dismiss(request_id);
    }

    /// 外壳检查更新的结果。
    pub fn update_changed(&self, update: pb::Update) {
        self.parts.board.update(|inputs| inputs.update = update);
    }

    // MARK: 启停

    /// 启动各部分，恢复用户上次的记录状态。没能启动的部分写进状态，其余的照常。
    pub async fn start(&self) {
        let mut tasks = self.tasks.lock().await;
        let Some(tasks) = &mut *tasks else { return };
        let parts = &self.parts;
        if let Err(error) = &parts.directories {
            tracing::error!(kind = %error.kind(), "the data directory could not be created");
            parts.board.update(|inputs| inputs.startup_failed("data-directory"));
            return;
        }
        // Hub 与采集互不依赖：一边没有起来，另一边照常。采到的先留在发件箱里，等 Hub 就绪再交出。
        parts.watch_hub();
        parts.chosen.start();
        upkeep::spawn(parts, tasks);
        parts.control.start().await;
        if let Err(error) = parts.start_capture(tasks).await {
            tracing::error!(%error, "the capture could not be started");
            parts.board.update(|inputs| inputs.startup_failed(error.category()));
        }
    }

    /// 收尾：停止采集，已经采到的写进发件箱，再关掉自己监管的 Hub。退出应用、重新启动、升级之前调用。
    ///
    /// 中途被放弃也不丢已经写进发件箱的内容。
    pub async fn stop(&self) {
        // 拿着锁做完：同时来的另一次要等到真的停下才返回。
        let mut running = self.tasks.lock().await;
        let Some(mut tasks) = running.take() else { return };
        let parts = &self.parts;
        // 先中止 Agent 正在做的事：之后停下的部分不会再有人用。
        parts.control.stop().await;
        tasks.shutdown().await;
        parts.chosen.stop();
        if let Ok(capture) = parts.capture.get() {
            capture.stop().await;
        }
        if let Ok(ingest) = parts.ingest.get() {
            ingest.stop().await;
        }
        parts.ready.hub_gone();
        parts.connection.stop().await;
    }

    /// 应用正在被系统终止、来不及等待时：至少请自己监管的 Hub 退出。可以在任何线程上调用。
    pub fn terminate_now(&self) {
        self.parts.connection.terminate_now();
    }
}

impl Parts {
    fn watch_hub(&self) {
        let info = ClientInfo { version: self.app_version.clone(), platform: self.platform.name };
        let source = match &self.location {
            HubLocation::Managed(layout) => {
                let memory = self.settings.folders().memory.clone();
                let program = self.hub_program.clone();
                let config = SupervisorConfig::new(program, layout.clone(), &self.instance, &self.paths, memory);
                HubSource::Process(HubSupervisor::start(config, &self.hub, info))
            }
            _ => HubSource::Connection(ConnectionMonitor::start(self.hub.clone(), info, &*self.platform.system)),
        };
        let (ready, mirror, ingest) = (self.ready.clone(), self.mirror.clone(), self.ingest.clone());
        let (access, approvals, control) = (self.access.clone(), self.approvals.clone(), self.control.clone());
        self.connection.start(source, move |change| match change {
            HubChange::Ready => {
                ready.hub_ready();
                control.hub_ready();
                approvals.retry_now();
                // Agent 是经这个 Hub 读个人记忆的：它刚才可能连不上。
                let access = access.clone();
                tokio::spawn(async move { access.refresh().await });
                if let Ok(ingest) = ingest.get() {
                    ingest.retry_now();
                }
            }
            HubChange::Gone => {
                ready.hub_gone();
                mirror.hub_gone();
            }
        });
    }
}

fn local_enrollment(hub_data: &std::path::Path) -> Enrollment {
    Enrollment::Local(LocalTokenAuthenticator::new(hub_data))
}

fn contract_platform(os: crate::instance::Os) -> pb::Platform {
    match os {
        crate::instance::Os::MacOs => pb::Platform::Macos,
        crate::instance::Os::Windows => pb::Platform::Windows,
    }
}

fn panel_options(preferences: &dyn PreferenceStore) -> PanelOptions {
    let flag = |key| preferences.flag(key).unwrap_or(false);
    PanelOptions {
        pinned: flag(preferences::keys::CHAT_PINNED),
        attach_screen: flag(preferences::keys::CHAT_ATTACH_SCREEN),
    }
}

fn save_panel_options(preferences: &dyn PreferenceStore, options: PanelOptions) {
    let PanelOptions { pinned, attach_screen } = options;
    for (key, value) in
        [(preferences::keys::CHAT_PINNED, pinned), (preferences::keys::CHAT_ATTACH_SCREEN, attach_screen)]
    {
        if let Err(error) = preferences.set(key, Preference::Boolean(value)) {
            tracing::warn!(%error, "a panel option was not saved");
        }
    }
}
