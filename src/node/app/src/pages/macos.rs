use std::path::Path;

use objc2::MainThreadMarker;
use objc2::rc::Retained;
use objc2_app_kit::{NSWindow, NSWindowCollectionBehavior, NSWindowStyleMask};
use objc2_foundation::NSString;
use objc2_web_kit::WKWebView;
use tauri::{AppHandle, LogicalPosition, Manager, TitleBarStyle, WebviewWindow, WebviewWindowBuilder, Wry};

use super::bring_to_front;
use crate::app::Parts;
use crate::bridge::Page;
use crate::floating::{self, Event};
use crate::{panel, window_requests};

type Builder<'a> = WebviewWindowBuilder<'a, Wry, AppHandle>;

/// 主窗口的顶栏画在页面里（高 52，左侧留了 78），红绿灯要与它对齐：竖直居中，左边留出同样的空。
const TRAFFIC_LIGHTS: LogicalPosition<f64> = LogicalPosition { x: 19.0, y: 26.0 };

pub(super) fn configure<'a>(builder: Builder<'a>, _: &Path) -> Builder<'a> {
    // 按住链接不弹预览：预览会去加载链接。
    builder.initialization_script(window_requests::SCRIPT).allow_link_preview(false)
}

pub(super) fn decorate(builder: Builder<'_>, page: Page) -> Builder<'_> {
    match page {
        Page::Main => {
            builder.title_bar_style(TitleBarStyle::Overlay).hidden_title(true).traffic_light_position(TRAFFIC_LIGHTS)
        }
        Page::Assistant => panel::decorate(builder),
        Page::Settings | Page::Onboarding | Page::Join | Page::Pairing => builder,
    }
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
                let name = NSString::from_str(&format!("Amai.{}", page.label()));
                window.setFrameUsingName(&name);
                window.setFrameAutosaveName(&name);
            }
            Page::Assistant => panel::prepare(app, &window, webview, main),
            Page::Pairing => prepare_pairing(app, &window, webview, main),
            Page::Settings | Page::Onboarding | Page::Join => {}
        }
    })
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
