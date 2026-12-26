use std::path::Path;
use std::sync::mpsc;

use objc2::MainThreadMarker;
use objc2::rc::Retained;
use objc2_app_kit::{NSWindow, NSWindowButton, NSWindowCollectionBehavior, NSWindowStyleMask};
use objc2_foundation::{NSPoint, NSRect, NSSize, NSString};
use objc2_web_kit::WKWebView;
use tauri::{AppHandle, LogicalPosition, Manager, TitleBarStyle, WebviewWindow, WebviewWindowBuilder, Wry};

use super::bring_to_front;
use crate::app::Parts;
use crate::bridge::Page;
use crate::floating::{self, Event};
use crate::{panel, window_requests};

type Builder<'a> = WebviewWindowBuilder<'a, Wry, AppHandle>;

/// 主窗口的顶栏画在页面里，高 52，左侧留了 78 给红绿灯：它们在这里竖直居中，左边从这里开始。
const TRAFFIC_LIGHTS_CENTER: f64 = 26.0;
const TRAFFIC_LIGHTS_LEFT: f64 = 18.0;

/// 主窗口的位置在应用的偏好里用这个名字。
pub(crate) const FRAME_NAME: &str = "Amai.main";

pub(super) fn configure<'a>(builder: Builder<'a>, _: &Path) -> Builder<'a> {
    // 按住链接不弹预览：预览会去加载链接。
    builder.initialization_script(window_requests::SCRIPT).allow_link_preview(false)
}

/// 在后台线程上调用。
pub(super) fn decorate<'a>(builder: Builder<'a>, app: &AppHandle, page: Page) -> Builder<'a> {
    match page {
        Page::Main => {
            let builder = builder.title_bar_style(TitleBarStyle::Overlay).hidden_title(true);
            match place_traffic_lights(app) {
                Some(place) => builder.traffic_light_position(place),
                None => builder,
            }
        }
        Page::Assistant => panel::decorate(builder),
        Page::Settings | Page::Onboarding | Page::Join | Page::Pairing => builder,
    }
}

/// 按钮不能直接放到某个位置，只能把它们所在的标题栏加高到"按钮的高 + y"：按钮离标题栏下缘的距离不变，而那取决于这个系统的
/// 标题栏原来有多高。
fn place_traffic_lights(app: &AppHandle) -> Option<LogicalPosition<f64>> {
    let (send, receive) = mpsc::channel();
    let measured = app.run_on_main_thread(move || {
        let main = MainThreadMarker::new().expect("this is the main thread");
        let content = NSRect::new(NSPoint::ZERO, NSSize::new(200.0, 200.0));
        let titled = NSWindowStyleMask::Titled;
        let window = NSWindow::frameRectForContentRect_styleMask(content, titled, main);
        let button = NSWindow::standardWindowButton_forStyleMask(NSWindowButton::CloseButton, titled, main);
        let _ = send.send(button.map(|button| (window.size.height - content.size.height, button.frame().size.height)));
    });
    measured.ok()?;
    let (title_bar, button) = receive.recv().ok()??;
    Some(LogicalPosition::new(TRAFFIC_LIGHTS_LEFT, TRAFFIC_LIGHTS_CENTER + title_bar / 2.0 - button))
}

/// 窗口建好、还没有显示时：接受页面对窗口的请求，放回上次的位置，或者搬进面板里。
pub(super) fn prepare(window: &WebviewWindow, page: Page, _: &Path) -> tauri::Result<()> {
    let app = window.app_handle().clone();
    window.with_webview(move |webview| {
        let main = MainThreadMarker::new().expect("webviews are configured on the main thread");
        // SAFETY: Tauri 给出的是这个窗口的 WKWebView 与 NSWindow，在这个闭包期间有效。
        let (webview, window) = unsafe {
            (&*webview.inner().cast::<WKWebView>(), Retained::retain(webview.ns_window().cast::<NSWindow>()))
        };
        let Some(window) = window else { return };
        window_requests::accept(webview, main);
        match page {
            Page::Main => {
                // 由系统记住位置与大小：换了显示器时它会挪回看得见的地方。
                let name = NSString::from_str(FRAME_NAME);
                window.setFrameUsingName(&name);
                window.setFrameAutosaveName(&name);
            }
            Page::Assistant => panel::prepare(app, &window, webview, main),
            Page::Pairing => prepare_pairing(app, &window, webview, main),
            Page::Settings | Page::Onboarding | Page::Join => {
                make_room_for_title_bar(&window);
                window.center();
            }
        }
    })
}

/// 标题栏盖在网页视图上，页面从标题栏下面开始：给出的是页面的大小，窗口要再高出一个标题栏。
fn make_room_for_title_bar(window: &NSWindow) {
    let whole = window.contentRectForFrameRect(window.frame()).size;
    let title_bar = whole.height - window.contentLayoutRect().size.height;
    window.setContentSize(NSSize::new(whole.width, whole.height + title_bar));
}

/// 配对确认浮在所有窗口之上、出现在每一个空间，不打断用户正在做的事：不切换应用，也不抢走键盘。
fn prepare_pairing(app: AppHandle, window: &NSWindow, webview: &WKWebView, main: MainThreadMarker) {
    let style = NSWindowStyleMask::Titled | NSWindowStyleMask::Closable;
    let adopted = floating::adopt(Page::Pairing, window, webview, style, main, move |event| {
        if event == Event::Close {
            app.state::<Parts>().pages.close(&app, Page::Pairing);
        }
    });
    let Some((panel, content)) = adopted else {
        tracing::error!("the pairing window has no content");
        return;
    };
    panel.setTitle(&window.title());
    panel.setContentView(Some(&content));
    panel.setCollectionBehavior(
        NSWindowCollectionBehavior::CanJoinAllSpaces | NSWindowCollectionBehavior::FullScreenAuxiliary,
    );
}

/// 在主线程上才碰得到面板。
fn on_main_thread(window: &WebviewWindow, act: impl FnOnce() + Send + 'static) -> tauri::Result<()> {
    window.app_handle().run_on_main_thread(act)
}

pub(super) fn reveal(window: &WebviewWindow, page: Page) -> tauri::Result<()> {
    match page {
        Page::Pairing => on_main_thread(window, || {
            if let Some(panel) = floating::get(Page::Pairing) {
                panel.center();
                panel.orderFrontRegardless();
            }
        }),
        _ => bring_to_front(window),
    }
}

pub(super) fn hide(windows: impl Iterator<Item = WebviewWindow>) {
    for window in windows {
        if let Err(error) = window.hide() {
            tracing::warn!(page = window.label(), %error, "a window could not be hidden");
        }
    }
    floating::hide_all();
}

pub(super) fn retitle(window: &WebviewWindow, page: Page, title: &str) -> tauri::Result<()> {
    if let Some(panel) = floating::get(page) {
        panel.setTitle(&NSString::from_str(title));
    }
    window.set_title(title)
}

pub(super) fn closed(page: Page) {
    if page == Page::Pairing {
        floating::remove(page);
    }
}
