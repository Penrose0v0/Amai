//! 屏幕文字：什么时候沿用上一次的、什么时候用控件树的、什么时候识别。

use futures::FutureExt;
use futures::future::{pending, ready};

use super::super::ScreenScope::{Desktop, FocusedWindow};
use super::super::fixtures::*;
use super::super::{SCREEN_TEXT_LIMIT, TREE_LIMIT};
use super::{blocked, unavailable};
use crate::capture::{AxTruncation, AxUnavailable, OcrLine, OcrResult};
use crate::perception::windows::fixtures::{GREEN, RED};
use crate::rules::PLACEHOLDER;

const LINES: [&str; 6] = [
    "Planning notes for the second half of the year",
    "The budget covers two more people and a new office",
    "Open questions before the review in the last week",
    "Who will write the summary for the board meeting",
    "Which of the three vendors can deliver in March",
    "The next meeting is on Thursday at ten o'clock",
];

/// 换了一行，版式不变。
fn changed_lines() -> [&'static str; 6] {
    let mut lines = LINES;
    lines[2] = "A completely different message has arrived here";
    lines
}

#[tokio::test(start_paused = true)]
async fn the_screen_is_recognized_again_only_when_it_changed_or_the_text_is_old() {
    let h = Harness::plain();
    let read = async || {
        h.pass(5).await;
        h.read_text(FocusedWindow).await.unwrap()
    };
    for text in ["first", "second", "third", "fourth"] {
        h.recognizer.say(text);
    }
    h.screen.show_window(page(&LINES, false));
    assert_eq!(read().await, "first");
    // 光标在闪：还是同一屏。
    h.screen.show_window(page(&LINES, true));
    assert_eq!(read().await, "first");
    assert_eq!((h.screen.calls().1, h.recognizer.calls()), (2, 1));
    // 版式没变，换了一行字。
    h.screen.show_window(page(&changed_lines(), false));
    assert_eq!(read().await, "second");
    // 画面一直没变，但比较看不出很小的改动：隔得久了重新识别。
    h.pass(85).await;
    assert_eq!(read().await, "second");
    assert_eq!(read().await, "third");
    // 用户删除数据之后不留着旧的文字。
    h.live.forget();
    assert_eq!(read().await, "fourth");
}

/// 面板打开时准备的文字，用户紧接着提问时直接用：不截图，但仍然先核对窗口。
#[tokio::test(start_paused = true)]
async fn text_read_a_moment_ago_is_reused_while_the_same_window_is_in_front() {
    let h = Harness::new(&[front("Report.md")], rules(vec![title_rule(None, "payroll")]));
    h.recognizer.say("report");
    assert_eq!(h.read_text(FocusedWindow).await.unwrap(), "report");
    h.pass(2).await;
    assert_eq!(h.read_text(FocusedWindow).await.unwrap(), "report");
    assert_eq!((h.screen.calls(), h.recognizer.calls(), h.windows.calls()), ((0, 1), 1, 3));

    // 换了内容（标题变了）：重新截，画面也变了就重新识别。
    h.windows.set(Ok(list(&[front("Letter.md")])));
    h.screen.show_window(page(&LINES, false));
    h.recognizer.say("letter");
    assert_eq!(h.read_text(FocusedWindow).await.unwrap(), "letter");
    h.windows.set(Ok(list(&[front("Payroll.md")])));
    assert_eq!(h.read_text(FocusedWindow).await, blocked("excludedWindow"));
    assert_eq!(h.screen.calls(), (0, 2));
}

#[tokio::test(start_paused = true)]
async fn the_text_of_a_window_is_not_used_for_the_whole_screen() {
    let h = Harness::plain();
    // 画面一模一样，范围不同。
    h.screen.show(window_image(RED));
    h.recognizer.say("window");
    h.recognizer.say("desktop");
    assert_eq!(h.read_text(FocusedWindow).await.unwrap(), "window");
    assert_eq!(h.read_text(Desktop).await.unwrap(), "desktop");
    assert_eq!(h.read_text(FocusedWindow).await.unwrap(), "public text");
}

#[tokio::test(start_paused = true)]
async fn the_control_tree_replaces_recognition_when_it_explains_the_picture() {
    // 助手面板盖着窗口的一部分：截到的窗口是完整的，控件树也要读完整的。
    let panel = crate::platform::RawWindow { layer: 3, ..other("Amai") };
    let h = Harness::new(&[front("Notes"), panel], rules(vec![]));
    h.screen.show_window(page(&LINES, false));
    *h.accessibility.tree.lock().unwrap() = Ok(page_tree(&LINES));
    assert_eq!(h.read_text(FocusedWindow).await.unwrap(), LINES.join("\n"));
    assert_eq!(h.recognizer.calls(), 0);
    {
        let targets = h.accessibility.targets.lock().unwrap();
        assert_eq!((targets[0].window_id, targets[0].pid), (FRONT_ID, FRONT_PID));
        assert_eq!(targets[0].visible_region, [FRONT_FRAME]);
    }

    // 画面上多了几行，控件树没有给出来。
    h.pass(5).await;
    let more: Vec<&str> = LINES.iter().chain(&LINES).copied().collect();
    h.screen.show_window(page(&more, false));
    h.recognizer.say("recognized");
    assert_eq!(h.read_text(FocusedWindow).await.unwrap(), "recognized");

    // 没有读完、读不到、应用不回应：识别。
    let mut partial = page_tree(&LINES);
    partial.truncations.push(AxTruncation::TimeLimit);
    for tree in [Ok(partial), Err(AxUnavailable::NotTrusted), Err(AxUnavailable::Unresponsive)] {
        let h = Harness::plain();
        h.screen.show_window(page(&LINES, false));
        *h.accessibility.tree.lock().unwrap() = tree;
        assert_eq!(h.read_text(FocusedWindow).await.unwrap(), "public text");
    }
}

#[tokio::test(start_paused = true)]
async fn an_app_that_does_not_answer_only_delays_the_text_for_a_moment() {
    let h = Harness::plain();
    let (hang, wait) = Hang::new();
    h.accessibility.during_read.set(wait);
    let live = h.live.clone();
    let text = tokio::spawn(async move { live.screen_text(FocusedWindow, MAX_AGE).await });
    hang.entered.await.unwrap();
    tokio::time::advance(TREE_LIMIT).await;
    assert_eq!(text.await.unwrap().unwrap(), "public text");
}

#[tokio::test(start_paused = true)]
async fn credentials_are_redacted_before_the_text_is_cut() {
    let h = Harness::plain();
    let secret = "sk-abcdefghijklmnopqrstuvwxyz123456";
    // 上限落在密钥中间：先截短的话，剩下的半截认不出来。
    let before = "あ".repeat(SCREEN_TEXT_LIMIT - 30);
    h.recognizer.say(&format!("{before}\napi_key = {secret}\nafter"));
    let text = h.read_text(FocusedWindow).await.unwrap();
    assert!(!text.contains("sk-abc"), "{}", &text[before.len()..]);
    assert!(text.starts_with(&before));
    assert!(text.chars().count() <= SCREEN_TEXT_LIMIT);

    let lines = ["The deploy key for the staging server is", "api_key = sk-abcdefghijklmnopqrstuvwxyz123456"];
    let h = Harness::plain();
    h.screen.show_window(page(&lines, false));
    *h.accessibility.tree.lock().unwrap() = Ok(page_tree(&lines));
    let text = h.read_text(FocusedWindow).await.unwrap();
    assert!(text.starts_with(lines[0]) && !text.contains(secret), "{text}");
    assert_eq!(h.recognizer.calls(), 0);
}

/// 识别把前缀读错、把后半截折到下一行时，密钥仍不交出去。
#[tokio::test(start_paused = true)]
async fn a_misread_credential_is_redacted_from_recognized_text() {
    let h = Harness::plain();
    h.recognizer.say("the old value was\nrk _live_hw4QIWKCfhbuBRqF\nafvgNKPE7xQ2\nand it has been rotated");
    let text = h.read_text(FocusedWindow).await.unwrap();
    assert_eq!(text, format!("the old value was\n{PLACEHOLDER}\n{PLACEHOLDER}\nand it has been rotated"));
}

/// 画面上只露出密钥的后半截、控件树没有读完：文字来自识别，密钥凭控件树里完整的那一份认出来。
#[tokio::test(start_paused = true)]
async fn a_credential_the_control_tree_has_is_redacted_from_recognized_text() {
    let h = Harness::plain();
    let mut partial = page_tree(&["api_key = sk-ant-api03-QwErTy12AsDf34ZxCv56UiOp78"]);
    partial.truncations.push(AxTruncation::TimeLimit);
    *h.accessibility.tree.lock().unwrap() = Ok(partial);
    h.recognizer.say("saved\n…34ZxCv56UiOp78");
    let text = h.read_text(FocusedWindow).await.unwrap();
    assert!(text.starts_with("saved\n") && text.contains(PLACEHOLDER) && !text.contains("ZxCv"), "{text}");
    assert_eq!(h.recognizer.calls(), 1);
}

#[tokio::test(start_paused = true)]
async fn lines_the_recognizer_is_not_sure_about_are_left_out() {
    let h = Harness::plain();
    let line = |text: &str, confidence| OcrLine { text: text.into(), confidence, bounds: None };
    let lines = vec![line("certain", Some(0.9)), line("®", Some(0.1)), line("unrated", None)];
    h.recognizer.next(ready(Ok(OcrResult { lines })).boxed());
    assert_eq!(h.read_text(FocusedWindow).await.unwrap(), "certain\nunrated");
}

/// 识别失败不等于屏幕上没有文字：报错，下一次再试。
#[tokio::test(start_paused = true)]
async fn a_failed_recognition_is_reported_and_tried_again() {
    let h = Harness::plain();
    h.recognizer.fail_next();
    h.recognizer.next(pending().boxed());
    h.recognizer.say("text");
    assert_eq!(h.read_text(FocusedWindow).await, unavailable("recognition failed"));
    assert_eq!(h.read_text(FocusedWindow).await, unavailable("recognition failed"));
    assert_eq!(h.read_text(FocusedWindow).await.unwrap(), "text");
}

/// 面板打开时的准备与用户的提问可能同时进行。
#[tokio::test(start_paused = true)]
async fn reads_at_the_same_time_share_one_capture() {
    let h = Harness::plain();
    let (first, second, image, focus) = tokio::join!(
        h.read_text(FocusedWindow),
        h.read_text(FocusedWindow),
        h.read_screen(Desktop),
        h.live.focus_for_opening()
    );
    assert_eq!(first.unwrap(), second.unwrap());
    assert_eq!((h.screen.calls(), h.recognizer.calls()), ((1, 1), 1));
    assert_eq!((image.unwrap().scope, focus.window_title.as_deref()), (Desktop, Some("Draft.md")));
}

/// 删除数据时正在进行的读取照常给出结果（是用户刚要的），但不留在内存里。
#[tokio::test(start_paused = true)]
async fn a_read_in_progress_is_not_kept_after_the_data_was_erased() {
    let h = Harness::plain();
    h.screen.show(window_image(GREEN));
    for scope in [FocusedWindow, Desktop] {
        let live = h.live.clone();
        h.recognizer.during_recognition.set(move || live.forget());
        assert_eq!(h.read_text(scope).await.unwrap(), "public text");
        assert!(h.live.state().last_text.is_none());
    }
    let live = h.live.clone();
    h.screen.during_capture.set(move || live.forget());
    h.pass(5).await;
    h.read_screen(Desktop).await.unwrap();
    assert!(h.live.state().latest.is_none());
}
