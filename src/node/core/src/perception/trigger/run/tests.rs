use std::sync::atomic::{AtomicBool, Ordering};

use TriggerKind::*;

use super::super::fixtures::{BeatCounters, Input, ManualTime, ms};
use super::*;
use crate::capture::CaptureTrigger;
use crate::geometry::Point;

// MARK: 逐次迭代

/// 手动拨时间、直接驱动一次次迭代。采集默认立即完成。
struct Rig {
    time: ManualTime,
    counters: Arc<BeatCounters>,
    power: watch::Sender<PowerProfile>,
    gate: watch::Sender<CaptureGate>,
    driver: Driver,
}

impl Rig {
    fn new(config: TriggerConfig) -> Self {
        let time = ManualTime::new();
        let counters = Arc::new(BeatCounters::new(&time));
        let power = watch::Sender::new(PowerProfile::Performance);
        let gate = watch::Sender::new(CaptureGate::OpenFrom(time.at(0)));
        let inputs = TriggerInputs { counters: counters.clone(), power: power.subscribe(), gate: gate.subscribe() };
        let driver = Driver::new(config, inputs, false).unwrap();
        Self { time, counters, power, gate, driver }
    }

    fn step(&mut self, at: u64) -> Option<CaptureRequest> {
        match self.driver.step(self.time.set(at)) {
            Some(Action::Capture(request)) => Some(request),
            Some(Action::Look) => panic!("no look was provided"),
            None => None,
        }
    }

    /// 每 `every` 毫秒迭代一次，返回（毫秒数, 请求）。
    fn run_every(&mut self, every: u64, from: u64, to: u64) -> Vec<(u64, CaptureRequest)> {
        let mut found = Vec::new();
        for at in (from..=to).step_by(every as usize) {
            if let Some(request) = self.step(at) {
                self.driver.capture_finished(CaptureFeedback::Captured, self.time.at(at));
                found.push((at, request));
            }
        }
        found
    }

    fn run(&mut self, from: u64, to: u64) -> Vec<(u64, CaptureRequest)> {
        self.run_every(100, from, to)
    }

    fn activate(&mut self, pid: u32, at: u64) {
        let now = self.time.set(at);
        self.driver.app_activated(pid, now);
    }

    fn focus(&mut self, window: u32, pid: u32, at: u64) {
        let now = self.time.set(at);
        self.driver.focused_window_changed(Some(window), pid, now);
    }

    fn pause(&mut self, paused: bool, at: u64) {
        let now = self.time.set(at);
        self.driver.set_paused(paused, now);
    }

    fn mode(&self) -> TriggerMode {
        *self.driver.mode.borrow()
    }

    fn signals(&self) -> Vec<(TriggerKind, u64)> {
        TriggerKind::ALL.iter().filter_map(|kind| Some((*kind, *self.driver.signals.get(kind)?))).collect()
    }
}

fn rig() -> Rig {
    Rig::new(TriggerConfig::default())
}

fn at(found: &[(u64, CaptureRequest)]) -> Vec<(u64, TriggerKind)> {
    found.iter().map(|(at, request)| (*at, request.trigger.kind)).collect()
}

fn trigger(kind: TriggerKind, detail: &str) -> CaptureTrigger {
    CaptureTrigger { kind, detail: Some(detail.to_owned()) }
}

#[test]
fn typing_then_a_pause_is_one_capture() {
    let mut rig = rig();
    rig.counters.add_repeated(Input::Key, 2000, 5020, 120);
    let found = rig.run(0, 18_000);
    // 最后一次按键在 4880，5000 的节拍上可见。打字期间没有采集。
    assert_eq!(at(&found), [(800, Timer), (6500, TypingPause), (16_500, Timer)]);
    assert_eq!(rig.signals(), [(TypingPause, 1)]);
    assert_eq!(rig.counters.reads(), 181);
}

#[test]
fn a_click_carries_the_mouse_location_at_discovery() {
    let mut rig = rig();
    rig.run(0, 1000);
    rig.counters.move_mouse(700.0, 300.0);
    rig.counters.add(Input::RightClick, 3200);
    let found = rig.run(1100, 5000);
    assert_eq!(at(&found), [(3800, Click)]);
    assert_eq!(found[0].1.pointer_locations, [Point::new(700.0, 300.0)]);
}

#[test]
fn switches_are_settled_and_merged() {
    let mut rig = rig();
    rig.run_every(50, 0, 2000);
    rig.focus(1, 100, 2000);
    rig.activate(200, 3000);
    rig.focus(7, 200, 3100);
    let found = rig.run_every(50, 3100, 5000);
    assert_eq!(at(&found), [(3750, AppSwitch)]);
    assert_eq!(found[0].1.trigger.detail, None);

    rig.focus(8, 200, 6000);
    rig.counters.add(Input::LeftClick, 5900);
    let found = rig.run_every(50, 6000, 8000);
    assert_eq!(at(&found), [(6750, WindowFocus)]);
    assert_eq!(found[0].1.trigger, trigger(WindowFocus, "+click"));
    assert_eq!(rig.signals(), [(AppSwitch, 1), (WindowFocus, 1), (Click, 1)]);
}

#[test]
fn a_user_pause_reads_nothing_and_replays_nothing() {
    let mut rig = rig();
    rig.run(0, 2000);
    assert_eq!(rig.mode(), TriggerMode::Events);
    rig.pause(true, 2050);
    assert_eq!(rig.mode(), TriggerMode::Inactive);

    let reads = rig.counters.reads();
    rig.counters.add_repeated(Input::LeftClick, 3000, 15_000, 1000);
    rig.counters.add_repeated(Input::Key, 3000, 15_000, 100);
    rig.counters.add_repeated(Input::Scroll, 16_000, 18_000, 20);
    rig.activate(300, 5000);
    rig.focus(3, 300, 5000);
    assert!(rig.run(2100, 20_000).is_empty());
    assert_eq!(rig.counters.reads(), reads);

    rig.pause(false, 20_050);
    let resumed = rig.run(20_100, 32_000);
    assert_eq!(at(&resumed), [(20_800, Timer), (30_800, Timer)]);
    assert!(resumed.iter().all(|(_, request)| request.pointer_locations.is_empty()));
    assert!(rig.signals().is_empty());

    rig.counters.add(Input::LeftClick, 33_000);
    assert_eq!(at(&rig.run(32_100, 35_000)), [(33_300, Click)]);
}

#[test]
fn a_blocked_system_reads_nothing_and_replays_nothing() {
    let mut rig = rig();
    rig.run(0, 2000);
    rig.gate.send_replace(CaptureGate::Blocked);
    let reads = rig.counters.reads();
    rig.counters.add_repeated(Input::Key, 3000, 6000, 100);
    rig.counters.add(Input::LeftClick, 7000);
    assert!(rig.run(2100, 35_000).is_empty());
    assert_eq!((rig.mode(), rig.counters.reads()), (TriggerMode::Suspended, reads));

    // 解锁之后要等到可以采集的那一刻。
    rig.gate.send_replace(CaptureGate::OpenFrom(rig.time.at(40_100)));
    let found = rig.run(35_100, 45_000);
    assert_eq!(at(&found), [(40_900, Timer)]);
    assert_eq!(rig.mode(), TriggerMode::Events);
    assert!(rig.signals().is_empty());
}

/// 没有人再报告锁屏与睡眠：不能当作没有锁屏继续采。
#[test]
fn losing_the_system_state_stops_capture() {
    let mut rig = rig();
    rig.run(0, 2000);
    rig.gate = watch::Sender::new(CaptureGate::Blocked);
    assert!(rig.run(2100, 60_000).is_empty());
    assert_eq!(rig.mode(), TriggerMode::Suspended);
}

#[test]
fn saver_reads_no_counters_and_keeps_the_stretched_timer() {
    let mut rig = rig();
    rig.run(0, 2000);
    rig.power.send_replace(PowerProfile::Saver);
    let reads = rig.counters.reads();
    rig.counters.add_repeated(Input::LeftClick, 3000, 60_000, 500);
    rig.activate(300, 3000);
    let found = rig.run(2100, 65_000);
    assert_eq!((rig.mode(), rig.counters.reads()), (TriggerMode::TimerOnly, reads));
    assert_eq!(at(&found), [(30_800, Timer), (60_800, Timer)]);

    // 省电期间的点击不补发，新的照常。
    rig.power.send_replace(PowerProfile::Performance);
    rig.counters.add(Input::LeftClick, 67_200);
    let back = rig.run(65_100, 69_000);
    assert_eq!(at(&back), [(67_800, Click)]);
    assert_eq!(rig.signals(), [(Click, 1)]);
}

#[test]
fn leaving_the_paused_profile_starts_with_a_fresh_capture() {
    let mut rig = rig();
    rig.run(0, 2000);
    rig.power.send_replace(PowerProfile::Paused);
    rig.counters.add_repeated(Input::LeftClick, 3000, 60_000, 500);
    assert!(rig.run(2100, 90_000).is_empty());
    assert_eq!(rig.mode(), TriggerMode::Suspended);
    rig.power.send_replace(PowerProfile::Balanced);
    assert_eq!(at(&rig.run(90_100, 95_000)), [(90_900, Timer)]);
}

#[test]
fn signals_merge_while_a_capture_is_in_flight() {
    let mut rig = rig();
    rig.run(0, 2000);
    rig.counters.add(Input::LeftClick, 2900);
    assert_eq!(rig.step(3000), None);
    assert_eq!(rig.step(3300).unwrap().trigger, Click.into());

    // 采集迟迟不结束：期间换了应用、滚动过，定时兜底也过了。
    rig.activate(500, 4000);
    rig.counters.add_repeated(Input::Scroll, 4000, 4400, 20);
    for at in (4100..=20_000).step_by(100) {
        assert_eq!(rig.step(at), None);
    }
    rig.driver.capture_finished(CaptureFeedback::Captured, rig.time.at(20_050));
    let merged = rig.step(20_100).unwrap();
    assert_eq!(merged.trigger, trigger(AppSwitch, "+scrollStop"));
    assert_eq!(merged.pointer_locations.len(), 1);
}

#[test]
fn a_capture_that_never_returns_is_reported_once() {
    let mut rig = rig();
    rig.step(0);
    assert!(rig.step(800).is_some());
    for at in (1000..=120_000).step_by(1000) {
        assert_eq!(rig.step(at), None);
    }
    assert_eq!(rig.driver.stats().stalled_captures, 1);
}

#[test]
fn configurations_that_cannot_work_are_rejected() {
    let time = ManualTime::new();
    let counters = BeatCounters::new(&time);
    let check = |change: fn(&mut TriggerConfig)| {
        let mut config = TriggerConfig::default();
        change(&mut config);
        config.validate(&counters)
    };
    assert_eq!(check(|_| {}), Ok(()));
    assert_eq!(check(|config| config.poll_interval = ms(1)), Err(TriggerConfigError::PollInterval));
    // 计数每 500 ms 更新一次：静默的阈值必须比它长。
    for stop in [200, 500] {
        assert!(stop <= (counters.update_interval() * 1000.0) as u64);
    }
    assert_eq!(check(|config| config.detector.scroll_stop = ms(200)), Err(TriggerConfigError::QuietThreshold));
    assert_eq!(check(|config| config.detector.scroll_stop = ms(500)), Err(TriggerConfigError::QuietThreshold));
    assert_eq!(check(|config| config.detector.typing_pause = ms(500)), Err(TriggerConfigError::QuietThreshold));
    assert_eq!(check(|config| config.detector.typing_sustained = ms(1000)), Err(TriggerConfigError::SustainedInterval));
    for change in [
        (|config: &mut TriggerConfig| config.scheduler.min_interval = Duration::ZERO) as fn(&mut TriggerConfig),
        |config| config.scheduler.soft_min_interval = ms(100),
        |config| config.scheduler.switch_settle = ms(5000),
        |config| config.scheduler.max_per_minute = 0,
        |config| config.scheduler.fallback_interval = Duration::ZERO,
    ] {
        assert_eq!(check(change), Err(TriggerConfigError::Scheduler));
    }
    // 设置里能选的每一个截图间隔都可以用。
    for seconds in [1, 5, 10, 20, 30, 60] {
        assert_eq!(TriggerConfig::with_interval(Duration::from_secs(seconds)).validate(&counters), Ok(()));
    }
}

#[test]
fn a_new_configuration_applies_at_once_and_a_bad_one_changes_nothing() {
    let mut rig = rig();
    assert!(rig.driver.set_config(TriggerConfig::with_interval(Duration::ZERO)).is_err());
    rig.driver.set_config(TriggerConfig::with_interval(Duration::from_secs(5))).unwrap();
    assert_eq!(at(&rig.run(0, 11_000)), [(800, Timer), (5800, Timer), (10_800, Timer)]);
}

// MARK: 真实的循环，虚拟的时间

type Captures = Arc<Mutex<Vec<(u64, CaptureTrigger)>>>;

struct Live {
    start: Instant,
    counters: Arc<BeatCounters>,
    power: watch::Sender<PowerProfile>,
    gate: watch::Sender<CaptureGate>,
    captures: Captures,
    triggers: TriggerLoop,
}

fn handler(
    start: Instant,
    captures: &Captures,
    work: impl Fn(CaptureRequest) -> BoxFuture<'static, CaptureFeedback> + Send + Sync + 'static,
) -> CaptureHandler {
    let captures = captures.clone();
    Arc::new(move |request| {
        captures.lock().unwrap().push((start.elapsed().as_millis() as u64, request.trigger.clone()));
        work(request)
    })
}

fn live(work: impl Fn(CaptureRequest) -> BoxFuture<'static, CaptureFeedback> + Send + Sync + 'static) -> Live {
    live_with(work, None)
}

fn live_with(
    work: impl Fn(CaptureRequest) -> BoxFuture<'static, CaptureFeedback> + Send + Sync + 'static,
    look: Option<LookHandler>,
) -> Live {
    let start = Instant::now();
    let counters = Arc::new(BeatCounters::with_time(move || start.elapsed().as_millis() as u64));
    let power = watch::Sender::new(PowerProfile::Performance);
    let gate = watch::Sender::new(CaptureGate::OpenFrom(start));
    let captures = Captures::default();
    let inputs = TriggerInputs { counters: counters.clone(), power: power.subscribe(), gate: gate.subscribe() };
    let capture = handler(start, &captures, work);
    let triggers = TriggerLoop::spawn(TriggerConfig::default(), inputs, capture, look).unwrap();
    Live { start, counters, power, gate, captures, triggers }
}

fn succeed(_: CaptureRequest) -> BoxFuture<'static, CaptureFeedback> {
    Box::pin(std::future::ready(CaptureFeedback::Captured))
}

impl Live {
    async fn until(&self, millis: u64) {
        tokio::time::sleep_until(self.start + ms(millis)).await;
    }

    fn take(&self) -> Vec<(u64, TriggerKind)> {
        std::mem::take(&mut *self.captures.lock().unwrap()).into_iter().map(|(at, it)| (at, it.kind)).collect()
    }
}

#[tokio::test(start_paused = true)]
async fn the_loop_wakes_exactly_when_something_is_due() {
    let live = live(succeed);
    live.counters.add(Input::LeftClick, 12_300);
    live.until(23_000).await;
    // 12500 的节拍上可见，12550 读到（每次采集之后重新起算 200 ms），再等 300 ms。
    assert_eq!(live.take(), [(750, Timer), (10_750, Timer), (12_850, Click), (22_850, Timer)]);
    live.triggers.app_activated(7);
    live.until(24_000).await;
    assert_eq!(live.take(), [(23_750, AppSwitch)]);
    live.triggers.stop().await;
}

#[tokio::test(start_paused = true)]
async fn pausing_and_stopping_end_all_activity() {
    let live = live(succeed);
    live.until(1000).await;
    let mut mode = live.triggers.watch_mode();
    assert_eq!(*mode.borrow_and_update(), TriggerMode::Events);
    live.take();

    live.triggers.set_paused(true);
    assert_eq!(*mode.borrow_and_update(), TriggerMode::Inactive);
    let reads = live.counters.reads();
    live.until(100_000).await;
    assert_eq!((live.take(), live.counters.reads()), (vec![], reads));

    live.triggers.set_paused(false);
    live.until(101_000).await;
    assert_eq!(live.take(), [(100_750, Timer)]);
    let Live { captures, counters, triggers, .. } = live;
    triggers.stop().await;
    let reads = counters.reads();
    tokio::time::sleep(ms(60_000)).await;
    assert_eq!((captures.lock().unwrap().len(), counters.reads()), (0, reads));
    assert_eq!(*mode.borrow_and_update(), TriggerMode::Inactive);
}

#[tokio::test(start_paused = true)]
async fn changes_of_system_state_and_power_take_effect_without_polling() {
    let live = live(succeed);
    let mut mode = live.triggers.watch_mode();
    let mut seen = Vec::new();
    let mut follow = async |until: u64| {
        live.until(until).await;
        if mode.has_changed().unwrap() {
            seen.push(*mode.borrow_and_update());
        }
    };
    follow(1000).await;
    live.gate.send_replace(CaptureGate::Blocked);
    follow(1001).await;
    live.gate.send_replace(CaptureGate::OpenFrom(live.start + ms(5000)));
    follow(4999).await;
    follow(5001).await;
    live.power.send_replace(PowerProfile::Saver);
    follow(5002).await;
    live.power.send_replace(PowerProfile::Paused);
    follow(5003).await;
    live.power.send_replace(PowerProfile::Balanced);
    follow(5004).await;
    use TriggerMode::*;
    assert_eq!(seen, [Events, Suspended, Events, TimerOnly, Suspended, Events]);
    live.triggers.stop().await;
}

#[tokio::test(start_paused = true)]
async fn stopping_waits_for_the_capture_in_flight() {
    let finished = Arc::new(AtomicBool::new(false));
    let flag = finished.clone();
    let live = live(move |_| {
        let flag = flag.clone();
        Box::pin(async move {
            tokio::time::sleep(ms(3000)).await;
            flag.store(true, Ordering::SeqCst);
            CaptureFeedback::Captured
        })
    });
    live.until(1000).await;
    let Live { start, captures, triggers, .. } = live;
    triggers.stop().await;
    assert!(finished.load(Ordering::SeqCst));
    assert_eq!(start.elapsed(), ms(3750));
    assert_eq!(captures.lock().unwrap().len(), 1);
}

#[tokio::test(start_paused = true)]
async fn a_capture_that_never_ends_is_cancelled_when_stopping() {
    struct Dropped(Arc<AtomicBool>);
    impl Drop for Dropped {
        fn drop(&mut self) {
            self.0.store(true, Ordering::SeqCst);
        }
    }
    let cancelled = Arc::new(AtomicBool::new(false));
    let flag = cancelled.clone();
    let live = live(move |_| {
        let guard = Dropped(flag.clone());
        Box::pin(async move {
            let _guard = guard;
            std::future::pending().await
        })
    });
    live.until(100_000).await;
    assert_eq!(live.triggers.stats().stalled_captures, 1);
    assert_eq!(live.take().len(), 1);
    live.triggers.stop().await;
    assert!(cancelled.load(Ordering::SeqCst));
}

#[tokio::test(start_paused = true)]
async fn a_capture_that_panics_counts_as_a_failure() {
    let live = live(|_| Box::pin(async { panic!("synthetic") }));
    live.until(61_000).await;
    assert_eq!(live.take(), [(750, Timer), (60_750, Timer)]);
    assert_eq!(live.triggers.stats().scheduler.consecutive_failures, 2);
    live.triggers.stop().await;
}

#[tokio::test(start_paused = true)]
async fn dropping_the_handle_ends_the_loop() {
    let live = live(succeed);
    live.until(1000).await;
    let Live { triggers, counters, captures, .. } = live;
    drop(triggers);
    let reads = counters.reads();
    tokio::time::sleep(ms(60_000)).await;
    assert_eq!((captures.lock().unwrap().len(), counters.reads()), (1, reads));
}

#[tokio::test(start_paused = true)]
async fn the_loop_wakes_only_to_read_the_counters_or_when_something_is_due() {
    let live = live(succeed);
    let mut end = 0;
    let mut wakeups_in_an_hour = async |live: &Live| {
        let before = live.triggers.stats().wakeups;
        end += 3_600_000;
        live.until(end).await;
        live.triggers.stats().wakeups - before
    };
    // 每秒读 5 次计数；每次采集另有一次是因为它结束。
    let events = wakeups_in_an_hour(&live).await;
    assert!((18_000..=18_500).contains(&events), "{events}");
    // 每 30 秒采一次，前后各醒一次。
    live.power.send_replace(PowerProfile::Saver);
    let saver = wakeups_in_an_hour(&live).await;
    assert!(saver <= 245, "{saver}");
    live.gate.send_replace(CaptureGate::Blocked);
    assert_eq!(wakeups_in_an_hour(&live).await, 1);
    live.triggers.set_paused(true);
    assert_eq!(wakeups_in_an_hour(&live).await, 1);
    live.triggers.stop().await;
}

// MARK: 画面变化

#[tokio::test(start_paused = true)]
async fn a_changed_screen_is_captured_after_activity_but_not_while_typing() {
    let start = Instant::now();
    let looks = Arc::new(Mutex::new(Vec::new()));
    let seen = looks.clone();
    // 第二眼看出变化。
    let look: LookHandler = Arc::new(move || {
        let mut seen = seen.lock().unwrap();
        seen.push(start.elapsed().as_millis() as u64);
        Box::pin(std::future::ready(seen.len() == 2))
    });
    let live = live_with(succeed, Some(look));
    let taken = || std::mem::take(&mut *looks.lock().unwrap());

    live.until(20_100).await;
    assert!(taken().is_empty(), "nothing to look for before any activity");
    live.triggers.app_activated(7);
    live.take();
    live.until(45_000).await;
    // 采到切换之后的画面是在 20850；23850 看一眼没有变，29850 变了。之后回到定时兜底。
    assert_eq!(taken(), [23_850, 29_850]);
    assert_eq!(live.take(), [(20_850, AppSwitch), (29_850, VisualChange), (39_850, Timer)]);

    // 点击之后开始打字：画面随着打字在变，不看，等停顿。
    live.counters.add(Input::LeftClick, 45_000);
    live.counters.add_repeated(Input::Key, 47_000, 54_000, 100);
    live.until(56_000).await;
    assert!(taken().is_empty());
    live.triggers.stop().await;
}

/// 看一眼迟迟不返回时，既不再看第二眼，也不空转。
#[tokio::test(start_paused = true)]
async fn a_look_that_hangs_does_not_spin_the_loop() {
    let looks = Arc::new(Mutex::new(0));
    let count = looks.clone();
    let look: LookHandler = Arc::new(move || {
        *count.lock().unwrap() += 1;
        Box::pin(std::future::pending())
    });
    let live = live_with(succeed, Some(look));
    live.until(1000).await;
    live.triggers.app_activated(7);
    live.until(60_000).await;
    assert_eq!(*looks.lock().unwrap(), 1);
    assert!(live.counters.reads() < 60 * 5 + 20);
    live.triggers.stop().await;
}
