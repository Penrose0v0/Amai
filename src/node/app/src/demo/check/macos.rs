//! 从 AppKit 那里看实际的样子。除了注明的，都在主线程上调用。

use std::cell::RefCell;
use std::ffi::{c_int, c_void};
use std::ptr;
use std::time::Duration;

use amai_node_core::preferences::keys::CHAT_FRAME;
use objc2::rc::Retained;
use objc2::runtime::NSObjectProtocol;
use objc2::{MainThreadMarker, msg_send, sel};
use objc2_app_kit::{
    NSAppearance, NSAppearanceCustomization, NSAppearanceNameAqua, NSAppearanceNameDarkAqua, NSApplication,
    NSApplicationActivationPolicy, NSBitmapImageFileType, NSEventModifierFlags, NSFloatingWindowLevel, NSMenu,
    NSMenuItem, NSOpenPanel, NSRunningApplication, NSScreen, NSStatusItem, NSTextField, NSView, NSWindow,
    NSWindowButton, NSWindowCollectionBehavior, NSWindowStyleMask, NSWorkspace,
};
use objc2_foundation::{NSDictionary, NSPoint, NSSize, NSString, NSUserDefaults};
use objc2_web_kit::WKWebView;
use tauri::tray::TrayIcon;
use tauri::{AppHandle, Manager};
use tokio::sync::oneshot;

use super::{Check, Seen};
use crate::bridge::Page;
use crate::demo::bystander::Running;
use crate::floating;
use crate::macos::{When, on_main_loop};
use crate::pages::FRAME_NAME;

fn main_thread() -> MainThreadMarker {
    MainThreadMarker::new().expect("called on the main thread")
}

fn window(app: &AppHandle, page: Page) -> Option<Retained<NSWindow>> {
    if let Some(panel) = floating::get(page) {
        return Some(Retained::into_super(Retained::into_super(panel)));
    }
    let window = app.get_webview_window(page.label())?.ns_window().ok()?;
    // SAFETY: Tauri 给出的是这个窗口的 NSWindow，窗口还在。
    unsafe { Retained::retain(window.cast()) }
}

/// 窗口的位置记在这个程序的偏好里：忘掉上一次检查留下的。
pub(super) fn forget_places() {
    NSWindow::removeFrameUsingName(&NSString::from_str(FRAME_NAME), main_thread());
    NSUserDefaults::standardUserDefaults().removeObjectForKey(&NSString::from_str(CHAT_FRAME));
}

pub(super) fn look(app: &AppHandle, page: Page) -> Option<Seen> {
    let window = window(app, page)?;
    let frame = window.frame();
    Some(Seen {
        is_visible: window.isVisible(),
        has_keyboard: window.isKeyWindow(),
        x: frame.origin.x,
        y: frame.origin.y,
        width: frame.size.width,
        height: frame.size.height,
        title: window.title().to_string(),
    })
}

/// 锁着屏的时候窗口照样能建，但系统不把键盘给任何应用。
pub(super) fn is_desktop_usable() -> bool {
    NSWorkspace::sharedWorkspace()
        .frontmostApplication()
        .and_then(|app| app.bundleIdentifier())
        .is_none_or(|front| front.to_string() != "com.apple.loginwindow")
}

pub(super) fn minimum_size(app: &AppHandle, page: Page) -> Option<(i32, i32)> {
    let size = window(app, page)?.contentMinSize();
    Some((size.width as i32, size.height as i32))
}

/// 三个按钮：最左边的左缘、竖直的中心（从窗口的上缘算）、最右边的右缘。
pub(super) fn traffic_lights(app: &AppHandle, page: Page) -> Option<(f64, f64, f64)> {
    let window = window(app, page)?;
    let place = |button| {
        let button = window.standardWindowButton(button)?;
        let place = button.convertRect_toView(button.bounds(), None);
        let center = window.frame().size.height - place.origin.y - place.size.height / 2.0;
        Some((place.origin.x, center, place.origin.x + place.size.width))
    };
    let (left, center, _) = place(NSWindowButton::CloseButton)?;
    let (_, _, right) = place(NSWindowButton::ZoomButton)?;
    Some((left, center, right))
}

pub(super) fn has_dock_icon() -> bool {
    NSApplication::sharedApplication(main_thread()).activationPolicy() == NSApplicationActivationPolicy::Regular
}

// MARK: 面板

/// 面板的样子里不对的地方。
pub(super) fn problems_of_panel(app: &AppHandle) -> Vec<String> {
    let Some(panel) = window(app, Page::Assistant) else { return vec!["no panel".into()] };
    let application = NSApplication::sharedApplication(main_thread());
    let behavior = panel.collectionBehavior();
    let mut problems = Vec::new();
    let mut require = |holds: bool, what: &str| {
        if !holds {
            problems.push(what.to_owned());
        }
    };
    require(panel.level() == NSFloatingWindowLevel, "it is not above other windows");
    require(panel.styleMask().contains(NSWindowStyleMask::NonactivatingPanel), "it activates the app");
    require(behavior.contains(NSWindowCollectionBehavior::MoveToActiveSpace), "it stays on another space");
    require(behavior.contains(NSWindowCollectionBehavior::FullScreenAuxiliary), "it is not above full screen apps");
    require(!application.isActive(), "the app is active");
    require(!panel.isOpaque(), "it is opaque");
    require(panel.hasShadow(), "it has no shadow");
    let visible = NSScreen::mainScreen(main_thread()).map(|screen| screen.visibleFrame());
    let corner = visible.map(|visible| (visible.origin.x + visible.size.width - 20.0, visible.origin.y + 20.0));
    let frame = panel.frame();
    let own = (frame.origin.x + frame.size.width, frame.origin.y);
    require(corner == Some(own), &format!("it is at {own:?}, not in the corner at {corner:?}"));
    problems
}

pub(super) fn move_panel(app: &AppHandle) {
    if let Some(panel) = window(app, Page::Assistant) {
        panel.setContentSize(NSSize::new(500.0, 600.0));
        panel.setFrameOrigin(NSPoint::new(300.0, 260.0));
    }
}

/// 在这个窗口的中心点一下，会不会落在它上面。
pub(super) fn takes_clicks(app: &AppHandle, page: Page) -> bool {
    window(app, page).is_some_and(|window| {
        let frame = window.frame();
        let center = NSPoint::new(frame.origin.x + frame.size.width / 2.0, frame.origin.y + frame.size.height / 2.0);
        let hit = NSWindow::windowNumberAtPoint_belowWindowWithWindowNumber(center, 0, main_thread());
        hit == window.windowNumber()
    })
}

/// 不能替用户移动鼠标：拖动要手动试。
pub(super) async fn drag_panel(check: &mut Check) {
    check.note("not checked here: dragging by the title bar", "");
}

pub(super) fn click_close(app: &AppHandle, page: Page) {
    if let Some(window) = window(app, page) {
        window.performClose(None);
    }
}

// MARK: 另一个应用与快捷键

/// 可以在任意线程上调用。
pub(super) fn window_of(process: u32) -> bool {
    NSRunningApplication::runningApplicationWithProcessIdentifier(process as i32)
        .is_some_and(|app| app.isFinishedLaunching())
}

/// 可以在任意线程上调用。
pub(super) fn switch_to(other: &mut Running) {
    other.tell("activate");
}

/// 系统不让没有授权的程序模拟按键，这里把"按下了"的事件直接交给登记的处理函数：登记本身有没有用要手动按一次。
pub(super) async fn press_hot_key(check: &Check) {
    let sent = check.on_main(|_| {
        let mut event = ptr::null_mut();
        // SAFETY: 参数的布局与系统头文件一致；事件由这里创建，也由这里释放。
        unsafe {
            CreateEvent(ptr::null(), u32::from_be_bytes(*b"keyb"), 5, 0.0, 0, &mut event);
            let status = SendEventToEventTarget(event, GetApplicationEventTarget());
            ReleaseEvent(event);
            status
        }
    });
    assert_eq!(sent.await, 0, "the hot key handler is installed");
}

#[link(name = "Carbon", kind = "framework")]
unsafe extern "C" {
    fn CreateEvent(
        allocator: *const c_void,
        class: u32,
        kind: u32,
        when: f64,
        attributes: u32,
        event: *mut *mut c_void,
    ) -> c_int;
    fn SendEventToEventTarget(event: *mut c_void, target: *mut c_void) -> c_int;
    fn ReleaseEvent(event: *mut c_void);
    fn GetApplicationEventTarget() -> *mut c_void;
}

// MARK: 菜单栏

fn tray(app: &AppHandle) -> TrayIcon {
    app.tray_by_id("amai").expect("the tray icon exists")
}

fn with_status_item<T: Send + 'static>(
    app: &AppHandle,
    look: impl FnOnce(&NSStatusItem) -> T + Send + 'static,
) -> Option<T> {
    tray(app).with_inner_tray_icon(|tray| tray.ns_status_item().map(|item| look(&item))).ok()?
}

/// 图标的颜色是不是由系统按菜单栏的深浅决定，以及读屏软件念的。
pub(super) fn icon(app: &AppHandle) -> Option<(bool, String)> {
    let read = |item: &NSStatusItem| {
        let image = item.button(main_thread())?.image()?;
        Some((image.isTemplate(), image.accessibilityDescription()?.to_string()))
    };
    with_status_item(app, read)?
}

/// 像点了图标那样打开菜单，随即关掉，然后交给 `look`：点菜单里的一项时，系统也是先关掉菜单再执行。
/// 系统没有打开它时没有。
async fn with_menu<T: Send + 'static>(check: &Check, look: impl FnOnce(&NSMenu) -> T + Send + 'static) -> Option<T> {
    let (reply, seen) = oneshot::channel();
    let app = check.app.clone();
    on_main_loop(When::Now, move |_| {
        // 菜单开着的时候转的是它自己的事件循环，由那里来执行这一段。
        let app_with_menu = app.clone();
        on_main_loop(When::Now, move |_| {
            with_status_item(&app_with_menu, |item| {
                if let Some(menu) = item.menu(main_thread()) {
                    menu.cancelTrackingWithoutAnimation();
                    let _ = reply.send(look(&menu));
                }
            });
        });
        // 菜单关掉之后才返回。
        let _ = tray(&app).show_menu();
    });
    tokio::time::timeout(Duration::from_secs(3), seen).await.ok()?.ok()
}

/// 菜单里每一行的文字与快捷键。不能点的在括号里，分隔线是 `—`。
pub(super) async fn menu_rows(check: &Check) -> Option<Vec<String>> {
    with_menu(check, |menu| menu.itemArray().iter().map(|item| row(&item)).collect()).await
}

fn row(item: &NSMenuItem) -> String {
    let title = item.title();
    let key = item.keyEquivalent().to_string();
    if item.isSeparatorItem() {
        "—".into()
    } else if !item.isEnabled() {
        format!("({title})")
    } else if key.is_empty() {
        title.to_string()
    } else {
        let has_command = item.keyEquivalentModifierMask() == NSEventModifierFlags::Command;
        format!("{title} {}{}", if has_command { "⌘" } else { "?" }, key.to_uppercase())
    }
}

/// 点菜单里的一项。
pub(super) async fn choose(check: &Check, title: &'static str) -> bool {
    let choose = |menu: &NSMenu| {
        let index = menu.indexOfItemWithTitle(&NSString::from_str(title));
        (index >= 0).then(|| menu.performActionForItemAtIndex(index)).is_some()
    };
    with_menu(check, choose).await == Some(true)
}

/// 图标在浅色与深色的菜单栏上的样子，存成 `<name>-light.png` 与 `<name>-dark.png`。
pub(super) fn draw_status_item(app: &AppHandle, name: String) {
    let draw = move |item: &NSStatusItem| {
        let button = item.button(main_thread())?;
        // SAFETY: 系统的常量。
        for (kind, appearance) in unsafe { [("light", NSAppearanceNameAqua), ("dark", NSAppearanceNameDarkAqua)] } {
            button.setAppearance(NSAppearance::appearanceNamed(appearance).as_deref());
            let picture = button.bitmapImageRepForCachingDisplayInRect(button.bounds())?;
            button.cacheDisplayInRect_toBitmapImageRep(button.bounds(), &picture);
            // SAFETY: 没有给任何选项。
            let png =
                unsafe { picture.representationUsingType_properties(NSBitmapImageFileType::PNG, &NSDictionary::new()) };
            std::fs::write(format!("{name}-{kind}.png"), png?.to_vec()).ok()?;
        }
        button.setAppearance(None);
        Some(())
    };
    if with_status_item(app, draw).flatten().is_none() {
        println!("      no picture of the icon");
    }
}

/// 打开菜单栏的菜单，做 `change`，看它是不是一直开着，再关掉。
pub(super) async fn menu_while(check: &Check, _: &str, change: impl AsyncFn(&Check)) -> bool {
    let is_open = async || {
        // 只在开着的时候挂着菜单。
        let look = |item: &NSStatusItem| item.menu(main_thread()).is_some();
        check.on_main(move |app| with_status_item(app, look)).await.unwrap_or_default()
    };
    // 菜单关掉之后 `show_menu` 才返回：由主线程的事件循环去打开，这里接着往下走。
    let app = check.app.clone();
    on_main_loop(When::Now, move |_| {
        let _ = tray(&app).show_menu();
    });
    let opened = check.within(Duration::from_secs(3), async || is_open().await.then_some(())).await.is_some();
    change(check).await;
    let stayed = is_open().await;
    check.on_main(|app| with_status_item(app, |item| item.menu(main_thread()).map(|menu| menu.cancelTracking()))).await;
    let closed = check.within(Duration::from_secs(3), async || (!is_open().await).then_some(())).await.is_some();
    opened && stayed && closed
}

/// 打开菜单栏的菜单，让它一直开着；开着之后写一行。
pub(in crate::demo) fn keep_menu_open(app: &AppHandle) {
    let app = app.clone();
    on_main_loop(When::Now, move |_| {
        // 菜单开着的时候转的是它自己的事件循环，由那里来执行这一句。
        on_main_loop(When::Now, |_| eprintln!("menu: open"));
        let _ = tray(&app).show_menu();
    });
}

// MARK: 对话框

/// 按掉正开着的警告，返回它上面的字。还没有出现时没有。
pub(super) fn dismiss_alert(_: &AppHandle) -> Option<Vec<String>> {
    fn collect(view: &NSView, texts: &mut Vec<String>) {
        if let Some(field) = view.downcast_ref::<NSTextField>() {
            texts.push(field.stringValue().to_string());
        }
        view.subviews().iter().for_each(|view| collect(&view, texts));
    }
    let alert = NSApplication::sharedApplication(main_thread()).modalWindow()?;
    let mut texts = Vec::new();
    collect(&*alert.contentView()?, &mut texts);
    // SAFETY: 发送者可以是空。
    unsafe { alert.defaultButtonCell()?.performClick(None) };
    Some(texts)
}

/// 取消应用自己打开的选文件夹的对话框，返回它是不是挂在设置窗口上。还没有出现时没有。
pub(super) fn cancel_dialog_of_settings(app: &AppHandle) -> Option<bool> {
    let windows = NSApplication::sharedApplication(main_thread()).windows();
    let dialog = windows.iter().filter_map(|window| window.downcast::<NSOpenPanel>().ok()).find(|it| it.isVisible())?;
    let owner = dialog.sheetParent();
    // SAFETY: 发送者可以是空。
    unsafe { dialog.cancel(None) };
    Some(owner.is_some() && owner == window(app, Page::Settings))
}

// MARK: 网页的进程

/// WebKit 没有公开的办法得到网页的进程，这几个名字只在检查里用。
fn web_processes(app: &AppHandle) -> Vec<(&'static str, i32)> {
    let mut processes = Vec::new();
    for page in Page::ALL {
        let Some(window) = app.get_webview_window(page.label()) else { continue };
        let (send, receive) = std::sync::mpsc::channel();
        let _ = window.with_webview(move |webview| {
            // SAFETY: Tauri 给出的是这个窗口的 WKWebView，在这个闭包期间有效；先问过认不认识。
            unsafe {
                let webview = &*webview.inner().cast::<WKWebView>();
                for (name, selector) in [("web", sel!(_webProcessIdentifier)), ("gpu", sel!(_gpuProcessIdentifier))] {
                    if webview.respondsToSelector(selector) {
                        let id: i32 = if name == "web" {
                            msg_send![webview, _webProcessIdentifier]
                        } else {
                            msg_send![webview, _gpuProcessIdentifier]
                        };
                        let _ = send.send((name, id));
                    }
                }
                let store = webview.configuration().websiteDataStore();
                if store.respondsToSelector(sel!(_networkProcessIdentifier)) {
                    let _ = send.send(("network", msg_send![&store, _networkProcessIdentifier]));
                }
            }
        });
        processes.extend(receive.iter().filter(|(_, id)| *id > 0));
    }
    processes.sort_unstable();
    processes.dedup();
    processes
}

/// 每次检查只开着一个页面，不必分辨是哪一个的进程。
pub(super) fn crash(app: &AppHandle, _: Page) -> bool {
    let Some((_, id)) = web_processes(app).into_iter().find(|(name, _)| *name == "web") else { return false };
    // SAFETY: 这个应用自己的网页进程。
    unsafe { kill(id, 9) == 0 }
}

/// 每个进程占用的物理内存（MB，与活动监视器的"内存"一列相同）。网页视图销毁之后，还在的辅助进程继续算。
pub(super) fn processes(app: &AppHandle) -> Vec<(String, f64)> {
    thread_local! {
        static KNOWN: RefCell<Vec<(&'static str, i32)>> = const { RefCell::new(Vec::new()) };
    }
    KNOWN.with_borrow_mut(|known| {
        known.extend(web_processes(app));
        known.sort_unstable();
        known.dedup();
        let own = [("app", std::process::id() as i32)];
        let measured = own.iter().chain(known.iter()).filter_map(|(name, id)| {
            let bytes = footprint(*id)?;
            Some(((*name).to_owned(), (bytes as f64 / 1_048_576.0 * 10.0).round() / 10.0))
        });
        measured.collect()
    })
}

fn footprint(process: i32) -> Option<u64> {
    /// `rusage_info_v4` 的大小（64 位的数，开头是 16 字节的标识）；占用的物理内存是标识之后的第 8 个数。
    const LENGTH: usize = 2 + 35;
    const V4: c_int = 4;
    let mut usage = [0u64; LENGTH + 16];
    // SAFETY: 缓冲区不小于系统要写的结构体。
    let status = unsafe { proc_pid_rusage(process, V4, usage.as_mut_ptr().cast()) };
    (status == 0).then_some(usage[2 + 7])
}

unsafe extern "C" {
    fn kill(process: c_int, signal: c_int) -> c_int;
    fn proc_pid_rusage(process: c_int, flavor: c_int, usage: *mut c_void) -> c_int;
}
