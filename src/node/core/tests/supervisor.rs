//! 监管真实的 Hub。隔离启动 `AMAI_HUB_BIN` 指向的程序，没有设置时跳过。

use std::fs::{self, File};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::time::Duration;

use amai_node_core::hub::auth::LocalTokenAuthenticator;
use amai_node_core::hub::client::ClientInfo;
use amai_node_core::hub::supervisor::{
    HubProcessFailure, HubProcessPhase, HubSupervisor, StopMethod, SupervisorConfig,
};
use amai_node_core::hub::testing::{HUB_BINARY, IsolatedHub};
use amai_node_core::hub::{HubClient, HubEndpoint};
use amai_node_core::instance::{HubLayout, Instance, NodePaths, Os};
use tokio::time::{sleep, timeout};

const SOON: Duration = Duration::from_secs(60);

/// 一份隔离的安装：数据、凭据与主目录都在自己的临时目录里。
struct Installation {
    config: SupervisorConfig,
    _directory: tempfile::TempDir,
}

impl Installation {
    fn new() -> Option<Self> {
        let Some(binary) = IsolatedHub::binary() else {
            eprintln!("skipped: {HUB_BINARY} is not set");
            return None;
        };
        let directory = tempfile::tempdir().unwrap();
        let home = directory.path().join("home");
        fs::create_dir(&home).unwrap();
        let paths = NodePaths::new(directory.path().join("Amai"), if cfg!(windows) { Os::Windows } else { Os::MacOs });
        let instance = Instance::test("supervisor").unwrap();
        #[cfg(unix)]
        let user = std::os::unix::fs::MetadataExt::uid(&fs::metadata(&home).unwrap());
        #[cfg(windows)]
        let user = 0;
        let layout = HubLayout::new(&paths, &instance, user);
        let mut config = SupervisorConfig::new(binary, layout, &instance, &paths, directory.path().join("memory"));
        assert!(config.secrets_in_file, "a test must not touch the system's credential store");
        // 测试进程被杀时 Hub 也不留下。
        config.extra_arguments =
            ["--memory-generation=off", "--mcp-listen", "off", "--exit-with-parent"].map(Into::into).into();
        #[cfg(windows)]
        config.extra_arguments.extend(["--listen".into(), free_loopback_address()]);
        config.environment = ["HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA"]
            .map(|variable| (variable.into(), home.to_str().unwrap().into()))
            .into();
        config.environment.push(("AMAI_HUB_BACKUP_DIR".into(), "off".into()));
        config.timing.restart_delays = vec![Duration::from_millis(100)];
        Some(Self { config, _directory: directory })
    }

    fn start(&self) -> HubSupervisor {
        let info = ClientInfo { version: "test".into(), platform: std::env::consts::OS };
        HubSupervisor::start(self.config.clone(), &self.client(), info)
    }

    #[cfg(unix)]
    fn client(&self) -> HubClient {
        let token = LocalTokenAuthenticator::new(&self.config.layout.data_directory);
        HubClient::new(HubEndpoint::UnixSocket(self.config.layout.endpoint.as_os_str().into()), Arc::new(token))
    }

    /// 命名管道要由平台的部分连接，这里走 Hub 同时监听的回环地址。证书指纹在运行信息里：要先有 Hub 在这里运行过。
    #[cfg(windows)]
    fn client(&self) -> HubClient {
        use amai_node_core::hub::endpoint::RemoteHubAddress;

        let token = LocalTokenAuthenticator::new(&self.config.layout.data_directory);
        let running: serde_json::Value =
            fs::read(self.data("host.json")).map_or_else(|_| unknown(), |info| serde_json::from_slice(&info).unwrap());
        let address =
            RemoteHubAddress::parse(running["tcp"].as_str().unwrap(), running["fingerprint"].as_str().unwrap());
        HubClient::new(HubEndpoint::Remote(address.unwrap()), Arc::new(token))
    }

    fn data(&self, name: &str) -> PathBuf {
        self.config.layout.data_directory.join(name)
    }

    /// 没有进程在使用数据目录。
    fn is_vacant(&self) -> bool {
        File::open(self.data("host.lock")).unwrap().try_lock().is_ok()
    }

    /// 不经监管启动一个使用同一份数据的 Hub，等到它可以连接。
    async fn serve(&self, extra: &[&str]) -> OtherHub {
        let layout = &self.config.layout;
        fs::create_dir_all(&layout.data_directory).unwrap();
        fs::create_dir_all(&layout.run_directory).unwrap();
        let mut command = Command::new(&self.config.executable);
        for (variable, _) in std::env::vars_os().filter(|(name, _)| name.to_string_lossy().starts_with("AMAI_")) {
            command.env_remove(variable);
        }
        command.envs(self.config.environment.clone()).env("AMAI_HUB_SECRETS", "file");
        command.arg("serve").arg("--data-dir").arg(&layout.data_directory);
        command.arg("--socket").arg(layout.endpoint.as_os_str());
        command.args(["--listen", "off"]).args(&self.config.extra_arguments).args(extra);
        let hub = OtherHub(command.stdin(Stdio::null()).stderr(Stdio::null()).spawn().unwrap());
        until("the other hub", || self.data("host.json").exists()).await;
        hub
    }

    /// 记下它的进程号，像启动它的应用那样。
    fn record(&self, hub: &OtherHub) {
        fs::write(self.config.layout.pid_file(), format!("{}\n", hub.0.id())).unwrap();
    }
}

/// 测试结束时（包括失败时）一定退出的 Hub。
struct OtherHub(Child);

impl Drop for OtherHub {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// 系统分配的空闲端口，取得之后就放开。固定下来，重新启动之后还是同一个地址。
#[cfg(windows)]
fn free_loopback_address() -> String {
    std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap().local_addr().unwrap().to_string()
}

/// 还没有 Hub 运行过时，一个连不上的地址。
#[cfg(windows)]
fn unknown() -> serde_json::Value {
    serde_json::json!({ "tcp": "127.0.0.1:1", "fingerprint": "00".repeat(32) })
}

/// 强行结束一个进程，像崩溃那样。
fn kill(process: u32) {
    #[cfg(unix)]
    rustix::process::kill_process(
        rustix::process::Pid::from_raw(process.try_into().unwrap()).unwrap(),
        rustix::process::Signal::KILL,
    )
    .unwrap();
    #[cfg(windows)]
    assert!(Command::new("taskkill").args(["/F", "/PID", &process.to_string()]).status().unwrap().success());
}

async fn until(what: &str, mut condition: impl FnMut() -> bool) {
    let waiting = async {
        while !condition() {
            sleep(Duration::from_millis(20)).await;
        }
    };
    timeout(SOON, waiting).await.unwrap_or_else(|_| panic!("still waiting: {what}"));
}

/// 等到就绪，返回进程号；`except` 是上一次的。
async fn running(supervisor: &HubSupervisor, except: Option<u32>) -> u32 {
    let mut phase = supervisor.subscribe();
    let process = |phase: &HubProcessPhase| match phase {
        HubProcessPhase::Running { process, handshake } if handshake.is_compatible() => Some(*process),
        HubProcessPhase::Failed(failure) => panic!("{failure:?}"),
        _ => None,
    };
    let ready = phase.wait_for(|phase| process(phase).is_some_and(|process| Some(process) != except));
    process(&timeout(SOON, ready).await.expect("the hub did not become ready").unwrap()).unwrap()
}

async fn failure(supervisor: &HubSupervisor) -> HubProcessFailure {
    let mut phase = supervisor.subscribe();
    let failed = timeout(SOON, phase.wait_for(|phase| matches!(phase, HubProcessPhase::Failed(_)))).await;
    let HubProcessPhase::Failed(failure) = failed.unwrap().unwrap().clone() else { unreachable!() };
    failure
}

/// 从早先的 Swift 应用（v0.3，数据库里只有合成的内容）升级上来：在原处接管它的数据库；崩溃之后还是同一份数据。
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread")]
async fn a_swift_installation_is_adopted_and_survives_a_crash() {
    use amai_contract::hub;

    let Some(installation) = Installation::new() else { return };
    fs::create_dir_all(installation.data("")).unwrap();
    let archive = "../macos/Tests/AmaiBenchmarkTests/Fixtures/frozen-v0.3-store/amai.sqlite.gz";
    let database = File::create(installation.data("amai.sqlite")).unwrap();
    assert!(Command::new("gunzip").arg("-c").arg(archive).stdout(database).status().unwrap().success());

    let supervisor = installation.start();
    let first = running(&supervisor, None).await;
    let journal: serde_json::Value =
        serde_json::from_slice(&fs::read(installation.data("host-adoption.json")).unwrap()).unwrap();
    assert_eq!(journal["state"], "committed");
    let backups = installation.config.node_directory.join("store-adoption-backups");
    assert_eq!(fs::read_dir(backups).unwrap().count(), 1);

    let client = installation.client();
    let recorded = async || {
        let privacy = client.service(hub::PrivacyServiceClient::new);
        let found = privacy.get_statistics(hub::GetStatisticsRequest::default()).await.unwrap().into_owned();
        (found.captures, found.observations)
    };
    assert_eq!(recorded().await, (5, 5));
    kill(first);
    running(&supervisor, Some(first)).await;
    assert_eq!(recorded().await, (5, 5));
    supervisor.stop().await;
}

/// 崩溃之后换一个进程回来；停止时自己收尾，什么都不留下。
#[tokio::test(flavor = "multi_thread")]
async fn a_hub_comes_back_after_a_crash_and_quits_gracefully() {
    for stop_method in [
        #[cfg(unix)]
        StopMethod::Signal,
        StopMethod::CloseInput,
    ] {
        let Some(mut installation) = Installation::new() else { return };
        installation.config.stop_method = stop_method;
        #[cfg(windows)]
        drop(installation.serve(&[]).await);

        let supervisor = installation.start();
        let first = running(&supervisor, None).await;
        assert!(!installation.is_vacant());
        kill(first);
        let second = running(&supervisor, Some(first)).await;
        let pid_file = installation.config.layout.pid_file();
        assert_eq!(fs::read_to_string(&pid_file).unwrap(), format!("{second}\n"));

        supervisor.stop().await;
        assert!(installation.is_vacant() && !pid_file.exists());
        assert!(!installation.data("host.json").exists(), "the hub was killed instead of quitting");
    }
}

/// 应用没有运行时由转发程序启动的 Hub：请它退出，再启动自己的。
#[tokio::test(flavor = "multi_thread")]
async fn an_on_demand_hub_makes_way() {
    let Some(installation) = Installation::new() else { return };
    let mut other = installation.serve(&["--exit-when-idle", "10m"]).await;
    let supervisor = installation.start();
    running(&supervisor, Some(other.0.id())).await;
    assert!(other.0.wait().unwrap().success());
    supervisor.stop().await;
}

/// 应用上次崩溃时留下的 Hub 也一样；没有反应的最后强行结束。
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread")]
async fn a_hub_left_by_a_crashed_application_makes_way() {
    use rustix::process::{Pid, Signal, kill_process};

    for frozen in [false, true] {
        let Some(mut installation) = Installation::new() else { return };
        installation.config.timing.grace = if frozen { Duration::from_secs(1) } else { SOON };
        let mut other = installation.serve(&[]).await;
        installation.record(&other);
        if frozen {
            kill_process(Pid::from_child(&other.0), Signal::STOP).unwrap();
        }
        let supervisor = installation.start();
        running(&supervisor, Some(other.0.id())).await;
        assert_eq!(other.0.wait().unwrap().success(), !frozen);
        supervisor.stop().await;
    }
}

/// 用户自己启动的、另一个正在运行的 Amai 启动的 Hub，都不由这里处置。
#[tokio::test(flavor = "multi_thread")]
async fn a_hub_of_someone_else_is_left_alone() {
    for another_application in [false, true] {
        let Some(mut installation) = Installation::new() else { return };
        installation.config.timing.patience = Duration::from_secs(1);
        let mut other = installation.serve(&[]).await;
        let lock = File::create(installation.config.layout.supervisor_lock_file()).unwrap();
        if another_application {
            installation.record(&other);
            lock.lock().unwrap();
        }
        let supervisor = installation.start();
        assert_eq!(failure(&supervisor).await, HubProcessFailure::DatabaseInUse);
        supervisor.stop().await;
        assert_eq!(other.0.try_wait().unwrap(), None);
        assert_eq!(installation.config.layout.pid_file().exists(), another_application);
    }
}

/// 还没有迁移的 v0.2 数据：不启动，也不建立新的数据库。
#[tokio::test(flavor = "multi_thread")]
async fn data_from_an_old_version_is_reported_and_left_untouched() {
    let Some(installation) = Installation::new() else { return };
    let memory = installation.config.memory_directory.join("general.md");
    fs::create_dir_all(memory.parent().unwrap()).unwrap();
    fs::write(&memory, "# Synthetic\n").unwrap();
    let supervisor = installation.start();
    assert_eq!(failure(&supervisor).await, HubProcessFailure::LegacyData);
    supervisor.stop().await;
    assert_eq!(fs::read_to_string(&memory).unwrap(), "# Synthetic\n");
    assert!(!installation.data("amai.sqlite").exists());
}
