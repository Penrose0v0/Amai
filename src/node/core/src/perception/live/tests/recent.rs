//! 最近几屏：有人读时才识别，每一屏只识别一次。缓冲本身的规则在 `perception::recent` 里测。

use std::time::Duration;

use super::super::RecentTextSource;
use super::super::ScreenScope::Desktop;
use super::super::fixtures::*;
use crate::perception::windows::fixtures::{BLACK, DESKTOP, GREEN, RED};

#[tokio::test(start_paused = true)]
async fn recent_screens_are_recognized_once_and_only_when_asked_for() {
    let h = Harness::plain();
    let start = h.now();
    h.background_capture(desktop(RED, DESKTOP), Some("Draft.md")).await;
    h.pass(10).await;
    h.background_capture(desktop(RED, DESKTOP), Some("Draft.md")).await;
    h.pass(10).await;
    h.frontmost.activate(app("Browser", 8));
    h.background_capture(desktop(RED, GREEN), None).await;
    assert_eq!(h.recognizer.calls(), 0);

    h.recognizer.say("editing Package.swift\nswift build");
    h.recognizer.say("reading a page\napi_key = sk-abcdefghijklmnopqrstuvwxyz123456");
    let states = h.live.recent_states().await;
    let [editor, browser] = &states[..] else { panic!("{} states", states.len()) };
    assert_eq!(editor.app_name.as_deref(), Some("Editor"));
    assert_eq!(editor.window_title.as_deref(), Some("Draft.md"));
    assert_eq!(editor.text, "editing Package.swift\nswift build");
    assert_eq!((editor.first_seen, editor.last_seen), (start, start + Duration::from_secs(10)));
    assert_eq!(editor.source, RecentTextSource::Ocr);
    // 被排除或没有标题的窗口，标题是空的；凭据已经换掉。
    assert_eq!((browser.app_name.as_deref(), browser.window_title.as_deref()), (Some("Browser"), None));
    assert!(browser.text.starts_with("reading a page\n") && !browser.text.contains("sk-abc"));

    assert_eq!(h.live.recent_states().await, states);
    assert_eq!(h.recognizer.calls(), 2);
    // 五分钟之后不再算"刚才"。
    h.pass(400).await;
    assert_eq!(h.live.recent_states().await, []);
}

#[tokio::test(start_paused = true)]
async fn nothing_is_collected_while_background_capture_is_off() {
    let h = Harness::plain();
    h.background_capture(desktop(RED, DESKTOP), None).await;
    h.live.set_background_active(false);
    assert_eq!(h.live.recent_states().await, []);
    // 暂停时正在进行的那次采集到了：不留。
    h.background_capture(desktop(RED, DESKTOP), None).await;
    assert_eq!(h.live.recent_states().await, []);
    assert!(h.live.state().latest.is_none());

    h.live.set_background_active(true);
    h.background_capture(desktop(RED, DESKTOP), None).await;
    assert_eq!(h.live.recent_states().await.len(), 1);
    h.live.forget();
    assert_eq!(h.live.recent_states().await, []);
}

/// 助手面板或主窗口在前台：画面上是它后面的窗口，不能把之前那个应用的一屏顶替成"Amai"的。
#[tokio::test(start_paused = true)]
async fn screens_behind_amai_itself_are_not_recent_screens() {
    let h = Harness::plain();
    h.background_capture(desktop(RED, DESKTOP), Some("Draft.md")).await;
    h.pass(5).await;
    h.frontmost.activate(app("Amai", OWN_PID));
    h.background_capture(desktop(RED, GREEN), None).await;
    let states = h.live.recent_states().await;
    let apps: Vec<_> = states.iter().map(|state| state.app_name.as_deref()).collect();
    assert_eq!(apps, [Some("Editor")]);
    assert!(!h.read_screen(Desktop).await.unwrap().reused_background_frame);
}

#[tokio::test(start_paused = true)]
async fn erased_screens_do_not_come_back_from_work_in_progress() {
    // 压缩画面的途中。
    let h = Harness::plain();
    tokio::join!(h.background_capture(desktop(RED, DESKTOP), None), async { h.live.forget() });
    assert_eq!(h.live.recent_states().await, []);

    // 识别文字的途中。
    h.background_capture(desktop(RED, DESKTOP), None).await;
    let live = h.live.clone();
    h.recognizer.during_recognition.set(move || live.forget());
    assert_eq!(h.live.recent_states().await, []);
}

#[tokio::test(start_paused = true)]
async fn readers_at_the_same_time_share_the_recognition_and_failures_are_tried_again() {
    let h = Harness::plain();
    h.background_capture(desktop(RED, DESKTOP), None).await;
    let (first, second) = tokio::join!(h.live.recent_states(), h.live.recent_states());
    assert_eq!((first.len(), first == second, h.recognizer.calls()), (1, true, 1));

    h.frontmost.activate(app("Browser", 8));
    h.background_capture(desktop(BLACK, GREEN), None).await;
    h.recognizer.fail_next();
    assert_eq!(h.live.recent_states().await.len(), 1);
    assert_eq!(h.live.recent_states().await.len(), 1, "both screens show the same text");
    assert_eq!(h.recognizer.calls(), 3);
}
