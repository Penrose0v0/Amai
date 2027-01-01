//! 焦点：前台应用、窗口标题与选区，以及什么时候允许经"复制"读选区。

use super::super::fixtures::*;
use super::super::focus::{FOCUS_LIMIT, OPENING_LIMIT};
use crate::perception::privacy::{ExcludedApps, ExclusionRules};
use crate::platform::{Permission, SecureInput};

#[tokio::test(start_paused = true)]
async fn focus_has_the_app_the_window_title_and_the_selection() {
    let h = Harness::plain();
    let focus = h.live.focus().await;
    assert_eq!((focus.app_name.as_deref(), focus.pid), (Some("Editor"), Some(FRONT_PID)));
    assert_eq!(focus.app_id.as_deref(), Some("com.example.editor"));
    assert_eq!(focus.window_title.as_deref(), Some("Draft.md"));
    assert_eq!(focus.selected_text.as_deref(), Some("selected in the front window"));
    assert!(focus.accessibility_granted && !focus.selection_is_copied);
    assert_eq!(focus.captured_at, h.now());

    // 助手面板打开之后 Amai 自己可能在前台：问的还是之前那个应用。
    h.frontmost.activate(app("Amai", OWN_PID));
    assert_eq!(h.live.focus().await, focus);

    h.status.denied.lock().unwrap().push(Permission::Accessibility);
    let untrusted = h.live.focus().await;
    assert_eq!(untrusted.app_name.as_deref(), Some("Editor"));
    assert_eq!((untrusted.window_title, untrusted.selected_text), (None, None));
    assert!(!untrusted.accessibility_granted);
}

#[tokio::test(start_paused = true)]
async fn a_selection_is_copied_only_when_opening_and_only_when_it_cannot_be_read() {
    let h = Harness::plain();
    let calls = || std::mem::take(&mut *h.selection.calls.lock().unwrap());
    *h.selection.copyable.lock().unwrap() = Some("copied".into());
    // 读得到的不用复制。
    let focus = h.live.focus_for_opening().await;
    assert_eq!(focus.selected_text.as_deref(), Some("selected in the front window"));
    assert!(!focus.selection_is_copied);
    assert_eq!(calls(), [(FRONT_PID, false)]);

    *h.selection.selected.lock().unwrap() = None;
    let focus = h.live.focus_for_opening().await;
    assert_eq!((focus.selected_text.as_deref(), focus.selection_is_copied), (Some("copied"), true));
    assert_eq!(focus.window_title.as_deref(), Some("Draft.md"));
    assert_eq!(calls(), [(FRONT_PID, false), (FRONT_PID, true)]);
    // 面板打开之后的定期刷新从不复制。
    let focus = h.live.focus().await;
    assert_eq!((focus.selected_text, focus.selection_is_copied), (None, false));
    assert_eq!(calls(), [(FRONT_PID, false)]);

    // 读第一次的时候，用户进了密码框，或判断不了。
    for state in [SecureInput::Active, SecureInput::Unknown] {
        let status = h.status.clone();
        h.selection.during_read.set(move || *status.secure_input.lock().unwrap() = state);
        assert_eq!(h.live.focus_for_opening().await.selected_text, None);
        assert_eq!(calls(), [(FRONT_PID, false)]);
        *h.status.secure_input.lock().unwrap() = SecureInput::Inactive;
    }
}

#[tokio::test(start_paused = true)]
async fn an_app_that_does_not_answer_leaves_only_its_name() {
    let h = Harness::plain();
    let (hang, wait) = Hang::new();
    h.selection.during_read.set(wait);
    let live = h.live.clone();
    let focus = tokio::spawn(async move { live.focus_for_opening().await });
    hang.entered.await.unwrap();
    tokio::time::advance(FOCUS_LIMIT).await;
    let focus = focus.await.unwrap();
    assert_eq!(focus.app_name.as_deref(), Some("Editor"));
    assert_eq!((focus.window_title, focus.selected_text), (None, None));
    // 没有回应的应用也不去复制。
    assert_eq!(*h.selection.calls.lock().unwrap(), [(FRONT_PID, false)]);
}

/// 复制卡住时，面板不会一直等下去，已经读到的标题照常给出。
#[tokio::test(start_paused = true)]
async fn a_copy_that_hangs_only_costs_the_selection() {
    let h = Harness::plain();
    *h.selection.selected.lock().unwrap() = None;
    *h.selection.copyable.lock().unwrap() = Some("copied".into());
    let (hang, wait) = Hang::new();
    let selection = h.selection.clone();
    h.selection.during_read.set(move || selection.during_read.set(wait));
    let live = h.live.clone();
    let focus = tokio::spawn(async move { live.focus_for_opening().await });
    hang.entered.await.unwrap();
    tokio::time::advance(OPENING_LIMIT).await;
    let focus = focus.await.unwrap();
    assert_eq!((focus.window_title.as_deref(), focus.selected_text), (Some("Draft.md"), None));
    assert_eq!(*h.selection.calls.lock().unwrap(), [(FRONT_PID, false), (FRONT_PID, true)]);
}

/// 准备会改变目标应用的状态：不允许读取的应用不碰。
#[tokio::test(start_paused = true)]
async fn every_app_that_comes_to_the_front_is_prepared_except_excluded_ones() {
    let h = Harness::plain();
    let settle = async || h.pass(1).await;
    settle().await;
    for app in [app("Browser", 8), app("Passwords", 9), app("Vault", 10), app("Amai", OWN_PID), app("Mail", 11)] {
        h.frontmost.activate(app);
        settle().await;
    }
    assert_eq!(*h.selection.prepared.lock().unwrap(), [FRONT_PID, 8, 11]);
    // 换了规则之后按新的来。
    h.live.set_rules(ExclusionRules::new(ExcludedApps::new([], ["Mail"]), Vec::new(), true, [""; 0]));
    h.frontmost.activate(app("Mail", 11));
    settle().await;
    assert_eq!(h.selection.prepared.lock().unwrap().len(), 3);
}
