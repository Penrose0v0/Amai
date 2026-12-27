use std::time::Instant;

use amai_contract::hub::{
    ClickInput, InputAction, OpenAction, ReadContextAction, ReadScreenAction, RunAction, TypeInput,
};

use super::super::testing::{FakeScreen, FakeSystem};
use super::*;
use crate::platform::PermissionStatus;

struct Rig {
    screen: Arc<FakeScreen>,
    system: Arc<FakeSystem>,
    device: ThisDevice,
    home: tempfile::TempDir,
}

fn rig() -> Rig {
    let (screen, system) = (FakeScreen::new(), Arc::new(FakeSystem::default()));
    let home = tempfile::tempdir().unwrap();
    let device = ThisDevice(Arc::new(Parts {
        desktop: screen.desktop(),
        opener: Opener { workspace: system.clone(), home: home.path().into() },
        commands: system.clone(),
        permissions: system.clone(),
        screen: Arc::default(),
    }));
    Rig { screen, system, device, home }
}

impl Rig {
    async fn perform(&self, seconds: i32, action: impl Into<Action>) -> Outcome {
        self.start(seconds, action, &CancellationToken::new()).await
    }

    fn start(
        &self,
        seconds: i32,
        action: impl Into<Action>,
        cancel: &CancellationToken,
    ) -> BoxFuture<'static, Outcome> {
        let action = Some(action.into());
        let operation = hub::DeviceOperation { timeout_seconds: seconds, action, ..Default::default() };
        self.device.perform(operation, cancel.clone())
    }

    async fn screenshot(&self) -> String {
        match self.perform(30, ReadScreenAction::default()).await {
            Outcome::Screenshot(shot) => shot.id,
            other => panic!("{other:?}"),
        }
    }
}

fn click(screenshot: &str) -> InputAction {
    let place = ClickInput { x: 0, y: 100, count: 1, ..Default::default() };
    InputAction { screenshot_id: screenshot.into(), input: Some(place.into()), ..Default::default() }
}

fn command(command: &str) -> RunAction {
    RunAction { command: command.into(), ..Default::default() }
}

fn reason(outcome: Outcome) -> (Reason, String) {
    match outcome {
        Outcome::Failure(failure) => (failure.reason.as_known().unwrap(), failure.message),
        other => panic!("{other:?}"),
    }
}

#[test]
fn what_the_device_can_do_follows_the_permissions() {
    const VIEW: Capability = Capability::View;
    const OPEN: Capability = Capability::Open;
    const COMMAND: Capability = Capability::Command;
    let rig = rig();
    assert_eq!(rig.device.capabilities(), [VIEW, OPEN, COMMAND, Capability::Input]);
    rig.system.permissions.lock().unwrap().insert("input", PermissionStatus::Denied);
    assert_eq!(rig.device.capabilities(), [VIEW, OPEN, COMMAND]);
    // 看不到屏幕就无从核对要点的位置。
    *rig.system.permissions.lock().unwrap() =
        [("screen", PermissionStatus::Denied), ("input", PermissionStatus::NotRequired)].into();
    assert_eq!(rig.device.capabilities(), [OPEN, COMMAND]);
}

#[tokio::test]
async fn every_operation_ends_in_a_result() {
    let rig = rig();
    match rig.perform(30, ReadContextAction::default()).await {
        Outcome::Context(context) => assert_eq!(context.screen_text.as_deref(), Some("what is on the screen")),
        other => panic!("{other:?}"),
    }
    let shot = rig.screenshot().await;
    assert!(matches!(rig.perform(30, click(&shot)).await, Outcome::Screenshot(shot) if !shot.id.is_empty()));
    let open = OpenAction { application: "notes".into(), ..Default::default() };
    assert!(matches!(rig.perform(30, open).await, Outcome::Opened(opened) if opened.app_name == "Notes"));
    let unknown = hub::DeviceOperation::default();
    let outcome = rig.device.perform(unknown, CancellationToken::new()).await;
    assert_eq!(reason(outcome).0, Reason::Unsupported);

    rig.screen.change(|scene| scene.locked = true);
    for action in [Action::from(ReadContextAction::default()), ReadScreenAction::default().into(), click(&shot).into()]
    {
        assert_eq!(reason(rig.perform(30, action).await), (Reason::Blocked, "The screen is locked.".into()));
    }
}

#[tokio::test]
async fn command_output_passes_the_gate_and_bad_requests_do_not_start() {
    let rig = rig();
    let secret = format!("sk-ant-api03-{}", "A".repeat(40));
    match rig.perform(30, command(&format!("echo {secret}"))).await {
        Outcome::Run(run) => {
            assert_eq!((run.exit_code, run.timed_out, run.truncated), (Some(0), false, false));
            assert!(run.stderr.starts_with("echo ") && !run.stderr.contains(&secret));
        }
        other => panic!("{other:?}"),
    }
    std::fs::write(rig.home.path().join("file"), "").unwrap();
    for (directory, expected) in
        [("~/nowhere", Reason::NotFound), ("~/file", Reason::NotFound), ("relative", Reason::Unspecified)]
    {
        let action = RunAction { working_directory: directory.into(), ..command("true") };
        assert_eq!(reason(rig.perform(30, action).await).0, expected, "{directory}");
    }
    assert_eq!(reason(rig.perform(30, command("echo \u{200B}")).await).0, Reason::Blocked);
    assert_eq!(rig.system.commands.lock().unwrap().0.len(), 1);
    let failure = reason(rig.perform(30, command("missing")).await);
    assert_eq!(failure, (Reason::Unspecified, "The command could not be started.".into()));
}

#[tokio::test]
async fn a_command_out_of_time_reports_what_it_printed_and_a_cancelled_one_has_really_ended() {
    let rig = rig();
    match rig.perform(1, command("sleep")).await {
        Outcome::Run(run) => assert_eq!((run.exit_code, run.timed_out, &*run.stderr), (None, true, "sleep\n")),
        other => panic!("{other:?}"),
    }
    let cancel = CancellationToken::new();
    let running = tokio::spawn(rig.start(600, command("sleep"), &cancel));
    while rig.system.commands.lock().unwrap().0.len() < 2 {
        tokio::time::sleep(Duration::from_millis(1)).await;
    }
    cancel.cancel();
    running.await.unwrap();
    assert_eq!(rig.system.commands.lock().unwrap().1, 0);
}

/// 一次点击和随后的截图不能被别的操作插进来；排队时已经放弃的不再执行。
#[tokio::test(flavor = "multi_thread")]
async fn the_screen_is_used_by_one_operation_at_a_time() {
    let rig = rig();
    let shot = rig.screenshot().await;
    rig.screen.change(|scene| scene.click_takes = Duration::from_millis(80));
    let never = CancellationToken::new();
    let cancelled = CancellationToken::new();
    let both =
        tokio::spawn(futures::future::join(rig.start(30, click(&shot), &never), rig.start(30, click(&shot), &never)));
    tokio::time::sleep(Duration::from_millis(20)).await;
    let queued = tokio::spawn(rig.start(30, click(&shot), &cancelled));
    cancelled.cancel();
    queued.await.unwrap();
    both.await.unwrap();
    let one = ["make way", "Left×1 at -1999,232", "come back"];
    assert_eq!(rig.screen.posted(), [one, one].concat());
}

/// 命令与打开不等屏幕。
#[tokio::test(flavor = "multi_thread")]
async fn commands_do_not_wait_for_the_screen() {
    let rig = rig();
    rig.screen.change(|scene| scene.screen_takes = Duration::from_millis(500));
    let reading = tokio::spawn(rig.start(30, ReadScreenAction::default(), &CancellationToken::new()));
    let started = Instant::now();
    rig.perform(30, command("echo")).await;
    assert!(started.elapsed() < Duration::from_millis(400) && !reading.is_finished());
}

/// 到时或被取消：已经开始的点击做完、窗口回来之后才返回，打字停在下一步之前。
#[tokio::test(flavor = "multi_thread")]
async fn an_abandoned_click_is_completed_first() {
    let rig = rig();
    let shot = rig.screenshot().await;
    rig.screen.change(|scene| scene.click_takes = Duration::from_millis(100));
    let cancel = CancellationToken::new();
    let clicking = tokio::spawn(rig.start(30, click(&shot), &cancel));
    while rig.screen.posted().is_empty() {
        tokio::time::sleep(Duration::from_millis(1)).await;
    }
    cancel.cancel();
    clicking.await.unwrap();
    assert_eq!(rig.screen.posted().last().unwrap(), "come back");
    assert_eq!(rig.screen.posted().len(), 3);

    cancel.cancel();
    let typing = TypeInput { text: "text".into(), ..Default::default() };
    let action = InputAction { screenshot_id: shot, input: Some(typing.into()), ..Default::default() };
    rig.start(30, action, &cancel).await;
    assert_eq!(rig.screen.posted().len(), 3);
}

#[tokio::test(flavor = "multi_thread")]
async fn what_takes_too_long_says_so() {
    let rig = rig();
    *rig.system.opens_slowly.lock().unwrap() = Duration::from_millis(1500);
    let open = OpenAction { application: "notes".into(), ..Default::default() };
    assert_eq!(reason(rig.perform(0, open).await), (Reason::Unspecified, "It took too long.".into()));
}
