//! 启动并看着这台设备上的 Hub（`amai-hub`）。
//!
//! Hub 是应用的子进程：退出应用就停止全部后台处理，崩溃之后由这里重新启动。两者仍是独立的程序，只经契约通信（ADR-0019）。
//!
//! 每次启动都按这个顺序：
//!
//! 1. 等到这份数据归自己监管，数据目录也空出来。外部 MCP 的转发程序启动的、应用上次崩溃时留下的 Hub 请它退出；
//!    正在升级数据库的等它做完；另一个 Amai 正在监管的不插手。
//! 2. `amai-hub adoption run`：接管旧版应用的数据库，或者新建一个并导入设置。做过的立即返回，上次中断了的先恢复。
//! 3. `amai-hub serve`，直到能完成握手。升级数据库没有时限，只要它报告的进度还在变就继续等。
//!
//! 意外退出按退避重新启动；重来也不会好的，停下来说明（[`HubProcessFailure`]）。

use std::fs::{self, File, TryLockError};
use std::io;
use std::path::{Path, PathBuf};
use std::pin::pin;
use std::process::{ExitStatus, Stdio};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_contract::node::{HubConnection, HubFailure, HubPhase};
use futures::future::BoxFuture;
use tokio::process::Command;
use tokio::sync::watch;
use tokio::time::{Instant, sleep, timeout};
use tokio_util::sync::CancellationToken;

use super::client::{ClientInfo, HubClient, HubHandshake};
use super::errors::HubError;
use crate::files;
use crate::instance::{HubLayout, Instance, NodePaths};
use data_directory::UpgradeProgress;
use process::RunningHub;

pub use process::StopMethod;

mod data_directory;
mod process;
#[cfg(all(test, unix))]
mod tests;

/// 等 Hub 就绪、等数据目录空出来时，隔多久看一次。
const POLL: Duration = Duration::from_millis(100);

const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(2);

/// 接管超过这么久才说：做过的立即返回，不必让人看见一闪。
const ADOPTION_NOTICE: Duration = Duration::from_secs(1);

// `amai-hub` 的退出码（src/hub/cmd/amai-hub/main.go）。
const REJECTED: i32 = 2;
const IN_USE: i32 = 3;
const LEGACY_DATA: i32 = 4;
const DATABASE_UPGRADE: i32 = 5;
const DISK_SPACE: i32 = 6;

// 同一种失败连续这么多次之后不再重试。
const MAX_REJECTED: u32 = 2;
const MAX_FAILED_UPGRADES: u32 = 3;
const MAX_IN_USE: u32 = 12;

/// 空的启动配置。有了它，Hub 不去读缺省位置上不相干的配置。
const EMPTY_CONFIG: &str = "# amai-hub 的启动配置（App 启动 Hub 时用）。见 src/hub/cmd/amai-hub/config.go。\n";

/// 本机的 Hub 进程现在怎么样。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum HubProcessPhase {
    Starting,
    /// 正在接管旧版应用的数据库，数据多时要几分钟。
    Adopting,
    /// 正在升级数据库。中途退出要从头再来。
    UpgradingDatabase {
        percent: i32,
    },
    /// 可以使用。带着进程号：两次就绪之间换过进程时也看得出来，每次就绪都要重新同步一遍。
    Running {
        handshake: HubHandshake,
        process: u32,
    },
    /// 意外退出了，过一会儿第 `attempt` 次重新启动。
    Restarting {
        attempt: u32,
    },
    /// 不再重试。
    Failed(HubProcessFailure),
    Stopped,
}

/// 重来也不会好的情况。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum HubProcessFailure {
    /// 应用里没有 Hub 的程序：安装不完整。
    MissingExecutable,
    /// 接管没有完成，数据保持原样。附 Hub 的说明，没有内容。
    Adoption(String),
    /// 别的进程一直在使用数据库，或者另一个 Amai 正在监管它。
    DatabaseInUse,
    /// 有 v0.2 的数据还没有迁移，什么都没有改动。
    LegacyData,
    /// Hub 与这个应用的版本不兼容。
    Incompatible(HubHandshake),
    /// 升级数据库反复失败、中断或停住。每次都整体撤销，数据库与升级之前相同。
    DatabaseUpgrade,
    /// 磁盘空间不够升级数据库，什么都没有改动。
    DiskSpace,
    /// Hub 不接受启动它的参数或配置。
    Rejected,
}

impl HubProcessPhase {
    /// 采集也要停：用户先用 v0.3 完成迁移，Hub 才会启动，采到的内容没有去处。其余的失败不影响采集，恢复之后补传。
    pub fn stops_capture(&self) -> bool {
        *self == Self::Failed(HubProcessFailure::LegacyData)
    }

    /// 给界面的状态。
    pub fn contract(&self) -> HubConnection {
        let mut connection = HubConnection::default();
        let phase = match self {
            Self::Starting => HubPhase::Connecting,
            Self::Adopting => HubPhase::Adopting,
            Self::UpgradingDatabase { percent } => {
                connection.progress_percent = *percent;
                HubPhase::UpgradingDatabase
            }
            Self::Running { handshake, .. } => {
                connection.hub_version.clone_from(&handshake.hub_version);
                HubPhase::Connected
            }
            Self::Restarting { attempt } => {
                connection.attempt = i32::try_from(*attempt).unwrap_or(i32::MAX);
                HubPhase::Restarting
            }
            Self::Failed(HubProcessFailure::Incompatible(handshake)) => {
                connection.hub_version.clone_from(&handshake.hub_version);
                HubPhase::Incompatible
            }
            Self::Failed(failure) => {
                connection.failure = failure.contract().into();
                HubPhase::Failed
            }
            Self::Stopped => HubPhase::Unspecified,
        };
        connection.phase = phase.into();
        connection
    }
}

impl HubProcessFailure {
    fn contract(&self) -> HubFailure {
        match self {
            Self::MissingExecutable => HubFailure::MissingExecutable,
            Self::Adoption(_) => HubFailure::Adoption,
            Self::DatabaseInUse => HubFailure::DatabaseInUse,
            Self::LegacyData => HubFailure::LegacyData,
            // 界面上是单独的一种状态，不算起不来。
            Self::Incompatible(_) => HubFailure::Unspecified,
            Self::DatabaseUpgrade => HubFailure::DatabaseUpgrade,
            Self::DiskSpace => HubFailure::DiskSpace,
            Self::Rejected => HubFailure::Rejected,
        }
    }
}

/// 怎样启动 Hub。
#[derive(Clone, Debug)]
pub struct SupervisorConfig {
    pub program: HubProgram,
    pub layout: HubLayout,
    /// Node 的数据根目录与记忆的导出目录：Hub 接管时从这里导入设置、备份记忆。
    pub node_directory: PathBuf,
    pub memory_directory: PathBuf,
    /// 凭据存在 Hub 的数据目录里，不进系统的凭据存储。
    pub secrets_in_file: bool,
    /// 凭据在系统凭据存储里的服务名前缀。`None`：Hub 自己的缺省，或者它的启动配置里写的。
    pub keyring_prefix: Option<String>,
    pub stop_method: StopMethod,
    pub timing: Timing,
}

/// 随应用安装的 `amai-hub`，以及启动它时附加的东西。
#[derive(Clone, Debug)]
pub struct HubProgram {
    pub executable: PathBuf,
    /// 附加给 `serve` 的参数与给它的环境变量。平时为空，隔离的验证用。
    pub arguments: Vec<String>,
    pub environment: Vec<(String, String)>,
}

impl From<PathBuf> for HubProgram {
    fn from(executable: PathBuf) -> Self {
        Self { executable, arguments: Vec::new(), environment: Vec::new() }
    }
}

impl SupervisorConfig {
    pub fn new(
        program: HubProgram,
        layout: HubLayout,
        instance: &Instance,
        paths: &NodePaths,
        memory_directory: PathBuf,
    ) -> Self {
        Self {
            program,
            layout,
            node_directory: paths.root().to_owned(),
            memory_directory,
            secrets_in_file: instance.keeps_hub_secrets_in_file(),
            keyring_prefix: (!instance.is_official()).then(|| instance.hub_keyring_prefix()),
            stop_method: StopMethod::default(),
            timing: Timing::default(),
        }
    }
}

/// 等多久。测试把它们缩短。
#[derive(Clone, Debug)]
pub struct Timing {
    /// 连续第几次重新启动之前等多久，再多的取最后一个。
    pub restart_delays: Vec<Duration>,
    /// 就绪之后运行超过这么久，次数从头算起。
    pub stable_after: Duration,
    /// 启动之后这么久还握不上手，当作失败。
    pub readiness: Duration,
    /// 升级数据库的进度停住这么久，当作卡住。
    pub upgrade_stall: Duration,
    /// 请 Hub 退出之后这么久还在，强行结束。它自己的上限是 20 秒。
    pub grace: Duration,
    /// 数据目录被别的进程占着时最多等多久。比 `grace` 长：请它退出之后要等得到。
    pub patience: Duration,
    /// 别的进程打开着数据库、却没有占着数据目录时，隔多久再试。
    pub in_use_retry: Duration,
}

impl Default for Timing {
    fn default() -> Self {
        Self {
            restart_delays: [1, 2, 5, 10, 30, 60].map(Duration::from_secs).into(),
            stable_after: Duration::from_secs(60),
            readiness: Duration::from_secs(60),
            upgrade_stall: Duration::from_secs(180),
            grace: Duration::from_secs(25),
            patience: Duration::from_secs(30),
            in_use_retry: Duration::from_millis(500),
        }
    }
}

type Handshake = Box<dyn Fn() -> BoxFuture<'static, Result<HubHandshake, HubError>> + Send + Sync>;

/// 看着一个 Hub 进程。释放时在后台请它退出；要等到它退出用 [`stop`](Self::stop)。
pub struct HubSupervisor {
    phase: watch::Receiver<HubProcessPhase>,
    running: Arc<Mutex<Option<Arc<RunningHub>>>>,
    stop: CancellationToken,
}

impl HubSupervisor {
    /// 开始启动。`hub` 是经本机端点连接这个 Hub 的客户端。在 tokio 运行时里调用。
    pub fn start(config: SupervisorConfig, hub: &HubClient, info: ClientInfo) -> Self {
        let hub = hub.with_timeout(HANDSHAKE_TIMEOUT);
        let handshake = move || {
            let (hub, info) = (hub.clone(), info.clone());
            Box::pin(async move { hub.hello(&info).await }) as BoxFuture<'static, _>
        };
        Self::with_handshake(config, Box::new(handshake))
    }

    fn with_handshake(config: SupervisorConfig, handshake: Handshake) -> Self {
        let (publish, phase) = watch::channel(HubProcessPhase::Starting);
        let running = Arc::<Mutex<_>>::default();
        let stop = CancellationToken::new();
        let worker = Worker { config, handshake, phase: publish, running: running.clone() };
        tokio::spawn(worker.run(stop.clone()));
        Self { phase, running, stop }
    }

    pub fn subscribe(&self) -> watch::Receiver<HubProcessPhase> {
        self.phase.clone()
    }

    /// 退出应用、重新启动、升级之前：请 Hub 优雅退出，等到它退出为止；到期还在就强行结束。
    pub async fn stop(&self) {
        self.stop.cancel();
        // 出错只说明那个任务已经不在了。
        let _ = self.subscribe().wait_for(|phase| *phase == HubProcessPhase::Stopped).await;
    }

    /// 应用正在被系统终止、来不及等待时：只请 Hub 退出。可以在任何线程上调用。
    pub fn terminate_now(&self) {
        if let Some(hub) = &*self.running.lock().unwrap() {
            hub.request_stop();
        }
    }
}

impl Drop for HubSupervisor {
    fn drop(&mut self) {
        self.stop.cancel();
    }
}

struct Worker {
    config: SupervisorConfig,
    handshake: Handshake,
    phase: watch::Sender<HubProcessPhase>,
    running: Arc<Mutex<Option<Arc<RunningHub>>>>,
}

impl Worker {
    async fn run(self, stop: CancellationToken) {
        let mut lock = None;
        tokio::select! {
            failure = self.supervise(&mut lock) => {
                tracing::error!(target: "hub.process", ?failure, "the hub is not running");
                self.publish(HubProcessPhase::Failed(failure));
                stop.cancelled().await;
            }
            () = stop.cancelled() => {}
        }
        let hub = self.running.lock().unwrap().clone();
        if let Some(hub) = hub {
            let _ = hub.stop(self.config.timing.grace).await;
            self.forget();
        }
        if let Some(directory) = &self.config.layout.short_socket_directory {
            // Hub 退出时删掉了自己的 socket，空了就不留。
            let _ = fs::remove_dir(directory);
        }
        drop(lock);
        self.publish(HubProcessPhase::Stopped);
    }

    /// 启动、看着、重新启动，直到遇上重来也不会好的失败。`lock` 是监管的锁，失败之后也拿着，直到停止。
    async fn supervise(&self, lock: &mut Option<File>) -> HubProcessFailure {
        if let Err(error) = prepare(&self.config.layout) {
            return HubProcessFailure::Adoption(format!("cannot prepare the directories: {error}"));
        }
        let timing = &self.config.timing;
        let mut attempts = Attempts::default();
        loop {
            self.publish(HubProcessPhase::Starting);
            let result = self.run_once(lock).await;
            self.forget();
            let ended = match result {
                Ok(ended) => ended,
                Err(failure) => return failure,
            };
            match attempts.after(&ended, timing) {
                Next::Retry => sleep(timing.in_use_retry).await,
                Next::Restart { attempt, delay } => {
                    let reason = ended.reason;
                    tracing::warn!(target: "hub.process", attempt, reason, ?delay, "the hub is not running and will be restarted");
                    self.publish(HubProcessPhase::Restarting { attempt });
                    sleep(delay).await;
                }
                Next::GiveUp(failure) => return failure,
            }
        }
    }

    /// 启动一次，直到它退出。
    async fn run_once(&self, lock: &mut Option<File>) -> Result<Ended, HubProcessFailure> {
        self.vacate(lock).await?;
        if let Some(ended) = self.adopt().await? {
            return Ok(ended);
        }
        self.publish(HubProcessPhase::Starting);
        let hub = match self.launch() {
            Ok(hub) => hub,
            Err(error) => return Ok(Ended::new(Err(error))),
        };
        let ready = tokio::select! {
            status = hub.wait() => return Ok(self.not_ready(status)),
            ready = self.ready(hub.id) => ready,
        };
        let Some(handshake) = ready else {
            // 启动了却一直不能用，或者升级的进度停住了。
            let status = hub.stop(self.config.timing.grace).await;
            return Ok(self.not_ready(status));
        };
        if !handshake.is_compatible() {
            let _ = hub.stop(self.config.timing.grace).await;
            return Err(HubProcessFailure::Incompatible(handshake));
        }
        tracing::info!(target: "hub.process", version = handshake.hub_version, process = hub.id, "the hub is ready");
        self.publish(HubProcessPhase::Running { handshake, process: hub.id });
        let since = Instant::now();
        let status = hub.wait().await;
        Ok(Ended { ready_for: Some(since.elapsed()), ..Ended::new(status) })
    }

    /// 等到这份数据归自己监管，并且没有别的进程在使用它。
    async fn vacate(&self, lock: &mut Option<File>) -> Result<(), HubProcessFailure> {
        let (directory, timing) = (&self.config.layout.data_directory, &self.config.timing);
        // 停在这里不变的，是被强行结束的 Hub 留下的。
        let mut progress = UpgradeProgress::read(directory);
        let mut deadline = Instant::now() + timing.patience;
        let mut asked: Option<Instant> = None;
        loop {
            // 另一个 Amai 正在监管时，占着数据目录的是它的 Hub，不是留下来的。
            let in_charge = claim(&self.config.layout.supervisor_lock_file(), lock);
            if in_charge && !data_directory::in_use(directory) {
                return Ok(());
            }
            if Instant::now() >= deadline {
                return Err(HubProcessFailure::DatabaseInUse);
            }
            let current = UpgradeProgress::read(directory);
            if current != progress {
                // 那个 Hub 在升级数据库：打断了要从头再来，等它做完。
                deadline = Instant::now() + if current.is_some() { timing.upgrade_stall } else { timing.patience };
                self.publish(current.as_ref().map_or(HubProcessPhase::Starting, UpgradeProgress::phase));
                progress = current;
            } else if asked.is_none() {
                if in_charge && self.retire(false).await {
                    asked = Some(Instant::now());
                    deadline = Instant::now() + timing.patience;
                }
            } else if asked.is_some_and(|asked| asked.elapsed() >= timing.grace) {
                self.retire(true).await;
            }
            sleep(POLL).await;
        }
    }

    /// 请占着数据目录的 Hub 退出（或者强行结束它）。那不是可以请它退出的 Hub 时返回 `false`。
    #[cfg(unix)]
    async fn retire(&self, force: bool) -> bool {
        use process::{Signal, signal};
        let Some(hub) = data_directory::retirable(&self.config.layout).await else { return false };
        tracing::info!(target: "hub.process", process = hub, force, "asking another hub to quit");
        signal(hub, if force { Signal::KILL } else { Signal::TERM });
        true
    }

    #[cfg(not(unix))]
    async fn retire(&self, force: bool) -> bool {
        if force || !data_directory::is_on_demand(&self.config.layout) {
            return false;
        }
        tracing::info!(target: "hub.process", "asking an on-demand hub to quit");
        let mut command = self.amai_hub(&["stop"]);
        command.stdout(Stdio::null());
        // 它等到那个 Hub 放开数据目录才返回。没有成功时下面照常等到期限。
        let _ = timeout(self.config.timing.grace, command.status()).await;
        true
    }

    /// `amai-hub adoption run`。成功时返回 `None`；数据库正被使用时是一次没有启动成的结局。
    async fn adopt(&self) -> Result<Option<Ended>, HubProcessFailure> {
        let mut command = self.amai_hub(&["adoption", "run"]);
        command.arg("--swift-root").arg(&self.config.node_directory);
        command.arg("--memory-dir").arg(&self.config.memory_directory);
        command.arg("--json").stdout(Stdio::piped());
        let failed = |error: io::Error| match error.kind() {
            io::ErrorKind::NotFound | io::ErrorKind::PermissionDenied => HubProcessFailure::MissingExecutable,
            kind => HubProcessFailure::Adoption(kind.to_string()),
        };
        let mut finished = pin!(command.spawn().map_err(failed)?.wait_with_output());
        let output = match timeout(ADOPTION_NOTICE, &mut finished).await {
            Ok(output) => output,
            Err(_) => {
                self.publish(HubProcessPhase::Adopting);
                finished.await
            }
        };
        let output = output.map_err(failed)?;
        match output.status.code() {
            Some(0) => Ok(None),
            Some(IN_USE) => Ok(Some(Ended::new(Ok(output.status)))),
            Some(LEGACY_DATA) => Err(HubProcessFailure::LegacyData),
            _ => {
                let report: Option<AdoptionReport> = serde_json::from_slice(&output.stdout).ok();
                Err(HubProcessFailure::Adoption(
                    report.map_or_else(|| output.status.to_string(), |report| report.error),
                ))
            }
        }
    }

    fn launch(&self) -> io::Result<Arc<RunningHub>> {
        let layout = &self.config.layout;
        let mut command = self.amai_hub(&["serve"]);
        command.arg("--socket").arg(layout.endpoint.as_os_str());
        // 不给备份目录：Hub 的缺省位置就是应用用的，明确给出的话定时备份会缺省打开。
        // 允许其他设备连接时，就绪之后再打开网络监听（`ready_sync::network_access`）。
        command.args(["--listen", "off"]).args(&self.config.program.arguments).stdout(Stdio::null());
        let hub = Arc::new(RunningHub::start(command, self.config.stop_method)?);
        *self.running.lock().unwrap() = Some(hub.clone());
        if let Err(error) = files::replace(&layout.pid_file(), format!("{}\n", hub.id).as_bytes()) {
            // 只影响一件事：应用崩溃之后，下次启动认不出留下的 Hub 是自己的。
            tracing::warn!(target: "hub.process", kind = ?error.kind(), "cannot record the hub's process id");
        }
        Ok(hub)
    }

    /// 对这个数据目录执行 `amai-hub <name>`。继承来的 `AMAI_HUB_*` 不算数，那是给别的 Hub 的设置。
    fn amai_hub(&self, name: &[&str]) -> Command {
        let layout = &self.config.layout;
        let mut command = Command::new(&self.config.program.executable);
        for (variable, _) in std::env::vars_os().filter(|(name, _)| name.to_string_lossy().starts_with("AMAI_HUB_")) {
            command.env_remove(variable);
        }
        if self.config.secrets_in_file {
            command.env("AMAI_HUB_SECRETS", "file");
        }
        if let Some(prefix) = &self.config.keyring_prefix {
            command.env("AMAI_HUB_KEYRING_PREFIX", prefix);
        }
        command.envs(self.config.program.environment.iter().map(|(name, value)| (name, value)));
        #[cfg(windows)]
        command.creation_flags(process::CREATE_NO_WINDOW);
        command.args(name);
        command.arg("--config").arg(layout.config_file()).arg("--data-dir").arg(&layout.data_directory);
        command.stdin(Stdio::null()).stderr(process::log_output(&layout.log_file()));
        command
    }

    /// 等到能握手。一直不能、或者升级的进度停住了时为 `None`。
    async fn ready(&self, process: u32) -> Option<HubHandshake> {
        let timing = &self.config.timing;
        let mut deadline = Instant::now() + timing.readiness;
        let mut progress = None;
        while Instant::now() < deadline {
            if let Ok(handshake) = (self.handshake)().await {
                return Some(handshake);
            }
            let current = UpgradeProgress::read(&self.config.layout.data_directory).filter(|it| it.pid == process);
            if current.is_some() && current != progress {
                deadline = Instant::now() + timing.upgrade_stall;
                self.publish(current.as_ref().map_or(HubProcessPhase::Starting, UpgradeProgress::phase));
                progress = current;
            }
            sleep(POLL).await;
        }
        None
    }

    /// 就绪之前就退出了。
    fn not_ready(&self, status: io::Result<ExitStatus>) -> Ended {
        let upgrading = matches!(*self.phase.borrow(), HubProcessPhase::UpgradingDatabase { .. });
        Ended { upgrading, ..Ended::new(status) }
    }

    /// 自己启动的 Hub 已经退出。
    fn forget(&self) {
        if self.running.lock().unwrap().take().is_some() {
            let _ = fs::remove_file(self.config.layout.pid_file());
        }
    }

    fn publish(&self, phase: HubProcessPhase) {
        self.phase.send_if_modified(|current| {
            let changed = *current != phase;
            if changed {
                *current = phase;
            }
            changed
        });
    }
}

/// 一次启动的结局。
struct Ended {
    /// 退出码。没能启动、被信号结束时没有。
    code: Option<i32>,
    /// 写进日志的原因。
    reason: String,
    /// 就绪之后运行了多久。
    ready_for: Option<Duration>,
    /// 退出时正在升级数据库。
    upgrading: bool,
}

impl Ended {
    fn new(status: io::Result<ExitStatus>) -> Self {
        let (code, reason) = match status {
            Ok(status) => (status.code(), status.to_string()),
            Err(error) => (None, error.kind().to_string()),
        };
        Self { code, reason, ready_for: None, upgrading: false }
    }
}

/// 结束之后怎么办。
#[derive(Debug, PartialEq, Eq)]
enum Next {
    /// 数据库被别的进程抢先用了：过一会儿再来，不算重新启动。
    Retry,
    Restart {
        attempt: u32,
        delay: Duration,
    },
    GiveUp(HubProcessFailure),
}

/// 各种失败连续了几次。
#[derive(Default)]
struct Attempts {
    restarts: u32,
    rejected: u32,
    upgrades: u32,
    in_use: u32,
}

impl Attempts {
    fn after(&mut self, ended: &Ended, timing: &Timing) -> Next {
        if let Some(ready_for) = ended.ready_for {
            // 重新启动的次数要稳定运行一阵才归零：每次就绪几秒就崩溃的话，不能一直马上重来。
            let restarts = if ready_for >= timing.stable_after { 0 } else { self.restarts };
            *self = Self { restarts, ..Self::default() };
        }
        match ended.code {
            Some(IN_USE) => {
                self.in_use += 1;
                return if self.in_use < MAX_IN_USE {
                    Next::Retry
                } else {
                    Next::GiveUp(HubProcessFailure::DatabaseInUse)
                };
            }
            Some(DISK_SPACE) => return Next::GiveUp(HubProcessFailure::DiskSpace),
            Some(REJECTED) => {
                self.rejected += 1;
                if self.rejected >= MAX_REJECTED {
                    return Next::GiveUp(HubProcessFailure::Rejected);
                }
            }
            code if ended.upgrading || code == Some(DATABASE_UPGRADE) => {
                self.upgrades += 1;
                if self.upgrades >= MAX_FAILED_UPGRADES {
                    return Next::GiveUp(HubProcessFailure::DatabaseUpgrade);
                }
            }
            _ => {}
        }
        self.restarts += 1;
        let index = (self.restarts as usize).min(timing.restart_delays.len()).saturating_sub(1);
        Next::Restart { attempt: self.restarts, delay: timing.restart_delays.get(index).copied().unwrap_or_default() }
    }
}

/// `amai-hub adoption run --json` 没有成功时的输出。
#[derive(serde::Deserialize)]
struct AdoptionReport {
    error: String,
}

fn prepare(layout: &HubLayout) -> io::Result<()> {
    for directory in [&layout.data_directory, &layout.run_directory, &layout.log_directory] {
        files::create_private_directory(directory)?;
    }
    #[cfg(unix)]
    if let Some(directory) = &layout.short_socket_directory {
        prepare_socket_directory(directory)?;
    }
    let config = layout.config_file();
    if !config.exists() {
        files::replace(&config, EMPTY_CONFIG.as_bytes())?;
    }
    Ok(())
}

/// `/tmp` 里谁都能建目录：确认它是自己的、只有自己能进的真目录，不是别人事先放好的，也不是链接。
#[cfg(unix)]
fn prepare_socket_directory(directory: &Path) -> io::Result<()> {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};

    files::create_private_directory(directory)?;
    let found = fs::symlink_metadata(directory)?;
    if !found.is_dir() || found.uid() != rustix::process::geteuid().as_raw() {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    if found.mode() & 0o077 != 0 {
        fs::set_permissions(directory, fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

/// 占住监管的锁，直到 `lock` 里的文件关掉。转发程序见到有人占着就只等应用的 Hub，不另外启动一个；它自己只占一瞬间，看应用在不在。
/// 别的程序占着时返回 `false`。
fn claim(path: &Path, lock: &mut Option<File>) -> bool {
    if lock.is_some() {
        return true;
    }
    // 打不开、文件系统不支持时照常运行：两个 Hub 之间还有数据目录的锁。
    let Ok(file) = files::open_or_create().read(true).write(true).open(path) else { return true };
    match file.try_lock() {
        Ok(()) => *lock = Some(file),
        Err(TryLockError::WouldBlock) => return false,
        Err(TryLockError::Error(_)) => {}
    }
    true
}
