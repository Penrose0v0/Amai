//! 协调器与真正的触发、采集、实时上下文接在一起，平台是假的。时钟是暂停的：没有事情可做时，等待的时间立即过去。

use std::path::Path;

use futures::poll;
use jiff::tz::TimeZone;
use tempfile::TempDir;

use super::*;
use crate::capture::{CaptureBatch, TextExtraction};
use crate::geometry::Rect;
use crate::perception::capturer::fixtures::{Desk, DeskCodec, Step, browser};
use crate::perception::extraction::fixtures::{FakeRecognizer, RecordingSink};
use crate::perception::live::{LiveSources, ScreenScope};
use crate::perception::privacy::ExcludedApps;
use crate::perception::spool::SpoolSettings;
use crate::perception::spool::fixtures::PlainCodec;
use crate::perception::windows::fixtures::VAULT;
use crate::platform::{
    EventCounterSample, FocusReading, FrontmostApp, Permission, PermissionSource, PermissionStatus, PowerSnapshot,
    SelectionSource, SystemEvent, ThermalLevel,
};
use pb::RecordingState as State;

const AC: PowerSnapshot = PowerSnapshot {
    on_ac_power: true,
    battery_percent: Some(50),
    low_power_mode: false,
    thermal: ThermalLevel::Nominal,
};
const SAVING: PowerSnapshot = PowerSnapshot { low_power_mode: true, ..AC };
const NEARLY_EMPTY: PowerSnapshot = PowerSnapshot { on_ac_power: false, battery_percent: Some(5), ..AC };

fn started_at() -> Timestamp {
    "2025-10-09T08:53:20Z".parse().unwrap()
}

/// 写进数据的时刻跟着运行时的时钟走。
struct RuntimeClock(Instant);

impl Clock for RuntimeClock {
    fn now(&self) -> Timestamp {
        started_at() + self.0.elapsed()
    }

    fn monotonic_nanos(&self) -> u64 {
        self.0.elapsed().as_nanos() as u64
    }
}

type EventHandler = Arc<dyn Fn(SystemEvent) + Send + Sync>;

/// 桌面之外的平台：输入计数、电源、系统事件。
struct Machine {
    input: Mutex<EventCounterSample>,
    input_delay: f64,
    power: Mutex<PowerSnapshot>,
    events: Mutex<Option<EventHandler>>,
}

impl Machine {
    fn click(&self) {
        self.input.lock().unwrap().left_mouse_down += 1;
    }

    fn set_power(&self, power: PowerSnapshot) {
        *self.power.lock().unwrap() = power;
    }

    fn send(&self, event: SystemEvent) {
        self.events.lock().unwrap().as_ref().unwrap()(event);
    }
}

impl EventCounterSource for Machine {
    fn sample(&self) -> EventCounterSample {
        *self.input.lock().unwrap()
    }

    fn update_interval(&self) -> f64 {
        self.input_delay
    }
}

impl PowerSource for Machine {
    fn snapshot(&self) -> PowerSnapshot {
        *self.power.lock().unwrap()
    }
}

impl SystemEventSource for Machine {
    fn subscribe(&self, handler: EventHandler) -> Subscription {
        *self.events.lock().unwrap() = Some(handler);
        Subscription::new(|| {})
    }
}

impl SelectionSource for Machine {
    fn read(&self, _: &FrontmostApp, _: bool) -> FocusReading {
        FocusReading::default()
    }
}

impl PermissionSource for Machine {
    fn status(&self, _: Permission) -> PermissionStatus {
        PermissionStatus::Granted
    }

    fn request(&self, _: Permission) -> bool {
        true
    }

    fn open_settings(&self, _: Permission) {}
}

struct Setup {
    trigger: CaptureTrigger,
    power: PowerSnapshot,
    input_delay: f64,
    always_recognizes: bool,
    warms_up_recognizer: bool,
    recognizer: FakeRecognizer,
}

impl Default for Setup {
    fn default() -> Self {
        Self {
            trigger: CaptureTrigger::Events,
            power: AC,
            input_delay: 0.0,
            always_recognizes: false,
            warms_up_recognizer: false,
            recognizer: FakeRecognizer::new(),
        }
    }
}

struct Rig {
    desk: Desk,
    machine: Arc<Machine>,
    recognizer: Arc<FakeRecognizer>,
    sink: Arc<RecordingSink>,
    live: Arc<LiveContext>,
    coordinator: Coordinator,
    state: watch::Receiver<CaptureState>,
    root: TempDir,
}

fn rules<const N: usize>(app_ids: [&str; N]) -> ExclusionRules {
    ExclusionRules::new(ExcludedApps::new(app_ids, []), Vec::new(), true, ["com.amai.node"])
}

/// 截图间隔缺省是 10 秒。
fn screen() -> ScreenConfiguration {
    ScreenConfiguration { target_height: 400, recognition_height: 400, ..Default::default() }
}

async fn pass(seconds: f64) {
    sleep(Duration::from_secs_f64(seconds)).await;
}

impl Rig {
    async fn new() -> Self {
        Self::with(Setup::default()).await
    }

    /// 屏幕上有一个编辑器（在前台）和它后面的浏览器。
    async fn with(setup: Setup) -> Self {
        let root = TempDir::new().unwrap();
        let desk = Desk::new();
        desk.change(|scene| scene.windows.push(browser(2, Rect::new(500.0, 500.0, 400.0, 300.0))));
        let machine = Arc::new(Machine {
            input: Mutex::default(),
            input_delay: setup.input_delay,
            power: Mutex::new(setup.power),
            events: Mutex::default(),
        });
        let clock = Arc::new(RuntimeClock(Instant::now()));
        let (recognizer, sink) = (Arc::new(setup.recognizer), Arc::new(RecordingSink::default()));
        let capture = desk.sources(recognizer.clone(), clock.clone());
        let live_sources = LiveSources {
            screen: capture.screen.clone(),
            windows: capture.windows.clone(),
            accessibility: capture.accessibility.clone(),
            recognizer: recognizer.clone(),
            selection: machine.clone(),
            secure_input: capture.secure_input.clone(),
            permissions: machine.clone(),
            clock: clock.clone(),
        };
        let live = Arc::new(LiveContext::new(live_sources, capture.target.clone(), rules([VAULT])));
        let codec = Arc::new(DeskCodec { desk: desk.clone(), plain: PlainCodec::default() });
        let spool = RawSpool::open(root.path().into(), SpoolSettings::default(), codec, clock, TimeZone::UTC).unwrap();
        let coordinator = Coordinator::new(CoordinatorOptions {
            sources: CoordinatorSources {
                capture,
                counters: machine.clone(),
                power: machine.clone(),
                system: machine.clone(),
            },
            spool: Arc::new(spool),
            sink: sink.clone(),
            live: live.clone(),
            screen: ScreenConfiguration { trigger: setup.trigger, ..screen() },
            rules: rules([VAULT]),
            always_recognizes: setup.always_recognizes,
            warms_up_recognizer: setup.warms_up_recognizer,
        })
        .await;
        let state = coordinator.state();
        Self { desk, machine, recognizer, sink, live, coordinator, state, root }
    }

    /// 已经在记录，并且采到了第一次。
    async fn recording() -> Self {
        Self::recording_with(Setup::default()).await
    }

    async fn recording_with(setup: Setup) -> Self {
        let rig = Self::with(setup).await;
        rig.coordinator.start().await;
        assert_eq!(rig.sink.next().await.skip_reason, None);
        // 批次交出时，那次采集可能还没有收尾。时钟走动，说明都做完了。
        pass(0.001).await;
        rig
    }

    /// 状态，以及是不是因为系统状态而不采集。
    fn now(&self) -> (State, bool) {
        let state = self.state.borrow();
        (state.recording.state.as_known().unwrap(), state.recording.system_blocked)
    }

    fn last_error(&self) -> Option<String> {
        self.state.borrow().last_error.clone()
    }

    fn screenshots(&self) -> u32 {
        self.desk.count(Step::Screenshot)
    }

    /// 到现在为止收到的批次各是因为什么跳过的。
    fn skip_reasons(&self) -> Vec<Option<String>> {
        self.sink.take().into_iter().map(|batch| batch.skip_reason).collect()
    }

    /// 助手现在要看屏幕时，用得上后台刚截到的画面。
    async fn has_latest_screen(&self) -> bool {
        let shot = self.live.screen(ScreenScope::Desktop, Duration::from_secs(3), 400).await.unwrap();
        shot.reused_background_frame
    }

    /// 原始缓冲里的文件，扩展名是 `extension` 的。
    fn files(&self, extension: &str) -> usize {
        let entries = |path: &Path| std::fs::read_dir(path).unwrap().map(|entry| entry.unwrap().path());
        let files = entries(self.root.path()).flat_map(|day| entries(&day).collect::<Vec<_>>());
        files.filter(|file| file.extension().is_some_and(|name| name == extension)).count()
    }

    /// 写入中的分段。
    fn open_segments(&self) -> usize {
        self.files("part")
    }
}

fn paused(count: usize) -> Vec<Option<String>> {
    vec![Some("userPaused".to_owned()); count]
}

// MARK: 开始

#[tokio::test(start_paused = true)]
async fn nothing_is_captured_until_someone_asks() {
    let rig = Rig::new().await;
    rig.machine.click();
    rig.desk.activate(200);
    pass(60.0).await;
    assert_eq!((rig.desk.count(Step::WindowList), rig.sink.take().len()), (0, 0));
    assert_eq!(rig.now(), (State::Paused, false));
    let metrics = rig.coordinator.metrics();
    assert_eq!((metrics.focus_changes, metrics.interval_seconds), (0, 0));

    rig.coordinator.start().await;
    assert_eq!(rig.now(), (State::Running, false));
    let batch = rig.sink.next().await;
    assert!(batch.skip_reason.is_none() && !batch.surfaces.is_empty());
    let metrics = rig.coordinator.metrics();
    assert_eq!((metrics.captured, metrics.displays, metrics.interval_seconds), (1, 1, 10));
    assert_eq!(metrics.power_profile, pb::PowerProfile::Performance);
    assert!(metrics.last_capture_time.is_set() && metrics.last_error.is_empty());
}

#[tokio::test(start_paused = true)]
async fn starting_again_changes_nothing() {
    let rig = Rig::new().await;
    rig.coordinator.start().await;
    rig.coordinator.start().await;
    pass(60.0).await;
    rig.coordinator.start().await;
    // 0.75 秒时第一次，此后每 10 秒一次。
    assert_eq!(rig.screenshots(), 6);
}

#[tokio::test(start_paused = true)]
async fn what_the_user_does_triggers_captures() {
    let rig = Rig::recording().await;
    let kind = async || rig.sink.next().await.trigger.kind;
    rig.machine.click();
    assert_eq!(kind().await, TriggerKind::Click);
    rig.desk.activate(200);
    assert_eq!(kind().await, TriggerKind::AppSwitch);
    // 同一个应用再通知一次：换了窗口。
    rig.desk.activate(200);
    assert_eq!(kind().await, TriggerKind::WindowFocus);
    rig.desk.activate(100);
    assert_eq!(kind().await, TriggerKind::AppSwitch);
    assert_eq!(kind().await, TriggerKind::Timer);
    assert_eq!(rig.coordinator.metrics().focus_changes, 2);
}

// MARK: 暂停

#[tokio::test(start_paused = true)]
async fn pausing_takes_effect_at_once_and_leaves_placeholders() {
    let rig = Rig::recording().await;
    assert!(rig.has_latest_screen().await);
    let screenshot = rig.desk.hold(Step::Screenshot, 1);
    screenshot.reached().await;
    // 不等正在截的那一张。
    rig.coordinator.pause().await;
    assert_eq!((rig.now(), rig.open_segments()), ((State::Paused, false), 0));
    drop(screenshot);
    let taken = rig.screenshots();

    rig.machine.click();
    rig.desk.activate(200);
    pass(35.0).await;
    // 立即一条，此后每个间隔一条。Hub 据此知道这一段是用户暂停的。
    assert_eq!(rig.skip_reasons(), paused(4));
    assert_eq!(rig.screenshots(), taken);
    let metrics = rig.coordinator.metrics();
    assert_eq!((metrics.focus_changes, metrics.interval_seconds, metrics.skipped), (0, 0, 4));
    assert!(!rig.has_latest_screen().await);

    rig.coordinator.start().await;
    assert_eq!(rig.now(), (State::Running, false));
    pass(30.0).await;
    assert_eq!(rig.skip_reasons(), vec![None; 3]);
}

/// 上次退出时是暂停的：启动之后留下的是"用户暂停"，不是一段空白。
#[tokio::test(start_paused = true)]
async fn pausing_before_ever_recording_leaves_placeholders_as_well() {
    let rig = Rig::new().await;
    rig.coordinator.pause().await;
    pass(15.0).await;
    assert_eq!((rig.now(), rig.skip_reasons()), ((State::Paused, false), paused(2)));
    assert_eq!(rig.screenshots(), 0);
    rig.coordinator.start().await;
    assert_eq!((rig.sink.next().await.skip_reason, rig.now()), (None, (State::Running, false)));
}

/// Hub 把相隔两分钟以上的当作没有数据。
#[tokio::test(start_paused = true)]
async fn placeholders_do_not_thin_out_while_saving_power() {
    let rig = Rig::with(Setup { power: SAVING, ..Default::default() }).await;
    rig.coordinator.pause().await;
    pass(35.0).await;
    assert_eq!(rig.skip_reasons(), paused(4));
}

// MARK: 停止

#[tokio::test(start_paused = true)]
async fn stopping_is_final() {
    let rig = Rig::recording().await;
    rig.coordinator.stop().await;
    assert_eq!((rig.now(), rig.open_segments()), ((State::Paused, false), 0));
    let looked = rig.desk.count(Step::WindowList);
    rig.coordinator.start().await;
    rig.coordinator.pause().await;
    rig.coordinator.stop().await;
    pass(60.0).await;
    // 占位也没有。
    assert_eq!((rig.desk.count(Step::WindowList), rig.skip_reasons().len()), (looked, 0));
    assert_eq!(rig.now(), (State::Paused, false));
}

#[tokio::test(start_paused = true)]
async fn the_last_request_wins() {
    let rig = Rig::new().await;
    tokio::join!(rig.coordinator.start(), rig.coordinator.pause());
    pass(1.0).await;
    assert_eq!((rig.now(), rig.screenshots()), ((State::Paused, false), 0));
    tokio::join!(rig.coordinator.pause(), rig.coordinator.start());
    pass(1.0).await;
    assert_eq!((rig.now(), rig.screenshots()), ((State::Running, false), 1));
    // 停止不论先后都算数。
    tokio::join!(rig.coordinator.stop(), rig.coordinator.start());
    pass(60.0).await;
    assert_eq!((rig.now(), rig.screenshots()), ((State::Paused, false), 1));
}

#[tokio::test(start_paused = true)]
async fn a_request_is_carried_out_even_if_nobody_waits_for_it() {
    let rig = Rig::recording().await;
    let mut pausing = Box::pin(rig.coordinator.pause());
    assert!(poll!(&mut pausing).is_pending());
    drop(pausing);
    pass(5.0).await;
    assert_eq!((rig.now(), rig.open_segments(), rig.skip_reasons()), ((State::Paused, false), 0, paused(1)));
}

#[tokio::test(start_paused = true)]
async fn what_was_captured_is_delivered_before_stopping() {
    let rig = Rig::with(Setup { recognizer: FakeRecognizer::held(), ..Default::default() }).await;
    rig.coordinator.start().await;
    pass(5.0).await;
    let recognized = async {
        pass(1.0).await;
        rig.recognizer.release(2);
    };
    tokio::join!(rig.coordinator.stop(), recognized);
    assert_eq!(rig.sink.take().len(), 1);

    // 识别没有回应时不一直等下去。
    let rig = Rig::with(Setup { recognizer: FakeRecognizer::held(), ..Default::default() }).await;
    rig.coordinator.start().await;
    pass(5.0).await;
    let stopping = Instant::now();
    rig.coordinator.stop().await;
    assert_eq!((stopping.elapsed(), rig.sink.take().len()), (DELIVERY_LIMIT, 0));
}

#[tokio::test(start_paused = true)]
async fn dropping_the_coordinator_stops_capturing() {
    for is_paused in [false, true] {
        let Rig { coordinator, desk, sink, root: _root, .. } = Rig::recording().await;
        if is_paused {
            coordinator.pause().await;
        }
        drop(coordinator);
        pass(1.0).await;
        sink.take();
        let looked = desk.count(Step::WindowList);
        desk.activate(200);
        pass(60.0).await;
        assert_eq!((desk.count(Step::WindowList), sink.take().len()), (looked, 0));
    }
}

// MARK: 不能采集的时候

#[tokio::test(start_paused = true)]
async fn locking_the_screen_puts_everything_away_until_it_has_settled_again() {
    let mut rig = Rig::recording().await;
    assert_eq!(rig.open_segments(), 1);
    rig.state.mark_unchanged();
    rig.machine.send(SystemEvent::ScreenLocked);
    rig.state.changed().await.unwrap();
    assert_eq!((rig.now(), rig.open_segments()), ((State::Running, true), 0));
    assert!(!rig.has_latest_screen().await);
    let taken = rig.screenshots();
    pass(60.0).await;
    assert_eq!(rig.screenshots(), taken);

    rig.state.mark_unchanged();
    let unlocked = Instant::now();
    rig.machine.send(SystemEvent::ScreenUnlocked);
    rig.state.changed().await.unwrap();
    assert_eq!((rig.now(), unlocked.elapsed().as_secs()), ((State::Running, false), 5));
    assert_eq!(rig.sink.next().await.skip_reason, None);

    // 用户暂停着时，锁屏不改变什么。
    rig.coordinator.pause().await;
    rig.machine.send(SystemEvent::ScreenLocked);
    pass(1.0).await;
    assert_eq!(rig.now(), (State::Paused, false));
}

#[tokio::test(start_paused = true)]
async fn a_nearly_empty_battery_stops_capturing_until_it_is_charged() {
    let rig = Rig::recording().await;
    rig.machine.set_power(NEARLY_EMPTY);
    pass(31.0).await;
    let taken = rig.screenshots();
    assert_eq!((rig.open_segments(), rig.has_latest_screen().await), (0, false));
    let taken = taken + 1;
    pass(60.0).await;
    assert_eq!(rig.screenshots(), taken);
    let metrics = rig.coordinator.metrics();
    assert_eq!((metrics.power_profile.as_known(), metrics.interval_seconds), (Some(pb::PowerProfile::Paused), 0));
    // 不是出了错，也不是用户暂停的。
    assert_eq!((rig.now(), rig.last_error()), ((State::Running, false), None));

    rig.sink.take();
    rig.machine.set_power(AC);
    pass(31.0).await;
    assert!(rig.screenshots() > taken);
}

#[tokio::test(start_paused = true)]
async fn a_dark_screen_is_neither_a_failure_nor_a_reason_to_wait() {
    let rig = Rig::recording().await;
    rig.desk.change(|scene| scene.screenshot_error = Some(ScreenCaptureError::NoDisplay));
    pass(600.0).await;
    assert_eq!((rig.now(), rig.last_error().as_deref()), ((State::Running, false), Some("noDisplay")));
    assert_eq!(rig.coordinator.metrics().failures, 0);
    rig.desk.change(|scene| scene.screenshot_error = None);
    pass(10.0).await;
    assert_eq!((rig.now(), rig.last_error()), ((State::Running, false), None));
}

#[tokio::test(start_paused = true)]
async fn a_missing_permission_is_told_apart_from_a_pause() {
    let mut rig = Rig::new().await;
    rig.desk.change(|scene| scene.screenshot_error = Some(ScreenCaptureError::PermissionDenied));
    rig.coordinator.start().await;
    rig.state.wait_for(|state| state.recording.state == State::PermissionMissing).await.unwrap();
    assert_eq!(rig.last_error().as_deref(), Some("permissionDenied"));
    // 用户暂停之后说的是暂停：否则看不出怎样继续。
    rig.coordinator.pause().await;
    assert_eq!(rig.now(), (State::Paused, false));
    rig.coordinator.start().await;
    assert_eq!(rig.now(), (State::PermissionMissing, false));

    rig.desk.change(|scene| scene.screenshot_error = None);
    rig.state.wait_for(|state| state.recording.state == State::Running).await.unwrap();
    assert_eq!(rig.last_error(), None);
}

#[tokio::test(start_paused = true)]
async fn repeated_failures_are_reported_and_forgotten_after_a_success() {
    let mut rig = Rig::recording().await;
    let failure = ScreenCaptureError::Failed("stream".into());
    rig.desk.change(|scene| scene.screenshot_error = Some(failure));
    // 第一次失败之后 60 秒再试，第二次之后 120 秒。
    pass(20.0).await;
    assert_eq!((rig.now(), rig.last_error().as_deref()), ((State::Running, false), Some("stream")));
    pass(180.0).await;
    assert_eq!((rig.now(), rig.coordinator.metrics().failures), ((State::Failing, false), 3));
    assert_eq!(rig.coordinator.metrics().last_error, "stream");

    rig.desk.change(|scene| scene.screenshot_error = None);
    rig.state.wait_for(|state| state.recording.state == State::Running).await.unwrap();
    assert_eq!((rig.last_error(), rig.coordinator.metrics().last_error), (None, String::new()));
}

#[tokio::test(start_paused = true)]
async fn the_state_is_published_only_when_it_changes() {
    let mut rig = Rig::recording().await;
    rig.state.mark_unchanged();
    pass(60.0).await;
    assert!(rig.screenshots() > 5 && !rig.state.has_changed().unwrap());
}

// MARK: 按间隔采集

#[tokio::test(start_paused = true)]
async fn a_fixed_interval_ignores_what_the_user_does() {
    let rig = Rig::with(Setup { trigger: CaptureTrigger::Timer, ..Default::default() }).await;
    rig.coordinator.start().await;
    for _ in 0..59 {
        rig.machine.click();
        pass(1.0).await;
    }
    assert_eq!(rig.screenshots(), 6);
    assert!(rig.sink.take().iter().all(|batch| batch.trigger.kind == TriggerKind::Timer));

    rig.coordinator.pause().await;
    pass(15.0).await;
    assert_eq!((rig.screenshots(), rig.skip_reasons()), (6, paused(2)));
    rig.coordinator.start().await;
    pass(1.0).await;
    assert_eq!(rig.screenshots(), 7);

    // 省电时隔三倍的时间。
    rig.machine.set_power(SAVING);
    pass(40.0).await;
    let taken = rig.screenshots();
    pass(90.0).await;
    assert_eq!(rig.screenshots() - taken, 3);
    assert_eq!(rig.coordinator.metrics().interval_seconds, 30);
}

/// 输入计数更新得太慢，判断不了停顿：不能因此不采集。
#[tokio::test(start_paused = true)]
async fn without_usable_input_counters_it_captures_at_the_interval() {
    let rig = Rig::with(Setup { input_delay: 5.0, ..Default::default() }).await;
    rig.coordinator.start().await;
    pass(35.0).await;
    assert_eq!((rig.now(), rig.screenshots()), ((State::Running, false), 4));
}

// MARK: 识别

#[tokio::test(start_paused = true)]
async fn recognition_waits_while_saving_power() {
    let is_deferred = |batch: CaptureBatch| {
        let windows = batch.surfaces.iter().filter(|surface| surface.window_id.is_some());
        windows.map(|surface| matches!(surface.text, TextExtraction::Deferred { .. })).collect::<Vec<_>>()
    };
    for (always_recognizes, deferred) in [(false, true), (true, false)] {
        let rig = Rig::with(Setup { power: SAVING, always_recognizes, ..Default::default() }).await;
        assert_eq!(rig.coordinator.heavy_work().allows(), always_recognizes);
        rig.coordinator.start().await;
        assert_eq!(is_deferred(rig.sink.next().await), [deferred; 2]);
    }
}

/// 没有开始记录、用着电池时也一样：开始的那一刻不必再等。
#[tokio::test(start_paused = true)]
async fn the_recognizer_is_loaded_at_launch() {
    let rig = Rig::with(Setup { power: SAVING, warms_up_recognizer: true, ..Default::default() }).await;
    pass(1.0).await;
    assert_eq!((rig.recognizer.calls(), rig.desk.count(Step::WindowList)), (1, 0));
}

// MARK: 改规则与删除

#[tokio::test(start_paused = true)]
async fn new_rules_and_a_new_interval_apply_at_once() {
    let rig = Rig::recording().await;
    let every_second = ScreenConfiguration { interval: Duration::from_secs(1), ..screen() };
    rig.coordinator.apply(&every_second, rules([VAULT, "com.example.editor"]));
    assert_eq!(rig.coordinator.metrics().interval_seconds, 1);
    pass(5.0).await;
    let reasons = rig.skip_reasons();
    assert!(reasons.len() >= 4, "{reasons:?}");
    assert!(reasons.iter().all(|reason| reason.as_deref() == Some("excludedApp")));
    assert!(rig.live.screen(ScreenScope::Desktop, Duration::ZERO, 400).await.is_err());
}

#[tokio::test(start_paused = true)]
async fn erasing_removes_what_was_captured_and_goes_on_recording() {
    let rig = Rig::recording().await;
    pass(20.0).await;
    let everything = (started_at(), started_at() + Duration::from_secs(3600));
    assert_eq!(rig.coordinator.erase(everything.0, everything.1).await.unwrap(), 1);
    assert_eq!((rig.files("mp4"), rig.files("part")), (0, 0));
    assert!(!rig.has_latest_screen().await);

    pass(20.0).await;
    assert!(rig.open_segments() == 1 && rig.now() == (State::Running, false));
    // 暂停、停止之后同样可以删除。
    rig.coordinator.pause().await;
    assert_eq!(rig.coordinator.erase(everything.0, everything.1).await.unwrap(), 1);
    rig.coordinator.stop().await;
    assert_eq!(rig.coordinator.erase(everything.0, everything.1).await.unwrap(), 0);
}

/// 用户暂停了几天，之前没有脱敏的画面照样到期就删除。
#[tokio::test(start_paused = true)]
async fn expired_frames_are_deleted_even_if_nothing_is_recorded() {
    let rig = Rig::new().await;
    let day = rig.root.path().join("2025-10-09");
    std::fs::create_dir(&day).unwrap();
    std::fs::write(day.join("20251009_080000000_d1.mp4"), "frames").unwrap();
    pass(48.0 * 3600.0).await;
    assert!(day.exists());
    pass(60.0 * 3600.0).await;
    assert!(!day.exists());
}
