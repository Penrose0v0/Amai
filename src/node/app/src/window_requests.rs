//! macOS：页面对自己所在的窗口的请求——拖动、双击顶栏、关闭。页面里的一段脚本（`scripts/window.js`）发来，这里交给系统。

use objc2::rc::{Retained, Weak};
use objc2::runtime::{NSObjectProtocol, ProtocolObject};
use objc2::{DefinedClass, MainThreadMarker, MainThreadOnly, define_class, msg_send};
use objc2_app_kit::{NSApplication, NSEvent, NSEventModifierFlags, NSEventType, NSWindow, NSWindowStyleMask};
use objc2_foundation::{NSObject, NSProcessInfo, NSString, NSUserDefaults, ns_string};
use objc2_web_kit::{WKScriptMessage, WKScriptMessageHandler, WKUserContentController, WKWebView};

pub(crate) const SCRIPT: &str = include_str!("scripts/window.js");

/// 接受这个网页视图的请求。请求对它当时所在的窗口生效：助手面板的网页视图是搬到面板里的。
pub(crate) fn accept(webview: &WKWebView, main: MainThreadMarker) {
    let handler = Handler::new(webview, main);
    // SAFETY: 在主线程上；处理对象由内容控制器持有，它只弱引用网页视图，不会成环。
    unsafe {
        let controller: Retained<WKUserContentController> = webview.configuration().userContentController();
        controller.addScriptMessageHandler_name(ProtocolObject::from_ref(&*handler), ns_string!("amaiWindow"));
    }
}

define_class!(
    // SAFETY: NSObject 没有子类化的要求；没有实现 Drop。
    #[unsafe(super(NSObject))]
    #[thread_kind = MainThreadOnly]
    #[name = "AmaiWindowRequestHandler"]
    #[ivars = Weak<WKWebView>]
    struct Handler;

    unsafe impl NSObjectProtocol for Handler {}

    unsafe impl WKScriptMessageHandler for Handler {
        #[unsafe(method(userContentController:didReceiveScriptMessage:))]
        fn did_receive(&self, _: &WKUserContentController, message: &WKScriptMessage) {
            // SAFETY: 系统在主线程上调用，消息体是页面给出的对象。
            let body = unsafe { message.body() };
            let Some(request) = body.downcast_ref::<NSString>() else { return };
            let Some(window) = self.ivars().load().and_then(|webview| webview.window()) else { return };
            match request.to_string().as_str() {
                "drag" => drag(&window, self.mtm()),
                "double-click" => double_click(&window),
                "close" => window.performClose(None),
                _ => {}
            }
        }
    }
);

impl Handler {
    fn new(webview: &WKWebView, main: MainThreadMarker) -> Retained<Self> {
        let this = Self::alloc(main).set_ivars(Weak::new(webview));
        // SAFETY: NSObject 的 init 没有别的要求。
        unsafe { msg_send![super(this), init] }
    }
}

fn drag(window: &NSWindow, main: MainThreadMarker) {
    // 消息从网页的进程绕了一圈才到：这时可能已经松开了，再开始拖动窗口会粘在鼠标上。
    const LEFT_BUTTON: usize = 1;
    if NSEvent::pressedMouseButtons() & LEFT_BUTTON == 0 {
        return;
    }
    let current = NSApplication::sharedApplication(main).currentEvent().filter(|event| {
        matches!(event.r#type(), NSEventType::LeftMouseDown | NSEventType::LeftMouseDragged)
            && event.windowNumber() == window.windowNumber()
    });
    // 当前的事件已经是别的了：照现在的位置补一个。
    let event = current.or_else(|| {
        NSEvent::mouseEventWithType_location_modifierFlags_timestamp_windowNumber_context_eventNumber_clickCount_pressure(
            NSEventType::LeftMouseDown,
            window.mouseLocationOutsideOfEventStream(),
            NSEventModifierFlags::empty(),
            NSProcessInfo::processInfo().systemUptime(),
            window.windowNumber(),
            None,
            0,
            1,
            1.0,
        )
    });
    if let Some(event) = event {
        window.performWindowDragWithEvent(&event);
    }
}

/// 照系统设置里双击标题栏的设置做。没有标题栏的面板不缩放，也不最小化。
fn double_click(window: &NSWindow) {
    if !window.styleMask().contains(NSWindowStyleMask::Titled) {
        return;
    }
    let action = NSUserDefaults::standardUserDefaults().stringForKey(ns_string!("AppleActionOnDoubleClick"));
    match action.map(|action| action.to_string()).as_deref() {
        Some("None") => {}
        Some("Minimize") => window.performMiniaturize(None),
        // 没有设置过时是缩放。
        _ => window.performZoom(None),
    }
}
