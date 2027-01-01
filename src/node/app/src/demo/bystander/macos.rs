use std::process::ExitCode;
use std::ptr::NonNull;

use block2::RcBlock;
use objc2::{MainThreadMarker, MainThreadOnly};
use objc2_app_kit::{
    NSApplication, NSApplicationActivationPolicy, NSBackingStoreType, NSTextView, NSWindow, NSWindowCollectionBehavior,
    NSWindowStyleMask,
};
use objc2_foundation::{NSPoint, NSRect, NSRunLoop, NSRunLoopCommonModes, NSSize, NSString, NSTimer};

use super::{Act, Bystander, FILLER, TITLE};

pub(super) fn run(bystander: Bystander) -> ExitCode {
    let main = MainThreadMarker::new().expect("runs on the main thread");
    let app = NSApplication::sharedApplication(main);
    app.setActivationPolicy(NSApplicationActivationPolicy::Accessory);
    let frame = NSRect::new(NSPoint::ZERO, NSSize::new(420.0, 260.0));
    // SAFETY: 参数与声明一致；由 Rust 持有，关闭时不释放。
    let window = unsafe {
        let window = NSWindow::initWithContentRect_styleMask_backing_defer(
            NSWindow::alloc(main),
            frame,
            NSWindowStyleMask::Titled | NSWindowStyleMask::Closable | NSWindowStyleMask::Resizable,
            NSBackingStoreType::Buffered,
            false,
        );
        window.setReleasedWhenClosed(false);
        window
    };
    let text = NSTextView::initWithFrame(NSTextView::alloc(main), frame);
    window.setTitle(&NSString::from_str(TITLE));
    window.setContentView(Some(&text));
    window.setCollectionBehavior(NSWindowCollectionBehavior::FullScreenPrimary);
    window.center();

    let timer = {
        let (app, window) = (app.clone(), window.clone());
        let tick = RcBlock::new(move |_: NonNull<NSTimer>| {
            let has_keyboard = app.isActive() && window.isKeyWindow();
            let act = |act| match act {
                Act::Activate => {
                    #[expect(deprecated, reason = "a background process has no other way to come forward")]
                    app.activateIgnoringOtherApps(true);
                    window.makeKeyAndOrderFront(None);
                }
                Act::Clear => text.setString(&NSString::new()),
                Act::Cover => {
                    text.setString(&NSString::from_str(&FILLER.repeat(400)));
                    if let Some(screen) = window.screen() {
                        window.setFrame_display(screen.visibleFrame(), true);
                    }
                }
                Act::FullScreen => window.toggleFullScreen(None),
                Act::Leave => std::process::exit(0),
            };
            bystander.tick(act, has_keyboard, text.string().to_string());
        });
        // SAFETY: 在主线程上建立，也只在主线程上触发。
        unsafe { NSTimer::timerWithTimeInterval_repeats_block(0.05, true, &tick) }
    };
    // SAFETY: 系统给出的常量。
    unsafe { NSRunLoop::mainRunLoop().addTimer_forMode(&timer, NSRunLoopCommonModes) };
    window.makeKeyAndOrderFront(None);
    window.makeFirstResponder(window.contentView().as_deref().map(AsRef::as_ref));
    app.run();
    ExitCode::SUCCESS
}
