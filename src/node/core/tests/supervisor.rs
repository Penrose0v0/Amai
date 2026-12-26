//! 监管真实的 Hub。隔离启动 `AMAI_HUB_BIN` 指向的程序，没有设置时跳过。
#![cfg(unix)]

use std::fs::{self, File};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::time::Duration;

use amai_contract::hub;
use amai_node_core::hub::auth::LocalTokenAuthenticator;
use amai_node_core::hub::client::ClientInfo;
use amai_node_core::hub::supervisor::{
    HubProcessFailure, HubProcessPhase, HubSupervisor, StopMethod, SupervisorConfig,
};
use amai_node_core::hub::testing::{HUB_BINARY, IsolatedHub};
use amai_node_core::hub::{HubClient, HubEndpoint};
use amai_node_core::instance::{HubLayout, Instance, NodePaths, Os};
use rustix::process::{Pid, Signal, kill_process, test_kill_process};
use tokio::time::{sleep, timeout};

const SOON: Duration = Duration::from_secs(60);

/// 早先的 Swift 应用（v0.3）写下的主数据库，只有合成的内容。
const SWIFT_DATABASE: &str =
    concat!(env!("CARGO_MANIFEST_DIR"), "/../macos/Tests/AmaiBenchmarkTests/Fixtures/frozen-v0.3-store/amai.sqlite.gz");

/// 一份隔离的安装：数据、凭据与主目录都在自己的临时目录里。
struct Installation {
    config: SupervisorConfig,
    directory: tempfile::TempDir,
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
        let paths = NodePaths::new(directory.path().join("Amai"), Os::MacOs);
        let instance = Instance::test("supervisor").unwrap();
        let layout = HubLayout::new(&paths, &instance, fs::metadata(&home).unwrap().uid());
        let mut config = SupervisorConfig::new(binary, layout, &instance, &paths, directory.path().join("memory"));
        assert!(config.secrets_in_file, "a test must not touch the system's credential store");
        // 测试进程被杀时 Hub 也不留下。
        config.extra_arguments =
            ["--memory-generation=off", "--mcp-listen", "off", "--exit-with-parent"].map(Into::into).into();
        config.environment =
            vec![("HOME".into(), home.to_str().unwrap().into()), ("AMAI_HUB_BACKUP_DIR".into(), "off".into())];
        config.timing.restart_delays = vec![Duration::from_millis(100)];
        Some(Self { config, directory })
    }

    fn client(&self) -> HubClient {
        let token = LocalTokenAuthenticator::new(&self.config.layout.data_directory);
        HubClient::new(HubEndpoint::UnixSocket(self.socket()), Arc::new(token))
    }

    fn start(&self) -> HubSupervisor {
        let info = ClientInfo { version: "test".into(), platform: "macos" };
        HubSupervisor::start(self.config.clone(), &self.client(), info)
    }

    fn socket(&self) -> PathBuf {
        self.config.layout.endpoint.as_os_str().into()
    }

    fn data(&self, name: &str) -> PathBuf {
        self.config.layout.data_directory.join(name)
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
        command.arg("serve").arg("--data-dir").arg(&layout.data_directory).arg("--socket").arg(self.socket());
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

impl OtherHub {
    fn signal(&self, signal: Signal) {
        kill_process(Pid::from_child(&self.0), signal).unwrap();
    }
}

impl Drop for OtherHub {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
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

fn is_alive(process: u32) -> bool {
    test_kill_process(Pid::from_raw(process.try_into().unwrap()).unwrap()).is_ok()
}

fn unpack(archive: &Path, target: &Path) {
    let unpacked = Command::new("gunzip").arg("-c").arg(archive).stdout(File::create(target).unwrap()).status();
    assert!(unpacked.unwrap().success());
}

/// 从 Swift 应用升级上来：在原处接管它的数据库；崩溃之后用同一份数据回来；停止之后什么都不留下。
#[tokio::test(flavor = "multi_thread")]
async fn a_swift_installation_is_adopted_and_survives_a_crash() {
    let Some(installation) = Installation::new() else { return };
    fs::create_dir_all(installation.data("")).unwrap();
    unpack(Path::new(SWIFT_DATABASE), &installation.data("amai.sqlite"));

    let supervisor = installation.start();
    let first = running(&supervisor, None).await;
    let journal: serde_json::Value =
        serde_json::from_slice(&fs::read(installation.data("host-adoption.json")).unwrap()).unwrap();
    assert_eq!(journal["state"], "committed");
    let backups = installation.directory.path().join("Amai/store-adoption-backups");
    assert_eq!(fs::read_dir(backups).unwrap().count(), 1);

    let client = installation.client();
    let recorded = async || {
        let privacy = client.service(hub::PrivacyServiceClient::new);
        let found = privacy.get_statistics(hub::GetStatisticsRequest::default()).await.unwrap().into_owned();
        (found.captures, found.observations)
    };
    assert_eq!(recorded().await, (5, 5));

    kill_process(Pid::from_raw(first as i32).unwrap(), Signal::KILL).unwrap();
    let second = running(&supervisor, Some(first)).await;
    assert_eq!(recorded().await, (5, 5));

    supervisor.stop().await;
    assert!(!is_alive(second));
    // Hub 自己收尾时才会删掉它们。
    assert!(!installation.socket().exists() && !installation.data("host.json").exists());
    assert!(!installation.config.layout.pid_file().exists());
}

/// Windows 上的停止办法，在这里同样能用。
#[tokio::test(flavor = "multi_thread")]
async fn a_new_installation_quits_gracefully_when_its_input_closes() {
    let Some(mut installation) = Installation::new() else { return };
    installation.config.stop_method = StopMethod::CloseInput;
    let supervisor = installation.start();
    let process = running(&supervisor, None).await;
    supervisor.stop().await;
    assert!(!is_alive(process));
    assert!(!installation.data("host.json").exists(), "the hub was killed instead of quitting");
}

/// 应用没有运行时由转发程序启动的、应用上次崩溃时留下的 Hub：请它退出，再启动自己的。没有反应的最后强行结束。
#[tokio::test(flavor = "multi_thread")]
async fn a_hub_left_running_makes_way() {
    for (left_by_us, frozen) in [(false, false), (true, false), (true, true)] {
        let Some(mut installation) = Installation::new() else { return };
        installation.config.timing.grace = if frozen { Duration::from_secs(1) } else { SOON };
        let mut other = if left_by_us {
            let hub = installation.serve(&[]).await;
            installation.record(&hub);
            hub
        } else {
            installation.serve(&["--exit-when-idle", "10m"]).await
        };
        if frozen {
            other.signal(Signal::STOP);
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
