//! 一批窗口的控件树读取：先读哪个、读不读、读到的能不能用。
//!
//! 控件树的查询在目标应用的主线程上执行，也拉长这一次采集，所以每一批都有配额：焦点窗口先读，其余按变化
//!（[`AxChanges`]）与应用的预算（[`AxBudget`]）决定。
//!
//! 读完要核对焦点没有变：变了，读到的可能已经是另一个窗口、另一个状态，不能与这张图配在一起。
//!
//! 所以控件树不是每次都有，而画面上可能还留着凭据残缺的一截：在里面见过的凭据跟着窗口（[`WindowTrees::known_secrets`]）。

use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::Duration;

use super::changes::{AxChanges, AxPlan, AxReadBudget, ChangeLimits, WindowObservation};
use super::inventory::WindowInfo;
use crate::ax::AxBudget;
use crate::blocking::BlockingLane;
use crate::capture::{AccessibilityExtraction, AxCapture, AxSnapshot, AxUnavailable};
use crate::clock::Clock;
use crate::perception::fingerprint::ScreenFingerprint;
use crate::platform::{AccessibilityReader, AxReadLimits, AxTarget};
use crate::rules::{ExactSecrets, guarded};

/// 只有数量与耗时。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct AccessibilityStats {
    pub fresh: u64,
    pub reused: u64,
    pub budget_skipped: u64,
    /// 读取期间焦点变了，读到的作废。
    pub unpaired: u64,
    pub unavailable: u64,
    /// 读取一共用的时间。
    pub read_time: Duration,
}

/// 这一批里的一个窗口。
#[derive(Clone, Copy)]
pub struct TreeRequest<'a> {
    pub info: &'a WindowInfo,
    pub fingerprint: &'a ScreenFingerprint,
    /// 引起这次采集的点击、输入或滚动落在它上面。
    pub event_in_window: bool,
}

pub struct WindowTrees {
    reader: Arc<dyn AccessibilityReader>,
    lane: Arc<BlockingLane>,
    clock: Arc<dyn Clock>,
    changes: AxChanges,
    budget: AxBudget,
    secrets: HashMap<u32, ExactSecrets>,
    pub stats: AccessibilityStats,
}

impl WindowTrees {
    /// 一批里给"按预算"的窗口（不在焦点上、没有事件、状态没变）的读取次数。
    const BACKGROUND_READS: usize = 2;
    /// 一批的读取时间。用完之后只读必须读的窗口，用到两倍之后都不再读：采集要等它们，这就是最长等待的量级。
    const TIME_BUDGET: Duration = Duration::from_millis(400);
    /// 一次读取的总时限。读取自己也有时限，这里防的是读取停在一次系统调用里。
    const READ_LIMIT: Duration = Duration::from_millis(500);

    /// `lane` 与别处读控件树的共用，同一时刻只有一次读取在打扰别的应用。
    pub fn new(reader: Arc<dyn AccessibilityReader>, lane: Arc<BlockingLane>, clock: Arc<dyn Clock>) -> Self {
        Self {
            reader,
            lane,
            clock,
            changes: AxChanges::new(ChangeLimits::default()),
            budget: AxBudget::default(),
            secrets: HashMap::new(),
            stats: AccessibilityStats::default(),
        }
    }

    /// 结果与 `windows` 一一对应。`is_paired`：截图之后到现在，前台应用与焦点窗口都没有变；没有新读取时不会去问。
    pub async fn read(
        &mut self,
        windows: &[TreeRequest<'_>],
        is_paired: impl Future<Output = bool>,
    ) -> Vec<AccessibilityExtraction> {
        let mut results = vec![AccessibilityExtraction::Skipped("none".into()); windows.len()];
        let mut fresh = Vec::new();
        let mut background_reads = 0;
        let started = self.clock.monotonic_nanos();
        // 焦点窗口先读：时间先花在它身上。
        let mut order: Vec<usize> = (0..windows.len()).collect();
        order.sort_by_key(|&index| !windows[index].info.is_focused);
        for index in order {
            let TreeRequest { info, fingerprint, event_in_window } = windows[index];
            let now = self.clock.monotonic_nanos();
            let elapsed = Duration::from_nanos(now.saturating_sub(started));
            let app = AxBudget::key(info.app_id.as_deref(), info.pid);
            // 过了时限的读取还停在某个应用里：排在它后面也只会等到时限，还会算成是这个应用慢。
            let is_blocked = self.lane.is_busy();
            let budget =
                if is_blocked || elapsed >= 2 * Self::TIME_BUDGET || !self.budget.allows(&app, now, info.is_focused) {
                    AxReadBudget::Exhausted
                } else if elapsed >= Self::TIME_BUDGET || background_reads >= Self::BACKGROUND_READS {
                    AxReadBudget::PriorityOnly
                } else {
                    AxReadBudget::Allowed
                };
            let observation = WindowObservation {
                window_id: info.window_id,
                fingerprint,
                title: info.title.as_deref(),
                frame: info.frame,
                is_focused: info.is_focused,
                event_in_window,
            };
            match self.changes.plan(&observation, budget, now) {
                AxPlan::Reuse(previous) => {
                    self.stats.reused += 1;
                    results[index] =
                        previous.map_or_else(AccessibilityExtraction::Unavailable, AccessibilityExtraction::Reused);
                }
                AxPlan::SkippedForBudget => {
                    self.stats.budget_skipped += 1;
                    results[index] = AccessibilityExtraction::Skipped("budget".into());
                }
                AxPlan::Redo(_) => {
                    background_reads += usize::from(!info.is_focused && !event_in_window);
                    let capture = self.read_window(info).await;
                    let finished = self.clock.monotonic_nanos();
                    self.stats.read_time += Duration::from_nanos(finished.saturating_sub(now));
                    self.budget.record(&app, &capture, finished);
                    fresh.push((index, capture));
                }
            }
        }
        if fresh.is_empty() {
            return results;
        }
        let is_paired = is_paired.await;
        let now = self.clock.monotonic_nanos();
        for (index, capture) in fresh {
            if !is_paired {
                // 不交回变化检测：下一批会重读。
                self.stats.unpaired += 1;
                results[index] = AccessibilityExtraction::Skipped("unpaired".into());
                continue;
            }
            let TreeRequest { info, fingerprint, .. } = windows[index];
            self.changes.record(info.window_id, capture.clone(), fingerprint.clone(), now);
            results[index] = match capture {
                Ok(snapshot) => {
                    self.stats.fresh += 1;
                    self.remember_secrets(info.window_id, &snapshot);
                    AccessibilityExtraction::Fresh(snapshot)
                }
                Err(reason) => {
                    self.stats.unavailable += 1;
                    AccessibilityExtraction::Unavailable(reason)
                }
            };
        }
        results
    }

    async fn read_window(&self, info: &WindowInfo) -> AxCapture {
        let target = AxTarget {
            window_id: info.window_id,
            pid: info.pid,
            title: info.title.clone(),
            frame: info.frame,
            visible_region: info.visible_region.clone(),
        };
        let reader = self.reader.clone();
        let read = self.lane.call(Self::READ_LIMIT, move || reader.read(&target, &AxReadLimits::default())).await;
        read.unwrap_or(Err(AxUnavailable::TimedOut))
    }

    /// 这个窗口在屏幕上的这段时间里，控件树里出现过的凭据。
    pub fn known_secrets(&self, window_id: u32) -> ExactSecrets {
        self.secrets.get(&window_id).cloned().unwrap_or_default()
    }

    fn remember_secrets(&mut self, window_id: u32, tree: &AxSnapshot) {
        // 没有找成的不在这里处理：封装时对同一棵树再找一次，找不成就不保存。
        let Some(mut secrets) = guarded(|| tree.secrets()) else { return };
        let known = self.secrets.entry(window_id).or_default();
        secrets.include(known);
        *known = secrets;
    }

    /// 清掉已经不在屏幕上的窗口。
    pub fn prune(&mut self, visible: &HashSet<u32>) {
        self.changes.prune(visible);
        self.secrets.retain(|window_id, _| visible.contains(window_id));
    }

    /// 丢掉读到过的内容。各应用读起来有多慢仍然记着。
    pub fn reset(&mut self) {
        self.changes.reset();
        self.secrets.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::super::fixtures::{FakeTrees, excluding, inventory, tree, window};
    use super::*;
    use crate::geometry::Rect;
    use crate::rules::redact_recognized;

    struct Rig {
        trees: Arc<FakeTrees>,
        windows: WindowTrees,
        infos: Vec<WindowInfo>,
        fingerprints: Vec<ScreenFingerprint>,
    }

    impl Rig {
        /// 窗口从 1 编号，互不遮挡，`apps` 是它们各自的应用；`focused` 是焦点窗口。
        fn new(apps: &[&str], focused: u32) -> Self {
            let trees = Arc::new(FakeTrees::default());
            let lane = Arc::new(BlockingLane::new("test"));
            let raw: Vec<_> = apps
                .iter()
                .zip(1..)
                .map(|(app, window_id)| {
                    let (column, row) = (f64::from((window_id - 1) % 3), f64::from((window_id - 1) / 3));
                    let mut raw = window(window_id, Rect::new(column * 330.0, row * 250.0, 320.0, 240.0));
                    (raw.pid, raw.app_id) = (100 + window_id, Some((*app).into()));
                    raw
                })
                .collect();
            let infos = inventory(&raw, Some(100 + focused), &excluding([])).windows;
            assert_eq!(infos.len(), apps.len());
            Self {
                windows: WindowTrees::new(trees.clone(), lane, trees.clock.clone()),
                trees,
                fingerprints: vec![ScreenFingerprint::layout_only(0); infos.len()],
                infos,
            }
        }

        /// 10 秒之后的一批：`events` 是有点击或输入的窗口。`is_paired` 为 `None` 时不应当问到。
        async fn read(&mut self, events: &[u32], is_paired: Option<bool>) -> Vec<String> {
            self.trees.clock.advance(Duration::from_secs(10));
            let requests: Vec<_> = self
                .infos
                .iter()
                .zip(&self.fingerprints)
                .map(|(info, fingerprint)| TreeRequest {
                    info,
                    fingerprint,
                    event_in_window: events.contains(&info.window_id),
                })
                .collect();
            let is_paired = async { is_paired.expect("nothing new was read") };
            let results = self.windows.read(&requests, is_paired).await;
            let describe = |result: &AccessibilityExtraction| match result {
                AccessibilityExtraction::Fresh(_) => "fresh".to_owned(),
                AccessibilityExtraction::Reused(_) => "reused".to_owned(),
                AccessibilityExtraction::Skipped(reason) => reason.clone(),
                AccessibilityExtraction::Unavailable(reason) => format!("{reason:?}"),
            };
            results.iter().map(describe).collect()
        }
    }

    #[tokio::test]
    async fn the_focused_window_comes_first_and_the_rest_have_a_quota() {
        let mut rig = Rig::new(&["a", "b", "c", "d", "e"], 3);
        let first = rig.read(&[], Some(true)).await;
        assert_eq!(rig.trees.take_reads(), [3, 1, 2]);
        assert_eq!(first, ["fresh", "fresh", "fresh", "budget", "budget"]);
        assert_eq!(rig.read(&[], Some(true)).await, ["reused", "reused", "reused", "fresh", "fresh"]);
        assert_eq!(rig.trees.take_reads(), [4, 5]);
        // 没有新读的，就不必核对焦点。
        assert_eq!(rig.read(&[], None).await, ["reused"; 5]);
        // 有事件的窗口不占名额。
        assert_eq!(rig.read(&[1, 2, 4, 5], Some(true)).await, ["fresh", "fresh", "reused", "fresh", "fresh"]);
        let stats = rig.windows.stats;
        assert_eq!((stats.fresh, stats.reused, stats.budget_skipped, stats.unpaired), (9, 9, 2, 0));

        // 离开过屏幕的、被清空过的从头开始。
        rig.windows.prune(&HashSet::from([1, 2, 3, 4]));
        assert_eq!(rig.read(&[], Some(true)).await, ["reused", "reused", "reused", "reused", "fresh"]);
        rig.windows.reset();
        rig.trees.take_reads();
        rig.read(&[], Some(true)).await;
        assert_eq!(rig.trees.take_reads(), [3, 1, 2]);
    }

    #[tokio::test]
    async fn a_batch_stops_reading_when_its_time_is_used_up() {
        let mut rig = Rig::new(&["a", "b", "c", "d", "e", "f"], 1);
        rig.trees.set_cost(Duration::from_millis(250));
        let results = rig.read(&[2, 3, 4, 5], Some(true)).await;
        assert_eq!(rig.trees.take_reads(), [1, 2, 3, 4]);
        assert_eq!(results, ["fresh", "fresh", "fresh", "fresh", "budget", "budget"]);
        assert_eq!(rig.windows.stats.read_time, Duration::from_secs(1));
        // 欠着的下一批补上。用掉一份时间之后不再读没有事件的窗口。
        rig.fingerprints.fill(ScreenFingerprint::layout_only(u64::MAX));
        rig.trees.set_cost(Duration::from_millis(400));
        rig.read(&[], Some(true)).await;
        assert_eq!(rig.trees.take_reads(), [1, 5]);
    }

    #[tokio::test]
    async fn a_slow_app_uses_up_only_its_own_budget() {
        let mut rig = Rig::new(&["slow", "slow", "other"], 1);
        rig.trees.set_cost(Duration::from_millis(200));
        assert_eq!(rig.read(&[2, 3], Some(true)).await, ["fresh", "budget", "fresh"]);
        assert_eq!(rig.trees.take_reads(), [1, 3]);
    }

    /// 读到的可能已经是另一个窗口：一概不用，也不当作读过。
    #[tokio::test]
    async fn what_was_read_while_the_focus_moved_is_not_used() {
        let mut rig = Rig::new(&["a", "b"], 1);
        assert_eq!(rig.read(&[], Some(false)).await, ["unpaired"; 2]);
        assert_eq!(rig.read(&[], Some(true)).await, ["fresh"; 2]);
        assert_eq!(rig.read(&[2], Some(false)).await, ["reused", "unpaired"]);
        assert_eq!(rig.read(&[], Some(true)).await, ["reused", "fresh"]);
        assert_eq!((rig.windows.stats.fresh, rig.windows.stats.unpaired), (3, 3));
    }

    /// 画面没变时沿用上次识别的文字，而这一次可能没有读到树：在里面见过的凭据仍然认得出来，直到窗口离开屏幕。
    #[tokio::test]
    async fn credentials_seen_in_a_window_stay_known() {
        const KEYS: [&str; 2] = ["sk-ant-api03-QwErTy12AsDf34ZxCv56UiOp78", "ghp_aB3dE5gH7jK9mN1pQ3sT5vW7xY9zA1bC3dE5"];
        // 窗口认不认得出两条各自的后半截。
        let known = |rig: &Rig, window_id| {
            let secrets = rig.windows.known_secrets(window_id);
            KEYS.map(|key| redact_recognized(&key[20..], &secrets).count == 1)
        };
        let mut rig = Rig::new(&["a", "b"], 1);
        rig.trees.set(1, Ok(tree(KEYS[0])));
        // 焦点变了的那一次读到的不算。
        assert_eq!(rig.read(&[], Some(false)).await, ["unpaired"; 2]);
        assert_eq!(known(&rig, 1), [false, false]);
        assert_eq!(rig.read(&[], Some(true)).await, ["fresh"; 2]);
        assert_eq!((known(&rig, 1), known(&rig, 2)), ([true, false], [false, false]));
        // 树里换了一条，画面上的可能还是上一条。
        rig.trees.set(1, Ok(tree(KEYS[1])));
        assert_eq!(rig.read(&[1], Some(true)).await, ["fresh", "reused"]);
        rig.trees.set(1, Err(AxUnavailable::Unresponsive));
        assert_eq!(rig.read(&[1], Some(true)).await, ["Unresponsive", "reused"]);
        assert_eq!((known(&rig, 1), known(&rig, 2)), ([true, true], [false, false]));

        rig.windows.prune(&HashSet::from([1]));
        assert_eq!(known(&rig, 1), [true, true]);
        rig.windows.prune(&HashSet::from([2]));
        assert_eq!(known(&rig, 1), [false, false]);
        rig.trees.set(1, Ok(tree(KEYS[0])));
        assert_eq!(rig.read(&[], Some(true)).await, ["fresh"; 2]);
        assert_eq!(known(&rig, 1), [true, false]);
        rig.windows.reset();
        assert_eq!(known(&rig, 1), [false, false]);
    }

    #[tokio::test]
    async fn an_unreadable_window_is_not_asked_again_on_every_batch() {
        let mut rig = Rig::new(&["a", "b"], 1);
        rig.trees.set(1, Err(AxUnavailable::NotTrusted));
        assert_eq!(rig.read(&[], Some(true)).await, ["NotTrusted", "fresh"]);
        assert_eq!(rig.read(&[], None).await, ["NotTrusted", "reused"]);
        assert_eq!((rig.windows.stats.unavailable, rig.windows.stats.reused), (1, 2));
    }

    /// 一个应用停在一次系统调用里：别的窗口这一批不读，但不算是它们的问题。
    #[tokio::test(start_paused = true)]
    async fn an_app_that_hangs_does_not_count_against_the_others() {
        let mut rig = Rig::new(&["a", "b", "c"], 1);
        let trees = rig.trees.clone();
        let hanging = trees.hang(1);
        let give_up = async {
            while !trees.has_reads() {
                tokio::task::yield_now().await;
            }
            tokio::time::advance(WindowTrees::READ_LIMIT).await;
        };
        let (results, ()) = tokio::join!(rig.read(&[2], Some(true)), give_up);
        assert_eq!(results, ["TimedOut", "budget", "budget"]);
        assert_eq!(rig.trees.take_reads(), [1]);

        drop(hanging);
        while rig.windows.lane.is_busy() {
            tokio::task::yield_now().await;
        }
        assert_eq!(rig.read(&[], Some(true)).await, ["TimedOut", "fresh", "fresh"]);
        assert_eq!(rig.trees.take_reads(), [2, 3]);
    }
}
