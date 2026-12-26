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
use crate::clock::Clock;
use crate::platform::{AccessibilityReader, AxReadLimits, AxTarget, RawWindow, WindowListSnapshot};

pub struct PrivateWindows {
    reader: Arc<dyn AccessibilityReader>,
    lane: Arc<BlockingLane>,
    clock: Arc<dyn Clock>,
    examined: Mutex<HashMap<u32, Examined>>,
}

/// 核对过的窗口。
struct Examined {
    pid: u32,
    /// 核对时清单里的标题。标题变了要重新核对：窗口刚打开时，辅助功能的标题可能还没有写好。
    title: Option<String>,
    /// 注明了无痕的那个标题。一个窗口不会从无痕变回普通，此后一直算数。
    private_title: Option<String>,
}

impl Examined {
    fn covers(&self, window: &RawWindow) -> bool {
        self.pid == window.pid && (self.private_title.is_some() || self.title == window.title)
    }
}

impl PrivateWindows {
    /// 一次核对用的时间，平时每个窗口几毫秒。来不及核对的留到下一次，核对过的不重来。
    const TIME_BUDGET: Duration = Duration::from_millis(200);
    /// 读一个窗口的时限。
    const READ_LIMIT: Duration = Duration::from_millis(100);

    /// `lane` 与别处读控件树的共用。
    pub fn new(reader: Arc<dyn AccessibilityReader>, lane: Arc<BlockingLane>, clock: Arc<dyn Clock>) -> Self {
        Self { reader, lane, clock, examined: Mutex::default() }
    }

    /// 核对清单里还没有核对过的浏览器窗口，再把认出的无痕窗口的标题换成辅助功能给出的：
    /// 此后按标题的规则（[`WindowPrivacyPolicy::decide`]）就会排除它们。
    pub async fn reveal(&self, snapshot: &mut WindowListSnapshot, privacy: &WindowPrivacyPolicy) {
        let unknown = self.unexamined(snapshot, privacy);
        if !unknown.is_empty() {
            let (reader, clock) = (self.reader.clone(), self.clock.clone());
            let deadline = clock.monotonic_nanos() + Self::TIME_BUDGET.as_nanos() as u64;
            let examine = move || examine(&*reader, unknown, || clock.monotonic_nanos() < deadline);
            // 到时间时可能刚开始读下一个。
            let limit = Self::TIME_BUDGET + Self::READ_LIMIT;
            let answers = self.lane.call(limit, examine).await.unwrap_or_default();
            let mut examined = self.examined.lock().unwrap();
            for (window, texts) in answers {
                let is_private = |text: &String| privacy.marks_private_browsing(window.app_id.as_deref(), text);
                let private_title = texts.into_iter().find(is_private);
                examined.insert(window.window_id, Examined { pid: window.pid, title: window.title, private_title });
            }
        }
        self.apply(snapshot, privacy);
    }

    /// 只用已经核对过的结果，不读控件树。
    pub fn apply(&self, snapshot: &mut WindowListSnapshot, privacy: &WindowPrivacyPolicy) {
        let mut examined = self.examined.lock().unwrap();
        let mut present = HashMap::new();
        for window in &mut snapshot.windows {
            let Some(known) = examined.remove(&window.window_id) else { continue };
            if known.pid == window.pid
                && privacy.checks_private_browsing(window.app_id.as_deref())
                && let Some(title) = &known.private_title
            {
                window.title = Some(title.clone());
            }
            present.insert(window.window_id, known);
        }
        // 已经不在屏幕上的窗口，连同标题一起忘掉。
        *examined = present;
    }

    /// 从前到后。
    fn unexamined(&self, snapshot: &WindowListSnapshot, privacy: &WindowPrivacyPolicy) -> Vec<RawWindow> {
        let examined = self.examined.lock().unwrap();
        let needs_check = |window: &&RawWindow| {
            privacy.checks_private_browsing(window.app_id.as_deref())
                && privacy.decide(window) == WindowDecision::Allowed
                && !examined.get(&window.window_id).is_some_and(|known| known.covers(window))
        };
        snapshot.windows.iter().filter(needs_check).cloned().collect()
    }
}

/// 读不到的与来不及读的不在结果里：下一次再试。
fn examine(
    reader: &dyn AccessibilityReader,
    windows: Vec<RawWindow>,
    has_time: impl Fn() -> bool,
) -> Vec<(RawWindow, Vec<String>)> {
    let mut unresponsive = HashSet::new();
    let mut answers = Vec::new();
    for window in windows {
        if !has_time() {
            break;
        }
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
        time_limit: PrivateWindows::READ_LIMIT,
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

#[cfg(test)]
mod tests {
    use super::super::fixtures::{FakeTrees, MAIN, excluding, tree, window};
    use super::*;
    use crate::geometry::Rect;

    struct Rig {
        trees: Arc<FakeTrees>,
        windows: PrivateWindows,
        policy: WindowPrivacyPolicy,
    }

    impl Rig {
        fn new() -> Self {
            let trees = Arc::new(FakeTrees::default());
            let lane = Arc::new(BlockingLane::new("test"));
            let windows = PrivateWindows::new(trees.clone(), lane, trees.clock.clone());
            Self { trees, windows, policy: excluding([]) }
        }

        /// 这次核对读了哪些窗口，以及结果里哪些要排除。
        async fn check(&self, windows: &[RawWindow]) -> (Vec<u32>, Vec<u32>) {
            let mut snapshot = WindowListSnapshot { windows: windows.to_vec(), displays: vec![MAIN] };
            self.windows.reveal(&mut snapshot, &self.policy).await;
            let mut excluded: Vec<u32> = self.policy.excluded_ids(&snapshot).into_iter().collect();
            excluded.sort_unstable();
            (self.trees.take_reads(), excluded)
        }
    }

    fn browser(window_id: u32, title: &str) -> RawWindow {
        RawWindow {
            pid: 200,
            app_id: Some("com.google.Chrome".into()),
            title: Some(title.into()),
            ..window(window_id, Rect::new(0.0, 0.0, 400.0, 300.0))
        }
    }

    const INCOGNITO: &str = "News - Google Chrome (Incognito)";
    const NONE: [u32; 0] = [];

    #[tokio::test]
    async fn a_browser_window_is_asked_once_for_every_title_it_shows() {
        let rig = Rig::new();
        let editor = window(1, MAIN.bounds);
        let news = [editor.clone(), browser(2, "News"), browser(3, "News")];
        assert_eq!(rig.check(&news).await, (vec![2, 3], vec![]));
        assert_eq!(rig.check(&news).await, (vec![], vec![]));
        assert_eq!(rig.check(&[editor, browser(2, "Weather"), browser(3, "News")]).await, (vec![2], vec![]));
        // 清单里的标题已经说明是无痕的，或者用户不排除无痕窗口：不用问。
        assert_eq!(rig.check(&[browser(4, INCOGNITO)]).await, (vec![], vec![4]));
        let rig = Rig { policy: WindowPrivacyPolicy { excludes_private_browsing: false, ..rig.policy }, ..rig };
        assert_eq!(rig.check(&[browser(5, "News")]).await, (vec![], vec![]));
    }

    #[tokio::test]
    async fn a_private_window_stays_private_for_as_long_as_it_exists() {
        let rig = Rig::new();
        rig.trees.set(2, Ok(tree(INCOGNITO)));
        assert_eq!(rig.check(&[browser(2, "News")]).await, (vec![2], vec![2]));
        // 换了网页也不再问。
        rig.trees.set(2, Ok(tree("Weather")));
        assert_eq!(rig.check(&[browser(2, "Weather")]).await, (vec![], vec![2]));
        // 关掉之后，同一个编号是另一个窗口。
        assert_eq!(rig.check(&[]).await, (vec![], vec![]));
        assert_eq!(rig.check(&[browser(2, "Weather")]).await, (vec![2], vec![]));

        rig.trees.set(3, Ok(tree(INCOGNITO)));
        assert_eq!(rig.check(&[browser(3, "News")]).await, (vec![3], vec![3]));
        rig.trees.set(3, Ok(tree("News")));
        let other = RawWindow { pid: 201, ..browser(3, "News") };
        assert_eq!(rig.check(&[other]).await, (vec![3], vec![]));
    }

    /// 用户不再排除无痕窗口之后，记下的是清单里现在的标题，不是当初核对到的那个。
    #[tokio::test]
    async fn turning_the_setting_off_restores_the_titles_of_the_list() {
        let rig = Rig::new();
        rig.trees.set(2, Ok(tree(INCOGNITO)));
        rig.check(&[browser(2, "News")]).await;
        let mut snapshot = WindowListSnapshot { windows: vec![browser(2, "Weather")], displays: vec![MAIN] };
        let off = WindowPrivacyPolicy { excludes_private_browsing: false, ..rig.policy };
        rig.windows.apply(&mut snapshot, &off);
        assert_eq!(snapshot.windows, [browser(2, "Weather")]);
    }

    #[tokio::test]
    async fn a_title_that_cannot_be_read_is_asked_for_again() {
        let rig = Rig::new();
        for unreadable in [Err(AxUnavailable::NotTrusted), Err(AxUnavailable::WindowNotFound), Ok(tree(""))] {
            rig.trees.set(2, unreadable);
            assert_eq!(rig.check(&[browser(2, "News")]).await, (vec![2], vec![]));
        }
        rig.trees.set(2, Ok(tree(INCOGNITO)));
        assert_eq!(rig.check(&[browser(2, "News")]).await, (vec![2], vec![2]));
    }

    #[tokio::test]
    async fn an_app_that_does_not_respond_is_asked_only_once() {
        let rig = Rig::new();
        rig.trees.set(2, Err(AxUnavailable::Unresponsive));
        rig.trees.set(5, Ok(tree(INCOGNITO)));
        let other = RawWindow { pid: 201, ..browser(5, "News") };
        let windows = [browser(2, "News"), browser(3, "News"), browser(4, "News"), other];
        assert_eq!(rig.check(&windows).await, (vec![2, 5], vec![5]));
    }

    /// 浏览器回应得慢时分几次核对完，每次核对过的都算数。
    #[tokio::test]
    async fn slow_browsers_are_checked_over_several_captures() {
        let rig = Rig::new();
        rig.trees.set_cost(Duration::from_millis(90));
        let windows: Vec<_> = (1..=7).map(|window_id| browser(window_id, "News")).collect();
        (1..=7).for_each(|window_id| rig.trees.set(window_id, Ok(tree(INCOGNITO))));
        assert_eq!(rig.check(&windows).await, (vec![1, 2, 3], vec![1, 2, 3]));
        assert_eq!(rig.check(&windows).await, (vec![4, 5, 6], vec![1, 2, 3, 4, 5, 6]));
        assert_eq!(rig.check(&windows).await, (vec![7], (1..=7).collect()));
        assert_eq!(rig.check(&windows).await.0, NONE);
    }
}
