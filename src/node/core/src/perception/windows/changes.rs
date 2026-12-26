//! 窗口级的变化检测：每个窗口这一批要不要重新识别文字、要不要重读控件树。纯逻辑，不做 I/O。
//!
//! | 画面 | 本批事件落在这个窗口 | 窗口状态变化 | 文字识别 | 控件树 |
//! |---|---|---|---|---|
//! | 变 | — | — | 重做 | 焦点窗口或有事件时重做，否则按预算 |
//! | 未变 | 是 | — | 沿用 | 重做（画面没变不代表控件树没变） |
//! | 未变 | 否 | 是 | 沿用 | 重做 |
//! | 未变 | 否 | 否 | 沿用 | 沿用 |
//!
//! - 没有上一次结果时无从沿用，重做。
//! - 连续沿用到上限后强制重做一次：指纹有容忍范围，只改了一个数字这样的变化会被判成"未变"。
//! - 画面是否变化，比的是**得出现有结果时的那张画面**，不是上一批的画面。否则连续的小变化每一步都在容忍范围内，
//!   累积起来已经面目全非，结果却一直被沿用。文字识别与控件树因此各有各的参照。
//! - 沿用时带的是**值**：上一次的结果是否已经存下，不影响这一次的完整性。
//!
//! 用法（同一个窗口须按批次顺序串行）：`plan` 得到做法；是"重做"的，做完用 `record` 交回结果，没做成就不交，下一批仍会要求重做；
//! 每一批结束时用 `prune` 清掉已经不在屏幕上的窗口。时间是单调钟的纳秒。
//!
//! 文字识别用 [`WindowResults`]，控件树用 [`AxChanges`]。

use std::collections::{HashMap, HashSet};
use std::time::Duration;

use crate::capture::AxCapture;
use crate::geometry::Rect;
use crate::perception::fingerprint::ScreenFingerprint;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ChangeLimits {
    /// 连续沿用同一份结果的次数上限。
    pub max_consecutive_reuses: u32,
    /// 沿用同一份结果的时长上限。
    pub max_reuse_duration: Duration,
    /// 次数上限生效所需的最短时长。事件触发下一分钟可以有几十批：没有这个下限，屏幕上每个静止的窗口每隔几秒就要重新识别一次。
    pub minimum_refresh_interval: Duration,
    /// 超出时丢掉最久没出现的窗口。
    pub max_tracked_windows: usize,
}

impl Default for ChangeLimits {
    fn default() -> Self {
        Self {
            max_consecutive_reuses: 30,
            max_reuse_duration: Duration::from_secs(300),
            minimum_refresh_interval: Duration::from_secs(30),
            max_tracked_windows: 128,
        }
    }
}

/// 重做的原因。只用于统计。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RedoReason {
    /// 没有可以沿用的结果：窗口第一次出现，或上一次没有做成。
    NoPrevious,
    ImageChanged,
    Event,
    StateChanged,
    ForcedRefresh,
}

/// 一次提取的结果、得出它时的画面，以及沿用了几次。
struct Extraction<V> {
    value: V,
    fingerprint: ScreenFingerprint,
    recorded_at: u64,
    reuses: u32,
}

impl<V: Clone> Extraction<V> {
    fn new(value: V, fingerprint: ScreenFingerprint, now: u64) -> Self {
        Self { value, fingerprint, recorded_at: now, reuses: 0 }
    }

    fn refresh_due(&self, now: u64, limits: &ChangeLimits) -> bool {
        let age = Duration::from_nanos(now.saturating_sub(self.recorded_at));
        age >= limits.max_reuse_duration
            || (self.reuses >= limits.max_consecutive_reuses && age >= limits.minimum_refresh_interval)
    }

    fn reuse(&mut self) -> V {
        self.reuses += 1;
        self.value.clone()
    }
}

/// 按窗口编号的状态，容量有上限。
struct WindowTable<S> {
    entries: HashMap<u32, (u64, S)>,
    capacity: usize,
}

impl<S: Default> WindowTable<S> {
    fn new(capacity: usize) -> Self {
        Self { entries: HashMap::new(), capacity: capacity.max(1) }
    }

    /// 这个窗口出现了一次：取出或新建它的状态。
    fn seen(&mut self, window_id: u32, now: u64) -> &mut S {
        if !self.entries.contains_key(&window_id) && self.entries.len() >= self.capacity {
            let oldest = self.entries.iter().min_by_key(|(_, (last_seen, _))| *last_seen).map(|(id, _)| *id);
            if let Some(oldest) = oldest {
                self.entries.remove(&oldest);
            }
        }
        let (last_seen, state) = self.entries.entry(window_id).or_default();
        *last_seen = now;
        state
    }

    /// 迟到的结果不会让已经清掉的窗口复活。
    fn get_mut(&mut self, window_id: u32) -> Option<&mut S> {
        self.entries.get_mut(&window_id).map(|(_, state)| state)
    }

    fn prune(&mut self, visible: &HashSet<u32>) {
        self.entries.retain(|window_id, _| visible.contains(window_id));
    }
}

// MARK: 只看画面的沿用

#[derive(Clone, Debug, PartialEq)]
pub enum ResultPlan<V> {
    Redo(RedoReason),
    Reuse(V),
}

/// 每个窗口上一次由画面得出的结果：画面没变、也没有沿用太久，就不重做。
pub struct WindowResults<V> {
    limits: ChangeLimits,
    windows: WindowTable<Option<Extraction<V>>>,
}

impl<V: Clone> WindowResults<V> {
    pub fn new(limits: ChangeLimits) -> Self {
        Self { limits, windows: WindowTable::new(limits.max_tracked_windows) }
    }

    pub fn plan(&mut self, window_id: u32, fingerprint: &ScreenFingerprint, now: u64) -> ResultPlan<V> {
        let Some(previous) = self.windows.seen(window_id, now) else {
            return ResultPlan::Redo(RedoReason::NoPrevious);
        };
        if !previous.fingerprint.is_same_screen(fingerprint) {
            ResultPlan::Redo(RedoReason::ImageChanged)
        } else if previous.refresh_due(now, &self.limits) {
            ResultPlan::Redo(RedoReason::ForcedRefresh)
        } else {
            ResultPlan::Reuse(previous.reuse())
        }
    }

    /// `fingerprint` 是得出这个结果的那张画面的指纹。
    pub fn record(&mut self, window_id: u32, value: V, fingerprint: ScreenFingerprint, now: u64) {
        if let Some(state) = self.windows.get_mut(window_id) {
            *state = Some(Extraction::new(value, fingerprint, now));
        }
    }

    /// 丢掉这个窗口的结果：下一次重做。
    pub fn forget(&mut self, window_id: u32) {
        if let Some(state) = self.windows.get_mut(window_id) {
            *state = None;
        }
    }

    pub fn prune(&mut self, visible: &HashSet<u32>) {
        self.windows.prune(visible);
    }

    /// 暂停、停止或隐私规则改变时清空：不把之前的内容带进之后的批次。
    pub fn reset(&mut self) {
        self.windows.entries.clear();
    }
}

// MARK: 控件树

/// 这一批里控件树读取的预算，由应用的档位（[`crate::ax::AxBudget`]）与本批的配额得出。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AxReadBudget {
    Allowed,
    /// 只够给必须读的窗口：焦点窗口、有事件落在上面的、状态变了的。
    PriorityOnly,
    /// 这个应用现在不能读（还在它那一档的间隔里），或这一批的时间用完了。
    Exhausted,
}

#[derive(Clone, Debug, PartialEq)]
pub enum AxPlan {
    Redo(RedoReason),
    /// 上一次读不到也是一种结果，同样沿用，不每一批都去重试。
    Reuse(AxCapture),
    /// 应当重读，但预算不允许，手里也没有与当前画面对应的结果。
    SkippedForBudget,
}

/// 变化检测要看的窗口状态。
#[derive(Clone, Debug)]
pub struct WindowObservation<'a> {
    pub window_id: u32,
    /// 窗口画面（裁剪后的可见部分）的指纹。
    pub fingerprint: &'a ScreenFingerprint,
    pub title: Option<&'a str>,
    pub frame: Rect,
    pub is_focused: bool,
    /// 触发这一批的事件（点击、输入、滚动）落在这个窗口上。
    pub event_in_window: bool,
}

#[derive(PartialEq)]
struct WindowState {
    title: Option<String>,
    frame: Rect,
    is_focused: bool,
}

#[derive(Default)]
struct AxState {
    window: Option<WindowState>,
    previous: Option<Extraction<AxCapture>>,
    /// 欠着的读取：事件、状态变化发生之后还没有重读过。预算不够的那一批不会把它弄丢。
    owes_event: bool,
    owes_state_change: bool,
}

/// 控件树的沿用。
pub struct AxChanges {
    limits: ChangeLimits,
    windows: WindowTable<AxState>,
}

impl AxChanges {
    pub fn new(limits: ChangeLimits) -> Self {
        Self { limits, windows: WindowTable::new(limits.max_tracked_windows) }
    }

    pub fn plan(&mut self, observation: &WindowObservation<'_>, budget: AxReadBudget, now: u64) -> AxPlan {
        let state = self.windows.seen(observation.window_id, now);
        let current = WindowState {
            title: observation.title.map(str::to_owned),
            frame: observation.frame,
            is_focused: observation.is_focused,
        };
        // 第一次看到这个窗口不算状态变化。
        state.owes_state_change |= state.window.as_ref().is_some_and(|previous| *previous != current);
        state.owes_event |= observation.event_in_window;
        state.window = Some(current);

        let reason = match &state.previous {
            None => Some(RedoReason::NoPrevious),
            Some(previous) if !previous.fingerprint.is_same_screen(observation.fingerprint) => {
                Some(RedoReason::ImageChanged)
            }
            Some(_) if state.owes_event => Some(RedoReason::Event),
            Some(_) if state.owes_state_change => Some(RedoReason::StateChanged),
            Some(previous) if previous.refresh_due(now, &self.limits) => Some(RedoReason::ForcedRefresh),
            Some(_) => None,
        };
        let may_read = match budget {
            AxReadBudget::Allowed => true,
            AxReadBudget::PriorityOnly => observation.is_focused || state.owes_event || state.owes_state_change,
            AxReadBudget::Exhausted => false,
        };
        match (reason, &mut state.previous) {
            (Some(reason), _) if may_read => AxPlan::Redo(reason),
            // 画面变了还沿用旧的树，等于把旧内容配给了新画面。
            (Some(RedoReason::NoPrevious | RedoReason::ImageChanged), _) | (_, None) => AxPlan::SkippedForBudget,
            (_, Some(previous)) => AxPlan::Reuse(previous.reuse()),
        }
    }

    /// 读不到也要交回来。`fingerprint` 是同一批里这个窗口的画面指纹。
    pub fn record(&mut self, window_id: u32, capture: AxCapture, fingerprint: ScreenFingerprint, now: u64) {
        if let Some(state) = self.windows.get_mut(window_id) {
            state.previous = Some(Extraction::new(capture, fingerprint, now));
            state.owes_event = false;
            state.owes_state_change = false;
        }
    }

    pub fn prune(&mut self, visible: &HashSet<u32>) {
        self.windows.prune(visible);
    }

    /// 暂停、停止或隐私规则改变时清空。
    pub fn reset(&mut self) {
        self.windows.entries.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::capture::{AxNode, AxSnapshot, AxUnavailable, OcrLine, OcrResult};

    use AxReadBudget::{Allowed, Exhausted, PriorityOnly};
    use RedoReason::{Event, ForcedRefresh, ImageChanged, NoPrevious, StateChanged};

    type OcrPlan = ResultPlan<OcrResult>;

    const FRAME: Rect = Rect::new(0.0, 0.0, 400.0, 300.0);
    const SECOND: u64 = 1_000_000_000;

    fn image_a() -> ScreenFingerprint {
        ScreenFingerprint::layout_only(0)
    }
    /// 与 A 是同一屏。
    fn image_a_noise() -> ScreenFingerprint {
        ScreenFingerprint::layout_only(0b1)
    }
    fn image_b() -> ScreenFingerprint {
        ScreenFingerprint::layout_only(0xFFFF_FFFF)
    }

    fn ocr(text: &str) -> OcrResult {
        OcrResult { lines: vec![OcrLine { text: text.into(), confidence: Some(1.0), bounds: None }] }
    }

    fn ax(text: &str) -> AxCapture {
        let node = AxNode {
            platform_role: "AXStaticText".into(),
            editable: None,
            title: None,
            value: Some(text.into()),
            description: None,
            frame: Some(FRAME),
            depth: 0,
            child_count: 0,
            is_focused: false,
        };
        Ok(AxSnapshot { nodes: vec![node], ..Default::default() })
    }

    /// 测试里一次观察的内容。
    #[derive(Clone)]
    struct Seen {
        id: u32,
        image: ScreenFingerprint,
        title: &'static str,
        frame: Rect,
        focused: bool,
        event: bool,
    }

    impl Default for Seen {
        fn default() -> Self {
            Self { id: 1, image: image_a(), title: "Doc", frame: FRAME, focused: false, event: false }
        }
    }

    /// 文字与控件树一起规划，便于按表逐行核对。
    struct Detector {
        ocr: WindowResults<OcrResult>,
        ax: AxChanges,
    }

    impl Detector {
        fn new(limits: ChangeLimits) -> Self {
            Self { ocr: WindowResults::new(limits), ax: AxChanges::new(limits) }
        }

        fn plan(&mut self, seen: &Seen, budget: AxReadBudget, now: u64) -> (OcrPlan, AxPlan) {
            let observation = WindowObservation {
                window_id: seen.id,
                fingerprint: &seen.image,
                title: Some(seen.title),
                frame: seen.frame,
                is_focused: seen.focused,
                event_in_window: seen.event,
            };
            (self.ocr.plan(seen.id, &seen.image, now), self.ax.plan(&observation, budget, now))
        }

        fn record(&mut self, text: &str, image: ScreenFingerprint, now: u64) {
            self.ocr.record(1, ocr(text), image.clone(), now);
            self.ax.record(1, ax(text), image, now);
        }
    }

    /// 看过一次窗口 1（画面 A），两种结果都交回了。
    fn primed_with(seen: &Seen, limits: ChangeLimits) -> Detector {
        let mut detector = Detector::new(limits);
        let plan = detector.plan(seen, Allowed, 0);
        assert_eq!(plan, (ResultPlan::Redo(NoPrevious), AxPlan::Redo(NoPrevious)));
        detector.record("first", image_a(), 0);
        detector
    }

    fn primed() -> Detector {
        primed_with(&Seen::default(), ChangeLimits::default())
    }

    fn reused(text: &str) -> (OcrPlan, AxPlan) {
        (ResultPlan::Reuse(ocr(text)), AxPlan::Reuse(ax(text)))
    }

    #[test]
    fn a_window_seen_for_the_first_time_is_extracted_within_budget() {
        let mut detector = Detector::new(ChangeLimits::default());
        let focused = Seen { focused: true, ..Seen::default() };
        let first = detector.plan(&focused, PriorityOnly, 0);
        assert_eq!(first, (ResultPlan::Redo(NoPrevious), AxPlan::Redo(NoPrevious)));
        let background = detector.plan(&Seen { id: 2, ..Seen::default() }, PriorityOnly, 0);
        assert_eq!(background, (ResultPlan::Redo(NoPrevious), AxPlan::SkippedForBudget));
        assert_eq!(detector.plan(&Seen { id: 3, ..Seen::default() }, Allowed, 0).1, AxPlan::Redo(NoPrevious));
        let exhausted = Seen { id: 4, focused: true, ..Seen::default() };
        assert_eq!(detector.plan(&exhausted, Exhausted, 0).1, AxPlan::SkippedForBudget);
    }

    /// 规则表的每一格，乘以每一种预算。
    #[test]
    fn every_cell_of_the_table_under_every_budget() {
        let moved = Rect::new(50.0, 0.0, 400.0, 300.0);
        let changed = Seen { image: image_b(), ..Seen::default() };
        let same = Seen { image: image_a_noise(), ..Seen::default() };
        let redo = |reason| AxPlan::Redo(reason);
        let reuse = || AxPlan::Reuse(ax("first"));
        let skipped = || AxPlan::SkippedForBudget;
        // 画面变了：文字一律重做。应用的预算用尽时谁都不读，也不拿旧的树充数。
        for (seen, allowed, priority_only, exhausted) in [
            (changed.clone(), redo(ImageChanged), skipped(), skipped()),
            (Seen { event: true, ..changed.clone() }, redo(ImageChanged), redo(ImageChanged), skipped()),
            (Seen { focused: true, ..changed.clone() }, redo(ImageChanged), redo(ImageChanged), skipped()),
        ] {
            for (budget, expected) in [(Allowed, allowed), (PriorityOnly, priority_only), (Exhausted, exhausted)] {
                assert_eq!(primed().plan(&seen, budget, 1), (ResultPlan::Redo(ImageChanged), expected), "{budget:?}");
            }
        }
        // 画面没变：文字一律沿用；有事件或状态变化时控件树重做。
        for (seen, reason) in [
            (Seen { event: true, ..same.clone() }, Some(Event)),
            (Seen { title: "Doc — edited", ..same.clone() }, Some(StateChanged)),
            (Seen { frame: moved, ..same.clone() }, Some(StateChanged)),
            (Seen { focused: true, ..same.clone() }, Some(StateChanged)),
            (same.clone(), None),
        ] {
            for budget in [Allowed, PriorityOnly, Exhausted] {
                let expected = match reason {
                    Some(reason) if budget != Exhausted => redo(reason),
                    _ => reuse(),
                };
                assert_eq!(primed().plan(&seen, budget, 1), (ResultPlan::Reuse(ocr("first")), expected), "{budget:?}");
            }
        }
    }

    #[test]
    fn a_reused_result_is_a_value() {
        let mut detector = primed();
        let earlier = detector.plan(&Seen::default(), Allowed, 1);
        let changed = Seen { image: image_b(), ..Seen::default() };
        detector.plan(&changed, Allowed, 2);
        detector.record("second", image_b(), 2);
        assert_eq!(detector.plan(&changed, Allowed, 3), reused("second"));
        detector.ocr.reset();
        detector.ax.reset();
        assert_eq!(earlier, reused("first"));
        assert_eq!(detector.plan(&changed, Allowed, 4), (ResultPlan::Redo(NoPrevious), AxPlan::Redo(NoPrevious)));
    }

    #[test]
    fn an_unavailable_read_is_reused_instead_of_retried_on_every_batch() {
        let mut detector = Detector::new(ChangeLimits::default());
        let focused = Seen { focused: true, ..Seen::default() };
        detector.plan(&focused, Allowed, 0);
        detector.ax.record(1, Err(AxUnavailable::WindowNotFound), image_a(), 0);
        assert_eq!(detector.plan(&focused, Allowed, 1).1, AxPlan::Reuse(Err(AxUnavailable::WindowNotFound)));
        let changed = Seen { image: image_b(), ..focused };
        assert_eq!(detector.plan(&changed, Allowed, 2).1, AxPlan::Redo(ImageChanged));
    }

    #[test]
    fn an_extraction_that_was_never_recorded_is_asked_for_again() {
        let mut detector = Detector::new(ChangeLimits::default());
        for now in 0..2 {
            let plan = detector.plan(&Seen::default(), Allowed, now);
            assert_eq!(plan, (ResultPlan::Redo(NoPrevious), AxPlan::Redo(NoPrevious)));
        }
        // 画面变了但识别没做成：参照仍是旧画面，不会把旧文字当成新画面的。
        let mut failed = primed();
        let changed = Seen { image: image_b(), ..Seen::default() };
        for now in 1..3 {
            assert_eq!(failed.plan(&changed, Allowed, now).0, ResultPlan::Redo(ImageChanged));
        }
    }

    #[test]
    fn a_read_owed_because_of_an_event_survives_a_batch_without_budget() {
        let mut detector = primed();
        let event = Seen { event: true, ..Seen::default() };
        assert_eq!(detector.plan(&event, Exhausted, 1).1, AxPlan::Reuse(ax("first")));
        // 下一批没有新事件，预算回来了：补上欠着的这一次，而且算优先。
        assert_eq!(detector.plan(&Seen::default(), PriorityOnly, 2).1, AxPlan::Redo(Event));
        detector.record("second", image_a(), 2);
        assert_eq!(detector.plan(&Seen::default(), Allowed, 3).1, AxPlan::Reuse(ax("second")));
    }

    #[test]
    fn each_result_is_compared_with_the_image_it_came_from() {
        let mut detector = primed();
        let changed = Seen { image: image_b(), ..Seen::default() };
        assert_eq!(detector.plan(&changed, PriorityOnly, 1).1, AxPlan::SkippedForBudget);
        detector.ocr.record(1, ocr("second"), image_b(), 1);
        // 画面与上一批相同：文字沿用新的；手里的仍是旧画面的树，不能沿用。
        let still = detector.plan(&changed, PriorityOnly, 2);
        assert_eq!(still, (ResultPlan::Reuse(ocr("second")), AxPlan::SkippedForBudget));
        assert_eq!(detector.plan(&changed, Allowed, 3).1, AxPlan::Redo(ImageChanged));
    }

    #[test]
    fn small_changes_that_add_up_are_caught() {
        let mut detector = primed();
        // 每一批只比上一批多翻一位：相邻两批永远相同，但离最初的画面越来越远。
        let redone_at = (1..=12u32).find(|step| {
            let image = ScreenFingerprint::layout_only((1 << step) - 1);
            matches!(
                detector.plan(&Seen { image, ..Seen::default() }, Allowed, u64::from(*step)).0,
                ResultPlan::Redo(_)
            )
        });
        assert_eq!(redone_at, Some(ScreenFingerprint::SAME_LAYOUT_DISTANCE + 1));
    }

    #[test]
    fn too_many_consecutive_reuses_force_one_redo() {
        let limits = ChangeLimits {
            max_consecutive_reuses: 3,
            minimum_refresh_interval: Duration::ZERO,
            ..ChangeLimits::default()
        };
        let mut detector = primed_with(&Seen::default(), limits);
        for now in 1..=3 {
            assert_eq!(detector.plan(&Seen::default(), Allowed, now), reused("first"));
        }
        // 后台窗口的控件树仍要看预算。
        assert_eq!(detector.plan(&Seen::default(), PriorityOnly, 4).1, AxPlan::Reuse(ax("first")));
        let forced = detector.plan(&Seen::default(), Allowed, 5);
        assert_eq!(forced, (ResultPlan::Redo(ForcedRefresh), AxPlan::Redo(ForcedRefresh)));
        detector.record("refreshed", image_a(), 5);
        assert_eq!(detector.plan(&Seen::default(), Allowed, 6), reused("refreshed"));
    }

    #[test]
    fn the_count_limit_waits_for_the_minimum_interval_and_the_duration_limit_does_not() {
        let limits = ChangeLimits { max_consecutive_reuses: 2, ..ChangeLimits::default() };
        let mut detector = primed_with(&Seen::default(), limits);
        for batch in 1..=10 {
            assert_eq!(detector.plan(&Seen::default(), Allowed, batch * SECOND).0, ResultPlan::Reuse(ocr("first")));
        }
        assert_eq!(detector.plan(&Seen::default(), Allowed, 30 * SECOND).0, ResultPlan::Redo(ForcedRefresh));
        for (now, expected) in [(299, ResultPlan::Reuse(ocr("first"))), (300, ResultPlan::Redo(ForcedRefresh))] {
            let mut sparse = primed_with(&Seen::default(), limits);
            assert_eq!(sparse.plan(&Seen::default(), Allowed, now * SECOND).0, expected);
        }
    }

    #[test]
    fn a_window_that_disappears_starts_over_when_it_comes_back() {
        let mut detector = primed();
        detector.ocr.prune(&HashSet::from([2]));
        detector.ax.prune(&HashSet::from([2]));
        // 迟到的结果不会让已清掉的窗口复活。
        detector.record("late", image_a(), 1);
        assert!(detector.ocr.windows.entries.is_empty() && detector.ax.windows.entries.is_empty());
        let back = detector.plan(&Seen::default(), Allowed, 2);
        assert_eq!(back, (ResultPlan::Redo(NoPrevious), AxPlan::Redo(NoPrevious)));
    }

    #[test]
    fn the_window_seen_longest_ago_is_evicted() {
        let mut changes = WindowResults::new(ChangeLimits { max_tracked_windows: 3, ..ChangeLimits::default() });
        for id in 1..=3 {
            changes.plan(id, &image_a(), u64::from(id));
            changes.record(id, ocr("text"), image_a(), u64::from(id));
        }
        // 窗口 1 又出现了一次，最久没出现的变成窗口 2。
        assert_eq!(changes.plan(1, &image_a(), 10), ResultPlan::Reuse(ocr("text")));
        changes.plan(4, &image_a(), 11);
        assert_eq!(changes.windows.entries.len(), 3);
        assert_eq!(changes.plan(1, &image_a(), 12), ResultPlan::Reuse(ocr("text")));
        assert_eq!(changes.plan(2, &image_a(), 13), ResultPlan::Redo(NoPrevious));
    }
}
