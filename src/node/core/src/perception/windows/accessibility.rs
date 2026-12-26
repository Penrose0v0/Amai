//! 一批窗口的控件树读取：先读哪个、读不读、读到的能不能用。
//!
//! 控件树的查询在目标应用的主线程上执行，也拉长这一次采集，所以每一批都有配额：焦点窗口先读，其余按变化
//!（[`AxChanges`]）与应用的预算（[`AxBudget`]）决定。
//!
//! 读完要核对焦点没有变：变了，读到的可能已经是另一个窗口、另一个状态，不能与这张图配在一起。

use std::collections::HashSet;
use std::sync::Arc;
use std::time::Duration;

use super::changes::{AxChanges, AxPlan, AxReadBudget, ChangeLimits, WindowObservation};
use super::inventory::WindowInfo;
use crate::ax::AxBudget;
use crate::blocking::BlockingLane;
use crate::capture::{AccessibilityExtraction, AxCapture, AxUnavailable};
use crate::clock::Clock;
use crate::perception::fingerprint::ScreenFingerprint;
use crate::platform::{AccessibilityReader, AxReadLimits, AxTarget};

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
        let changes = AxChanges::new(ChangeLimits::default());
        Self { reader, lane, clock, changes, budget: AxBudget::default(), stats: AccessibilityStats::default() }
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
            let budget = if elapsed >= 2 * Self::TIME_BUDGET || !self.budget.allows(&app, now, info.is_focused) {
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

    /// 清掉已经不在屏幕上的窗口。
    pub fn prune(&mut self, visible: &HashSet<u32>) {
        self.changes.prune(visible);
    }

    /// 丢掉读到过的内容。各应用读起来有多慢仍然记着。
    pub fn reset(&mut self) {
        self.changes.reset();
    }
}
