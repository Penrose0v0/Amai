//! 输入计数的采样序列、应用与窗口的切换 → 触发信号。

use std::time::Duration;

use tokio::time::Instant;

use crate::capture::TriggerKind;
use crate::geometry::Point;
use crate::platform::EventCounterSample;

/// 此刻值得采集一次。采不采、什么时候采由 [`super::scheduler::CaptureScheduler`] 决定。
#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct TriggerSignal {
    pub kind: TriggerKind,
    /// 发现的时刻。比事件发生得晚：计数的更新延迟，再加一个轮询周期。
    pub at: Instant,
    /// 点击与滚动：最近一次看到计数变化时鼠标的位置。
    pub location: Option<Point>,
    /// 不是真的停顿或停止，而是连续活动太久的兜底。
    pub is_sustained: bool,
}

impl TriggerSignal {
    pub fn new(kind: TriggerKind, at: Instant) -> Self {
        Self { kind, at, location: None, is_sustained: false }
    }
}

/// 静默多久算停下来。各个数值都有待用真实使用标定。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DetectorConfig {
    pub typing_pause: Duration,
    /// 一直在输入、没有停顿时，每隔这么久触发一次。
    pub typing_sustained: Duration,
    /// E1：200 ms 会被后续的滚动推翻，700 ms 没有。
    pub scroll_stop: Duration,
    pub scroll_sustained: Duration,
}

impl Default for DetectorConfig {
    fn default() -> Self {
        Self {
            typing_pause: Duration::from_millis(1500),
            typing_sustained: Duration::from_secs(10),
            scroll_stop: Duration::from_millis(700),
            scroll_sustained: Duration::from_secs(5),
        }
    }
}

/// 一轮连续的输入或滚动。
#[derive(Clone, Copy, Debug)]
struct Burst {
    last_change_at: Instant,
    /// 兜底计时的起点：这一轮开始的时刻，每次兜底之后前移。
    anchor_at: Instant,
    location: Option<Point>,
}

/// 把计数采样、应用激活与焦点窗口的变化归一成触发信号。纯逻辑，时间由调用方传入。
///
/// - **点击**：任一鼠标按键的计数变了。
/// - **输入停顿**、**滚动停止**：计数变过，随后静默够久。活动期间不触发；一直不停时按 `*_sustained` 兜底。
/// - **应用切换**：前台进程变了。激活通知与"焦点窗口换到另一个进程"是同一件事的两个来源，先到的触发，另一个不重复。
/// - **窗口切换**：同一个进程里焦点窗口变了。
///
/// 静默了多久从"看到计数变化的时刻"算起，不用系统给的"距上次输入多久"：macOS 上它在计数刚变化时就已经是约 500 ms。
///
/// 信号里没有次数：密码框里敲了几下，不应该能从触发里看出来。
#[derive(Debug, Default)]
pub(super) struct TriggerDetector {
    config: DetectorConfig,
    previous: Option<EventCounterSample>,
    typing: Option<Burst>,
    scrolling: Option<Burst>,
    active_pid: Option<u32>,
    /// 焦点窗口（没有可识别的窗口时为 `None`）与它的进程。
    focused: Option<(Option<u32>, u32)>,
}

impl TriggerDetector {
    pub fn new(config: DetectorConfig) -> Self {
        Self { config, ..Self::default() }
    }

    pub fn set_config(&mut self, config: DetectorConfig) {
        self.config = config;
    }

    /// 丢掉全部状态。停止观察（暂停、锁屏、省电）之后调用：下一次采样只建立新的基线，期间的输入与切换不会补发。
    pub fn reset(&mut self) {
        *self = Self::new(self.config);
    }

    /// 正在输入或滚动，还没有停下来。
    #[cfg(test)]
    fn is_busy(&self) -> bool {
        self.typing.is_some() || self.scrolling.is_some()
    }

    /// 喂入一次采样，返回得出的信号（通常为空）。第一次只建立基线。
    ///
    /// 采样间隔不需要均匀：计数是累计的，轮询被推迟时不会丢输入，只是发现得更晚。
    pub fn ingest(&mut self, sample: EventCounterSample, now: Instant) -> Vec<TriggerSignal> {
        let Some(previous) = self.previous.replace(sample) else { return Vec::new() };
        let mut signals = Vec::new();

        // 只看变了没有：计数会回绕，也会在会话切换时重置，差值不可靠。
        if sample.left_mouse_down != previous.left_mouse_down
            || sample.right_mouse_down != previous.right_mouse_down
            || sample.other_mouse_down != previous.other_mouse_down
        {
            signals
                .push(TriggerSignal { location: sample.mouse_location, ..TriggerSignal::new(TriggerKind::Click, now) });
        }
        if sample.key_down != previous.key_down {
            note(&mut self.typing, now, None);
        }
        if sample.scroll_wheel != previous.scroll_wheel {
            // 停止要等静默之后才判定得出，那时鼠标可能已经移走：记下滚动时的位置。
            note(&mut self.scrolling, now, sample.mouse_location);
        }

        let DetectorConfig { typing_pause, typing_sustained, scroll_stop, scroll_sustained } = self.config;
        signals.extend(settle(&mut self.scrolling, TriggerKind::ScrollStop, scroll_stop, scroll_sustained, now));
        signals.extend(settle(&mut self.typing, TriggerKind::TypingPause, typing_pause, typing_sustained, now));
        signals
    }

    /// 前台应用的通知。同一个进程可能重复通知（Windows 上换前台窗口也会通知），只有进程变了才算。
    pub fn app_activated(&mut self, pid: u32, now: Instant) -> Option<TriggerSignal> {
        let previous = self.active_pid.replace(pid);
        (previous != Some(pid)).then(|| TriggerSignal::new(TriggerKind::AppSwitch, now))
    }

    /// 焦点窗口变了。重置之后的第一次只建立基线。
    pub fn focused_window_changed(&mut self, window_id: Option<u32>, pid: u32, now: Instant) -> Option<TriggerSignal> {
        let current = (window_id, pid);
        let Some(previous) = self.focused.replace(current) else {
            self.active_pid.get_or_insert(pid);
            return None;
        };
        if previous == current {
            return None;
        }
        if previous.1 != pid {
            // 激活通知报过就不再报；没报过的（不激活应用的浮动面板拿到焦点）由这里报。
            return self.app_activated(pid, now);
        }
        Some(TriggerSignal::new(TriggerKind::WindowFocus, now))
    }
}

fn note(slot: &mut Option<Burst>, now: Instant, location: Option<Point>) {
    let anchor_at = slot.map_or(now, |burst| burst.anchor_at);
    *slot = Some(Burst { last_change_at: now, anchor_at, location });
}

fn settle(
    slot: &mut Option<Burst>,
    kind: TriggerKind,
    quiet: Duration,
    sustained: Duration,
    now: Instant,
) -> Option<TriggerSignal> {
    let burst = slot.as_mut()?;
    let signal = TriggerSignal { location: burst.location, ..TriggerSignal::new(kind, now) };
    if now >= burst.last_change_at + quiet {
        *slot = None;
        return Some(signal);
    }
    if now >= burst.anchor_at + sustained {
        burst.anchor_at = now;
        return Some(TriggerSignal { is_sustained: true, ..signal });
    }
    None
}

#[cfg(test)]
mod tests {
    use TriggerKind::*;

    use super::super::fixtures::{BeatCounters, Input, ManualTime};
    use super::*;

    /// 按固定周期轮询，返回（发现的毫秒数, 信号）。
    fn poll(
        detector: &mut TriggerDetector,
        counters: &BeatCounters,
        time: &ManualTime,
        until: u64,
        every: u64,
    ) -> Vec<(u64, TriggerSignal)> {
        let mut found = Vec::new();
        for at in (0..=until).step_by(every as usize) {
            let now = time.set(at);
            found.extend(detector.ingest(counters.read(), now).into_iter().map(|signal| (at, signal)));
        }
        found
    }

    /// 在时间轴上发生这些输入，每 200 ms 读一次计数。
    fn detect(config: DetectorConfig, until: u64, inputs: &[(Input, u64, u64, u64)]) -> Vec<(u64, TriggerSignal)> {
        let time = ManualTime::new();
        let counters = BeatCounters::new(&time);
        for &(input, from, to, every) in inputs {
            counters.add_repeated(input, from, to, every);
        }
        poll(&mut TriggerDetector::new(config), &counters, &time, until, 200)
    }

    fn times(found: &[(u64, TriggerSignal)]) -> Vec<u64> {
        found.iter().map(|(at, _)| *at).collect()
    }

    fn kinds(signals: &[TriggerSignal]) -> Vec<TriggerKind> {
        signals.iter().map(|signal| signal.kind).collect()
    }

    #[test]
    fn the_first_sample_is_only_a_baseline() {
        let time = ManualTime::new();
        let mut detector = TriggerDetector::default();
        let first = EventCounterSample { key_down: 900, left_mouse_down: 40, scroll_wheel: 7000, ..Default::default() };
        assert!(detector.ingest(first, time.at(0)).is_empty());
        assert!(detector.ingest(first, time.at(60_000)).is_empty());
        assert!(!detector.is_busy());
    }

    #[test]
    fn any_mouse_button_is_one_click_with_the_mouse_location() {
        let presses: [fn(&mut EventCounterSample); 3] = [
            |sample| sample.left_mouse_down += 3,
            |sample| sample.right_mouse_down += 1,
            |sample| sample.other_mouse_down += 1,
        ];
        for press in presses {
            let time = ManualTime::new();
            let mut detector = TriggerDetector::default();
            let mut sample = EventCounterSample { mouse_location: Some(Point::new(1.0, 1.0)), ..Default::default() };
            detector.ingest(sample, time.at(0));
            press(&mut sample);
            sample.mouse_location = Some(Point::new(640.0, 360.0));
            // 两次读数之间点了几下看不出来，也不会说出来。
            let click = TriggerSignal { location: sample.mouse_location, ..TriggerSignal::new(Click, time.at(200)) };
            assert_eq!(detector.ingest(sample, time.at(200)), [click]);
            assert!(detector.ingest(sample, time.at(400)).is_empty());
        }
    }

    #[test]
    fn a_counter_that_wraps_or_resets_is_just_a_change() {
        let time = ManualTime::new();
        let mut detector = TriggerDetector::default();
        let before = EventCounterSample { key_down: u32::MAX, left_mouse_down: u32::MAX, ..Default::default() };
        let after = EventCounterSample { key_down: 2, ..Default::default() };
        detector.ingest(before, time.at(0));
        assert_eq!(kinds(&detector.ingest(after, time.at(200))), [Click]);
        assert_eq!(kinds(&detector.ingest(after, time.at(1700))), [TypingPause]);
    }

    #[test]
    fn a_typing_pause_is_reported_once_after_the_last_change() {
        let time = ManualTime::new();
        let mut detector = TriggerDetector::default();
        let mut sample = EventCounterSample { mouse_location: Some(Point::default()), ..Default::default() };
        detector.ingest(sample, time.at(0));
        for at in (200..=1000).step_by(200) {
            sample.key_down += 2;
            assert!(detector.ingest(sample, time.at(at)).is_empty());
        }
        assert!(detector.ingest(sample, time.at(2499)).is_empty());
        assert!(detector.is_busy());
        // 打字与鼠标在哪里无关，不带位置。
        assert_eq!(detector.ingest(sample, time.at(2500)), [TriggerSignal::new(TypingPause, time.at(2500))]);
        assert!(!detector.is_busy());
        assert!(detector.ingest(sample, time.at(4800)).is_empty());
    }

    #[test]
    fn typing_seen_through_the_counter_beat_ends_in_one_pause() {
        // 最后一次按键在 3050：3500 的节拍上可见，3600 读到，静默 1500 ms 之后的第一次轮询是 5200。
        let found = detect(DetectorConfig::default(), 8000, &[(Input::Key, 50, 3050, 100)]);
        assert_eq!(times(&found), [5200]);
        assert_eq!((found[0].1.kind, found[0].1.is_sustained), (TypingPause, false));
    }

    #[test]
    fn only_gaps_longer_than_the_threshold_split_a_burst() {
        let typing = [(Input::Key, 100, 1000, 100), (Input::Key, 1900, 2500, 100), (Input::Key, 5500, 6000, 100)];
        let found = detect(DetectorConfig::default(), 10_000, &typing);
        assert_eq!(times(&found), [4200, 7600]);
    }

    #[test]
    fn typing_without_a_pause_is_reported_at_the_sustained_interval() {
        let typing = [(Input::Key, 100, 25_000, 150)];
        let found = detect(DetectorConfig::default(), 30_000, &typing);
        assert_eq!(times(&found), [10_600, 20_600, 26_600]);
        assert_eq!(found.iter().map(|(_, signal)| signal.is_sustained).collect::<Vec<_>>(), [true, true, false]);

        let shorter = DetectorConfig { typing_sustained: Duration::from_secs(4), ..Default::default() };
        assert_eq!(times(&detect(shorter, 9000, &typing)), [4600, 8600]);
    }

    #[test]
    fn a_long_gap_between_samples_delays_a_pause_but_does_not_lose_or_repeat_it() {
        let time = ManualTime::new();
        let mut detector = TriggerDetector::default();
        let mut sample = EventCounterSample::default();
        detector.ingest(sample, time.at(0));
        sample.key_down += 5;
        assert!(detector.ingest(sample, time.at(200)).is_empty());
        // 进程被挂起，或机器睡了几个小时而没有收到睡眠通知。
        let late = 4 * 3_600_000;
        assert_eq!(detector.ingest(sample, time.at(late)), [TriggerSignal::new(TypingPause, time.at(late))]);
        assert!(detector.ingest(sample, time.at(late + 200)).is_empty());
    }

    #[test]
    fn a_scroll_stop_carries_the_location_of_the_last_scroll() {
        let time = ManualTime::new();
        let mut detector = TriggerDetector::default();
        let mut sample = EventCounterSample::default();
        detector.ingest(sample, time.at(0));
        for (at, x) in [(200, 300.0), (600, 310.0)] {
            sample.scroll_wheel += 12;
            sample.mouse_location = Some(Point::new(x, 420.0));
            assert!(detector.ingest(sample, time.at(at)).is_empty());
        }
        sample.mouse_location = Some(Point::new(900.0, 50.0));
        assert!(detector.ingest(sample, time.at(1299)).is_empty());
        let stop =
            TriggerSignal { location: Some(Point::new(310.0, 420.0)), ..TriggerSignal::new(ScrollStop, time.at(1300)) };
        assert_eq!(detector.ingest(sample, time.at(1300)), [stop]);
        assert!(detector.ingest(sample, time.at(3000)).is_empty());
    }

    #[test]
    fn scrolling_seen_through_the_counter_beat_ends_in_one_stop() {
        let once = detect(DetectorConfig::default(), 6000, &[(Input::Scroll, 20, 2420, 16)]);
        assert_eq!(times(&once), [3400]);

        let long = detect(DetectorConfig::default(), 15_000, &[(Input::Scroll, 20, 12_000, 50)]);
        assert_eq!(times(&long), [5600, 10_600, 12_800]);
        assert!(long.iter().all(|(_, signal)| signal.kind == ScrollStop && signal.location.is_some()));
        assert_eq!(long.iter().map(|(_, signal)| signal.is_sustained).collect::<Vec<_>>(), [true, true, false]);
    }

    /// 阈值必须大于计数的更新间隔，见 [`super::super::TriggerConfig::validate`]。
    #[test]
    fn a_threshold_below_the_counter_beat_would_split_one_scroll_into_many() {
        let time = ManualTime::new();
        let counters = BeatCounters::new(&time);
        counters.add_repeated(Input::Scroll, 20, 2420, 16);
        let config = DetectorConfig { scroll_stop: Duration::from_millis(200), ..Default::default() };
        assert!(poll(&mut TriggerDetector::new(config), &counters, &time, 6000, 100).len() > 1);
    }

    #[test]
    fn typing_scrolling_and_clicking_are_tracked_independently() {
        let inputs = [(Input::Key, 100, 900, 100), (Input::Scroll, 1100, 1400, 20), (Input::LeftClick, 2700, 2700, 1)];
        let found = detect(DetectorConfig::default(), 5000, &inputs);
        let found: Vec<_> = found.iter().map(|(at, signal)| (*at, signal.kind)).collect();
        assert_eq!(found, [(2400, ScrollStop), (2600, TypingPause), (3000, Click)]);
    }

    #[test]
    fn a_different_process_is_an_app_switch() {
        let time = ManualTime::new();
        let mut detector = TriggerDetector::default();
        assert_eq!(detector.app_activated(100, time.at(10)), Some(TriggerSignal::new(AppSwitch, time.at(10))));
        assert_eq!(detector.app_activated(100, time.at(20)), None);
        assert!(detector.app_activated(200, time.at(30)).is_some());
        assert!(detector.app_activated(100, time.at(40)).is_some());
    }

    #[test]
    fn another_window_of_the_same_process_is_a_window_switch() {
        let now = ManualTime::new().at(0);
        let mut detector = TriggerDetector::default();
        let mut change = |window| detector.focused_window_changed(window, 100, now).map(|signal| signal.kind);
        assert_eq!(change(Some(1)), None, "the first one is the baseline");
        assert_eq!(change(Some(2)), Some(WindowFocus));
        assert_eq!(change(Some(2)), None);
        // 没有可识别的焦点窗口也是一种状态。
        assert_eq!(change(None), Some(WindowFocus));
        assert_eq!(change(Some(1)), Some(WindowFocus));
    }

    #[test]
    fn a_change_across_processes_is_one_app_switch_whichever_source_is_first() {
        let now = ManualTime::new().at(0);
        let kind = |signal: Option<TriggerSignal>| signal.map(|signal| signal.kind);
        let started = || {
            let mut detector = TriggerDetector::default();
            detector.focused_window_changed(Some(1), 100, now);
            detector
        };

        let mut activation_first = started();
        assert_eq!(kind(activation_first.app_activated(200, now)), Some(AppSwitch));
        assert_eq!(kind(activation_first.focused_window_changed(Some(9), 200, now)), None);
        assert_eq!(kind(activation_first.focused_window_changed(Some(10), 200, now)), Some(WindowFocus));

        let mut window_first = started();
        assert_eq!(kind(window_first.focused_window_changed(Some(9), 200, now)), Some(AppSwitch));
        assert_eq!(kind(window_first.app_activated(200, now)), None);

        // 不激活应用的浮动面板拿到焦点，再还回去：没有激活通知。
        let mut panel = started();
        assert_eq!(kind(panel.focused_window_changed(Some(50), 300, now)), Some(AppSwitch));
        assert_eq!(kind(panel.focused_window_changed(Some(1), 100, now)), Some(AppSwitch));
    }

    #[test]
    fn nothing_from_before_or_during_a_reset_is_replayed() {
        let time = ManualTime::new();
        let mut detector = TriggerDetector::default();
        let mut sample = EventCounterSample::default();
        detector.ingest(sample, time.at(0));
        detector.focused_window_changed(Some(1), 100, time.at(0));
        sample.key_down += 3;
        sample.scroll_wheel += 3;
        detector.ingest(sample, time.at(200));
        assert!(detector.is_busy());

        detector.reset();
        sample.key_down += 40;
        sample.left_mouse_down += 6;
        assert!(detector.ingest(sample, time.at(60_000)).is_empty());
        assert!(detector.ingest(sample, time.at(62_000)).is_empty());
        assert_eq!(detector.focused_window_changed(Some(7), 100, time.at(62_000)), None);
        sample.left_mouse_down += 1;
        assert_eq!(kinds(&detector.ingest(sample, time.at(62_200))), [Click]);
    }
}
