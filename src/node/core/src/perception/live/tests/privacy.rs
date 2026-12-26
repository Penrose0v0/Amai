//! 被排除的内容不出现在任何一条出口里：截图、屏幕文字、标题、选区。

use super::super::LiveContextError;
use super::super::ScreenScope::{Desktop, FocusedWindow};
use super::super::fixtures::*;
use super::{blocked, unavailable};
use crate::perception::windows::fixtures::{BLACK, DESKTOP, RED, SECRET};
use crate::platform::{Permission, RawWindow, SecureInput, WindowListError};

const FRONT_PIXELS: usize = 600 * 800;

/// 连是哪个应用都不给。
async fn assert_focus_is_empty(h: &Harness, name: &str) {
    for focus in [h.live.focus().await, h.live.focus_for_opening().await] {
        assert_eq!((&focus.app_name, &focus.app_id, focus.pid), (&None, &None, None), "{name}");
        assert_eq!((&focus.window_title, &focus.selected_text), (&None, &None), "{name}");
    }
    // 选区没有去读，更没有去复制。
    assert!(h.selection.calls.lock().unwrap().is_empty(), "{name}");
}

#[tokio::test(start_paused = true)]
async fn an_excluded_front_window_is_neither_captured_nor_read() {
    let browser = |app_id: &str, title: &str| RawWindow { app_id: Some(app_id.into()), ..front(title) };
    let payroll = rules(vec![title_rule(Some("com.example.editor"), "payroll")]);
    let cases = [
        ("private browsing", browser("com.apple.Safari", "Bank — Private Browsing"), None, rules(vec![])),
        // Chromium 只在给辅助功能的标题里注明。
        ("incognito", browser("com.google.Chrome", "Bank"), Some("Bank (Incognito)"), rules(vec![])),
        ("title rule", front("Payroll 2026.xlsx"), None, payroll),
        ("unknown owner", RawWindow { is_owner_known: false, ..front("Notes") }, None, rules(vec![])),
    ];
    for (name, window, accessibility_title, rules) in cases {
        let h = Harness::new(&[window], rules);
        *h.accessibility.window_title.lock().unwrap() = accessibility_title.map(Into::into);
        h.screen.show(desktop(SECRET, DESKTOP));
        h.screen.show_window(window_image(SECRET));

        assert_eq!(h.read_screen(FocusedWindow).await, blocked("excludedWindow"), "{name}");
        assert_eq!(h.read_text(FocusedWindow).await, blocked("excludedWindow"), "{name}");
        // 没有截它，也没有退回整屏。
        assert_eq!((h.screen.calls(), h.recognizer.calls()), ((0, 0), 0), "{name}");
        assert_focus_is_empty(&h, name).await;

        // 整屏的画面里它是黑的，文字里没有它。
        let image = decode(&h.read_screen(Desktop).await.unwrap().jpeg);
        assert_eq!(count_near(&image, SECRET), 0, "{name}");
        assert!(count_near(&image, BLACK) >= FRONT_PIXELS, "{name}");
        assert_eq!(h.read_text(Desktop).await.unwrap(), "public text", "{name}");
    }
}

#[tokio::test(start_paused = true)]
async fn windows_of_excluded_apps_are_black_in_every_picture_of_the_screen() {
    let h = Harness::new(&[front("Report.md"), other("Vault")], rules(vec![]));
    let fresh = h.read_screen(Desktop).await.unwrap();
    let reused = h.read_screen(Desktop).await.unwrap();
    assert_eq!((fresh.reused_background_frame, reused.reused_background_frame), (false, true));
    for shot in [fresh, reused] {
        let image = decode(&shot.jpeg);
        assert_eq!(count_near(&image, SECRET), 0);
        assert!(count_near(&image, RED) > FRONT_PIXELS * 99 / 100, "the front window is untouched");
    }
    assert_eq!(h.read_text(Desktop).await.unwrap(), "public text");
    // 前台窗口没有被排除：照常单独截它，标题与选区照常给出。
    assert_eq!(h.read_screen(FocusedWindow).await.unwrap().scope, FocusedWindow);
    let focus = h.live.focus().await;
    assert_eq!(focus.window_title.as_deref(), Some("Report.md"));
    assert_eq!(focus.selected_text.as_deref(), Some("selected in the front window"));
}

#[tokio::test(start_paused = true)]
async fn a_window_that_appears_during_the_capture_is_black_too() {
    let h = Harness::new(&[front("Report.md")], rules(vec![]));
    let windows = h.windows.clone();
    h.screen.during_capture.set(move || windows.set(Ok(list(&[front("Report.md"), other("Vault")]))));
    let image = decode(&h.read_screen(Desktop).await.unwrap().jpeg);
    assert_eq!(count_near(&image, SECRET), 0);
}

#[tokio::test(start_paused = true)]
async fn a_front_window_that_becomes_excluded_while_being_read_is_not_returned() {
    let by_title = || rules(vec![title_rule(None, "payroll")]);
    let turns = |h: &Harness| {
        let windows = h.windows.clone();
        move || windows.set(Ok(list(&[front("Payroll 2026.xlsx")])))
    };
    let h = Harness::new(&[front("Report.md")], by_title());
    h.screen.during_capture.set(turns(&h));
    assert_eq!(h.read_text(FocusedWindow).await, blocked("excludedWindow"));
    assert_eq!((h.screen.calls(), h.recognizer.calls()), ((0, 1), 0));

    let h = Harness::new(&[front("Report.md")], by_title());
    h.screen.during_capture.set(turns(&h));
    assert_eq!(h.read_screen(FocusedWindow).await, blocked("excludedWindow"));
    assert_eq!(h.screen.calls(), (0, 1));

    // 读焦点时：清单里的标题还没有变，控件树给的已经是新的。
    let h = Harness::new(&[front("Report.md")], by_title());
    let selection = h.selection.clone();
    h.selection.during_read.set(move || *selection.title.lock().unwrap() = Some("Payroll 2026.xlsx".into()));
    let focus = h.live.focus().await;
    assert_eq!((focus.app_name, focus.window_title, focus.selected_text), (None, None, None));

    // 准备复制时已经换成了被排除的窗口：不复制。
    let h = Harness::new(&[front("Report.md")], by_title());
    *h.selection.selected.lock().unwrap() = None;
    *h.selection.copyable.lock().unwrap() = Some("copied".into());
    h.selection.during_read.set(turns(&h));
    assert_eq!(h.live.focus_for_opening().await.selected_text, None);
    assert_eq!(*h.selection.calls.lock().unwrap(), [(FRONT_PID, false)]);
}

#[tokio::test(start_paused = true)]
async fn nothing_is_read_when_the_window_list_is_unavailable() {
    let h = Harness::new(&[front("Report.md"), other("Notes")], rules(vec![]));
    h.windows.set(Err(WindowListError::Unavailable));
    for scope in [Desktop, FocusedWindow] {
        assert_eq!(h.read_screen(scope).await, blocked("policyUnavailable"));
        assert_eq!(h.read_text(scope).await, blocked("policyUnavailable"));
    }
    assert_eq!((h.screen.calls(), h.recognizer.calls()), ((0, 0), 0));
    assert_focus_is_empty(&h, "unavailable list").await;

    // 截图之后才读不到：截到的丢掉，窗口不退回整屏，整屏也不留给下一次。
    let windows = list(&[front("Report.md"), other("Notes")]);
    h.windows.set(Ok(windows.clone()));
    for (scope, calls) in [(FocusedWindow, (0, 1)), (Desktop, (1, 1))] {
        h.windows.queue([Ok(windows.clone()), Err(WindowListError::Unavailable)]);
        assert_eq!(h.read_screen(scope).await, blocked("policyUnavailable"));
        assert_eq!(h.screen.calls(), calls);
    }
    assert!(!h.read_screen(Desktop).await.unwrap().reused_background_frame);
}

#[tokio::test(start_paused = true)]
async fn a_display_missing_from_the_window_list_cannot_be_masked_and_is_not_returned() {
    let h = Harness::new(&[front("Report.md"), other("Vault")], rules(vec![]));
    *h.screen.displays.lock().unwrap() = vec![(7, desktop(RED, SECRET))];
    *h.screen.focus.lock().unwrap() = Some(7);
    assert_eq!(h.read_text(Desktop).await, unavailable("redaction"));
    assert_eq!(h.read_screen(Desktop).await, unavailable("redaction"));
    assert_eq!(h.recognizer.calls(), 0);
}

#[tokio::test(start_paused = true)]
async fn new_rules_apply_to_what_was_kept_and_void_reads_in_progress() {
    let h = Harness::new(&[front("Report.md"), other("Notes")], rules(vec![]));
    let without_notes = rules(vec![title_rule(Some("com.example.notes"), "")]);
    h.background_capture(desktop(RED, SECRET), Some("Report.md")).await;
    h.live.set_rules(without_notes.clone());
    assert_eq!(h.live.recent_states().await, []);
    let shot = h.read_screen(Desktop).await.unwrap();
    assert!(!shot.reused_background_frame);
    assert_eq!(count_near(&decode(&shot.jpeg), SECRET), 0);

    // 读到一半换规则：作废，也不留下。
    let change = |h: &Harness| {
        let (live, rules) = (h.live.clone(), without_notes.clone());
        move || live.set_rules(rules)
    };
    for scope in [Desktop, FocusedWindow] {
        h.pass(5).await;
        h.screen.during_capture.set(change(&h));
        assert_eq!(h.read_screen(scope).await, unavailable("interrupted"));
        h.pass(5).await;
        h.recognizer.during_recognition.set(change(&h));
        assert_eq!(h.read_text(scope).await, unavailable("interrupted"));
    }
    let calls = h.recognizer.calls();
    h.read_text(FocusedWindow).await.unwrap();
    assert_eq!(h.recognizer.calls(), calls + 1);

    h.selection.during_read.set(change(&h));
    assert_eq!(h.live.focus().await.selected_text, None);
    assert!(h.live.focus().await.selected_text.is_some());
}

#[tokio::test(start_paused = true)]
async fn excluded_apps_password_input_and_missing_permission_block_every_read() {
    let h = Harness::plain();
    h.background_capture(desktop(RED, DESKTOP), None).await;
    let secure_input = |state| *h.status.secure_input.lock().unwrap() = state;
    let assert_blocked = async |reason: &str| {
        for scope in [Desktop, FocusedWindow] {
            assert_eq!(h.read_screen(scope).await, blocked(reason));
            assert_eq!(h.read_text(scope).await, blocked(reason));
        }
        assert_focus_is_empty(&h, reason).await;
    };
    secure_input(SecureInput::Active);
    assert_blocked("secureInput").await;
    // 判断不了按正在输入处理。
    secure_input(SecureInput::Unknown);
    assert_blocked("secureInput").await;
    secure_input(SecureInput::Inactive);
    h.frontmost.activate(app("Passwords", 9));
    assert_blocked("excludedApp").await;

    // 没有录屏权限时，先说清楚是缺权限，而不是被规则拦下。
    h.frontmost.activate(app("Editor", FRONT_PID));
    h.status.denied.lock().unwrap().push(Permission::ScreenRecording);
    for scope in [Desktop, FocusedWindow] {
        assert_eq!(h.read_screen(scope).await, Err(LiveContextError::ScreenRecordingDenied));
        assert_eq!(h.read_text(scope).await, Err(LiveContextError::ScreenRecordingDenied));
    }
    assert_eq!((h.screen.calls(), h.recognizer.calls()), ((0, 0), 0));
    assert_eq!(h.live.focus().await.window_title.as_deref(), Some("Draft.md"));
}

#[tokio::test(start_paused = true)]
async fn debug_output_has_no_content() {
    let h = Harness::new(&[front(SECRET_TEXT)], rules(vec![]));
    *h.selection.selected.lock().unwrap() = Some(SECRET_TEXT.into());
    h.recognizer.say(SECRET_TEXT);
    h.background_capture(desktop(RED, DESKTOP), Some(SECRET_TEXT)).await;
    let recent = h.live.recent_states().await;
    assert_eq!(recent.len(), 1);
    let focus = h.live.focus().await;
    assert_eq!(focus.selected_text.as_deref(), Some(SECRET_TEXT));
    let screen = h.read_screen(FocusedWindow).await.unwrap();
    let output = format!("{recent:?} {focus:?} {screen:?}");
    assert!(!output.contains(SECRET_TEXT) && !output.contains("Editor"), "{output}");
}
