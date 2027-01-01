//! 截图与窗口清单在真实桌面上的行为。需要已登录的桌面，所以缺省跳过；SSH 会话里没有桌面，结果无效。
//!
//! 在测试机上：`cargo test -p amai-node-platform --test win_screen_desktop -- --ignored --test-threads 1`
//!
//! 能用自己窗口的画面核对的就不截整屏。必须截整屏的几项（`whole_display` 开头）要求幕布前面没有别的窗口：
//! 一直停着不走的系统通知会让它们失败，那时没有截图，结论是“没有验证”。
#![cfg(windows)]

mod win_screen_fixture;

use std::time::{Duration, Instant};

use amai_node_core::geometry::Rect;
use amai_node_core::image::PixelImage;
use amai_node_core::perception::privacy::{ExcludedApps, ExclusionRules};
use amai_node_core::perception::windows::{WindowFilter, WindowInventory, WindowPrivacyRule};
use amai_node_core::platform::{
    ExcludedWindow, ExclusionPlan, RawWindow, ScreenCapture, ScreenCaptureError, ScreenCaptureRequest, ScreenSource,
    VisibleWindow,
};
use amai_node_platform::windows::screen::GraphicsCapture;
use futures::executor::block_on;
use win_screen_fixture::{
    CURTAIN, Color, Fill, GREEN, RED, Spec, Stage, Window, coordinate_color, mismatches, pixel, visible,
};
use windows::Win32::Foundation::COLORREF;
use windows::Win32::Graphics::Gdi::{CreateRoundRectRgn, SetWindowRgn};
use windows::Win32::UI::WindowsAndMessaging::{
    LWA_ALPHA, SW_MAXIMIZE, SW_MINIMIZE, SetLayeredWindowAttributes, SetWindowDisplayAffinity, ShowWindow,
    WDA_EXCLUDEFROMCAPTURE, WDA_MONITOR, WM_MOUSEMOVE, WS_CAPTION, WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW,
    WS_EX_TOPMOST, WS_EX_TRANSPARENT, WS_OVERLAPPEDWINDOW, WS_POPUP, WS_SYSMENU,
};

const BLACK: Color = [0, 0, 0];
const FULL: u32 = 2160;

fn capture(stage: &Stage, source: &GraphicsCapture, exclusions: ExclusionPlan) -> ScreenCapture {
    // 要排除什么的时候，画面由我们自己的窗口拼成，不会带进别的内容。
    if exclusions.excluded_windows.is_empty() {
        stage.assert_only_ours();
    }
    let request = ScreenCaptureRequest {
        exclusions,
        target_height: FULL,
        frontmost_pid: Some(std::process::id()),
        ..ScreenCaptureRequest::default()
    };
    block_on(source.capture_displays(request)).expect("capture")
}

/// 一个并不存在的被排除窗口：只为让那块屏幕走拼接。
fn excluded(frame: Rect) -> Vec<ExcludedWindow> {
    vec![ExcludedWindow { window_id: 0, frame }]
}

/// 主屏的画面。主屏从 (0, 0) 开始，画面坐标就是全局坐标。
fn main_display(stage: &Stage, capture: &ScreenCapture) -> PixelImage {
    let displays = stage.snapshot().displays;
    let main = displays.iter().find(|display| display.bounds.x == 0.0 && display.bounds.y == 0.0).unwrap();
    let frame = capture.frames.iter().find(|frame| frame.display_id == main.display_id).unwrap();
    assert_eq!((frame.image.width(), frame.image.height()), (stage.width, stage.height));
    frame.image.clone()
}

fn count(image: &PixelImage, color: Color) -> usize {
    let whole = (0, 0, image.width() as usize, image.height() as usize);
    whole.2 * whole.3 - mismatches(image, whole, |_, _| color)
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn whole_display_is_captured_pixel_for_pixel() {
    let stage = Stage::set();
    let _window = Window::open(Spec { frame: (300, 200, 701, 503), ..Spec::default() });
    let result = capture(&stage, &GraphicsCapture::new(), ExclusionPlan::default());
    let image = main_display(&stage, &result);
    let inside = mismatches(&image, (300, 200, 1001, 703), |x, y| coordinate_color(x - 300, y - 200));
    assert_eq!(inside, 0);
    assert_eq!(mismatches(&image, (0, 0, 1200, 200), |_, _| CURTAIN), 0);
    assert_eq!(result.focus_display_id, result.frames.first().map(|frame| frame.display_id));
}

/// 用户加了一条规则（标题包含 `title`）之后，核心由窗口清单算出的范围。只看自己的窗口：幕布后面用户的窗口也在清单里。
fn plan_with_a_rule(stage: &Stage, title: &str) -> ExclusionPlan {
    let rule = WindowPrivacyRule { app_id: None, title_contains: title.into() };
    let rules = ExclusionRules::new(ExcludedApps::default(), vec![rule], true, ["Amai.exe"]);
    let (own, filter) = (std::process::id(), WindowFilter::default());
    let mut snapshot = stage.snapshot();
    snapshot.windows.retain(|window| window.pid == own);
    WindowInventory::build(&snapshot, Some(own), &filter, &rules.windows, false).exclusion_plan()
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn excluded_windows_never_reach_the_image() {
    let stage = Stage::set();
    // 从后到前：被遮住一角的允许窗口、被排除的窗口、盖在它上面的允许窗口。
    let below = Window::open(Spec { title: "Below", frame: (200, 200, 400, 300), ..Spec::default() });
    let secret = Window::open(Spec {
        title: "Minutes ＳＥＣＲＥＴ",
        frame: (500, 400, 400, 300),
        fill: Fill::Solid(RED),
        ..Spec::default()
    });
    let above = Window::open(Spec { title: "Above", frame: (700, 600, 500, 300), ..Spec::default() });
    let source = GraphicsCapture::new();
    let alone = block_on(source.capture_window(secret.id(), FULL)).unwrap().expect("on screen");
    assert_eq!(count(&alone, RED), 400 * 300, "nothing but the plan keeps it out");

    let ours = stage.ours();
    let titles: Vec<_> = ours.iter().map(|window| window.title.as_deref().unwrap()).collect();
    assert_eq!(titles, ["Above", "Minutes ＳＥＣＲＥＴ", "Below"], "front to back");
    let listed = |window: &Window| stage.listed(window);
    let plan = ExclusionPlan {
        excluded_windows: vec![ExcludedWindow { window_id: secret.id(), frame: Rect::new(500.0, 400.0, 400.0, 300.0) }],
        allowed: vec![
            visible(&listed(&above), &[Rect::new(700.0, 600.0, 500.0, 300.0)]),
            visible(&listed(&below), &[Rect::new(200.0, 200.0, 400.0, 200.0), Rect::new(200.0, 400.0, 300.0, 100.0)]),
        ],
    };
    assert_eq!(listed(&secret).frame, Rect::new(500.0, 400.0, 400.0, 300.0));
    assert_eq!(plan_with_a_rule(&stage, "secret"), plan);
    let image = main_display(&stage, &capture(&stage, &source, plan));
    assert_eq!(count(&image, RED), 0);
    assert_eq!(mismatches(&image, (700, 600, 1200, 900), |x, y| coordinate_color(x - 700, y - 600)), 0);
    assert_eq!(mismatches(&image, (200, 200, 600, 400), |x, y| coordinate_color(x - 200, y - 200)), 0);
    assert_eq!(mismatches(&image, (200, 400, 500, 500), |x, y| coordinate_color(x - 200, y - 200)), 0);
    // 被排除窗口的位置、没有允许的窗口的地方都是黑的。
    assert_eq!(mismatches(&image, (500, 400, 900, 600), |_, _| BLACK), 0);
    assert_eq!(count(&image, CURTAIN), 0);
}

/// 盖住它的窗口可能背景透明，从清单里看不出来：完全盖住的也不能用整屏的画面。
#[test]
#[ignore = "needs a signed-in desktop"]
fn a_completely_covered_excluded_window_keeps_the_display_composed() {
    let stage = Stage::set();
    let secret =
        Window::open(Spec { title: "Secret", frame: (400, 300, 200, 150), fill: Fill::Solid(RED), ..Spec::default() });
    let _cover = Window::open(Spec { title: "Cover", frame: (300, 200, 500, 400), ..Spec::default() });
    let plan = plan_with_a_rule(&stage, "secret");
    assert_eq!(plan.excluded_windows.iter().map(|window| window.window_id).collect::<Vec<_>>(), [secret.id()]);
    let image = main_display(&stage, &capture(&stage, &GraphicsCapture::new(), plan));
    assert_eq!(mismatches(&image, (300, 200, 800, 600), |x, y| coordinate_color(x - 300, y - 200)), 0);
    // 整屏的画面里会有幕布。
    assert_eq!(count(&image, CURTAIN) + count(&image, RED), 0);
}

/// 逐个打开带系统边框的几种窗口，`check` 得到拼出来的画面与窗口在里面的范围（左、上、右、下）。
fn with_framed_windows(
    stage: &Stage,
    source: &GraphicsCapture,
    check: impl Fn(&str, &Window, &PixelImage, (usize, usize, usize, usize)),
) {
    let kinds = [
        ("Normal", WS_OVERLAPPEDWINDOW, WS_EX_TOPMOST),
        ("Tool", WS_POPUP | WS_CAPTION | WS_SYSMENU, WS_EX_TOPMOST | WS_EX_TOOLWINDOW),
        ("Maximized", WS_OVERLAPPEDWINDOW, WS_EX_TOPMOST),
    ];
    for (title, style, ex_style) in kinds {
        let window = Window::open(Spec { title, style, ex_style, frame: (240, 180, 703, 501), ..Spec::default() });
        if title == "Maximized" {
            // SAFETY: 自己的窗口。
            let _ = unsafe { ShowWindow(window.hwnd(), SW_MAXIMIZE) };
        }
        // 等打开与最大化的动画放完。
        std::thread::sleep(Duration::from_millis(600));
        let listed = stage.listed(&window);
        // 任取一个被排除的区域，让这块屏幕走拼接。
        let plan = ExclusionPlan {
            excluded_windows: excluded(Rect::new(0.0, f64::from(stage.height) - 8.0, 8.0, 8.0)),
            allowed: vec![visible(&listed, &[listed.frame])],
        };
        let composed = main_display(stage, &capture(stage, source, plan));
        // 四周留几个像素：圆角处透出下面的内容。
        let frame = listed.frame;
        let inside = (
            frame.x.max(0.0) as usize + 10,
            frame.y.max(0.0) as usize + 10,
            (frame.max_x() as usize).min(stage.width as usize) - 10,
            (frame.max_y() as usize).min(stage.height as usize) - 10,
        );
        println!("{title}: {frame:?}");
        check(title, &window, &composed, inside);
    }
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn windows_with_system_frames_line_up_and_maximized_ones_too() {
    let stage = Stage::set();
    with_framed_windows(&stage, &GraphicsCapture::new(), |title, window, composed, inside| {
        // 客户区里每个像素的颜色就是它的坐标。
        let (left, top) = window.client_origin();
        let client = (inside.0.max(left), inside.1.max(top), inside.2, inside.3);
        assert!((client.2 - client.0) * (client.3 - client.1) > 200_000);
        assert_eq!(mismatches(composed, client, |x, y| coordinate_color(x - left, y - top)), 0, "{title}");
    });
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn whole_display_and_composed_picture_agree() {
    let stage = Stage::set();
    let source = GraphicsCapture::new();
    with_framed_windows(&stage, &source, |title, _, composed, inside| {
        let whole = main_display(&stage, &capture(&stage, &source, ExclusionPlan::default()));
        let different = mismatches(composed, inside, |x, y| pixel(&whole, x, y));
        let total = (inside.2 - inside.0) * (inside.3 - inside.1);
        println!("{title}: {different} of {total} pixels differ");
        assert!(different * 500 < total, "{title}: {different} of {total} pixels differ");
    });
}

/// 绿色的窗口前面有两个不让截图的红色窗口：前一个的位置上系统给出的是它后面的内容，后一个是黑色。
fn protected_windows() -> (Window, Window, Window) {
    let below = Window::open(Spec { fill: Fill::Solid(GREEN), frame: (300, 300, 600, 400), ..Spec::default() });
    let absent = Window::open(Spec {
        title: "Absent",
        frame: (400, 350, 200, 150),
        fill: Fill::Solid(RED),
        // SAFETY: 自己的窗口，在创建它的线程上设置。
        setup: |hwnd| unsafe { SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE) }.unwrap(),
        ..Spec::default()
    });
    let blank = Window::open(Spec {
        title: "Blank",
        frame: (650, 350, 200, 150),
        fill: Fill::Solid(RED),
        // SAFETY: 同上。
        setup: |hwnd| unsafe { SetWindowDisplayAffinity(hwnd, WDA_MONITOR) }.unwrap(),
        ..Spec::default()
    });
    (below, absent, blank)
}

/// 允许截不让截图的那个窗口。
fn allowing(stage: &Stage, absent: &Window, excluded_windows: Vec<ExcludedWindow>) -> ExclusionPlan {
    let allowed = vec![visible(&stage.listed(absent), &[Rect::new(400.0, 350.0, 200.0, 150.0)])];
    ExclusionPlan { excluded_windows, allowed }
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn protected_windows_hide_nothing_and_show_nothing() {
    let stage = Stage::set();
    let (_below, absent, blank) = protected_windows();
    // 清单里它不算不透明：盖不住被排除的窗口。
    let hidden = stage.listed(&absent);
    assert!(hidden.alpha < 0.99 && hidden.alpha >= 0.5);
    assert_eq!(stage.listed(&blank).alpha, 1.0);

    let source = GraphicsCapture::new();
    let plan = allowing(&stage, &absent, excluded(Rect::new(0.0, 0.0, 10.0, 10.0)));
    let composed = main_display(&stage, &capture(&stage, &source, plan));
    assert_eq!(count(&composed, RED) + count(&composed, GREEN) + count(&composed, CURTAIN), 0);
    for window in [&absent, &blank] {
        let result = block_on(source.capture_window(window.id(), FULL));
        assert!(matches!(result, Err(ScreenCaptureError::Failed(_))));
    }
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn whole_display_leaves_protected_windows_out() {
    let stage = Stage::set();
    let (_below, absent, _blank) = protected_windows();
    let source = GraphicsCapture::new();
    let bare = main_display(&stage, &capture(&stage, &source, ExclusionPlan::default()));
    assert_eq!(count(&bare, RED), 0);
    assert_eq!(pixel(&bare, 450, 400), GREEN, "the system shows what is underneath");
    let masked = main_display(&stage, &capture(&stage, &source, allowing(&stage, &absent, Vec::new())));
    assert_eq!(mismatches(&masked, (400, 350, 600, 500), |_, _| BLACK), 0, "not attributed to the wrong window");
    assert_eq!(pixel(&masked, 390, 400), GREEN);
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn a_single_window_is_captured_without_what_covers_it() {
    let stage = Stage::set();
    let window = Window::open(Spec { title: "Target", frame: (300, 200, 640, 480), ..Spec::default() });
    let _cover = Window::open(Spec { frame: (400, 300, 300, 300), fill: Fill::Solid(RED), ..Spec::default() });
    let source = GraphicsCapture::new();
    let image = block_on(source.capture_window(window.id(), FULL)).unwrap().expect("on screen");
    assert_eq!((image.width(), image.height()), (640, 480));
    assert_eq!(mismatches(&image, (0, 0, 640, 480), coordinate_color), 0);
    let small = block_on(source.capture_window(window.id(), 240)).unwrap().unwrap();
    assert_eq!((small.width(), small.height()), (320, 240));

    // SAFETY: 自己的窗口。
    let _ = unsafe { ShowWindow(window.hwnd(), SW_MINIMIZE) };
    std::thread::sleep(Duration::from_millis(500));
    assert!(block_on(source.capture_window(window.id(), FULL)).unwrap().is_none());
    assert!(stage.ours().iter().all(|listed| listed.window_id != window.id()));
    let id = window.id();
    drop(window);
    assert!(block_on(source.capture_window(id, FULL)).unwrap().is_none());
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn a_hung_window_keeps_its_identity_and_does_not_hold_up_the_capture() {
    let stage = Stage::set();
    let hung = Window::open(Spec {
        title: "Hung",
        style: WS_OVERLAPPEDWINDOW,
        frame: (300, 200, 600, 400),
        ..Spec::default()
    });
    let other = Window::open(Spec { title: "Other", frame: (1000, 200, 300, 200), ..Spec::default() });
    let source = GraphicsCapture::new();
    let healthy = stage.listed(&hung);
    hung.hang(20);
    let started = Instant::now();
    let mut slowest = Duration::ZERO;
    // 系统大约 5 秒后判定挂起，再过一会换上替身：两个阶段都要覆盖。
    while started.elapsed() < Duration::from_secs(14) {
        // 有输入在排队，系统才会判定它挂起。
        hung.post(WM_MOUSEMOVE, 0);
        let listing = Instant::now();
        let ours = stage.ours();
        assert!(listing.elapsed() < Duration::from_millis(200));
        let listed: Vec<&RawWindow> = ours.iter().filter(|window| window.title.as_deref() == Some("Hung")).collect();
        assert_eq!(listed.len(), 1);
        assert_eq!((listed[0].window_id, listed[0].frame), (hung.id(), healthy.frame));
        assert!(stage.snapshot().windows.iter().all(|window| window.is_owner_known || window.layer != 0));

        let region = |window: &RawWindow| -> VisibleWindow { visible(window, &[window.frame]) };
        let plan = ExclusionPlan {
            excluded_windows: excluded(Rect::new(0.0, 0.0, 4.0, 4.0)),
            allowed: vec![region(listed[0]), region(&stage.listed(&other))],
        };
        let capturing = Instant::now();
        let image = main_display(&stage, &capture(&stage, &source, plan));
        slowest = slowest.max(capturing.elapsed());
        assert_eq!(mismatches(&image, (1000, 200, 1300, 400), |x, y| coordinate_color(x - 1000, y - 200)), 0);
        let shown = pixel(&image, 600, 420) != BLACK;
        println!("{:>5.1}s hung window shown: {shown}, {:?}", started.elapsed().as_secs_f64(), capturing.elapsed());
        std::thread::sleep(Duration::from_millis(700));
    }
    assert!(slowest < Duration::from_millis(1200), "slowest capture took {slowest:?}");
    let image = block_on(source.capture_window(hung.id(), FULL)).unwrap().expect("the stand-in has its last picture");
    assert!(image.width() > 500);
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn layers_opacity_and_owners_are_reported() {
    let stage = Stage::set();
    let open = |title, style, ex_style, setup| {
        Window::open(Spec { title, style, ex_style, setup, frame: (300, 300, 400, 300), ..Spec::default() })
    };
    let pinned = open("Pinned", WS_OVERLAPPEDWINDOW, WS_EX_TOPMOST, |_| {});
    let panel = open("Panel", WS_POPUP, WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, |_| {});
    let half = open("Half", WS_POPUP, WS_EX_TOPMOST | WS_EX_LAYERED, |hwnd| {
        // SAFETY: 自己的窗口。
        unsafe { SetLayeredWindowAttributes(hwnd, COLORREF(0), 128, LWA_ALPHA) }.unwrap();
    });
    let overlay = open("Overlay", WS_POPUP, WS_EX_TOPMOST | WS_EX_LAYERED | WS_EX_TRANSPARENT, |hwnd| {
        // SAFETY: 自己的窗口。
        unsafe { SetLayeredWindowAttributes(hwnd, COLORREF(0), 255, LWA_ALPHA) }.unwrap();
    });
    let round = open("Round", WS_POPUP, WS_EX_TOPMOST, |hwnd| {
        // SAFETY: 自己的窗口；区域交给系统之后由系统释放。
        unsafe { SetWindowRgn(hwnd, Some(CreateRoundRectRgn(0, 0, 400, 300, 80, 80)), true) };
    });
    let summary = |window: &Window| {
        let listed = stage.listed(window);
        assert!(listed.is_owner_known);
        let own = std::env::current_exe().unwrap();
        assert_eq!(listed.app_id.as_deref(), own.file_name().unwrap().to_str());
        (listed.layer, (listed.alpha * 100.0).round())
    };
    assert_eq!(summary(&pinned), (0, 100.0));
    assert_eq!(summary(&panel), (3, 100.0));
    assert_eq!(summary(&half), (0, 50.0));
    assert_eq!(summary(&overlay), (1000, 100.0));
    assert_eq!(summary(&round), (0, 90.0));

    let snapshot = stage.snapshot();
    let layer_of = |layer| snapshot.windows.iter().filter(|window| window.layer == layer).count();
    assert!(layer_of(20) >= 1, "the taskbar is listed");
    assert!(layer_of(-1) >= 1, "the desktop is listed");
    // 只统计归属不明的普通窗口有几个：它们会被整个涂黑。
    let unknown = snapshot.windows.iter().filter(|window| window.layer == 0 && !window.is_owner_known).count();
    println!("{} windows, {unknown} normal windows without a known owner", snapshot.windows.len());
}
