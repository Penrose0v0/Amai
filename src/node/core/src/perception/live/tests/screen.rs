//! 截图：什么时候用后台刚截过的画面，截窗口还是整屏。

use std::time::Duration;

use super::super::ScreenScope::{Desktop, FocusedWindow};
use super::super::fixtures::*;
use super::super::{LiveContextError, TEXT_IMAGE_HEIGHT};
use super::unavailable;
use crate::image::PixelImage;
use crate::perception::capturer::CaptureObserver;
use crate::perception::windows::fixtures::{DESKTOP, GREEN, MAIN, RED, SECRET, SIDE};
use crate::platform::{ScreenCaptureError, WindowListSnapshot};

#[tokio::test(start_paused = true)]
async fn a_fresh_background_frame_is_reused_and_a_stale_one_is_not() {
    let h = Harness::plain();
    let captured_at = h.now();
    h.background_capture(desktop(GREEN, DESKTOP), None).await;
    h.pass(1).await;
    let reused = h.read_screen(Desktop).await.unwrap();
    assert!(reused.reused_background_frame);
    assert_eq!((reused.captured_at, h.screen.calls()), (captured_at, (0, 0)));
    assert!(count_near(&decode(&reused.jpeg), GREEN) > 0);

    h.pass(5).await;
    let fresh = h.read_screen(Desktop).await.unwrap();
    assert!(!fresh.reused_background_frame);
    assert_eq!((fresh.captured_at, h.screen.calls()), (h.now(), (1, 0)));
    assert!(count_near(&decode(&fresh.jpeg), RED) > 0);
    {
        // 密码管理器与 Amai 自己的窗口交给系统去掉。
        let requests = h.screen.display_requests.lock().unwrap();
        let excluded: Vec<_> = requests[0].excluded_app_ids.iter().map(String::as_str).collect();
        assert_eq!(excluded, ["com.example.amai", "com.example.passwords"]);
        assert_eq!(requests[0].frontmost_pid, Some(FRONT_PID));
    }

    // 现截的那一张随后也可以用。
    assert!(h.read_screen(Desktop).await.unwrap().reused_background_frame);
    assert_eq!(h.screen.calls(), (1, 0));
}

#[tokio::test(start_paused = true)]
async fn a_frame_that_no_longer_shows_what_the_user_sees_is_not_reused() {
    let h = Harness::plain();
    h.background_capture(desktop(GREEN, DESKTOP), None).await;
    h.frontmost.activate(app("Browser", 8));
    assert!(!h.read_screen(Desktop).await.unwrap().reused_background_frame);

    // 后台这一次因为隐私规则没有截：上一张也不能再当作现在的。
    h.background_capture(desktop(GREEN, DESKTOP), None).await;
    h.live.did_not_capture();
    assert!(!h.read_screen(Desktop).await.unwrap().reused_background_frame);

    // 系统时间往回调了：分不清那一张是多久之前的。
    h.background_capture(desktop(GREEN, DESKTOP), None).await;
    h.clock.set_now(h.now() - Duration::from_secs(60));
    assert!(!h.read_screen(Desktop).await.unwrap().reused_background_frame);
}

/// 要了一张很小的图之后，留下来的那一张仍然够用来识别文字。
#[tokio::test(start_paused = true)]
async fn a_small_picture_is_scaled_down_from_a_frame_that_can_still_be_read() {
    let h = Harness::plain();
    let small = decode(&h.live.screen(Desktop, MAX_AGE, 200).await.unwrap().jpeg);
    assert_eq!((small.width(), small.height()), (250, 200));
    assert_eq!(h.screen.display_requests.lock().unwrap()[0].target_height, TEXT_IMAGE_HEIGHT);
    let full = h.read_screen(Desktop).await.unwrap();
    assert!(full.reused_background_frame);
    assert_eq!(decode(&full.jpeg).height(), 800);
}

#[tokio::test(start_paused = true)]
async fn the_latest_frame_is_released_soon_after_it_was_captured() {
    let h = Harness::plain();
    h.background_capture(desktop(GREEN, DESKTOP), None).await;
    h.pass(3).await;
    h.background_capture(desktop(GREEN, DESKTOP), None).await;
    h.pass(3).await;
    // 前一张的期限到了，不影响后来的这一张。
    assert!(h.live.state().latest.is_some());
    h.pass(3).await;
    assert!(h.live.state().latest.is_none());
}

#[tokio::test(start_paused = true)]
async fn the_front_window_is_captured_on_its_own_when_there_is_one() {
    let h = Harness::new(&[front("Report.md"), other("Notes")], rules(vec![]));
    let window = h.live.screen(FocusedWindow, MAX_AGE, 400).await.unwrap();
    assert_eq!((window.scope, window.app_id.as_deref()), (FocusedWindow, Some("com.example.editor")));
    assert_eq!(*h.screen.window_requests.lock().unwrap(), [(FRONT_ID, 400)]);
    let image = decode(&window.jpeg);
    assert_eq!((image.width(), image.height()), (300, 400));
    assert_eq!(count_near(&image, RED), 300 * 400);

    // 截不到、截的时候关掉了、本来就没有窗口：给整屏。
    type Change = fn(&Harness);
    let cases: [(&str, Change); 4] = [
        ("not found", |h| *h.screen.window.lock().unwrap() = None),
        ("failed", |h| *h.screen.window_error.lock().unwrap() = Some(ScreenCaptureError::Failed("gone".into()))),
        ("closed", |h| {
            let windows = h.windows.clone();
            h.screen.during_capture.set(move || windows.set(Ok(list(&[other("Notes")]))));
        }),
        ("no window", |h| h.windows.set(Ok(list(&[other("Notes")])))),
    ];
    for (name, change) in cases {
        let h = Harness::new(&[front("Report.md"), other("Notes")], rules(vec![]));
        change(&h);
        let shot = h.read_screen(FocusedWindow).await.unwrap();
        assert_eq!((shot.scope, h.screen.calls().0), (Desktop, 1), "{name}");
    }
}

/// 启动时 Amai 自己在前台，用户还没有切换过应用。
#[tokio::test(start_paused = true)]
async fn the_whole_screen_can_be_read_before_any_app_is_known() {
    let h = Harness::with_app(app("Amai", OWN_PID), &[front("Draft.md")], rules(vec![]));
    let shot = h.read_screen(FocusedWindow).await.unwrap();
    assert_eq!((shot.scope, shot.reused_background_frame, shot.app_id), (Desktop, false, None));
    assert!(h.read_screen(Desktop).await.unwrap().reused_background_frame);
    let focus = h.live.focus_for_opening().await;
    assert_eq!((focus.pid, focus.window_title, focus.selected_text), (None, None, None));
    assert!(h.selection.calls.lock().unwrap().is_empty());
}

#[tokio::test(start_paused = true)]
async fn the_display_the_user_is_working_on_is_the_one_returned() {
    let h = Harness::plain();
    let windows = vec![front("Draft.md")];
    h.windows.set(Ok(WindowListSnapshot { windows, displays: vec![MAIN, SIDE] }));
    let side = PixelImage::filled(800, 600, GREEN);
    *h.screen.displays.lock().unwrap() = vec![(1, desktop(RED, DESKTOP)), (2, side)];
    *h.screen.focus.lock().unwrap() = Some(2);
    let image = decode(&h.read_screen(Desktop).await.unwrap().jpeg);
    assert_eq!((image.width(), image.height()), (800, 600));
}

#[tokio::test(start_paused = true)]
async fn failures_are_told_apart() {
    for (error, expected) in [
        (ScreenCaptureError::PermissionDenied, Err(LiveContextError::ScreenRecordingDenied)),
        (ScreenCaptureError::NoDisplay, unavailable("no display")),
        (ScreenCaptureError::Failed("details".into()), unavailable("capture failed")),
    ] {
        let h = Harness::plain();
        *h.screen.error.lock().unwrap() = Some(error);
        assert_eq!(h.read_screen(Desktop).await, expected);
    }
    // 权限在截图时才发现没有：窗口也不退回整屏。
    let h = Harness::plain();
    *h.screen.window_error.lock().unwrap() = Some(ScreenCaptureError::PermissionDenied);
    assert_eq!(h.read_screen(FocusedWindow).await, Err(LiveContextError::ScreenRecordingDenied));
    assert_eq!(h.screen.calls().0, 0);
}

/// 没有规则命中时画面原样，窗口清单也不多读：截图前后各一次，用现成的画面时不读，读焦点时一次。
#[tokio::test(start_paused = true)]
async fn nothing_is_changed_or_read_twice_when_no_rule_matches() {
    let unrelated = rules(vec![title_rule(Some("com.example.editor"), "payroll")]);
    let h = Harness::new(&[front("Report.md"), other("Notes")], unrelated);
    let calls = |expected: usize| assert_eq!(h.windows.calls(), expected);
    let image = decode(&h.read_screen(Desktop).await.unwrap().jpeg);
    assert!(count_near(&image, SECRET) > 300 * 300 * 98 / 100 && count_near(&image, RED) > 600 * 800 * 98 / 100);
    calls(2);
    assert!(h.read_screen(Desktop).await.unwrap().reused_background_frame);
    calls(2);
    h.read_screen(FocusedWindow).await.unwrap();
    calls(4);
    h.live.focus().await;
    calls(5);
}
