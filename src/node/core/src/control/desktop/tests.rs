use amai_contract::hub::{ClickInput, InputAction, KeyInput, PointerButton, ScrollInput, TypeInput};
use tokio_util::sync::CancellationToken;

use super::super::testing::{DISPLAY, FakeScreen, app, excluding, window};
use super::*;
use crate::geometry::{DisplayGeometry, Rect};
use crate::image::PixelImage;
use crate::perception::live::FocusSnapshot;
use crate::perception::windows::WindowPrivacyRule;

struct Rig {
    screen: Arc<FakeScreen>,
    desktop: Desktop,
}

fn rig() -> Rig {
    let screen = FakeScreen::new();
    Rig { desktop: screen.desktop(), screen }
}

fn input(screenshot: &str, input: impl Into<Input>) -> InputAction {
    InputAction { screenshot_id: screenshot.into(), input: Some(input.into()), ..Default::default() }
}

fn click(screenshot: &str, x: i32, y: i32) -> InputAction {
    input(screenshot, ClickInput { x, y, count: 1, button: PointerButton::Left.into(), ..Default::default() })
}

fn typing(screenshot: &str, text: &str) -> InputAction {
    input(screenshot, TypeInput { text: text.into(), ..Default::default() })
}

fn key(screenshot: &str, keys: &str) -> InputAction {
    input(screenshot, KeyInput { keys: keys.into(), ..Default::default() })
}

impl Rig {
    async fn perform(&self, action: InputAction) -> Result<hub::DeviceScreenshot, Failure> {
        self.desktop.perform(&action, &Scope::new(CancellationToken::new())).await
    }

    /// 被拒绝，而且什么都没有输入。
    #[track_caller]
    fn refused(&self, action: InputAction, reason: Reason) -> impl Future<Output = ()> + '_ {
        let caller = std::panic::Location::caller();
        async move {
            let before = self.screen.posted();
            let refused = self.perform(action).await.map_err(|failure| failure.reason);
            assert_eq!(refused.map(|_| "done"), Err(reason), "{caller}");
            assert_eq!(self.screen.posted(), before, "{caller}");
        }
    }

    async fn screenshot(&self) -> hub::DeviceScreenshot {
        self.desktop.screenshot().await.unwrap()
    }

    async fn unreadable(&self) -> Reason {
        self.desktop.screenshot().await.unwrap_err().reason
    }
}

#[tokio::test]
async fn a_screenshot_is_scaled_to_what_models_see_and_positions_map_back_to_the_screen() {
    let rig = rig();
    let shot = rig.screenshot().await;
    assert_eq!((shot.width, shot.height, &*shot.app_name, &*shot.window_title), (1516, 758, "Notes", "Plan"));
    let image = pixels::decode_jpeg(&shot.jpeg).unwrap();
    assert_eq!((image.width(), image.height()), (1516, 758));

    // 显示器在主屏的左边，坐标是负的；Notes 在这个位置，Amai 的面板虽然盖着它，但会让开。
    let after = rig.perform(click(&shot.id, 0, 100)).await.unwrap();
    assert_ne!(after.id, shot.id);
    let place = ClickInput { x: 758, y: 379, ..Default::default() };
    rig.perform(input(&after.id, ClickInput { count: 2, ..place.clone() })).await.unwrap();
    let right = ClickInput { count: 9, button: PointerButton::Right.into(), ..place };
    rig.perform(input(&after.id, right)).await.unwrap();
    let scroll = ScrollInput { x: 1515, y: 757, delta_y: 5, delta_x: -2, ..Default::default() };
    rig.perform(input(&after.id, scroll)).await.unwrap();
    let expected = ["Left×1 at -1999,232", "Left×2 at -999,600", "Right×3 at -999,600", "scroll -2,5 at 0,1099"];
    let expected: Vec<&str> = expected.into_iter().flat_map(|act| ["make way", act, "come back"]).collect();
    assert_eq!(rig.screen.posted(), expected);
    rig.refused(click(&after.id, 1516, 0), Reason::Unspecified).await;
    rig.refused(click(&after.id, -1, 0), Reason::Unspecified).await;
}

#[test]
fn small_screens_are_sent_as_they_are() {
    let jpeg = pixels::encode_jpeg(&PixelImage::filled(1200, 800, [9; 3]), 80).unwrap();
    let same = fitted(jpeg.clone(), MODEL_AREA, MODEL_EDGE).unwrap();
    assert_eq!(same, (jpeg.clone(), 1200, 800));
    let (_, width, height) = fitted(jpeg, MODEL_AREA, 600.0).unwrap();
    assert_eq!((width, height), (600, 400));
    // 上限是长边的，竖着的屏幕也一样。
    let portrait = pixels::encode_jpeg(&PixelImage::filled(1080, 1920, [9; 3]), 80).unwrap();
    let (_, width, height) = fitted(portrait, MODEL_AREA, MODEL_EDGE).unwrap();
    assert!(height <= 1568 && f64::from(width * height) <= MODEL_AREA, "{width}×{height}");
}

const MAIL: Rect = Rect::new(-600.0, 300.0, 500.0, 500.0);

#[tokio::test]
async fn a_position_is_refused_when_the_window_there_changed_since_the_screenshot() {
    let rig = rig();
    let shot = rig.screenshot().await;
    let action = click(&shot.id, 1200, 400);
    let original = rig.screen.scene().windows;
    let mail = window(20, 13, Some("com.apple.mail"), MAIL);

    rig.screen.change(|scene| scene.windows.insert(1, mail.clone()));
    rig.refused(action.clone(), Reason::StaleScreenshot).await;
    // 换到下面、被挡住的窗口不影响。
    rig.screen.change(|scene| scene.windows = [original.clone(), vec![mail]].concat());
    rig.perform(action.clone()).await.unwrap();
    // 盖着一层菜单时，那一层也要一样。
    let menu = window(21, 11, Some("com.apple.Safari"), Rect::new(-600.0, 400.0, 300.0, 300.0));
    rig.screen.change(|scene| {
        scene.windows = original.clone();
        scene.windows.insert(0, RawWindow { layer: 101, ..menu });
    });
    rig.refused(action.clone(), Reason::StaleScreenshot).await;
    rig.screen.change(|scene| {
        scene.windows = original.clone();
        scene.windows[2].frame.x += 40.0;
    });
    rig.refused(action.clone(), Reason::StaleScreenshot).await;
    rig.screen.change(|scene| {
        scene.windows = original;
        scene.displays = vec![DisplayGeometry { bounds: Rect::new(0.0, 0.0, 2000.0, 1000.0), ..DISPLAY }];
    });
    rig.refused(action, Reason::StaleScreenshot).await;
}

#[tokio::test]
async fn a_transparent_layer_over_everything_does_not_hide_what_changed_below_it() {
    let rig = rig();
    let overlay = RawWindow { layer: 25, ..window(30, 14, Some("com.example.overlay"), DISPLAY.bounds) };
    rig.screen.change(|scene| scene.windows.insert(0, overlay));
    let shot = rig.screenshot().await;
    rig.perform(click(&shot.id, 1200, 400)).await.unwrap();
    rig.screen.change(|scene| scene.windows.insert(1, window(20, 13, Some("com.apple.mail"), MAIL)));
    rig.refused(click(&shot.id, 1200, 400), Reason::StaleScreenshot).await;
}

#[tokio::test]
async fn screenshots_are_forgotten_after_a_while() {
    let rig = rig();
    rig.refused(click("unknown", 1, 1), Reason::StaleScreenshot).await;
    let shot = rig.screenshot().await;
    rig.screen.clock.advance(ScreenshotLedger::LIFETIME + Duration::from_secs(1));
    rig.refused(click(&shot.id, 1200, 400), Reason::StaleScreenshot).await;
    let first = rig.screenshot().await;
    for _ in 0..ScreenshotLedger::CAPACITY {
        rig.screenshot().await;
    }
    rig.refused(click(&first.id, 1200, 400), Reason::StaleScreenshot).await;
}

#[tokio::test]
async fn typing_goes_to_the_window_in_the_screenshot_or_nowhere() {
    let rig = rig();
    let shot = rig.screenshot().await;
    let shot = rig.perform(typing(&shot.id, "你好\n")).await.unwrap();
    let shot = rig.perform(key(&shot.id, "cmd+s")).await.unwrap();
    let expected = [r#"Text("你好") into 10"#, "Key(Return) into 10", "Character('s') into 10"];
    assert_eq!(rig.screen.posted(), expected);

    let id = &*shot.id;
    rig.refused(key(id, "hyper+q"), Reason::Unspecified).await;
    rig.refused(typing(id, "rm\u{202E}x"), Reason::Blocked).await;
    for (error, reason) in [
        (InputError::NoSuchKey, Reason::Unspecified),
        (InputError::MorePrivileged, Reason::Blocked),
        (InputError::Elsewhere, Reason::StaleScreenshot),
    ] {
        rig.screen.change(|scene| scene.input_error = Some(error));
        rig.refused(key(id, "cmd+s"), reason).await;
    }
    rig.screen.change(|scene| {
        scene.input_error = None;
        scene.yields_keyboard = false;
    });
    rig.refused(typing(id, "x"), Reason::Blocked).await;
    for secure_input in [SecureInput::Active, SecureInput::Unknown] {
        rig.screen.change(|scene| {
            scene.yields_keyboard = true;
            scene.secure_input = secure_input;
        });
        rig.refused(typing(id, "x"), Reason::Blocked).await;
    }
    rig.screen.change(|scene| {
        scene.secure_input = SecureInput::Inactive;
        scene.front = Some(app("Safari", "com.apple.Safari", 11));
    });
    rig.refused(typing(id, "x"), Reason::StaleScreenshot).await;
    // 同一个应用里换了窗口（例如弹出一个确认框）。
    let dialog = window(22, 10, Some("com.apple.Notes"), Rect::new(-1800.0, 400.0, 300.0, 120.0));
    rig.screen.change(|scene| {
        scene.front = Some(app("Notes", "com.apple.Notes", 10));
        scene.windows.insert(1, dialog);
    });
    rig.refused(typing(id, "x"), Reason::StaleScreenshot).await;
}

#[tokio::test]
async fn typing_stops_when_the_keyboard_moves_to_another_application() {
    let rig = rig();
    let shot = rig.screenshot().await;
    rig.screen.change(|scene| scene.switches_after = Some(2));
    let failure = rig.perform(typing(&shot.id, "a\nb")).await.unwrap_err();
    assert!(failure.message.contains("part way"), "{failure:?}");
    assert_eq!(rig.screen.posted(), [r#"Text("a") into 10"#, "Key(Return) into 10"]);
}

/// 批准的按钮在自己的窗口上：让不开就不能点。
#[tokio::test]
async fn nothing_is_clicked_when_our_own_windows_stay_in_the_way() {
    let rig = rig();
    let shot = rig.screenshot().await;
    rig.screen.change(|scene| scene.makes_way = false);
    let failure = rig.perform(click(&shot.id, 0, 100)).await.unwrap_err();
    assert_eq!(failure.reason, Reason::Blocked);
    assert_eq!(rig.screen.posted(), ["make way", "come back"]);

    // 让开了，但会收到点击的还是自己的窗口（系统替我们开的对话框）。
    rig.screen.change(|scene| {
        scene.makes_way = true;
        scene.input_error = Some(InputError::OwnWindow);
        scene.posted.clear();
    });
    let failure = rig.perform(click(&shot.id, 0, 100)).await.unwrap_err();
    assert_eq!(failure.reason, Reason::Blocked);
    assert_eq!(rig.screen.posted(), ["make way", "come back"]);
}

#[tokio::test]
async fn nothing_is_entered_into_windows_that_run_commands_but_scrolling_them_is_fine() {
    let rig = rig();
    rig.screen.change(|scene| {
        scene.front = Some(app("Terminal", "com.apple.Terminal", 12));
        let app_id = Some("com.apple.Terminal".into());
        scene.focus = FocusSnapshot { app_id, pid: Some(12), ..scene.focus.clone() };
        // 菜单栏属于窗口服务器，查不到应用：终端在前台时，它的"编辑 > 粘贴"也不行。
        let menu_bar = window(40, 1, None, Rect::new(-2000.0, 100.0, 2000.0, 30.0));
        scene.windows.insert(0, RawWindow { layer: 24, ..menu_bar });
    });
    let shot = rig.screenshot().await;
    rig.refused(typing(&shot.id, "rm -rf ~\n"), Reason::Blocked).await;
    rig.refused(key(&shot.id, "return"), Reason::Blocked).await;
    rig.refused(click(&shot.id, 1350, 720), Reason::Blocked).await;
    rig.refused(click(&shot.id, 100, 5), Reason::Blocked).await;
    let scroll = ScrollInput { x: 1350, y: 720, delta_y: 3, ..Default::default() };
    rig.perform(input(&shot.id, scroll)).await.unwrap();
    // 点别的应用的窗口可以：就这样换过去。
    rig.perform(click(&shot.id, 1200, 400)).await.unwrap();
    rig.screen.change(|scene| scene.front = Some(app("Notes", "com.apple.Notes", 10)));
    rig.perform(click(&shot.id, 100, 5)).await.unwrap();
}

/// 资源管理器的地址栏与"运行"对话框会执行打进去的命令；点击照常。
#[tokio::test]
async fn the_windows_shell_takes_clicks_but_no_keys() {
    let rig = rig();
    rig.screen.change(|scene| {
        scene.front = Some(app("Explorer", "explorer.exe", 10));
        scene.windows[1].app_id = Some("explorer.exe".into());
        scene.focus.app_id = Some("explorer.exe".into());
    });
    let shot = rig.screenshot().await;
    rig.refused(typing(&shot.id, "cmd\n"), Reason::Blocked).await;
    rig.refused(key(&shot.id, "return"), Reason::Blocked).await;
    rig.perform(click(&shot.id, 0, 100)).await.unwrap();
}

#[tokio::test]
async fn system_dialogs_excluded_windows_and_a_locked_screen_are_off_limits() {
    let rig = rig();
    let shot = rig.screenshot().await;
    let original = rig.screen.scene();
    let restore = || rig.screen.change(|scene| *scene = original.clone());
    let id = &*shot.id;
    // 对话框在屏幕的任何地方，都不能按回车替用户回答它，也不能点别处。
    for dialog in ["com.apple.SecurityAgent", "com.apple.coreservices.uiagent", "consent.exe"] {
        restore();
        let dialog = window(50, 60, Some(dialog), Rect::new(-100.0, 200.0, 90.0, 60.0));
        rig.screen.change(|scene| scene.windows.insert(0, RawWindow { layer: 8, ..dialog }));
        rig.refused(key(id, "return"), Reason::Blocked).await;
        rig.refused(click(id, 1200, 400), Reason::Blocked).await;
    }
    // 被隐私规则排除的窗口与应用。
    restore();
    rig.screen.change(|scene| scene.privacy = excluding(&["com.apple.Safari"]));
    rig.refused(click(id, 1200, 400), Reason::Blocked).await;
    let rule = WindowPrivacyRule { app_id: None, title_contains: "Plan".into() };
    rig.screen.change(|scene| {
        scene.privacy = WindowPrivacyPolicy { rules: vec![rule], ..excluding(&[]) };
        scene.windows[1].title = Some("Plan".into());
    });
    rig.refused(typing(id, "x"), Reason::Blocked).await;
    rig.screen.change(|scene| scene.privacy = excluding(&["com.apple.Notes"]));
    rig.refused(click(id, 1200, 400), Reason::Blocked).await;
    // 普通窗口查不到属于谁。
    restore();
    rig.screen.change(|scene| scene.windows[2].is_owner_known = false);
    rig.refused(click(id, 1200, 400), Reason::Blocked).await;

    restore();
    rig.screen.change(|scene| scene.locked = true);
    rig.refused(click(id, 1200, 400), Reason::Blocked).await;
    assert_eq!(rig.unreadable().await, Reason::Blocked);
}

#[tokio::test]
async fn why_the_screen_could_not_be_read() {
    let rig = rig();
    for (error, reason) in [
        (LiveContextError::Blocked("excludedApp".into()), Reason::Blocked),
        (LiveContextError::ScreenRecordingDenied, Reason::PermissionMissing),
        (LiveContextError::Unavailable("x".into()), Reason::Unspecified),
    ] {
        rig.screen.change(|scene| scene.unreadable = Some(error));
        assert_eq!(rig.unreadable().await, reason);
    }
    rig.screen.change(|scene| {
        scene.unreadable = None;
        scene.focus.app_id = Some("com.1password.1password".into());
    });
    assert_eq!(rig.unreadable().await, Reason::Blocked);
    rig.screen.change(|scene| {
        scene.focus.app_id = Some("com.apple.Notes".into());
        scene.displays.clear();
    });
    assert_eq!(rig.unreadable().await, Reason::Unspecified);
}

#[tokio::test]
async fn input_that_was_made_is_never_reported_as_not_made() {
    let rig = rig();
    let shot = rig.screenshot().await;
    rig.screen.change(|scene| scene.unreadable = Some(LiveContextError::Blocked("excludedApp".into())));
    let after = rig.perform(click(&shot.id, 1200, 400)).await.unwrap();
    assert!(after.id.is_empty() && after.jpeg.is_empty());
    assert!(rig.screen.posted().contains(&"Left×1 at -416,628".to_owned()));
}

#[tokio::test]
async fn titles_and_secrets_leave_the_device_only_after_the_gate() {
    let rig = rig();
    let secret = format!("sk-ant-api03-{}", "A".repeat(40));
    rig.screen.change(|scene| scene.focus.window_title = Some(format!("key {secret}")));
    let plain = rig.screenshot().await;
    assert!(!plain.window_title.is_empty() && !plain.window_title.contains(&secret));
    // 截图上的凭据所在的行涂黑。
    let black = |shot: &hub::DeviceScreenshot| {
        let image = pixels::decode_jpeg(&shot.jpeg).unwrap();
        let row = image.row(image.height() * 15 / 100);
        row.as_chunks::<4>().0.iter().filter(|pixel| pixel[..3].iter().all(|value| *value < 40)).count()
    };
    assert_eq!(black(&plain), 0);
    rig.screen.change(|scene| scene.lines = vec![secret]);
    assert!(black(&rig.screenshot().await) > 200);
}
