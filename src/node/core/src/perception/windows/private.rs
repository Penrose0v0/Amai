//! 认出只在辅助功能里注明的无痕窗口。
//!
//! Chromium 系的浏览器不把"无痕"写进系统窗口清单里的标题，只写进给辅助功能用的那一份（`… (Incognito)`）。
//! 所以清单里看上去正常的浏览器窗口，再用辅助功能里的名字核对一次；还没有核对到的先当作判定不了，与读不到标题一样排除。
//!
//! 仍然是尽力而为：没有辅助功能权限、一直得不到回答、名字里没有注明时认不出来，只按清单里的标题判定。

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use super::privacy::{WindowDecision, WindowPrivacyPolicy};
use crate::blocking::BlockingLane;
use crate::capture::AxUnavailable;
use crate::clock::Clock;
use crate::platform::{AccessibilityReader, AxTarget, RawWindow, WindowListSnapshot};

pub struct PrivateWindows {
    reader: Arc<dyn AccessibilityReader>,
    lane: Arc<BlockingLane>,
    clock: Arc<dyn Clock>,
    known: Mutex<HashMap<u32, Known>>,
}

/// 问过的窗口。
struct Known {
    pid: u32,
    answer: Answer,
}

enum Answer {
    /// `title` 是核对时清单里的标题。标题变了要重新核对：窗口刚打开时，辅助功能里的名字可能还没有写好。
    Normal { title: Option<String> },
    /// 注明了无痕的那个名字。一个窗口不会从无痕变回普通，此后一直算数。
    Private { name: String },
    /// 还没有得到过回答，从这个时刻开始。
    Pending { since: u64 },
}

impl Known {
    fn covers(&self, window: &RawWindow) -> bool {
        let is_settled = match &self.answer {
            Answer::Normal { title } => *title == window.title,
            Answer::Private { .. } => true,
            Answer::Pending { .. } => false,
        };
        self.pid == window.pid && is_settled
    }
}

impl PrivateWindows {
    /// 一次核对用的时间，平时每个窗口几毫秒。来不及核对的留到下一次，核对过的不重来。
    const TIME_BUDGET: Duration = Duration::from_millis(200);
    /// 问一个窗口的时限。
    const READ_LIMIT: Duration = Duration::from_millis(100);
    /// 一直得不到回答的窗口排除这么久。再往后多半是这个应用答不了，只能看清单里的标题：不能因此再也不采集这个浏览器。
    const PATIENCE: Duration = Duration::from_secs(60);

    /// `lane` 与别处读控件树的共用。
    pub fn new(reader: Arc<dyn AccessibilityReader>, lane: Arc<BlockingLane>, clock: Arc<dyn Clock>) -> Self {
        Self { reader, lane, clock, known: Mutex::default() }
    }

    /// 核对清单里还没有核对过的浏览器窗口，再把结果写进它们的标题：无痕窗口换成辅助功能给出的名字，还没有核对到的
    /// 当作读不到标题。此后按标题的规则（[`WindowPrivacyPolicy::decide`]）就会排除它们。
    pub async fn reveal(&self, snapshot: &mut WindowListSnapshot, privacy: &WindowPrivacyPolicy) {
        let unknown = self.unknown(snapshot, privacy);
        if !unknown.is_empty() {
            let (reader, clock, windows) = (self.reader.clone(), self.clock.clone(), unknown.clone());
            let deadline = clock.monotonic_nanos() + Self::TIME_BUDGET.as_nanos() as u64;
            let ask = move || ask(&*reader, &windows, || clock.monotonic_nanos() < deadline);
            // 到时间时可能刚开始问下一个。
            let limit = Self::TIME_BUDGET + Self::READ_LIMIT;
            let mut names = self.lane.call(limit, ask).await.unwrap_or_default();
            let now = self.clock.monotonic_nanos();
            let mut known = self.known.lock().unwrap();
            for RawWindow { window_id, pid, app_id, title, .. } in unknown {
                let answer = match names.remove(&window_id) {
                    Some(Ok(name)) if privacy.marks_private_browsing(app_id.as_deref(), &name) => {
                        Answer::Private { name }
                    }
                    Some(Ok(_)) => Answer::Normal { title },
                    // 问多少次都一样，只看清单里的标题。
                    Some(Err(NotTrusted)) => continue,
                    // 以前核对过、只是标题又变了的，沿用以前的结论。
                    None if known.get(&window_id).is_some_and(|known| known.pid == pid) => continue,
                    None => Answer::Pending { since: now },
                };
                known.insert(window_id, Known { pid, answer });
            }
        }
        self.apply(snapshot, privacy);
    }

    /// 只用已经知道的，不去问。这些窗口弹出的菜单一类也一起标出来。
    pub fn apply(&self, snapshot: &mut WindowListSnapshot, privacy: &WindowPrivacyPolicy) {
        let now = self.clock.monotonic_nanos();
        let mut known = self.known.lock().unwrap();
        let mut present = HashMap::new();
        for window in &mut snapshot.windows {
            let Some(found) = known.remove(&window.window_id) else { continue };
            if found.pid == window.pid && privacy.checks_private_browsing(window.app_id.as_deref()) {
                match &found.answer {
                    Answer::Normal { .. } => {}
                    Answer::Private { name } => window.title = Some(name.clone()),
                    Answer::Pending { since } if now.saturating_sub(*since) < Self::PATIENCE.as_nanos() as u64 => {
                        window.title = None;
                    }
                    Answer::Pending { .. } => {}
                }
            }
            present.insert(window.window_id, found);
        }
        // 已经不在屏幕上的窗口，连同标题一起忘掉。
        *known = present;
        privacy.mark_attached_windows(snapshot);
    }

    /// 从前到后。
    fn unknown(&self, snapshot: &WindowListSnapshot, privacy: &WindowPrivacyPolicy) -> Vec<RawWindow> {
        let known = self.known.lock().unwrap();
        let needs_check = |window: &&RawWindow| {
            privacy.checks_private_browsing(window.app_id.as_deref())
                && privacy.decide(window) == WindowDecision::Allowed
                && !known.get(&window.window_id).is_some_and(|known| known.covers(window))
        };
        snapshot.windows.iter().filter(needs_check).cloned().collect()
    }
}

/// 没有读控件树的权限。
struct NotTrusted;

/// 没有回答的与来不及问的不在结果里：下一次再试。
fn ask(
    reader: &dyn AccessibilityReader,
    windows: &[RawWindow],
    has_time: impl Fn() -> bool,
) -> HashMap<u32, Result<String, NotTrusted>> {
    let mut unresponsive = HashSet::new();
    let mut answers = HashMap::new();
    for window in windows {
        if !has_time() {
            break;
        }
        // 同一个进程不回应时，它的每个窗口都会等到时限。
        if unresponsive.contains(&window.pid) {
            continue;
        }
        let target = AxTarget {
            window_id: window.window_id,
            pid: window.pid,
            title: window.title.clone(),
            frame: window.frame,
            visible_region: vec![window.frame],
        };
        let has_no_title = window.title.as_deref().is_none_or(str::is_empty);
        match reader.window_name(&target, PrivateWindows::READ_LIMIT) {
            // 清单里有标题、这里却没有名字：还没有写好。菜单一类的窗口两边都没有。
            Ok(name) if name.as_deref().is_none_or(str::is_empty) && !has_no_title => {}
            Ok(name) => _ = answers.insert(window.window_id, Ok(name.unwrap_or_default())),
            Err(AxUnavailable::NotTrusted) => _ = answers.insert(window.window_id, Err(NotTrusted)),
            Err(AxUnavailable::Unresponsive | AxUnavailable::TimedOut) => _ = unresponsive.insert(window.pid),
            Err(AxUnavailable::WindowNotFound) => {}
        }
    }
    answers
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

    /// 没有核对到的先排除，每次采集再问；一直没有回答时不能永远不采集这个窗口。
    #[tokio::test]
    async fn a_window_is_left_out_until_it_is_known_not_to_be_private() {
        let news = [browser(2, "News")];
        for unanswered in [Err(AxUnavailable::WindowNotFound), Err(AxUnavailable::TimedOut), Ok(tree(""))] {
            let rig = Rig::new();
            rig.trees.set(2, unanswered.clone());
            assert_eq!(rig.check(&news).await, (vec![2], vec![2]));
            rig.trees.set(2, Ok(tree("News")));
            assert_eq!(rig.check(&news).await, (vec![2], vec![]));
            // 换了网页之后没有问到：已经知道它不是无痕的。
            rig.trees.set(2, unanswered.clone());
            assert_eq!(rig.check(&[browser(2, "Weather")]).await, (vec![2], vec![]));

            let rig = Rig::new();
            rig.trees.set(2, unanswered);
            assert_eq!(rig.check(&news).await, (vec![2], vec![2]));
            rig.trees.clock.advance(PrivateWindows::PATIENCE);
            assert_eq!(rig.check(&news).await, (vec![2], vec![]));
            // 晚到的回答仍然算数。
            rig.trees.set(2, Ok(tree(INCOGNITO)));
            assert_eq!(rig.check(&news).await, (vec![2], vec![2]));
        }
    }

    #[tokio::test]
    async fn only_the_listed_title_counts_without_the_permission() {
        let rig = Rig::new();
        rig.trees.set(2, Err(AxUnavailable::NotTrusted));
        assert_eq!(rig.check(&[browser(2, "News"), browser(4, INCOGNITO)]).await, (vec![2], vec![4]));
    }

    /// 菜单一类的窗口在哪里都没有名字，跟着它们所属的窗口。
    #[tokio::test]
    async fn a_window_without_any_title_is_left_out_only_with_the_window_it_belongs_to() {
        let rig = Rig::new();
        let normal = [browser(2, ""), browser(3, "News")];
        assert_eq!(rig.check(&normal).await, (vec![2, 3], vec![]));
        assert_eq!(rig.check(&normal).await, (vec![], vec![]));

        rig.trees.set(5, Ok(tree(INCOGNITO)));
        let private = [browser(4, ""), browser(5, "News")];
        assert_eq!(rig.check(&private).await, (vec![4, 5], vec![4, 5]));
        assert_eq!(rig.check(&private).await, (vec![], vec![4, 5]));
        // 所属的窗口还没有核对到时也一样。
        rig.trees.set(7, Err(AxUnavailable::TimedOut));
        assert_eq!(rig.check(&[browser(6, ""), browser(7, "News")]).await, (vec![6, 7], vec![6, 7]));
    }

    #[tokio::test]
    async fn an_app_that_does_not_respond_is_asked_only_once() {
        let rig = Rig::new();
        rig.trees.set(2, Err(AxUnavailable::Unresponsive));
        let other = RawWindow { pid: 201, ..browser(5, "News") };
        let windows = [browser(2, "News"), browser(3, "News"), browser(4, "News"), other];
        assert_eq!(rig.check(&windows).await, (vec![2, 5], vec![2, 3, 4]));
    }

    /// 浏览器回应得慢时分几次核对完，每次核对过的都算数。
    #[tokio::test]
    async fn slow_browsers_are_checked_over_several_captures() {
        let rig = Rig::new();
        rig.trees.set_cost(Duration::from_millis(90));
        let windows: Vec<_> = (1..=7).map(|window_id| browser(window_id, "News")).collect();
        rig.trees.set(5, Ok(tree(INCOGNITO)));
        assert_eq!(rig.check(&windows).await, (vec![1, 2, 3], vec![4, 5, 6, 7]));
        assert_eq!(rig.check(&windows).await, (vec![4, 5, 6], vec![5, 7]));
        assert_eq!(rig.check(&windows).await, (vec![7], vec![5]));
        assert_eq!(rig.check(&windows).await.0, NONE);
    }
}
