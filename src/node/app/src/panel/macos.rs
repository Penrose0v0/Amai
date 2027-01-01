//! macOS 的助手面板：浮在别的窗口之上，得到键盘而不切换应用；玻璃材质，始终是深色。位置记在应用的偏好里。

use std::cell::{Cell, RefCell};
use std::ptr::NonNull;

use amai_node_core::preferences::keys::CHAT_FRAME;
use block2::RcBlock;
use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2::{MainThreadMarker, MainThreadOnly, Message, available};
use objc2_app_kit::{
    NSAnimatablePropertyContainer, NSAnimationContext, NSAppearance, NSAppearanceCustomization,
    NSAppearanceNameDarkAqua, NSApplication, NSAutoresizingMaskOptions, NSColor, NSEvent, NSGlassEffectView,
    NSGlassEffectViewStyle, NSRunningApplication, NSScreen, NSView, NSVisualEffectBlendingMode, NSVisualEffectMaterial,
    NSVisualEffectState, NSVisualEffectView, NSWindow, NSWindowAnimationBehavior, NSWindowCollectionBehavior,
    NSWindowStyleMask,
};
use objc2_core_foundation::CGFloat;
use objc2_foundation::{
    NSArray, NSIntersectsRect, NSNumber, NSPoint, NSPointInRect, NSRect, NSRectFromString, NSSize, NSString,
    NSUserDefaults, NSValue, ns_string,
};
use objc2_quartz_core::{
    CABasicAnimation, CAKeyframeAnimation, CALayer, CAMediaTiming, CAMediaTimingFunction, CAMediaTimingFunctionName,
    CATransform3D, NSValueCATransform3DAdditions, kCACornerCurveContinuous, kCAFillModeForwards,
    kCAMediaTimingFunctionEaseIn, kCAMediaTimingFunctionEaseInEaseOut, kCAMediaTimingFunctionEaseOut,
};
use objc2_web_kit::WKWebView;
use tauri::utils::config::BackgroundThrottlingPolicy;
use tauri::{AppHandle, Manager, WebviewWindowBuilder, Wry};

use crate::app::Parts;
use crate::bridge::Page;
use crate::floating::{self, Event, FloatingPanel};

const SIZE: NSSize = NSSize::new(460.0, 580.0);
const MINIMUM: (f64, f64) = (380.0, 400.0);
/// 缺省的位置离屏幕右下角多远。
const MARGIN: CGFloat = 20.0;
const CORNER_RADIUS: CGFloat = 25.0;
/// 出现的动画：略大一点出来，收到位，同时淡入。
const APPEAR_SECONDS: f64 = 0.30;
const APPEAR_SCALES: [CGFloat; 3] = [1.03, 0.99, 1.0];
const APPEAR_TIMES: [f64; 3] = [0.0, 0.55, 1.0];
/// 收起的动画：略微放大，同时淡出。
const LEAVE_SECONDS: f64 = 0.12;
const LEAVE_SCALE: CGFloat = 1.02;

// MARK: 准备

pub(crate) fn decorate(builder: WebviewWindowBuilder<'_, Wry, AppHandle>) -> WebviewWindowBuilder<'_, Wry, AppHandle> {
    builder
        .transparent(true)
        // 收起的几分钟里照常收着对话的变化，再打开时是最新的。
        .background_throttling(BackgroundThrottlingPolicy::Disabled)
        // 固定着的面板没有焦点时，点一下按钮就要有用，不能只是得到焦点。
        .accept_first_mouse(true)
}

/// 网页视图刚建好：搬进面板里。
pub(crate) fn prepare(app: AppHandle, window: &NSWindow, webview: &WKWebView, main: MainThreadMarker) {
    let style = NSWindowStyleMask::Borderless | NSWindowStyleMask::Resizable | NSWindowStyleMask::FullSizeContentView;
    let adopted = floating::adopt(Page::Assistant, window, webview, style, main, move |event| {
        let panel = &app.state::<Parts>().panel;
        match event {
            Event::Close => panel.close(&app),
            Event::GotKeyboard => panel.got_keyboard(),
            Event::LostFocus => panel.lost_focus(&app),
            Event::Changed => remember_frame(),
        }
    });
    let Some((panel, content)) = adopted else {
        tracing::error!("the assistant's window has no content");
        return;
    };
    // 出现在用户现在的空间里，包括别的应用全屏的那种；用户切到别的空间时留在原处。
    panel.setCollectionBehavior(
        NSWindowCollectionBehavior::MoveToActiveSpace | NSWindowCollectionBehavior::FullScreenAuxiliary,
    );
    panel.setHasShadow(true);
    panel.setMovableByWindowBackground(true);
    panel.set_minimum(MINIMUM);
    panel.setAnimationBehavior(NSWindowAnimationBehavior::None);
    panel.setContentView(Some(&card(&content, main)));
    // 放进玻璃之后再设：它会改窗口的这两项。
    panel.clear_background();
}

/// 圆角的一张：材质在下，内容在上。玻璃自己的方形投影由圆角裁掉，窗口的投影照旧。
fn card(content: &NSView, main: MainThreadMarker) -> Retained<NSView> {
    let card = NSView::initWithFrame(NSView::alloc(main), NSRect::new(NSPoint::ZERO, SIZE));
    round(&card);
    // 玻璃在两种外观下都是深的：跟着系统用浅色时，文字会看不清。网页也由此知道用深色。
    // SAFETY: 系统给出的常量。
    card.setAppearance(NSAppearance::appearanceNamed(unsafe { NSAppearanceNameDarkAqua }).as_deref());

    if available!(macos = 26.0) {
        let glass = NSGlassEffectView::new(main);
        glass.setCornerRadius(CORNER_RADIUS);
        glass.setStyle(NSGlassEffectViewStyle::Clear);
        glass.setTintColor(None);
        glass.setContentView(Some(content));
        fill(&card, &glass);
    } else {
        let blur = NSVisualEffectView::new(main);
        blur.setMaterial(NSVisualEffectMaterial::HUDWindow);
        blur.setBlendingMode(NSVisualEffectBlendingMode::BehindWindow);
        blur.setState(NSVisualEffectState::Active);
        blur.setEmphasized(false);
        fill(&card, &blur);
        let shade = NSView::new(main);
        shade.setWantsLayer(true);
        if let Some(layer) = shade.layer() {
            layer.setBackgroundColor(Some(&NSColor::colorWithWhite_alpha(0.0, 0.2).CGColor()));
        }
        fill(&card, &shade);
        fill(&card, content);
    }
    card
}

fn round(view: &NSView) {
    view.setWantsLayer(true);
    if let Some(layer) = view.layer() {
        layer.setCornerRadius(CORNER_RADIUS);
        // SAFETY: 系统给出的常量。
        layer.setCornerCurve(unsafe { kCACornerCurveContinuous });
        layer.setMasksToBounds(true);
    }
}

/// 铺满，跟着改大小。
fn fill(outer: &NSView, inner: &NSView) {
    inner.setFrame(outer.bounds());
    inner.setAutoresizingMask(
        NSAutoresizingMaskOptions::ViewWidthSizable | NSAutoresizingMaskOptions::ViewHeightSizable,
    );
    outer.addSubview(inner);
}

pub(super) fn remove() {
    floating::remove(Page::Assistant);
}

// MARK: 出现与收起

/// 非激活的面板不改变哪个应用在前面，没有要先记下的。
pub(super) fn will_open() {}

pub(super) fn show(takes_keyboard: bool) -> bool {
    let Some(panel) = floating::get(Page::Assistant) else { return false };
    let main = panel.mtm();
    let frame = saved_frame(main)
        .or_else(|| NSScreen::mainScreen(main).map(|screen| bottom_right(&screen, SIZE)))
        .unwrap_or_else(|| panel.frame());
    panel.setFrame_display(frame, false);
    present(&panel, takes_keyboard);
    true
}

thread_local! {
    /// 每次出现与收起加一：收起的动画做完时，靠它知道这期间有没有又打开。
    static TURN: Cell<u64> = const { Cell::new(0) };
}

fn next_turn() -> u64 {
    TURN.set(TURN.get() + 1);
    TURN.get()
}

/// 键盘马上回到之前的窗口（那个应用一直在前面），面板随后淡出。
pub(super) fn hide(_: bool) {
    let Some(panel) = floating::get(Page::Assistant) else { return };
    let turn = next_turn();
    // 在别的空间里没有人看着；再放到前面还会把它带到这个空间来。
    if !panel.isOnActiveSpace() {
        panel.orderOut(None);
        return;
    }
    if panel.isKeyWindow() {
        yield_key(&panel);
    }
    panel.setIgnoresMouseEvents(true);
    if let Some(layer) = panel.contentView().and_then(|content| content.layer()) {
        layer.addAnimation_forKey(&swell(&layer), Some(ns_string!("leave")));
    }
    let fading = panel.clone();
    // SAFETY: 系统给出的常量。
    let easing = unsafe { kCAMediaTimingFunctionEaseIn };
    fade(&panel, 0.0, LEAVE_SECONDS, easing, move || {
        if TURN.get() == turn {
            fading.orderOut(None);
            rest(&fading);
        }
    });
}

/// 收起的动画留下的都去掉。
fn rest(panel: &FloatingPanel) {
    if let Some(layer) = panel.contentView().and_then(|content| content.layer()) {
        layer.removeAnimationForKey(ns_string!("leave"));
    }
    panel.setIgnoresMouseEvents(false);
}

/// 显示着的面板在别的空间，或者鼠标在另一块屏幕上：搬过来。
pub(super) fn come_here() -> bool {
    let Some(panel) = floating::get(Page::Assistant) else { return false };
    if !panel.isOnActiveSpace() {
        present(&panel, true);
        return true;
    }
    let mouse = NSEvent::mouseLocation();
    let under_mouse = NSScreen::screens(panel.mtm()).iter().find(|screen| NSPointInRect(mouse, screen.frame()));
    match under_mouse {
        Some(screen) if panel.screen().is_some_and(|current| current != screen) => {
            panel.setFrame_display(bottom_right(&screen, panel.frame().size), true);
            present(&panel, true);
            true
        }
        _ => false,
    }
}

/// 键盘不在面板上，也不在应用的另一个窗口上。
pub(super) fn user_has_left() -> bool {
    MainThreadMarker::new().is_none_or(|main| NSApplication::sharedApplication(main).keyWindow().is_none())
}

/// 鼠标的哪个键正按着，不管在哪个应用里。
pub(super) fn is_mouse_down() -> bool {
    NSEvent::pressedMouseButtons() != 0
}

pub(super) fn is_under_mouse() -> bool {
    floating::get(Page::Assistant)
        .is_some_and(|panel| panel.isOnActiveSpace() && NSPointInRect(NSEvent::mouseLocation(), panel.frame()))
}

pub(super) fn focus_page() {
    floating::focus_page(Page::Assistant);
}

/// 已经显示着的面板拿过键盘。
pub(super) fn take_keyboard() {
    if let Some(panel) = floating::get(Page::Assistant) {
        panel.makeKeyAndOrderFront(None);
        floating::focus_page(Page::Assistant);
    }
}

// MARK: 给 Agent 的操作让开

/// 键盘在不切换应用的面板上（助手或配对确认）。
pub(super) fn has_keyboard() -> bool {
    MainThreadMarker::new()
        .is_some_and(|main| !is_app_in_front() && NSApplication::sharedApplication(main).keyWindow().is_some())
}

/// 应用自己在前面：主窗口或设置，键盘属于它。面板拿着键盘时 `NSApplication` 也说自己是激活的，不能问它。
pub(super) fn is_app_in_front() -> bool {
    NSRunningApplication::currentApplication().isActive()
}

/// 把面板移出屏幕，键盘就回到前台应用；再放回来，但不要键盘。
pub(super) fn give_keyboard_back() -> bool {
    let Some(window) = MainThreadMarker::new().and_then(|main| NSApplication::sharedApplication(main).keyWindow())
    else {
        return true;
    };
    yield_key(&window);
    true
}

fn yield_key(window: &NSWindow) {
    window.orderOut(None);
    window.orderFrontRegardless();
}

thread_local! {
    /// 为了让点击穿过而改过的窗口，之后只恢复它们。
    static TRANSPARENT: RefCell<Vec<Retained<NSWindow>>> = const { RefCell::new(Vec::new()) };
}

/// 自己的窗口对鼠标透明：点击穿过它们，落在下面的窗口上。在主线程上调用。
pub(crate) fn set_mouse_transparent(transparent: bool) -> bool {
    let Some(main) = MainThreadMarker::new() else { return false };
    if transparent {
        let windows = NSApplication::sharedApplication(main).windows();
        for window in windows.iter().filter(|window| !window.ignoresMouseEvents()) {
            window.setIgnoresMouseEvents(true);
            TRANSPARENT.with_borrow_mut(|changed| changed.push(window));
        }
    } else {
        for window in TRANSPARENT.take() {
            window.setIgnoresMouseEvents(false);
        }
    }
    true
}

fn present(panel: &FloatingPanel, takes_keyboard: bool) {
    next_turn();
    rest(panel);
    panel.setAlphaValue(0.0);
    if takes_keyboard {
        panel.makeKeyAndOrderFront(None);
        floating::focus_page(Page::Assistant);
    } else {
        panel.orderFrontRegardless();
    }

    if let Some(layer) = panel.contentView().and_then(|content| content.layer()) {
        layer.addAnimation_forKey(&pop(&layer), Some(ns_string!("appear")));
    }
    // SAFETY: 系统给出的常量。
    fade(panel, 1.0, APPEAR_SECONDS, unsafe { kCAMediaTimingFunctionEaseOut }, || {});
}

fn fade(
    panel: &FloatingPanel,
    alpha: CGFloat,
    seconds: f64,
    easing: &'static CAMediaTimingFunctionName,
    done: impl Fn() + 'static,
) {
    let panel = panel.retain();
    let changes = RcBlock::new(move |context: NonNull<NSAnimationContext>| {
        // SAFETY: 由 AppKit 给出，在这个闭包期间有效。
        let context = unsafe { context.as_ref() };
        context.setDuration(seconds);
        context.setTimingFunction(Some(&timing(easing)));
        context.setAllowsImplicitAnimation(true);
        panel.animator().setAlphaValue(alpha);
    });
    NSAnimationContext::runAnimationGroup_completionHandler(&changes, Some(&RcBlock::new(done)));
}

/// 做完之后停在最后的样子，直到窗口移出屏幕。
fn swell(layer: &CALayer) -> Retained<CABasicAnimation> {
    let animation = CABasicAnimation::animationWithKeyPath(Some(ns_string!("transform")));
    // SAFETY: `transform` 的值是 `CATransform3D`；系统给出的常量。
    unsafe {
        animation.setToValue(Some(&NSValue::valueWithCATransform3D(centered_scale(layer, LEAVE_SCALE))));
        animation.setFillMode(kCAFillModeForwards);
    }
    animation.setRemovedOnCompletion(false);
    animation.setDuration(LEAVE_SECONDS);
    // SAFETY: 系统给出的常量。
    animation.setTimingFunction(Some(&timing(unsafe { kCAMediaTimingFunctionEaseIn })));
    animation
}

fn pop(layer: &CALayer) -> Retained<CAKeyframeAnimation> {
    let animation = CAKeyframeAnimation::animationWithKeyPath(Some(ns_string!("transform")));
    let scales = APPEAR_SCALES.map(|scale| {
        // SAFETY: 变换是一个普通的值。
        let value: Retained<AnyObject> =
            unsafe { NSValue::valueWithCATransform3D(centered_scale(layer, scale)) }.into();
        value
    });
    // SAFETY: `transform` 的值是 `CATransform3D`；系统给出的常量。
    unsafe {
        animation.setValues(Some(&NSArray::from_retained_slice(&scales)));
        animation.setTimingFunctions(Some(&NSArray::from_retained_slice(&[
            timing(kCAMediaTimingFunctionEaseOut),
            timing(kCAMediaTimingFunctionEaseInEaseOut),
        ])));
    }
    animation.setKeyTimes(Some(&NSArray::from_retained_slice(&APPEAR_TIMES.map(NSNumber::new_f64))));
    animation.setDuration(APPEAR_SECONDS);
    animation
}

fn timing(name: &'static CAMediaTimingFunctionName) -> Retained<CAMediaTimingFunction> {
    CAMediaTimingFunction::functionWithName(name)
}

/// 绕中心缩放。视图的图层以左下角为锚点，直接缩放会往一边跑。
fn centered_scale(layer: &CALayer, scale: CGFloat) -> CATransform3D {
    let (bounds, anchor) = (layer.bounds(), layer.anchorPoint());
    let offset =
        |origin: CGFloat, length: CGFloat, anchor: CGFloat| (origin + length / 2.0 - anchor * length) * (1.0 - scale);
    CATransform3D::new_translation(
        offset(bounds.origin.x, bounds.size.width, anchor.x),
        offset(bounds.origin.y, bounds.size.height, anchor.y),
        0.0,
    )
    .scale(scale, scale, 1.0)
}

// MARK: 位置

fn bottom_right(screen: &NSScreen, size: NSSize) -> NSRect {
    let visible = screen.visibleFrame();
    let x = visible.origin.x + visible.size.width - size.width - MARGIN;
    NSRect::new(NSPoint::new(x, visible.origin.y + MARGIN), size)
}

/// 上次的位置。那块屏幕已经拔掉时没有。
fn saved_frame(main: MainThreadMarker) -> Option<NSRect> {
    let text = NSUserDefaults::standardUserDefaults().stringForKey(&NSString::from_str(CHAT_FRAME))?;
    let frame = NSRectFromString(&text);
    let is_on_screen = NSScreen::screens(main).iter().any(|screen| NSIntersectsRect(screen.visibleFrame(), frame));
    (frame.size.width > 0.0 && frame.size.height > 0.0 && is_on_screen).then_some(frame)
}

fn remember_frame() {
    // 没有显示时的移动是应用自己放的。
    let Some(panel) = floating::get(Page::Assistant).filter(|panel| panel.isVisible()) else { return };
    let frame = NSString::from_rect(panel.frame());
    // SAFETY: 值是字符串，可以存进偏好。
    unsafe {
        NSUserDefaults::standardUserDefaults().setObject_forKey(Some(&frame), &NSString::from_str(CHAT_FRAME));
    }
}
