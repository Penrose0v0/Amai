//! 只看监管本身，Hub 是冒充的（见 [`fake`]）。真实的 Hub 在 `tests/supervisor.rs`。

use super::fake::{Script, Step, VARIABLE};
use super::*;
use crate::hub::errors::HubTransportError;
use crate::instance::Os;

/// 一个冒充的 Hub 与它的目录。
struct Fake {
    config: SupervisorConfig,
    directory: tempfile::TempDir,
}

impl Fake {
    /// 正常的 Hub。
    fn healthy() -> Self {
        Self::serving([Step::Up, Step::UntilAsked])
    }

    /// 接管立即成功，`serve` 做给定的几步。
    fn serving(serve: impl Into<Vec<Step>>) -> Self {
        Self::new([], serve)
    }

    fn new(adoption: impl Into<Vec<Step>>, serve: impl Into<Vec<Step>>) -> Self {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path();
        let paths = NodePaths::new(root, Os::CURRENT);
        let instance = Instance::dev();
        let layout = HubLayout::new(&paths, &instance, user());
        let script = Script {
            root: root.to_owned(),
            data: layout.data_directory.clone(),
            adoption: adoption.into(),
            serve: serve.into(),
        };
        let mut program = HubProgram::from(std::env::current_exe().unwrap());
        program.environment = vec![(VARIABLE.into(), serde_json::to_string(&script).unwrap())];
        let mut config = SupervisorConfig::new(program, layout, &instance, &paths, root.join("memory"));
        config.timing = Timing {
            restart_delays: vec![Duration::from_millis(10)],
            in_use_retry: Duration::from_millis(10),
            grace: Duration::from_secs(5),
            ..Timing::default()
        };
        Self { config, directory }
    }

    fn start(&self) -> HubSupervisor {
        self.start_answering(handshake(1, 1))
    }

    /// 每次启动、执行到 `up` 之后，用 `answer` 回答握手。
    fn start_answering(&self, answer: HubHandshake) -> HubSupervisor {
        let ups = self.file("ups");
        let answered = Mutex::new(0);
        let handshake = move || {
            let ups = fs::read_to_string(&ups).unwrap_or_default().lines().count();
            let mut answered = answered.lock().unwrap();
            let result = if ups > *answered {
                *answered = ups;
                Ok(answer.clone())
            } else {
                Err(HubTransportError::Unreachable(io::ErrorKind::NotFound).into())
            };
            Box::pin(std::future::ready(result)) as BoxFuture<'static, _>
        };
        HubSupervisor::with_handshake(self.config.clone(), Box::new(handshake))
    }

    /// 每次调用的参数。
    fn arguments(&self) -> Vec<String> {
        let calls = fs::read_to_string(self.file("calls")).unwrap_or_default();
        calls.lines().map(str::to_owned).collect()
    }

    /// 每次调用的命令。
    fn calls(&self) -> Vec<String> {
        self.arguments().iter().map(|line| line.split(' ').next().unwrap_or_default().to_owned()).collect()
    }

    fn starts(&self) -> usize {
        self.calls().iter().filter(|call| *call == "serve").count()
    }

    fn file(&self, name: &str) -> PathBuf {
        self.directory.path().join(name)
    }

    /// 占着数据目录，像另一个 Hub 那样。
    fn occupy(&self) -> File {
        hold(&self.config.layout.data_directory.join("host.lock"))
    }

    fn write_progress(&self, process: u32, percent: i32) {
        let data = &self.config.layout.data_directory;
        let progress = serde_json::json!({
            "pid": process, "state": "upgrading_database", "percent": percent, "updated_at": percent.to_string(),
        });
        files::replace(&data.join("host-startup.json"), progress.to_string().as_bytes()).unwrap();
    }
}

/// 占着一把锁，像另一个程序那样。
fn hold(path: &Path) -> File {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let lock = File::create(path).unwrap();
    lock.lock().unwrap();
    lock
}

fn handshake(protocol_version: i32, min_client_protocol_version: i32) -> HubHandshake {
    HubHandshake { hub_version: "0.5.0".into(), protocol_version, min_client_protocol_version, needs_update: false }
}

async fn wait(supervisor: &HubSupervisor, wanted: impl Fn(&HubProcessPhase) -> bool) -> HubProcessPhase {
    let mut phase = supervisor.subscribe();
    let found = timeout(Duration::from_secs(30), phase.wait_for(|phase| wanted(phase))).await;
    found.unwrap_or_else(|_| panic!("still {:?}", supervisor.subscribe().borrow())).unwrap().clone()
}

async fn failure(supervisor: &HubSupervisor) -> HubProcessFailure {
    let phase = wait(supervisor, |phase| matches!(phase, HubProcessPhase::Failed(_))).await;
    let HubProcessPhase::Failed(failure) = phase else { unreachable!() };
    failure
}

async fn running(supervisor: &HubSupervisor, except: Option<u32>) -> u32 {
    let ready = |phase: &HubProcessPhase| match phase {
        HubProcessPhase::Running { process, .. } => Some(*process),
        _ => None,
    };
    let phase = wait(supervisor, |phase| ready(phase).is_some_and(|process| Some(process) != except)).await;
    ready(&phase).unwrap()
}

#[cfg(unix)]
fn user() -> u32 {
    rustix::process::geteuid().as_raw()
}

#[cfg(windows)]
fn user() -> u32 {
    0
}

#[cfg(unix)]
fn is_alive(process: u32) -> bool {
    let process = rustix::process::Pid::from_raw(process.try_into().unwrap()).unwrap();
    rustix::process::test_kill_process(process).is_ok()
}

#[cfg(windows)]
fn is_alive(process: u32) -> bool {
    let filter = format!("PID eq {process}");
    let found = std::process::Command::new("tasklist").args(["/FI", &filter, "/FO", "CSV", "/NH"]).output().unwrap();
    String::from_utf8_lossy(&found.stdout).contains(&format!("\"{process}\""))
}

/// 强行结束一个进程，像崩溃那样。
#[cfg(unix)]
fn kill(process: u32) {
    process::signal(process, process::Signal::KILL);
}

#[cfg(windows)]
fn kill(process: u32) {
    let result = std::process::Command::new("taskkill").args(["/F", "/PID", &process.to_string()]).output();
    assert!(result.unwrap().status.success());
}

// MARK: 启动

#[tokio::test]
async fn a_ready_hub_is_announced_with_its_process_and_quits_with_the_supervisor() {
    let fake = Fake::healthy();
    let supervisor = fake.start();
    let process = running(&supervisor, None).await;
    let layout = &fake.config.layout;
    let common = format!("--config {} --data-dir {}", layout.config_file().display(), layout.data_directory.display());
    let root = fake.directory.path().display();
    let memory = fake.file("memory");
    let with_parent = if cfg!(windows) { " --exit-with-parent" } else { "" };
    let expected = [
        format!("adoption run {common} --swift-root {root} --memory-dir {} --json", memory.display()),
        format!("serve {common} --socket {} --listen off{with_parent}", layout.endpoint.as_os_str().to_string_lossy()),
    ];
    assert_eq!(fake.arguments(), expected);
    assert_eq!(fs::read_to_string(layout.pid_file()).unwrap(), format!("{process}\n"));
    assert!(fs::read_to_string(layout.config_file()).unwrap().starts_with('#'));
    // 转发程序由此知道应用在运行。
    assert!(File::open(layout.supervisor_lock_file()).unwrap().try_lock().is_err());

    supervisor.stop().await;
    assert_eq!(*supervisor.subscribe().borrow(), HubProcessPhase::Stopped);
    assert!(!is_alive(process));
    assert!(!layout.pid_file().exists());
    assert!(File::open(layout.supervisor_lock_file()).unwrap().try_lock().is_ok());
}

#[tokio::test]
async fn closing_the_input_is_enough_where_there_are_no_signals() {
    let mut fake = Fake::serving([Step::Up, Step::UntilAsked, Step::Record("quit".into())]);
    fake.config.stop_method = StopMethod::CloseInput;
    fake.config.program.arguments = vec!["--memory-generation=off".into()];
    let supervisor = fake.start();
    running(&supervisor, None).await;
    supervisor.stop().await;
    // 它自己走到了最后，没有被强行结束。
    assert_eq!(fake.calls(), ["adoption", "serve", "quit"]);
    let serve = &fake.arguments()[1];
    assert!(serve.ends_with("--listen off --memory-generation=off --exit-with-parent"), "{serve}");
}

#[tokio::test]
async fn a_hub_that_ignores_the_request_is_killed_after_the_grace_period() {
    let mut fake = Fake::serving([Step::Stubborn, Step::Up, Step::Sleep(60_000)]);
    fake.config.timing.grace = Duration::from_millis(300);
    let supervisor = fake.start();
    let process = running(&supervisor, None).await;
    supervisor.stop().await;
    assert!(!is_alive(process));
}

#[tokio::test]
async fn credentials_go_where_the_instance_keeps_them() {
    for (instance, expected) in [
        (Instance::official(), "unset unset"),
        (Instance::dev(), "com.amai.host.dev unset"),
        (Instance::test("a").unwrap(), "com.amai.host.test-a file"),
    ] {
        let names = ["AMAI_HUB_KEYRING_PREFIX", "AMAI_HUB_SECRETS"].map(str::to_owned);
        let mut fake = Fake::serving([Step::Environment(names.into()), Step::Exit(DISK_SPACE)]);
        fake.config.environment = instance.hub_environment();
        failure(&fake.start()).await;
        assert_eq!(fs::read_to_string(fake.file("environment")).unwrap(), expected);
    }
}

#[cfg(unix)]
#[tokio::test]
async fn the_short_socket_directory_belongs_to_this_user_alone() {
    use std::os::unix::fs::PermissionsExt;

    let mut fake = Fake::healthy();
    let long = fake.file(&"y".repeat(90));
    let paths = NodePaths::new(&long, Os::MacOs);
    fake.config.layout = HubLayout::new(&paths, &Instance::dev(), user());
    let short = fake.config.layout.short_socket_directory.clone().unwrap();
    let mode = |path: &Path| fs::symlink_metadata(path).unwrap().permissions().mode() & 0o777;

    fs::create_dir(&short).unwrap();
    fs::set_permissions(&short, fs::Permissions::from_mode(0o755)).unwrap();
    let supervisor = fake.start();
    running(&supervisor, None).await;
    assert_eq!(mode(&short), 0o700);
    supervisor.stop().await;
    assert!(!short.exists());

    // 别人事先放好的链接。
    std::os::unix::fs::symlink(fake.directory.path(), &short).unwrap();
    let refused = failure(&fake.start()).await;
    fs::remove_file(&short).unwrap();
    assert!(matches!(refused, HubProcessFailure::Adoption(_)), "{refused:?}");
    assert_eq!(fake.starts(), 1);
}

// MARK: 接管

#[tokio::test]
async fn a_missing_program_is_reported_at_once() {
    let mut fake = Fake::serving([]);
    fake.config.program.executable = fake.file("nowhere");
    assert_eq!(failure(&fake.start()).await, HubProcessFailure::MissingExecutable);
}

#[tokio::test]
async fn the_hub_does_not_start_unless_its_data_is_in_order() {
    let report = |error: &str, code: i32| {
        vec![Step::Print(serde_json::json!({ "error": error, "report": {} }).to_string()), Step::Exit(code)]
    };
    let status = if cfg!(windows) { "exit code: 7" } else { "exit status: 7" };
    for (adoption, expected) in [
        (report("integrity check failed", 1), HubProcessFailure::Adoption("integrity check failed".into())),
        (report("data from v0.2 has not been migrated", LEGACY_DATA), HubProcessFailure::LegacyData),
        (vec![Step::Exit(7)], HubProcessFailure::Adoption(status.into())),
    ] {
        let fake = Fake::new(adoption, []);
        assert_eq!(failure(&fake.start()).await, expected);
        assert_eq!(fake.calls(), ["adoption"]);
    }
}

#[tokio::test]
async fn a_long_adoption_is_shown() {
    let fake = Fake::new([Step::Sleep(2000)], [Step::Up, Step::UntilAsked]);
    let supervisor = fake.start();
    wait(&supervisor, |phase| *phase == HubProcessPhase::Adopting).await;
    running(&supervisor, None).await;
    supervisor.stop().await;
}

/// 留下的话，下次启动时它还占着数据目录。
#[tokio::test]
async fn an_adoption_ends_with_the_application() {
    let fake = Fake::new([Step::Sleep(2000), Step::Record("survived".into())], [Step::Up, Step::UntilAsked]);
    let supervisor = fake.start();
    wait(&supervisor, |phase| *phase == HubProcessPhase::Adopting).await;
    supervisor.stop().await;
    sleep(Duration::from_millis(1500)).await;
    assert_eq!(fake.calls(), ["adoption"]);
}

#[tokio::test]
async fn a_database_opened_by_another_program_is_retried_then_reported() {
    let fake = Fake::new([Step::ExitBefore { calls: 3, code: IN_USE }], [Step::Exit(DISK_SPACE)]);
    assert_eq!(failure(&fake.start()).await, HubProcessFailure::DiskSpace);
    assert_eq!(fake.calls(), ["adoption", "adoption", "adoption", "serve"]);

    let fake = Fake::new([Step::Exit(IN_USE)], []);
    assert_eq!(failure(&fake.start()).await, HubProcessFailure::DatabaseInUse);
    assert_eq!(fake.calls().len(), MAX_IN_USE as usize);
}

// MARK: 重新启动

#[tokio::test]
async fn a_crashed_hub_comes_back_as_another_process() {
    let fake = Fake::healthy();
    let supervisor = fake.start();
    let first = running(&supervisor, None).await;
    kill(first);
    let second = running(&supervisor, Some(first)).await;
    // 每次启动之前都先接管：上一次可能正好在接管的中途被杀。
    assert_eq!(fake.calls(), ["adoption", "serve", "adoption", "serve"]);
    assert_eq!(fs::read_to_string(fake.config.layout.pid_file()).unwrap(), format!("{second}\n"));
    supervisor.stop().await;
}

#[tokio::test]
async fn an_urgent_stop_does_not_wait_and_the_hub_returns_if_the_application_survives() {
    let fake = Fake::healthy();
    let supervisor = fake.start();
    let first = running(&supervisor, None).await;
    supervisor.terminate_now();
    // 用户取消了注销：应用还在，Hub 照样要在。
    running(&supervisor, Some(first)).await;
    supervisor.stop().await;
    supervisor.terminate_now();
}

#[tokio::test]
async fn crashes_during_the_start_are_counted_and_stopping_does_not_wait_for_the_next_one() {
    let mut fake = Fake::serving([Step::Exit(1)]);
    fake.config.timing.restart_delays = vec![Duration::from_millis(1), Duration::from_millis(1), Duration::MAX];
    let supervisor = fake.start();
    wait(&supervisor, |phase| *phase == HubProcessPhase::Restarting { attempt: 3 }).await;
    assert_eq!(fake.starts(), 3);
    timeout(Duration::from_secs(5), supervisor.stop()).await.unwrap();
}

#[tokio::test]
async fn a_hub_that_never_answers_is_replaced() {
    let mut fake = Fake::serving([Step::UntilAsked]);
    fake.config.timing.readiness = Duration::from_millis(300);
    fake.config.timing.restart_delays = vec![Duration::MAX];
    let supervisor = fake.start();
    wait(&supervisor, |phase| *phase == HubProcessPhase::Restarting { attempt: 1 }).await;
    assert!(!fake.config.layout.pid_file().exists());
    supervisor.stop().await;
}

#[tokio::test]
async fn an_incompatible_hub_is_stopped_and_not_restarted() {
    let mut fake = Fake::serving([Step::Up, Step::UntilAsked, Step::Record("quit".into())]);
    fake.config.stop_method = StopMethod::CloseInput;
    let supervisor = fake.start_answering(handshake(3, 2));
    assert_eq!(failure(&supervisor).await, HubProcessFailure::Incompatible(handshake(3, 2)));
    assert_eq!(fake.calls(), ["adoption", "serve", "quit"]);
}

#[tokio::test]
async fn a_rejected_configuration_is_tried_twice() {
    let fake = Fake::serving([Step::Exit(REJECTED)]);
    assert_eq!(failure(&fake.start()).await, HubProcessFailure::Rejected);
    assert_eq!(fake.starts(), 2);
}

#[tokio::test]
async fn dropping_the_supervisor_stops_the_hub() {
    let fake = Fake::healthy();
    let supervisor = fake.start();
    let process = running(&supervisor, None).await;
    let mut phase = supervisor.subscribe();
    drop(supervisor);
    timeout(Duration::from_secs(30), phase.wait_for(|phase| *phase == HubProcessPhase::Stopped))
        .await
        .unwrap()
        .unwrap();
    assert!(!is_alive(process));
}

// MARK: 升级数据库

#[tokio::test]
async fn an_upgrade_may_take_longer_than_a_start() {
    let mut fake = Fake::serving([Step::Upgrade { steps: 12, process: None }, Step::Exit(DISK_SPACE)]);
    fake.config.timing.readiness = Duration::from_secs(1);
    fake.config.timing.upgrade_stall = Duration::from_secs(5);
    let supervisor = fake.start();
    wait(&supervisor, |phase| matches!(phase, HubProcessPhase::UpgradingDatabase { percent } if *percent > 6)).await;
    // 走完全部的步骤，以自己的退出码结束，没有中途被杀掉重来。
    assert_eq!(failure(&supervisor).await, HubProcessFailure::DiskSpace);
    assert_eq!(fake.starts(), 1);
}

#[tokio::test]
async fn an_upgrade_that_stalls_or_fails_is_given_up_after_a_few_attempts() {
    let upgrade = |steps| Step::Upgrade { steps, process: None };
    for serve in
        [vec![upgrade(2), Step::UntilAsked], vec![upgrade(1), Step::Exit(1)], vec![Step::Exit(DATABASE_UPGRADE)]]
    {
        let mut fake = Fake::serving(serve);
        fake.config.timing.upgrade_stall = Duration::from_millis(500);
        assert_eq!(failure(&fake.start()).await, HubProcessFailure::DatabaseUpgrade);
        assert_eq!(fake.starts(), 3);
    }
}

#[tokio::test]
async fn progress_left_by_another_process_does_not_count() {
    let mut fake = Fake::serving([Step::Upgrade { steps: 1, process: Some(1) }, Step::UntilAsked]);
    fake.config.timing.readiness = Duration::from_millis(500);
    fake.config.timing.restart_delays = vec![Duration::MAX];
    let supervisor = fake.start();
    let mut phase = supervisor.subscribe();
    while !matches!(*phase.borrow_and_update(), HubProcessPhase::Restarting { .. }) {
        assert_eq!(*phase.borrow(), HubProcessPhase::Starting);
        phase.changed().await.unwrap();
    }
    supervisor.stop().await;
}

// MARK: 占着数据目录的别的进程

#[tokio::test]
async fn another_application_in_charge_of_the_data_is_waited_for() {
    let mut fake = Fake::healthy();
    let other = hold(&fake.config.layout.supervisor_lock_file());
    let supervisor = fake.start();
    sleep(Duration::from_millis(300)).await;
    assert!(fake.calls().is_empty());
    drop(other);
    running(&supervisor, None).await;
    supervisor.stop().await;

    let _other = hold(&fake.config.layout.supervisor_lock_file());
    fake.config.timing.patience = Duration::from_millis(300);
    assert_eq!(failure(&fake.start()).await, HubProcessFailure::DatabaseInUse);
    assert_eq!(fake.starts(), 1);
}

#[tokio::test]
async fn an_upgrade_in_another_hub_is_waited_for() {
    let mut fake = Fake::serving([Step::Exit(DISK_SPACE)]);
    fake.config.timing.patience = Duration::from_millis(500);
    let lock = fake.occupy();
    // 上一个被杀掉的 Hub 留下的进度，不再变化。
    fake.write_progress(1, 40);
    let supervisor = fake.start();
    for percent in 1..=5 {
        sleep(Duration::from_millis(200)).await;
        fake.write_progress(2, percent);
        wait(&supervisor, |phase| *phase == HubProcessPhase::UpgradingDatabase { percent }).await;
    }
    fs::remove_file(fake.config.layout.data_directory.join("host-startup.json")).unwrap();
    wait(&supervisor, |phase| *phase == HubProcessPhase::Starting).await;
    assert!(fake.calls().is_empty());
    drop(lock);
    assert_eq!(failure(&supervisor).await, HubProcessFailure::DiskSpace);
    assert_eq!(fake.calls(), ["adoption", "serve"]);
}

/// Windows 上不给别的进程发信号，只请转发程序启动的那一个退出（`tests/supervisor.rs`）。
#[cfg(unix)]
#[tokio::test]
async fn a_process_that_is_not_the_listening_hub_is_never_signalled() {
    let mut fake = Fake::serving([]);
    fake.config.timing.patience = Duration::from_millis(500);
    let _lock = fake.occupy();
    let mut stranger = Command::new("/bin/sleep").arg("60").kill_on_drop(true).spawn().unwrap();
    // 运行信息说的是这个进程，在端点上监听的却是另一个（这个测试自己）：那个号码已经换了主人。
    let socket = fake.file("s");
    let _listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    let info = serde_json::json!({ "pid": stranger.id(), "socket": socket, "on_demand": true });
    let data = &fake.config.layout.data_directory;
    fs::write(data.join("host.json"), info.to_string()).unwrap();
    assert_eq!(failure(&fake.start()).await, HubProcessFailure::DatabaseInUse);
    assert_eq!(stranger.try_wait().unwrap(), None);
    assert!(fake.calls().is_empty());
}

// MARK: 决定

fn ended(code: Option<i32>) -> Ended {
    Ended { code, reason: String::new(), ready_for: None, upgrading: false }
}

#[test]
fn restarts_back_off_until_the_hub_has_been_stable() {
    let timing = Timing::default();
    let mut attempts = Attempts::default();
    let mut next = |ready_for: Option<u64>| {
        let ended = Ended { ready_for: ready_for.map(Duration::from_secs), ..ended(Some(1)) };
        let Next::Restart { attempt, delay } = attempts.after(&ended, &timing) else { panic!("gave up") };
        (attempt, delay.as_secs())
    };
    let delays: Vec<_> = (0..8).map(|_| next(None)).collect();
    assert_eq!(delays, [(1, 1), (2, 2), (3, 5), (4, 10), (5, 30), (6, 60), (7, 60), (8, 60)]);
    // 就绪几秒又崩溃的，接着往下数。
    assert_eq!(next(Some(5)), (9, 60));
    assert_eq!(next(Some(60)), (1, 1));
}

#[test]
fn being_ready_once_clears_the_failures_of_earlier_starts() {
    let timing = Timing::default();
    let mut attempts = Attempts::default();
    let ready = Ended { ready_for: Some(Duration::from_secs(1)), ..ended(None) };
    for code in [REJECTED, DATABASE_UPGRADE, REJECTED] {
        assert!(matches!(attempts.after(&ended(Some(code)), &timing), Next::Restart { .. }));
        assert!(matches!(attempts.after(&ready, &timing), Next::Restart { .. }));
    }
    assert!(matches!(attempts.after(&ended(Some(REJECTED)), &timing), Next::Restart { .. }));
    assert_eq!(attempts.after(&ended(Some(REJECTED)), &timing), Next::GiveUp(HubProcessFailure::Rejected));
}

#[test]
fn the_interface_sees_every_phase() {
    use HubProcessFailure as Failure;
    use HubProcessPhase as Phase;
    let connection = |phase: HubPhase| HubConnection { phase: phase.into(), ..Default::default() };
    let failed = |failure: HubFailure| HubConnection { failure: failure.into(), ..connection(HubPhase::Failed) };
    let version = |phase| HubConnection { hub_version: "0.5.0".into(), ..connection(phase) };
    for (phase, expected) in [
        (Phase::Starting, connection(HubPhase::Connecting)),
        (Phase::Adopting, connection(HubPhase::Adopting)),
        (
            Phase::UpgradingDatabase { percent: 40 },
            HubConnection { progress_percent: 40, ..connection(HubPhase::UpgradingDatabase) },
        ),
        (Phase::Running { handshake: handshake(1, 1), process: 7 }, version(HubPhase::Connected)),
        (Phase::Restarting { attempt: 2 }, HubConnection { attempt: 2, ..connection(HubPhase::Restarting) }),
        (Phase::Failed(Failure::Incompatible(handshake(3, 2))), version(HubPhase::Incompatible)),
        (Phase::Failed(Failure::MissingExecutable), failed(HubFailure::MissingExecutable)),
        (Phase::Failed(Failure::Adoption("detail".into())), failed(HubFailure::Adoption)),
        (Phase::Failed(Failure::DatabaseInUse), failed(HubFailure::DatabaseInUse)),
        (Phase::Failed(Failure::LegacyData), failed(HubFailure::LegacyData)),
        (Phase::Failed(Failure::DatabaseUpgrade), failed(HubFailure::DatabaseUpgrade)),
        (Phase::Failed(Failure::DiskSpace), failed(HubFailure::DiskSpace)),
        (Phase::Failed(Failure::Rejected), failed(HubFailure::Rejected)),
        (Phase::Stopped, HubConnection::default()),
    ] {
        assert_eq!(phase.contract(), expected, "{phase:?}");
    }
}
