//! 在真实屏幕上截合成窗口、读窗口清单。需要屏幕录制权限，会短暂显示几个窗口，所以缺省不运行：
//!
//! ```sh
//! cargo build -p amai-node-platform --examples
//! cargo test -p amai-node-platform --test mac_screen_live -- --ignored --test-threads=1
//! ```
//!
//! 整屏画面只在内存里核对合成窗口所在的区域，不保存、不识别其他内容。锁屏或熄屏时跳过。

#![cfg(target_os = "macos")]

mod mac_screen_support;

use std::collections::BTreeSet;
use std::time::{Duration, Instant};

use amai_node_core::geometry::Rect;
use amai_node_core::image::PixelImage;
use amai_node_core::platform::{
    ExcludedWindow, ExclusionPlan, RawWindow, ScreenCapture, ScreenCaptureError, ScreenCaptureRequest, ScreenSource,
    WindowListError, WindowListSource,
};
use amai_node_platform::macos::{ScreenCaptureKitSource, SystemWindowListSource};
use mac_screen_support::stage::{ASLEEP, Stage, unavailable};
use mac_screen_support::{images, page};
use objc2_core_graphics::CGDisplayPixelsWide;

/// 不缩小。
const FULL: u32 = 100_000;
const PAGE: &str = "Amai synthetic page,120,120,760,560,page,shadow";

macro_rules! needs_screen {
    () => {
        if let Some(reason) = unavailable() {
            eprintln!("skipped: {reason}");
            return;
        }
    };
}

#[test]
fn the_window_list_is_never_silently_empty() {
    // 不弹授权提示。没有显示器（熄屏、没有登录的桌面）时必须报错，而不是给出空清单。
    match SystemWindowListSource.snapshot() {
        Ok(snapshot) => {
            assert!(!snapshot.windows.is_empty() && !snapshot.displays.is_empty());
            assert!(snapshot.windows.iter().all(|window| window.window_id != 0));
            assert!(snapshot.displays.iter().all(|display| !display.bounds.is_empty()));
        }
        Err(WindowListError::NoDisplay | WindowListError::Unavailable) => {}
    }
}

#[test]
#[ignore = "shows synthetic windows"]
fn the_window_list_describes_synthetic_windows_front_to_back() {
    // 清单先读一次：之后才启动的应用也要能认出来。熄屏时系统仍然给出窗口，但可能没有活动的显示器。
    if let Err(error) = SystemWindowListSource.snapshot() {
        eprintln!("skipped: {error}");
        return;
    }
    let bundle_id = "com.amai.node-test.mac-screen.listed";
    let stage = Stage::launch_app(
        bundle_id,
        &[
            "Amai synthetic panel,620,200,80,60,#3366cc,floating",
            "Amai synthetic below,200,200,400,300,#1ec8a0",
            "Amai synthetic 上层,260,240,200,120,#ff00aa",
        ],
    );
    let snapshot = SystemWindowListSource.snapshot().expect("window list");
    let mine: Vec<&RawWindow> = snapshot.windows.iter().filter(|window| window.pid == stage.pid).collect();
    let [panel, above, below] = mine[..] else { panic!("expected three windows, found {}", mine.len()) };
    assert_eq!([panel.window_id, below.window_id, above.window_id], stage.windows[..]);
    assert_eq!([panel.layer, above.layer, below.layer], [3, 0, 0]);
    assert_eq!(above.title.as_deref(), Some("Amai synthetic 上层"));
    assert_eq!(above.frame, Rect::new(260.0, 240.0, 200.0, 120.0));
    assert_eq!(below.frame, Rect::new(200.0, 200.0, 400.0, 300.0));
    for window in mine {
        assert!(window.is_owner_known);
        assert_eq!(window.app_id.as_deref(), Some(bundle_id));
        assert_eq!(window.app_name.as_deref(), Some("Amai Synthetic Stage"));
        assert_eq!(window.alpha, 1.0);
    }
}

fn assert_blocks(image: &PixelImage, origin: (f64, f64), scale: f64) {
    for ([x, y, width, height], color) in page::BLOCKS {
        // 色块的中心与靠近四角的位置：几何与颜色都要对。
        for (dx, dy) in [(0.5, 0.5), (0.03, 0.05), (0.97, 0.05), (0.03, 0.95), (0.97, 0.95)] {
            let (x, y) = ((origin.0 + x + width * dx) * scale, (origin.1 + y + height * dy) * scale);
            let found = images::pixel(image, x, y);
            assert!(images::is_close(found, color, 3), "at {x},{y}: expected {color:?}, found {found:?}");
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "shows synthetic windows and needs the screen recording permission"]
async fn window_capture_is_exactly_the_window() {
    needs_screen!();
    // 盖住页面一角的另一个窗口不应当出现在单窗口截图里。
    let stage = Stage::launch(&[PAGE, "Amai synthetic cover,100,100,200,200,#ff00aa"]);
    let source = ScreenCaptureKitSource;
    let image = source.capture_window(stage.windows[0], FULL).await.expect("capture").expect("on screen");
    let scale = f64::from(image.width()) / page::WIDTH;
    assert_eq!(f64::from(image.height()), page::HEIGHT * scale);
    assert_blocks(&image, (0.0, 0.0), scale);

    // 与离屏画出的同一页逐像素比较：没有阴影、没有偏移，文字只有反走样的差别。
    let ratio = images::different_pixels(&image, &page::render(0, scale), 24);
    println!("window {}x{} scale {scale}, {:.3}% pixels differ", image.width(), image.height(), ratio * 100.0);
    assert!(ratio < 0.01, "{ratio}");

    let small = source.capture_window(stage.windows[0], 280).await.expect("capture").expect("on screen");
    assert_eq!((small.width(), small.height()), (380, 280));

    let window = stage.windows[0];
    drop(stage);
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(source.capture_window(window, FULL).await.expect("capture").is_none(), "a closed window is not found");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "shows synthetic windows and needs the screen recording permission"]
async fn excluded_application_never_appears_in_display_capture() {
    needs_screen!();
    const SECRET: [u8; 3] = [255, 0, 170];
    const BENEATH: [u8; 3] = [30, 200, 160];
    let bundle_id = "com.amai.node-test.mac-screen.excluded";
    let beneath = Stage::launch(&["Amai synthetic beneath,300,200,500,400,#1ec8a0"]);
    // 浮动面板在更高的层上，核心不单独处理它：同样要由系统去掉。
    let secret = Stage::launch_app(
        bundle_id,
        &["Amai synthetic secret,400,300,300,200,#ff00aa", "Amai synthetic panel,320,520,60,60,#ff00aa,floating"],
    );
    let source = ScreenCaptureKitSource;
    let request = |excluded: &[&str]| ScreenCaptureRequest {
        excluded_app_ids: excluded.iter().map(|id| (*id).to_owned()).collect::<BTreeSet<_>>(),
        target_height: FULL,
        frontmost_pid: Some(beneath.pid),
        ..Default::default()
    };
    let count = |image: &PixelImage| images::pixels(image).filter(|pixel| images::is_close(*pixel, SECRET, 3)).count();

    let shown = source.capture_displays(request(&[])).await.expect("capture");
    let main = shown.focus_display_id.expect("focus display");
    let frame = |capture: &ScreenCapture| {
        capture.frames.iter().find(|frame| frame.display_id == main).expect("main display").image.clone()
    };
    let image = frame(&shown);
    let scale = f64::from(image.width()) / CGDisplayPixelsWide(main) as f64;
    let shows = |image: &PixelImage, x: f64, y: f64, color| {
        images::is_close(images::pixel(image, x * scale, y * scale), color, 3)
    };
    assert!(shows(&image, 550.0, 400.0, SECRET));
    assert!(shows(&image, 401.0, 301.0, SECRET));
    assert!(shows(&image, 350.0, 550.0, SECRET), "the floating panel");
    assert!(shows(&image, 350.0, 250.0, BENEATH));
    assert!(count(&image) >= ((300.0 * 200.0 + 60.0 * 60.0) * scale * scale * 0.99) as usize);

    // 大小写不同也要排除；名单里没在运行的应用不影响。
    for excluded in [bundle_id.to_owned(), bundle_id.to_uppercase()] {
        let hidden = source.capture_displays(request(&[&excluded, "com.example.not-running"])).await.expect("capture");
        let image = frame(&hidden);
        assert!(shows(&image, 550.0, 400.0, BENEATH) && shows(&image, 350.0, 550.0, BENEATH), "what is beneath shows");
        for frame in &hidden.frames {
            assert_eq!(count(&frame.image), 0, "no pixel of the excluded application");
        }
    }
    drop(secret);
}

/// 按标题规则排除的窗口被背景透明的窗口完全盖住：清单里两个窗口都是不透明的，要由系统按窗口去掉。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "shows synthetic windows and needs the screen recording permission"]
async fn an_excluded_window_does_not_show_through_a_translucent_one() {
    needs_screen!();
    let bundle_id = "com.amai.node-test.mac-screen.translucent";
    let stage = Stage::launch_app(
        bundle_id,
        &[
            "Amai synthetic beneath,300,200,500,400,#1ec8a0",
            "Amai synthetic secret,400,300,300,200,#ff00aa",
            "Amai synthetic glass,300,200,500,400,#ffffff,glass",
        ],
    );
    let listed = SystemWindowListSource.snapshot().expect("window list").windows;
    let find = |id: u32| listed.iter().find(|window| window.window_id == id).expect("listed");
    let [_, secret, glass] = stage.windows[..] else { panic!("three windows") };
    assert_eq!(find(glass).alpha, 1.0, "nothing in the list tells that it is translucent");

    let source = ScreenCaptureKitSource;
    // 应用本身也在名单里时，窗口随应用一起去掉：不能因为又列了一次反而显示出来。
    let capture = async |windows: &[u32], apps: &[&str]| {
        let excluded_windows =
            windows.iter().map(|id| ExcludedWindow { window_id: *id, frame: find(*id).frame }).collect();
        let request = ScreenCaptureRequest {
            excluded_app_ids: apps.iter().map(|id| (*id).to_owned()).collect(),
            exclusions: ExclusionPlan { excluded_windows, allowed: Vec::new() },
            target_height: FULL,
            frontmost_pid: Some(stage.pid),
        };
        let capture = source.capture_displays(request).await.expect("capture");
        let main = capture.focus_display_id.expect("focus display");
        let image = capture.frames.into_iter().find(|frame| frame.display_id == main).expect("main display").image;
        let scale = f64::from(image.width()) / CGDisplayPixelsWide(main) as f64;
        // 被排除的窗口的中央，与只有底下那个窗口的地方。
        [(550.0, 400.0), (350.0, 250.0)].map(|(x, y)| images::pixel(&image, x * scale, y * scale))
    };
    let [covered, bare] = capture(&[], &[]).await;
    assert!(!images::is_close(covered, bare, 20), "it shows through: {covered:?} and {bare:?}");
    let [covered, bare] = capture(&[secret], &[]).await;
    assert!(images::is_close(covered, bare, 3), "it is gone: {covered:?} and {bare:?}");
    let [covered, _] = capture(&[secret], &[bundle_id]).await;
    assert!(!images::is_close(covered, [255, 0, 170], 60), "removed with its application: {covered:?}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "shows synthetic windows and needs the screen recording permission"]
async fn display_capture_geometry_and_scaling() {
    needs_screen!();
    let stage = Stage::launch(&[PAGE]);
    let source = ScreenCaptureKitSource;
    let request =
        |target_height| ScreenCaptureRequest { target_height, frontmost_pid: Some(stage.pid), ..Default::default() };
    let full = source.capture_displays(request(FULL)).await.expect("capture");
    let display = full.focus_display_id.expect("focus display");
    let frame = full.frames.iter().find(|frame| frame.display_id == display).expect("focus display");
    let scale = f64::from(frame.image.width()) / CGDisplayPixelsWide(display) as f64;
    assert_blocks(&frame.image, (120.0, 120.0), scale);

    let small = source.capture_displays(request(720)).await.expect("capture");
    for frame in &small.frames {
        assert_eq!(frame.image.height(), 720);
        assert_eq!(frame.image.width() % 2, 0);
    }
    assert!(full.frames.is_sorted_by_key(|frame| frame.display_id));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "shows synthetic windows and needs the screen recording permission"]
async fn a_held_frame_is_not_overwritten_by_later_captures() {
    needs_screen!();
    let mut stage = Stage::launch(&[PAGE]);
    let source = ScreenCaptureKitSource;
    let window = stage.windows[0];
    let held = source.capture_window(window, FULL).await.expect("capture").expect("on screen");
    let before = held.bytes().to_vec();
    for index in 1..8 {
        stage.show_page(index);
        let next = source.capture_window(window, FULL).await.expect("capture").expect("on screen");
        assert_ne!(next.bytes(), &before[..], "the page changed");
    }
    assert_eq!(held.bytes(), &before[..]);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "shows synthetic windows and only runs while the display is asleep"]
async fn a_sleeping_display_is_reported_at_once() {
    if unavailable() != Some(ASLEEP) {
        eprintln!("skipped: the display is awake");
        return;
    }
    let stage = Stage::launch(&[PAGE]);
    let started = Instant::now();
    let displays = ScreenCaptureKitSource.capture_displays(ScreenCaptureRequest::default()).await;
    assert_eq!(displays.expect_err("nothing to capture"), ScreenCaptureError::NoDisplay);
    let window = ScreenCaptureKitSource.capture_window(stage.windows[0], FULL).await;
    assert_eq!(window.expect_err("nothing to capture"), ScreenCaptureError::NoDisplay);
    assert!(started.elapsed() < Duration::from_secs(2), "{:?}", started.elapsed());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "shows synthetic windows and needs the screen recording permission"]
async fn abandoned_captures_do_no_harm() {
    needs_screen!();
    let stage = Stage::launch(&[PAGE]);
    let source = ScreenCaptureKitSource;
    let window = stage.windows[0];
    for delay in [0, 1, 5, 10, 20, 30, 40, 60] {
        // 到时就丢掉 future：有的停在枚举，有的停在截图。
        let capture = source.capture_window(window, FULL);
        let _ = tokio::time::timeout(Duration::from_millis(delay), capture).await;
    }
    let image = source.capture_window(window, FULL).await.expect("capture").expect("on screen");
    assert_blocks(&image, (0.0, 0.0), f64::from(image.width()) / page::WIDTH);
}
