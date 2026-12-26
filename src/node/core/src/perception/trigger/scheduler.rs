//! 触发信号 → 采集请求。

use std::cmp::Reverse;
use std::collections::{HashMap, VecDeque};
use std::time::Duration;

use tokio::time::Instant;

use super::detector::TriggerSignal;
use crate::capture::{CaptureTrigger, TriggerKind};
use crate::geometry::Point;
use crate::perception::power::PowerProfile;

/// "现在采集一次"。
#[derive(Clone, Debug, PartialEq)]
pub struct CaptureRequest {
    /// `kind` 是并入这次采集的原因里优先级最高的，其余的列在 `detail` 里（`appSwitch`、`"+click +typingPause"`）。
    /// 主因是连续输入或滚动的兜底时，`detail` 以 `sustained` 开头。
    pub trigger: CaptureTrigger,
    /// 并入的点击与滚动发现时鼠标的位置，从旧到新。落在哪个窗口上由窗口清单判断。
    pub pointer_locations: Vec<Point>,
}

/// 一次采集的结果里调度需要知道的部分。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CaptureFeedback {
    /// 截到了，画面与上一张相同也算。
    Captured,
    /// 按规则没有采：密码框、被排除的应用、读不到窗口清单、期间被暂停。下一次照常。
    Skipped,
    /// 截图本身失败：没有权限、没有显示器、系统出错。
    Failed,
}

/// 各个数值都有待用真实使用标定。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SchedulerConfig {
    /// 两次采集之间至少隔这么久。
    pub min_interval: Duration,
    /// 只有输入停顿、滚动停止之类的原因时，距上一次采集至少这么久：用户还在同一个界面里连续操作。
    pub soft_min_interval: Duration,
    /// 换应用、换窗口之后等切换动画结束。
    pub switch_settle: Duration,
    /// 点击之后等界面响应。发现点击本来就要 0–700 ms，这段等待补上发现得早的那些。
    pub click_settle: Duration,
    /// 稳定等待的总上限：一直在切换（按住 ⌘Tab）时不无限推后。
    pub max_settle_wait: Duration,
    /// 任意一分钟内由操作触发的采集数上限。
    pub max_per_minute: usize,
    /// 定时兜底的间隔：用户配置的截图间隔。
    pub fallback_interval: Duration,
}

impl Default for SchedulerConfig {
    fn default() -> Self {
        Self {
            min_interval: Duration::from_millis(200),
            soft_min_interval: Duration::from_millis(1500),
            switch_settle: Duration::from_millis(750),
            click_settle: Duration::from_millis(300),
            max_settle_wait: Duration::from_secs(2),
            max_per_minute: 30,
            fallback_interval: Duration::from_secs(10),
        }
    }
}

impl SchedulerConfig {
    pub(super) fn is_consistent(&self) -> bool {
        self.min_interval > Duration::ZERO
            && self.soft_min_interval >= self.min_interval
            && self.switch_settle.max(self.click_settle) <= self.max_settle_wait
            && self.max_per_minute >= 1
            // 比最小间隔还密就不再是兜底。
            && self.fallback_interval >= self.min_interval
    }

    fn settle(&self, kind: TriggerKind) -> Duration {
        match kind {
            TriggerKind::AppSwitch | TriggerKind::WindowFocus => self.switch_settle,
            TriggerKind::Click => self.click_settle,
            TriggerKind::Timer
            | TriggerKind::TypingPause
            | TriggerKind::ScrollStop
            | TriggerKind::Clipboard
            | TriggerKind::VisualChange
            | TriggerKind::Manual => Duration::ZERO,
        }
    }
}

/// 合并时留哪个原因作主因：数值大的优先。
fn priority(kind: TriggerKind) -> u8 {
    match kind {
        TriggerKind::Manual => 8,
        TriggerKind::AppSwitch => 7,
        TriggerKind::WindowFocus => 6,
        TriggerKind::Click => 5,
        TriggerKind::Clipboard => 4,
        TriggerKind::ScrollStop => 3,
        TriggerKind::TypingPause => 2,
        TriggerKind::VisualChange => 1,
        TriggerKind::Timer => 0,
    }
}

/// 单独出现时不值得紧跟着上一次采集再采的原因。
fn is_soft(kind: TriggerKind) -> bool {
    match kind {
        TriggerKind::TypingPause | TriggerKind::ScrollStop | TriggerKind::Clipboard | TriggerKind::VisualChange => true,
        TriggerKind::Manual
        | TriggerKind::AppSwitch
        | TriggerKind::WindowFocus
        | TriggerKind::Click
        | TriggerKind::Timer => false,
    }
}

/// 只有计数。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SchedulerStats {
    pub received: u64,
    /// 并入已有的等待窗口、没有单独引起一次采集的信号。
    pub merged: u64,
    /// 暂停、省电或失败退避期间丢弃的信号。
    pub dropped: u64,
    /// 因为每分钟的上限而推迟的等待窗口。
    pub rate_limited: u64,
    /// 发出的请求，按主因分。
    pub requests: HashMap<TriggerKind, u64>,
    /// 连续失败的次数，成功一次归零。
    pub consecutive_failures: u32,
}

#[derive(Debug)]
struct Reason {
    kind: TriggerKind,
    is_sustained: bool,
}

/// 等待窗口：里面的信号并成一次采集。
#[derive(Debug)]
struct Pending {
    first_at: Instant,
    /// 稳定等待到期的时刻。
    ready_at: Instant,
    reasons: Vec<Reason>,
    pointer_locations: VecDeque<Point>,
    is_counted_as_rate_limited: bool,
}

/// 把触发信号变成采集请求。纯逻辑，时间由调用方传入。
///
/// 任意时刻最多只有一个等待窗口，到达的信号全部并进去，所以不会堆积。窗口在以下几条都满足时到期：
///
/// 1. 稳定等待：换应用或窗口、点击之后等界面稳定。窗口里再来切换就重新计时，但从第一个信号算起不超过 `max_settle_wait`。
/// 2. 距上一次采集不少于 `min_interval`；只有"软"的原因时不少于 `soft_min_interval`。来得太早的是推迟而不是丢弃：
///    停顿之后的画面正是要采的。
/// 3. 最近一分钟的采集数没有达到 `max_per_minute`。
///
/// 定时兜底保证的是下限：距上一次采集满一个间隔就采，不受第 2、3 条约束（但计入每分钟的次数）。到点时有窗口在排队，
/// 就带着它的原因一起采。它不打断稳定等待：切换动画中途的画面没有用。
///
/// 截图失败之后停一段时间，到时直接再试一次，一直失败就越停越久：没有权限、没有显示器时照常重试只会空转。
#[derive(Debug)]
pub(super) struct CaptureScheduler {
    config: SchedulerConfig,
    is_active: bool,
    activated_at: Instant,
    pending: Option<Pending>,
    /// 激活之后还没有发出过请求时为 `None`。
    last_request_at: Option<Instant>,
    /// 最近 `max_per_minute` 次请求的时刻。暂停不清空：上限约束的是真实的采集频率。
    recent: VecDeque<Instant>,
    /// 失败之后等到这一刻。
    held_until: Option<Instant>,
    stats: SchedulerStats,
}

const RATE_WINDOW: Duration = Duration::from_secs(60);
const MAX_POINTER_LOCATIONS: usize = 8;
const FAILURE_BACKOFF: [Duration; 4] =
    [Duration::from_secs(60), Duration::from_secs(120), Duration::from_secs(300), Duration::from_secs(600)];

impl CaptureScheduler {
    pub fn new(config: SchedulerConfig, now: Instant) -> Self {
        Self {
            config,
            is_active: false,
            activated_at: now,
            pending: None,
            last_request_at: None,
            recent: VecDeque::new(),
            held_until: None,
            stats: SchedulerStats::default(),
        }
    }

    pub fn set_config(&mut self, config: SchedulerConfig) {
        self.config = config;
    }

    pub fn stats(&self) -> &SchedulerStats {
        &self.stats
    }

    pub fn has_pending(&self) -> bool {
        self.pending.is_some()
    }

    /// 开始或恢复。之前的等待、间隔与失败退避全部作废，画面稳定之后先采一次，让此刻的状态尽快有一条记录。
    pub fn activate(&mut self, now: Instant) {
        self.is_active = true;
        self.activated_at = now;
        self.pending = None;
        self.last_request_at = None;
        self.held_until = None;
    }

    /// 暂停或停止：丢掉等待窗口，之后的信号也丢弃。
    pub fn deactivate(&mut self) {
        self.is_active = false;
        self.pending = None;
    }

    pub fn submit(&mut self, signal: TriggerSignal, profile: PowerProfile) {
        self.stats.received += 1;
        if !self.is_active || self.held_until.is_some() || !profile.allows_event_triggers() {
            self.stats.dropped += 1;
            return;
        }
        let ready_at = signal.at + self.config.settle(signal.kind);
        let window = match &mut self.pending {
            Some(window) => {
                self.stats.merged += 1;
                window.ready_at = window.ready_at.max(ready_at.min(window.first_at + self.config.max_settle_wait));
                window
            }
            None => self.pending.insert(Pending {
                first_at: signal.at,
                ready_at,
                reasons: Vec::new(),
                pointer_locations: VecDeque::new(),
                is_counted_as_rate_limited: false,
            }),
        };
        match window.reasons.iter_mut().find(|reason| reason.kind == signal.kind) {
            // 以最近一个信号为准：兜底之后来了真正的停顿，就不再标 sustained。
            Some(reason) => reason.is_sustained = signal.is_sustained,
            None => window.reasons.push(Reason { kind: signal.kind, is_sustained: signal.is_sustained }),
        }
        if let Some(location) = signal.location {
            if window.pointer_locations.len() == MAX_POINTER_LOCATIONS {
                window.pointer_locations.pop_front();
            }
            window.pointer_locations.push_back(location);
        }
    }

    /// 此刻该不该采。返回请求时就当作已经采了：间隔与次数从这一刻算起。
    pub fn poll(&mut self, now: Instant, profile: PowerProfile) -> Option<CaptureRequest> {
        if !self.is_active {
            return None;
        }
        if !profile.captures_screen() {
            // 不留着信号等以后补发；离开这一档时按刚恢复处理。
            self.activate(now);
            return None;
        }
        if !profile.allows_event_triggers() {
            self.pending = None;
        }
        self.count_rate_limit(now);
        (now >= self.next_deadline(profile)?).then(|| self.emit(now))
    }

    /// [`Self::poll`] 从哪一刻起会给出请求；没有新的信号就不会更早。
    pub fn next_deadline(&self, profile: PowerProfile) -> Option<Instant> {
        if !self.is_active {
            return None;
        }
        let interval = profile.interval(self.config.fallback_interval)?;
        if self.held_until.is_some() {
            return self.held_until;
        }
        let fallback =
            self.last_request_at.map_or(self.activated_at + self.config.switch_settle, |last| last + interval);
        let Some(window) = self.pending.as_ref().filter(|_| profile.allows_event_triggers()) else {
            return Some(fallback);
        };
        let unthrottled = self.due_before_rate_limit(window);
        let due = self.rate_release().map_or(unthrottled, |release| release.max(unthrottled));
        Some(due.min(fallback.max(window.ready_at)))
    }

    pub fn capture_finished(&mut self, feedback: CaptureFeedback, now: Instant) {
        match feedback {
            CaptureFeedback::Captured => self.stats.consecutive_failures = 0,
            CaptureFeedback::Skipped => {}
            CaptureFeedback::Failed => {
                let index = (self.stats.consecutive_failures as usize).min(FAILURE_BACKOFF.len() - 1);
                self.stats.consecutive_failures += 1;
                self.held_until = Some(now + FAILURE_BACKOFF[index]);
                self.pending = None;
            }
        }
    }

    fn due_before_rate_limit(&self, window: &Pending) -> Instant {
        let Some(last) = self.last_request_at else { return window.ready_at };
        let is_soft = window.reasons.iter().all(|reason| is_soft(reason.kind));
        let interval = if is_soft { self.config.soft_min_interval } else { self.config.min_interval };
        window.ready_at.max(last + interval)
    }

    /// 达到每分钟的上限时，最早的一次滑出一分钟的时刻。
    fn rate_release(&self) -> Option<Instant> {
        let oldest = self.recent.len().checked_sub(self.config.max_per_minute)?;
        Some(self.recent[oldest] + RATE_WINDOW)
    }

    fn count_rate_limit(&mut self, now: Instant) {
        let is_waiting_for_release = self.pending.as_ref().is_some_and(|window| {
            !window.is_counted_as_rate_limited
                && now >= self.due_before_rate_limit(window)
                && self.rate_release().is_some_and(|release| release > now)
        });
        if is_waiting_for_release && let Some(window) = &mut self.pending {
            window.is_counted_as_rate_limited = true;
            self.stats.rate_limited += 1;
        }
    }

    fn emit(&mut self, now: Instant) -> CaptureRequest {
        let (reasons, locations) =
            self.pending.take().map(|window| (window.reasons, window.pointer_locations)).unwrap_or_default();
        let trigger = merge(reasons);
        self.held_until = None;
        self.last_request_at = Some(now);
        self.recent.push_back(now);
        while self.recent.len() > self.config.max_per_minute {
            self.recent.pop_front();
        }
        *self.stats.requests.entry(trigger.kind).or_default() += 1;
        CaptureRequest { trigger, pointer_locations: locations.into() }
    }
}

/// 没有原因就是定时采集。
fn merge(mut reasons: Vec<Reason>) -> CaptureTrigger {
    reasons.sort_by_key(|reason| Reverse(priority(reason.kind)));
    let [primary, rest @ ..] = reasons.as_slice() else { return TriggerKind::Timer.into() };
    let own = primary.is_sustained.then(|| "sustained".to_owned());
    let others = rest.iter().map(|reason| format!("+{}", reason.kind.as_str()));
    let parts: Vec<String> = own.into_iter().chain(others).collect();
    CaptureTrigger { kind: primary.kind, detail: (!parts.is_empty()).then(|| parts.join(" ")) }
}

#[cfg(test)]
mod tests {
    use TriggerKind::*;

    use super::super::fixtures::{ManualTime, ms};
    use super::*;

    const FULL: PowerProfile = PowerProfile::Performance;

    /// 激活之后在 750 ms 采过第一次的调度器。
    struct Rig {
        time: ManualTime,
        scheduler: CaptureScheduler,
    }

    fn started(config: SchedulerConfig) -> Rig {
        let time = ManualTime::new();
        let mut scheduler = CaptureScheduler::new(config, time.at(0));
        scheduler.activate(time.at(0));
        let first = scheduler.poll(time.at(750), FULL).unwrap();
        assert_eq!(first.trigger, Timer.into());
        Rig { time, scheduler }
    }

    impl Rig {
        fn signal(&self, kind: TriggerKind, at: u64) -> TriggerSignal {
            let location = matches!(kind, Click | ScrollStop).then(|| Point::new(at as f64, 0.0));
            TriggerSignal { location, ..TriggerSignal::new(kind, self.time.at(at)) }
        }

        fn submit(&mut self, kind: TriggerKind, at: u64) {
            self.scheduler.submit(self.signal(kind, at), FULL);
        }

        fn submit_sustained(&mut self, kind: TriggerKind, at: u64) {
            self.scheduler.submit(TriggerSignal { is_sustained: true, ..self.signal(kind, at) }, FULL);
        }

        fn poll(&mut self, at: u64) -> Option<CaptureRequest> {
            self.scheduler.poll(self.time.at(at), FULL)
        }

        fn deadline(&self, profile: PowerProfile) -> Option<u64> {
            let deadline = self.scheduler.next_deadline(profile)?;
            Some((deadline - self.time.at(0)).as_millis() as u64)
        }

        /// 每 50 ms 轮询一次，返回（毫秒数, 请求）。
        fn drain(&mut self, from: u64, to: u64, profile: PowerProfile) -> Vec<(u64, CaptureRequest)> {
            self.drain_with(from, to, profile, |_, _| {})
        }

        /// 同上；每次轮询之前先发生这一刻的信号。
        fn drain_with(
            &mut self,
            from: u64,
            to: u64,
            profile: PowerProfile,
            mut happen: impl FnMut(&mut Self, u64),
        ) -> Vec<(u64, CaptureRequest)> {
            let mut found = Vec::new();
            for at in (from..=to).step_by(50) {
                happen(self, at);
                found.extend(self.scheduler.poll(self.time.at(at), profile).map(|request| (at, request)));
            }
            found
        }
    }

    fn times(found: &[(u64, CaptureRequest)]) -> Vec<u64> {
        found.iter().map(|(at, _)| *at).collect()
    }

    fn kinds(found: &[(u64, CaptureRequest)]) -> Vec<TriggerKind> {
        found.iter().map(|(_, request)| request.trigger.kind).collect()
    }

    fn trigger(kind: TriggerKind, detail: &str) -> CaptureTrigger {
        CaptureTrigger { kind, detail: Some(detail.to_owned()) }
    }

    // MARK: 启停与定时兜底

    #[test]
    fn nothing_happens_before_activation() {
        let time = ManualTime::new();
        let mut scheduler = CaptureScheduler::new(SchedulerConfig::default(), time.at(0));
        scheduler.submit(TriggerSignal::new(Click, time.at(100)), FULL);
        assert_eq!(scheduler.poll(time.at(60_000), FULL), None);
        assert_eq!(scheduler.next_deadline(FULL), None);
        assert_eq!((scheduler.has_pending(), scheduler.stats().dropped), (false, 1));
    }

    #[test]
    fn the_first_capture_waits_until_the_screen_has_settled() {
        let time = ManualTime::new();
        let mut scheduler = CaptureScheduler::new(SchedulerConfig::default(), time.at(0));
        scheduler.activate(time.at(5000));
        assert_eq!(scheduler.poll(time.at(5749), FULL), None);
        let first = CaptureRequest { trigger: Timer.into(), pointer_locations: Vec::new() };
        assert_eq!(scheduler.poll(time.at(5750), FULL), Some(first));
    }

    #[test]
    fn without_signals_there_is_one_capture_per_configured_interval() {
        let mut rig = started(SchedulerConfig::default());
        let found = rig.drain(800, 35_000, FULL);
        assert_eq!(times(&found), [10_750, 20_750, 30_750]);
        assert!(found.iter().all(|(_, request)| request.trigger == Timer.into()));

        let mut slower = started(SchedulerConfig { fallback_interval: ms(30_000), ..Default::default() });
        assert_eq!(times(&slower.drain(800, 65_000, FULL)), [30_750, 60_750]);
    }

    #[test]
    fn the_fallback_counts_from_the_last_capture_of_any_kind() {
        let mut rig = started(SchedulerConfig::default());
        rig.submit(Click, 8000);
        let found = rig.drain(8000, 25_000, FULL);
        assert_eq!((times(&found), kinds(&found)), (vec![8300, 18_300], vec![Click, Timer]));
    }

    // MARK: 稳定等待

    #[test]
    fn a_click_is_captured_after_the_interface_responds_and_carries_its_location() {
        let mut rig = started(SchedulerConfig::default());
        rig.submit(Click, 3000);
        assert_eq!(rig.poll(3299), None);
        let request = rig.poll(3300).unwrap();
        assert_eq!(request.trigger, Click.into());
        assert_eq!(request.pointer_locations, [Point::new(3000.0, 0.0)]);
        assert!(!rig.scheduler.has_pending());
    }

    #[test]
    fn switches_wait_for_the_animation() {
        for kind in [AppSwitch, WindowFocus] {
            let mut rig = started(SchedulerConfig::default());
            rig.submit(kind, 3000);
            let found = rig.drain(3000, 5000, FULL);
            assert_eq!(times(&found), [3750]);
            assert_eq!(found[0].1.trigger, kind.into());
        }
    }

    #[test]
    fn repeated_switches_restart_the_wait_up_to_a_cap() {
        let mut rig = started(SchedulerConfig::default());
        rig.submit(AppSwitch, 3000);
        rig.submit(AppSwitch, 3500);
        assert_eq!(times(&rig.drain(3000, 6000, FULL)), [4250]);

        // 3000–5800 每 400 ms 换一次应用：没有上限就会一直等到最后一次之后。
        let mut rig = started(SchedulerConfig::default());
        let found = rig.drain_with(3000, 8000, FULL, |rig, at| {
            if at <= 5800 && (at - 3000) % 400 == 0 {
                rig.submit(AppSwitch, at);
            }
        });
        assert_eq!(times(&found), [5000, 6550]);
    }

    #[test]
    fn the_fallback_does_not_cut_a_settle_wait_short() {
        let mut rig = started(SchedulerConfig::default());
        rig.submit(AppSwitch, 10_700);
        let found = rig.drain(10_700, 12_000, FULL);
        assert_eq!((times(&found), kinds(&found)), (vec![11_450], vec![AppSwitch]));
    }

    // MARK: 合并

    #[test]
    fn signals_in_one_window_become_one_capture_with_the_strongest_reason() {
        let mut rig = started(SchedulerConfig::default());
        for (kind, at) in
            [(TypingPause, 3000), (AppSwitch, 3050), (Click, 3200), (ScrollStop, 3400), (WindowFocus, 3450)]
        {
            rig.submit(kind, at);
        }
        let found = rig.drain(3000, 9000, FULL);
        assert_eq!(times(&found), [4200], "750 ms after the last switch");
        assert_eq!(found[0].1.trigger, trigger(AppSwitch, "+windowFocus +click +scrollStop +typingPause"));
        assert_eq!(found[0].1.pointer_locations, [Point::new(3200.0, 0.0), Point::new(3400.0, 0.0)]);
        let stats = rig.scheduler.stats();
        assert_eq!((stats.received, stats.merged, stats.requests[&AppSwitch]), (5, 4, 1));
    }

    #[test]
    fn of_two_reasons_the_stronger_one_leads() {
        let order = [Manual, AppSwitch, WindowFocus, Click, Clipboard, ScrollStop, TypingPause, VisualChange];
        for pair in order.windows(2) {
            let mut rig = started(SchedulerConfig::default());
            rig.submit(pair[1], 5000);
            rig.submit(pair[0], 5000);
            let found = rig.drain(5000, 8000, FULL);
            assert_eq!(found.len(), 1);
            assert_eq!(found[0].1.trigger, trigger(pair[0], &format!("+{}", pair[1].as_str())));
        }
        assert!(priority(VisualChange) > priority(Timer));
    }

    #[test]
    fn a_repeated_reason_is_listed_once() {
        let mut rig = started(SchedulerConfig::default());
        for at in [3000, 3100, 3200] {
            rig.submit(Click, at);
        }
        let found = rig.drain(3000, 5000, FULL);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].1.trigger, Click.into());
        assert_eq!(found[0].1.pointer_locations.len(), 3);
    }

    #[test]
    fn a_real_pause_replaces_the_sustained_mark() {
        let mut rig = started(SchedulerConfig::default());
        rig.submit_sustained(TypingPause, 12_000);
        assert_eq!(rig.poll(12_000).unwrap().trigger, trigger(TypingPause, "sustained"));

        rig.submit_sustained(ScrollStop, 12_100);
        rig.submit_sustained(TypingPause, 12_200);
        rig.submit(ScrollStop, 12_900);
        let found = rig.drain(12_100, 15_000, FULL);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].1.trigger, trigger(ScrollStop, "+typingPause"));
    }

    #[test]
    fn a_flood_collapses_into_one_capture_with_a_bounded_payload() {
        let mut rig = started(SchedulerConfig::default());
        for index in 0..10_000 {
            let kind = if index % 2 == 0 { Click } else { ScrollStop };
            let signal =
                TriggerSignal { location: Some(Point::new(index as f64, 0.0)), ..rig.signal(kind, 3000 + index / 100) };
            rig.scheduler.submit(signal, FULL);
        }
        let found = rig.drain(3000, 9000, FULL);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].1.trigger, trigger(Click, "+scrollStop"));
        assert_eq!(found[0].1.pointer_locations.len(), MAX_POINTER_LOCATIONS);
        assert_eq!(found[0].1.pointer_locations.last(), Some(&Point::new(9999.0, 0.0)));
        assert_eq!(rig.scheduler.stats().merged, 9999);
    }

    // MARK: 间隔与上限

    #[test]
    fn captures_are_never_closer_than_the_minimum_interval() {
        let mut rig = started(SchedulerConfig { click_settle: Duration::ZERO, ..Default::default() });
        rig.submit(Click, 3000);
        assert!(rig.poll(3000).is_some());
        rig.submit(Click, 3050);
        assert_eq!(rig.poll(3199), None);
        assert!(rig.poll(3200).is_some());
    }

    #[test]
    fn soft_reasons_alone_are_delayed_not_dropped() {
        for kind in [TypingPause, ScrollStop] {
            let mut rig = started(SchedulerConfig::default());
            rig.submit(Click, 3000);
            assert!(rig.poll(3300).is_some());
            rig.submit(kind, 3700);
            let found = rig.drain(3700, 6000, FULL);
            assert_eq!((times(&found), kinds(&found)), (vec![4800], vec![kind]));
        }
        // 离上一次采集已经够久时不用等。
        let mut rig = started(SchedulerConfig::default());
        rig.submit(TypingPause, 6000);
        assert_eq!(rig.poll(6000).unwrap().trigger, TypingPause.into());
    }

    #[test]
    fn a_hard_reason_lifts_the_soft_minimum() {
        let mut rig = started(SchedulerConfig::default());
        rig.submit(Click, 3000);
        assert!(rig.poll(3300).is_some());
        rig.submit(TypingPause, 3400);
        rig.submit(Click, 3500);
        let found = rig.drain(3500, 6000, FULL);
        assert_eq!(times(&found), [3800]);
        assert_eq!(found[0].1.trigger, trigger(Click, "+typingPause"));
    }

    #[test]
    fn captures_caused_by_activity_are_capped_per_minute() {
        // 兜底拉到一分钟，单看上限。每秒点击一次，持续两分钟。
        let mut rig =
            started(SchedulerConfig { max_per_minute: 5, fallback_interval: ms(60_000), ..Default::default() });
        let found = rig.drain_with(1000, 121_000, FULL, |rig, at| {
            if at % 1000 == 0 {
                rig.submit(Click, at);
            }
        });
        // 加上启动那一次正好用完上限；之后要等最早的一次滑出一分钟，推迟的点击并成一次。
        assert_eq!(times(&found)[..5], [1300, 2300, 3300, 4300, 60_750]);
        assert!(found.len() <= 11, "{}", found.len());
        assert!(kinds(&found).iter().all(|kind| *kind == Click));
        let all: Vec<u64> = std::iter::once(750).chain(times(&found)).collect();
        for start in &all {
            assert!(all.iter().filter(|at| (*start..start + 60_000).contains(at)).count() <= 5);
        }
        assert!(rig.scheduler.stats().rate_limited > 0);
    }

    #[test]
    fn the_cap_does_not_stop_the_fallback_which_carries_the_waiting_reasons() {
        let mut rig = started(SchedulerConfig { max_per_minute: 3, ..Default::default() });
        let found = rig.drain_with(1000, 40_000, FULL, |rig, at| {
            if at % 1000 == 0 && at <= 30_000 {
                rig.submit(Click, at);
            }
        });
        assert_eq!(times(&found)[..4], [1300, 2300, 12_300, 22_300]);
        assert!(kinds(&found)[..4].iter().all(|kind| *kind == Click));
        assert!(times(&found).windows(2).all(|pair| pair[1] - pair[0] <= 10_000));
    }

    // MARK: 档位与暂停

    #[test]
    fn balanced_behaves_like_performance() {
        let mut rig = started(SchedulerConfig::default());
        rig.scheduler.submit(rig.signal(Click, 3000), PowerProfile::Balanced);
        let found = rig.drain(3000, 14_000, PowerProfile::Balanced);
        assert_eq!((times(&found), kinds(&found)), (vec![3300, 13_300], vec![Click, Timer]));
    }

    #[test]
    fn saver_keeps_only_the_fallback_at_three_times_the_interval() {
        let mut rig = started(SchedulerConfig::default());
        for at in (1000..=60_000).step_by(1000) {
            rig.scheduler.submit(rig.signal(Click, at), PowerProfile::Saver);
        }
        assert_eq!((rig.scheduler.has_pending(), rig.scheduler.stats().dropped), (false, 60));
        let found = rig.drain(800, 95_000, PowerProfile::Saver);
        assert_eq!(times(&found), [30_750, 60_750, 90_750]);
        assert!(found.iter().all(|(_, request)| request.trigger == Timer.into()));

        // 换到省电档时已经在等的窗口也作废。
        let mut rig = started(SchedulerConfig::default());
        rig.submit(AppSwitch, 3000);
        assert_eq!(rig.deadline(PowerProfile::Saver), Some(30_750));
        let found = rig.drain(3050, 31_000, PowerProfile::Saver);
        assert_eq!((times(&found), kinds(&found)), (vec![30_750], vec![Timer]));
    }

    #[test]
    fn the_paused_profile_captures_nothing_and_replays_nothing() {
        let mut rig = started(SchedulerConfig::default());
        rig.submit(Click, 3000);
        assert!(rig.drain(3000, 120_000, PowerProfile::Paused).is_empty());
        assert_eq!(rig.deadline(PowerProfile::Paused), None);
        let found = rig.drain(120_050, 125_000, FULL);
        assert_eq!((times(&found), kinds(&found)), (vec![120_750], vec![Timer]));
    }

    #[test]
    fn nothing_from_a_pause_is_replayed_on_resume() {
        let mut rig = started(SchedulerConfig::default());
        rig.submit(AppSwitch, 3000);
        rig.scheduler.deactivate();
        rig.submit(Click, 4000);
        rig.submit(TypingPause, 9000);
        assert!(rig.drain(3000, 300_000, FULL).is_empty());
        assert_eq!((rig.scheduler.has_pending(), rig.scheduler.stats().dropped), (false, 2));

        rig.scheduler.activate(rig.time.at(300_000));
        let found = rig.drain(300_000, 312_000, FULL);
        assert_eq!(times(&found), [300_750, 310_750]);
        let timer = CaptureRequest { trigger: Timer.into(), pointer_locations: Vec::new() };
        assert!(found.iter().all(|(_, request)| *request == timer));
    }

    // MARK: 失败退避

    #[test]
    fn repeated_failures_wait_longer_each_time_and_success_resets_the_wait() {
        let mut rig = started(SchedulerConfig::default());
        let mut now = 750;
        for (failures, wait) in [(1, 60_000), (2, 120_000), (3, 300_000), (4, 600_000), (5, 600_000)] {
            // 失败要过一会儿才知道：从那时算起。
            rig.scheduler.capture_finished(CaptureFeedback::Failed, rig.time.at(now + 40));
            assert_eq!(rig.scheduler.stats().consecutive_failures, failures);
            // 等待期间的操作不会提前重试，也不会留到以后。
            rig.submit(AppSwitch, now + 1000);
            let retry = now + 40 + wait;
            assert_eq!(rig.poll(retry - 1), None);
            assert_eq!(rig.deadline(FULL), Some(retry));
            assert_eq!(rig.poll(retry).unwrap().trigger, Timer.into());
            now = retry;
        }
        rig.scheduler.capture_finished(CaptureFeedback::Captured, rig.time.at(now + 40));
        assert_eq!(rig.scheduler.stats().consecutive_failures, 0);
        assert_eq!(rig.deadline(FULL), Some(now + 10_000));
        rig.scheduler.capture_finished(CaptureFeedback::Failed, rig.time.at(now + 40));
        assert_eq!(rig.deadline(FULL), Some(now + 60_040));
    }

    #[test]
    fn a_skipped_capture_is_not_a_failure() {
        let mut rig = started(SchedulerConfig::default());
        rig.scheduler.capture_finished(CaptureFeedback::Failed, rig.time.at(800));
        rig.poll(60_800).unwrap();
        rig.scheduler.capture_finished(CaptureFeedback::Skipped, rig.time.at(60_850));
        // 照常继续，但也说明不了截图已经恢复。
        assert_eq!(rig.deadline(FULL), Some(70_800));
        assert_eq!(rig.scheduler.stats().consecutive_failures, 1);
    }

    /// 用户给了权限之后按"继续"，或接上显示器、解锁：不用等满退避的时间。
    #[test]
    fn resuming_retries_at_once() {
        let mut rig = started(SchedulerConfig::default());
        rig.scheduler.capture_finished(CaptureFeedback::Failed, rig.time.at(800));
        rig.scheduler.deactivate();
        rig.scheduler.activate(rig.time.at(5000));
        assert_eq!(rig.deadline(FULL), Some(5750));
    }

    // MARK: 不变式

    /// 固定种子的伪随机数（SplitMix64）。
    struct Random(u64);

    impl Random {
        fn below(&mut self, limit: u64) -> u64 {
            self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
            let mut value = self.0;
            value = (value ^ (value >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
            value = (value ^ (value >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
            (value ^ (value >> 31)) % limit
        }
    }

    /// 运行循环按 `next_deadline` 睡：算早了会空转，算晚了会漏采。
    #[test]
    fn the_deadline_is_exactly_when_polling_starts_to_succeed() {
        let mut random = Random(7);
        for _ in 0..500 {
            let mut rig = started(SchedulerConfig { max_per_minute: 4, ..Default::default() });
            let mut now = 750;
            for _ in 0..40 {
                now += random.below(3000);
                match random.below(12) {
                    0 => rig.scheduler.activate(rig.time.at(now)),
                    1 => rig.scheduler.capture_finished(CaptureFeedback::Failed, rig.time.at(now)),
                    other => rig.submit(TriggerKind::ALL[(other % 9) as usize], now),
                }
                let deadline = rig.deadline(FULL).unwrap();
                if deadline > now {
                    assert_eq!(rig.poll(deadline - 1), None, "nothing before the deadline");
                }
                if random.below(3) == 0 {
                    now = now.max(deadline);
                    assert!(rig.poll(now).is_some(), "due at the deadline");
                }
            }
        }
    }
}
