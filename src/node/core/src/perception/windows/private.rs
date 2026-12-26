//! 认出只在辅助功能里注明的无痕窗口。
//!
//! Chromium 系的浏览器不把"无痕"写进系统窗口清单里的标题，只写进给辅助功能用的那一份（`… (Incognito)`）。
//! 所以清单里看上去正常的浏览器窗口，再用控件树里的标题核对一次。
//!
//! 仍然是尽力而为：没有辅助功能权限、浏览器没有回应、标题没有注明时认不出来，只按清单里的标题判定。

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use super::privacy::{WindowDecision, WindowPrivacyPolicy};
use crate::blocking::BlockingLane;
use crate::capture::{AxCapture, AxNode, AxUnavailable};
use crate::platform::{AccessibilityReader, AxReadLimits, AxTarget, RawWindow, WindowListSnapshot};

pub struct PrivateWindows {
    reader: Arc<dyn AccessibilityReader>,
    lane: Arc<BlockingLane>,
    examined: Mutex<HashMap<u32, Examined>>,
}

/// 核对过的窗口。
struct Examined {
    pid: u32,
    /// 核对时清单里的标题。标题变了要重新核对：窗口刚打开时，辅助功能的标题可能还没有写好。
    title: Option<String>,
    /// 辅助功能的标题按规则应当排除时，就是那个标题。一个窗口不会从无痕变回普通，此后一直算数。
    excluded_title: Option<String>,
}

impl Examined {
    fn covers(&self, window: &RawWindow) -> bool {
        self.pid == window.pid && (self.excluded_title.is_some() || self.title == window.title)
    }
}

impl PrivateWindows {
    /// 等核对的时间上限。每个窗口只在第一次出现与换标题时核对，平时每个几毫秒。
    const LIMIT: Duration = Duration::from_millis(300);
    /// 一次最多核对这么多个窗口，其余的留到下一次。
    const MAX_WINDOWS: usize = 8;

    /// `lane` 与别处读控件树的共用。
    pub fn new(reader: Arc<dyn AccessibilityReader>, lane: Arc<BlockingLane>) -> Self {
        Self { reader, lane, examined: Mutex::default() }
    }

    /// 核对清单里还没有核对过的浏览器窗口，再把认出的无痕窗口的标题换成辅助功能给出的：
    /// 此后按标题的规则（[`WindowPrivacyPolicy::decide`]）就会排除它们。
    pub async fn reveal(&self, snapshot: &mut WindowListSnapshot, privacy: &WindowPrivacyPolicy) {
        let unknown = self.unexamined(snapshot, privacy);
        if !unknown.is_empty() {
            let reader = self.reader.clone();
            let answers = self.lane.call(Self::LIMIT, move || examine(&*reader, unknown)).await.unwrap_or_default();
            let mut examined = self.examined.lock().unwrap();
            for (window, texts) in answers {
                let (app_id, app_name) = (window.app_id.as_deref(), window.app_name.as_deref());
                let is_excluded =
                    |text: &String| privacy.decide_title(app_id, app_name, Some(text)) != WindowDecision::Allowed;
                let excluded_title = texts.into_iter().find(is_excluded);
                examined.insert(window.window_id, Examined { pid: window.pid, title: window.title, excluded_title });
            }
        }
        self.apply(snapshot);
    }

    /// 只用已经核对过的结果，不读控件树。
    pub fn apply(&self, snapshot: &mut WindowListSnapshot) {
        let mut examined = self.examined.lock().unwrap();
        let mut present = HashMap::new();
        for window in &mut snapshot.windows {
            let Some(known) = examined.remove(&window.window_id) else { continue };
            if known.pid == window.pid
                && let Some(title) = &known.excluded_title
            {
                window.title = Some(title.clone());
            }
            present.insert(window.window_id, known);
        }
        // 已经不在屏幕上的窗口，连同标题一起忘掉。
        *examined = present;
    }

    fn unexamined(&self, snapshot: &WindowListSnapshot, privacy: &WindowPrivacyPolicy) -> Vec<RawWindow> {
        let examined = self.examined.lock().unwrap();
        let needs_check = |window: &&RawWindow| {
            privacy.checks_private_browsing(window.app_id.as_deref())
                && privacy.decide(window) == WindowDecision::Allowed
                && !examined.get(&window.window_id).is_some_and(|known| known.covers(window))
        };
        snapshot.windows.iter().filter(needs_check).take(Self::MAX_WINDOWS).cloned().collect()
    }
}

/// 读不到的不在结果里：下一次再试。
fn examine(reader: &dyn AccessibilityReader, windows: Vec<RawWindow>) -> Vec<(RawWindow, Vec<String>)> {
    let mut unresponsive = HashSet::new();
    let mut answers = Vec::new();
    for window in windows {
        // 同一个进程不回应时，它的每个窗口都会等到时限。
        if unresponsive.contains(&window.pid) {
            continue;
        }
        match read_top(reader, &window) {
            Ok(snapshot) => {
                let texts: Vec<_> = snapshot.nodes.iter().flat_map(AxNode::texts).map(str::to_owned).collect();
                if !texts.is_empty() {
                    answers.push((window, texts));
                }
            }
            Err(AxUnavailable::Unresponsive | AxUnavailable::TimedOut) => {
                unresponsive.insert(window.pid);
            }
            Err(AxUnavailable::NotTrusted | AxUnavailable::WindowNotFound) => {}
        }
    }
    answers
}

/// 窗口自己与它最上面的几个元素：macOS 上写在窗口的标题里，Windows 上写在窗口里的第一个面板上。
fn read_top(reader: &dyn AccessibilityReader, window: &RawWindow) -> AxCapture {
    let limits = AxReadLimits {
        time_limit: Duration::from_millis(100),
        max_nodes: 3,
        max_visited: 3,
        max_depth: 1,
        ..AxReadLimits::default()
    };
    let target = AxTarget {
        window_id: window.window_id,
        pid: window.pid,
        title: window.title.clone(),
        frame: window.frame,
        visible_region: vec![window.frame],
    };
    reader.read(&target, &limits)
}
