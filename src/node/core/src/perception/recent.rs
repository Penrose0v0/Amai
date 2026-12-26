//! 最近几分钟里屏幕上出现过的几屏，助手据此知道用户刚才在看什么。只在内存里，数量与时间都有上限。
//!
//! 换了应用、或同一个应用里画面大变，才算新的一屏；打几个字、滚动几行只更新最后一屏。
//! 文字到有人来读时才识别，识别过的记下来：没有人用助手时，这里只是偶尔压缩一张画面。

use std::time::Duration;

use bytes::Bytes;
use jiff::Timestamp;

use super::fingerprint::{ScreenFingerprint, ScreenLines};
use super::live::{RecentTextSource, RecentTextState};

const CAPACITY: usize = 5;
const MAX_AGE: Duration = Duration::from_secs(300);
/// 同一个应用里，版式的距离达到它才算换了一屏（64 位中的位数）。
const NEW_SCREEN_DISTANCE: u32 = 12;
/// 两屏文字相同的行达到这个比例时只留较新的：来回切换同一个窗口时常见。
const SAME_TEXT_SIMILARITY: f64 = 0.8;

/// `then` 是否在 `now` 之前的 `limit` 之内。系统时间往回调过、`then` 落在将来时不算：分不清过了多久。
pub(super) fn is_within(now: Timestamp, then: Timestamp, limit: Duration) -> bool {
    Duration::try_from(now.duration_since(then)).is_ok_and(|age| age <= limit)
}

/// 观察到的一屏，已经涂黑。
pub(super) struct SeenScreen {
    pub seen_at: Timestamp,
    pub app_name: Option<String>,
    pub app_id: Option<String>,
    pub window_title: Option<String>,
    pub fingerprint: ScreenFingerprint,
    pub jpeg: Bytes,
}

struct RecentScreen {
    /// 每换一张画面换一个：识别文字期间画面可能已经更新或淘汰，结果只写回它所属的那一张。
    id: u64,
    first_seen: Timestamp,
    last: SeenScreen,
    text: Option<String>,
}

#[derive(Default)]
pub(super) struct RecentScreens {
    /// 从旧到新。
    screens: Vec<RecentScreen>,
    next_id: u64,
}

impl RecentScreens {
    /// 与最后一屏相同时只更新它的时间，返回 `true`。返回 `false` 时才需要压缩画面、再 [`Self::record`]。
    pub fn touch(&mut self, fingerprint: &ScreenFingerprint, app_id: Option<&str>, now: Timestamp) -> bool {
        self.prune(now);
        match self.screens.last_mut() {
            Some(screen) if screen.last.app_id.as_deref() == app_id => {
                let same = screen.last.fingerprint.is_same_screen(fingerprint);
                if same {
                    screen.last.seen_at = now;
                }
                same
            }
            _ => false,
        }
    }

    pub fn record(&mut self, seen: SeenScreen) {
        self.prune(seen.seen_at);
        let id = self.next_id;
        self.next_id += 1;
        if let Some(screen) = self.screens.last_mut()
            && screen.last.app_id == seen.app_id
            && screen.last.fingerprint.layout_distance(&seen.fingerprint) < NEW_SCREEN_DISTANCE
        {
            // 版式没变、只换了文字（聊天来了新消息、列表翻页）：文字要重新识别。
            let window_title = seen.window_title.or(screen.last.window_title.take());
            *screen = RecentScreen {
                id,
                first_seen: screen.first_seen,
                last: SeenScreen { window_title, ..seen },
                text: None,
            };
            return;
        }
        self.screens.push(RecentScreen { id, first_seen: seen.seen_at, last: seen, text: None });
        if self.screens.len() > CAPACITY {
            self.screens.remove(0);
        }
    }

    pub fn prune(&mut self, now: Timestamp) {
        self.screens.retain(|screen| is_within(now, screen.last.seen_at, MAX_AGE));
    }

    pub fn clear(&mut self) {
        self.screens.clear();
    }

    /// 还没有识别过文字的画面。
    pub fn unread(&self) -> Vec<(u64, Bytes)> {
        let unread = self.screens.iter().filter(|screen| screen.text.is_none());
        unread.map(|screen| (screen.id, screen.last.jpeg.clone())).collect()
    }

    /// 那张画面已经不在了时不写。
    pub fn set_text(&mut self, id: u64, text: String) {
        if let Some(screen) = self.screens.iter_mut().find(|screen| screen.id == id) {
            screen.text = Some(text);
        }
    }

    /// 从旧到新。去掉文字与更新的一屏几乎相同的；没有文字的不返回。
    pub fn distinct(&self) -> Vec<RecentTextState> {
        let mut kept: Vec<(&RecentScreen, &str, ScreenLines)> = Vec::new();
        for screen in self.screens.iter().rev() {
            let Some(text) = screen.text.as_deref().filter(|text| !text.is_empty()) else { continue };
            let lines = ScreenLines::of(text);
            if kept.iter().all(|(_, _, newer)| newer.similarity(&lines) < SAME_TEXT_SIMILARITY) {
                kept.push((screen, text, lines));
            }
        }
        let state = |(screen, text, _): (&RecentScreen, &str, ScreenLines)| RecentTextState {
            first_seen: screen.first_seen,
            last_seen: screen.last.seen_at,
            app_name: screen.last.app_name.clone(),
            window_title: screen.last.window_title.clone(),
            text: text.to_owned(),
            source: RecentTextSource::Ocr,
        };
        kept.into_iter().rev().map(state).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at(second: u64) -> Timestamp {
        "2026-12-26T08:00:00Z".parse::<Timestamp>().unwrap() + Duration::from_secs(second)
    }

    fn seen(app: &str, layout: u64, second: u64) -> SeenScreen {
        SeenScreen {
            seen_at: at(second),
            app_name: Some(app.into()),
            app_id: Some(app.to_lowercase()),
            window_title: Some(format!("{app} at {second}")),
            fingerprint: ScreenFingerprint::layout_only(layout),
            jpeg: Bytes::from(vec![second as u8]),
        }
    }

    /// 按正式的用法记一次：先比较，变了才记。
    fn note(screens: &mut RecentScreens, seen: SeenScreen) -> bool {
        let unchanged = screens.touch(&seen.fingerprint, seen.app_id.as_deref(), seen.seen_at);
        if !unchanged {
            screens.record(seen);
        }
        !unchanged
    }

    fn read_all(screens: &mut RecentScreens, text: impl Fn(u64) -> String) {
        for (id, _) in screens.unread() {
            screens.set_text(id, text(id));
        }
    }

    fn titles(screens: &RecentScreens) -> Vec<String> {
        screens.distinct().into_iter().filter_map(|state| state.window_title).collect()
    }

    #[test]
    fn keeps_the_newest_five_and_one_of_two_with_the_same_text() {
        let mut screens = RecentScreens::default();
        for index in 0..8 {
            assert!(note(&mut screens, seen(&format!("App{index}"), 0, index)));
        }
        assert_eq!(screens.unread().len(), 5);
        read_all(&mut screens, |id| match id {
            4 | 6 => "第一行内容\n第二行内容\n第三行内容".into(),
            id => format!("独有的内容 {id}\n另一行 {id}"),
        });
        let apps: Vec<_> = screens.distinct().into_iter().filter_map(|state| state.app_name).collect();
        assert_eq!(apps, ["App3", "App5", "App6", "App7"]);
    }

    #[test]
    fn small_changes_in_the_same_app_update_the_last_screen() {
        let mut screens = RecentScreens::default();
        assert!(note(&mut screens, seen("Editor", 0, 0)));
        // 光标、时钟：同一屏。
        assert!(!note(&mut screens, seen("Editor", 0b111, 10)));
        read_all(&mut screens, |_| "old".into());
        // 版式相近、内容变了：还是这一屏，但文字要重新识别。
        assert!(note(&mut screens, seen("Editor", 0xFF, 20)));
        assert_eq!(screens.unread(), [(1, Bytes::from_static(&[20]))]);
        read_all(&mut screens, |_| "new".into());
        assert_eq!(titles(&screens), ["Editor at 20"]);
        assert_eq!(screens.distinct()[0].first_seen, at(0));
        // 版式大变，或换了应用：新的一屏。
        assert!(note(&mut screens, seen("Editor", 0xFFFF_FFFF, 30)));
        assert!(note(&mut screens, seen("Browser", 0xFFFF_FFFF, 40)));
        read_all(&mut screens, |id| format!("text {id}"));
        assert_eq!(titles(&screens), ["Editor at 20", "Editor at 30", "Browser at 40"]);
    }

    #[test]
    fn an_update_without_a_title_keeps_the_known_one() {
        let mut screens = RecentScreens::default();
        note(&mut screens, seen("Editor", 0, 0));
        note(&mut screens, SeenScreen { window_title: None, ..seen("Editor", 0xFF, 5) });
        read_all(&mut screens, |_| "text".into());
        assert_eq!(titles(&screens), ["Editor at 0"]);
    }

    #[test]
    fn screens_expire_five_minutes_after_they_were_last_seen() {
        let mut screens = RecentScreens::default();
        note(&mut screens, seen("Editor", 0, 0));
        note(&mut screens, seen("Browser", 0, 100));
        note(&mut screens, seen("Browser", 0, 200));
        read_all(&mut screens, |id| format!("text {id}"));
        screens.prune(at(301));
        assert_eq!(titles(&screens), ["Browser at 100"]);
        screens.prune(at(500));
        assert_eq!(screens.distinct().len(), 1);
        screens.prune(at(501));
        assert!(screens.distinct().is_empty());
        // 系统时间往回调了：分不清是多久之前的，不留。
        note(&mut screens, seen("Editor", 0, 400));
        screens.prune(at(399));
        assert!(screens.unread().is_empty());
    }

    #[test]
    fn a_late_result_is_not_written_to_a_newer_picture() {
        let mut screens = RecentScreens::default();
        note(&mut screens, seen("Editor", 0, 0));
        let (id, _) = screens.unread().remove(0);
        note(&mut screens, seen("Editor", 0xFF, 5));
        screens.set_text(id, "text of the old picture".into());
        assert_eq!(screens.unread().len(), 1);
        assert!(screens.distinct().is_empty());
    }
}
