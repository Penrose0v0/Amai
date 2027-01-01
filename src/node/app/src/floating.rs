//! macOS：不切换应用也能用的窗口（非激活的 `NSPanel`）——助手面板与配对确认。
//!
//! Tauri 只创建普通的窗口，普通的窗口要得到键盘就得先切换到这个应用。所以网页视图先建在一个看不见的窗口里，再搬进这里的面板；
//! 原来的窗口留着，它销毁时网页视图才销毁，那时用 [`remove`] 收走面板。

use std::cell::RefCell;
use std::collections::HashMap;

use objc2::rc::Retained;
use objc2::runtime::{AnyObject, NSObjectProtocol, ProtocolObject};
use objc2::{DefinedClass, MainThreadMarker, MainThreadOnly, define_class, msg_send};
use objc2_app_kit::{
    NSBackingStoreType, NSColor, NSFloatingWindowLevel, NSPanel, NSView, NSWindow, NSWindowDelegate, NSWindowStyleMask,
};
use objc2_foundation::{NSNotification, NSObject, NSPoint, NSRect, NSSize};
use objc2_web_kit::WKWebView;

use crate::bridge::Page;

/// 面板上发生的事。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Event {
    /// 用户要关掉它：关闭按钮、⌘W、页面的 `window.close()`。面板自己不关，由收到的一方决定。
    Close,
    GotKeyboard,
    /// 键盘给了别的窗口。
    LostFocus,
    /// 移动了，或者改了大小。
    Changed,
}

struct Floating {
    panel: Retained<FloatingPanel>,
    webview: Retained<WKWebView>,
    /// 面板只弱引用它的代理。
    _delegate: Retained<Delegate>,
}

thread_local! {
    /// 都在主线程上。
    static OPEN: RefCell<HashMap<Page, Floating>> = RefCell::default();
}

/// 把 `window` 里的网页视图搬进一个新的面板。返回面板与搬过来的内容（还没有放进去：放在什么材质上由调用的一方决定）。
pub(crate) fn adopt(
    page: Page,
    window: &NSWindow,
    webview: &WKWebView,
    style: NSWindowStyleMask,
    main: MainThreadMarker,
    on_event: impl Fn(Event) + 'static,
) -> Option<(Retained<FloatingPanel>, Retained<NSView>)> {
    // 网页视图外面还有一层，没有被网页用掉的按键由它交给菜单：连它一起搬。
    let content = window.contentView()?;
    let size = content.frame().size;
    window.setContentView(Some(&NSView::new(main)));

    let panel =
        FloatingPanel::new(NSRect::new(NSPoint::ZERO, size), style | NSWindowStyleMask::NonactivatingPanel, main);
    // SAFETY: 由 Rust 持有，关闭时不能再由 AppKit 释放一次。
    unsafe { panel.setReleasedWhenClosed(false) };
    panel.setLevel(NSFloatingWindowLevel);
    // 应用本来就不在前面，不因此收起。
    panel.setHidesOnDeactivate(false);
    panel.setBecomesKeyOnlyIfNeeded(false);
    let delegate = Delegate::new(Box::new(on_event), main);
    panel.setDelegate(Some(ProtocolObject::from_ref(&*delegate)));
    // SAFETY: 网页视图由 Tauri 创建，是一个活着的对象，这里多持有一份。
    let webview = unsafe { Retained::retain(std::ptr::from_ref(webview).cast_mut()) }?;
    OPEN.with_borrow_mut(|open| open.insert(page, Floating { panel: panel.clone(), webview, _delegate: delegate }));
    Some((panel, content))
}

/// 这个页面的面板。只在主线程上调用。
pub(crate) fn get(page: Page) -> Option<Retained<FloatingPanel>> {
    OPEN.with_borrow(|open| open.get(&page).map(|floating| floating.panel.clone()))
}

/// 键盘给网页，而不是停在面板上。
pub(crate) fn focus_page(page: Page) {
    let floating = OPEN.with_borrow(|open| open.get(&page).map(|open| (open.panel.clone(), open.webview.clone())));
    if let Some((panel, webview)) = floating {
        panel.makeFirstResponder(Some(&webview));
    }
}

/// 网页视图已经销毁：收走面板。
pub(crate) fn remove(page: Page) {
    let removed = OPEN.with_borrow_mut(|open| open.remove(&page));
    if let Some(Floating { panel, .. }) = removed {
        panel.setDelegate(None);
        panel.orderOut(None);
    }
}

pub(crate) fn hide_all() {
    let panels: Vec<_> = OPEN.with_borrow(|open| open.values().map(|floating| floating.panel.clone()).collect());
    for panel in panels {
        panel.orderOut(None);
    }
}

define_class!(
    // SAFETY: NSPanel 可以有子类，没有别的要求；没有实现 Drop。
    #[unsafe(super(NSPanel))]
    #[thread_kind = MainThreadOnly]
    #[name = "AmaiFloatingPanel"]
    pub(crate) struct FloatingPanel;

    impl FloatingPanel {
        /// 没有标题栏的窗口缺省得不到键盘，里面就不能打字。
        #[unsafe(method(canBecomeKeyWindow))]
        fn can_become_key(&self) -> bool {
            true
        }

        #[unsafe(method(canBecomeMainWindow))]
        fn can_become_main(&self) -> bool {
            false
        }

        /// 缺省的做法是按一下关闭按钮，没有按钮时什么也不做。
        #[unsafe(method(performClose:))]
        fn perform_close(&self, _: Option<&AnyObject>) {
            if let Some(delegate) = self.delegate() {
                delegate.windowShouldClose(self);
            }
        }
    }

    unsafe impl NSObjectProtocol for FloatingPanel {}
);

impl FloatingPanel {
    fn new(frame: NSRect, style: NSWindowStyleMask, main: MainThreadMarker) -> Retained<Self> {
        let this = Self::alloc(main).set_ivars(());
        // SAFETY: 参数与 `NSPanel` 的声明一致。
        unsafe {
            msg_send![
                super(this),
                initWithContentRect: frame,
                styleMask: style,
                backing: NSBackingStoreType::Buffered,
                defer: false,
            ]
        }
    }

    /// 底下没有颜色，由内容自己的材质决定样子。
    pub fn clear_background(&self) {
        self.setOpaque(false);
        self.setBackgroundColor(Some(&NSColor::clearColor()));
    }

    pub fn set_minimum(&self, (width, height): (f64, f64)) {
        self.setMinSize(NSSize::new(width, height));
    }
}

define_class!(
    // SAFETY: NSObject 没有子类化的要求；没有实现 Drop。
    #[unsafe(super(NSObject))]
    #[thread_kind = MainThreadOnly]
    #[name = "AmaiFloatingPanelDelegate"]
    #[ivars = Box<dyn Fn(Event)>]
    struct Delegate;

    unsafe impl NSObjectProtocol for Delegate {}

    unsafe impl NSWindowDelegate for Delegate {
        #[unsafe(method(windowShouldClose:))]
        fn should_close(&self, _: &NSWindow) -> bool {
            self.ivars()(Event::Close);
            false
        }

        #[unsafe(method(windowDidBecomeKey:))]
        fn did_become_key(&self, _: &NSNotification) {
            self.ivars()(Event::GotKeyboard);
        }

        #[unsafe(method(windowDidResignKey:))]
        fn did_resign_key(&self, _: &NSNotification) {
            self.ivars()(Event::LostFocus);
        }

        #[unsafe(method(windowDidMove:))]
        fn did_move(&self, _: &NSNotification) {
            self.ivars()(Event::Changed);
        }

        #[unsafe(method(windowDidResize:))]
        fn did_resize(&self, _: &NSNotification) {
            self.ivars()(Event::Changed);
        }
    }
);

impl Delegate {
    fn new(on_event: Box<dyn Fn(Event)>, main: MainThreadMarker) -> Retained<Self> {
        let this = Self::alloc(main).set_ivars(on_event);
        // SAFETY: NSObject 的 init 没有别的要求。
        unsafe { msg_send![super(this), init] }
    }
}
