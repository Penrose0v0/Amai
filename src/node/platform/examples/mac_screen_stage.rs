//! 合成窗口：截图测试只截它。
//!
//! 每个参数一个窗口：`标题,x,y,宽,高,内容[,选项…]`，坐标是全局坐标（主屏左上为原点，点），内容是 `page` 或 `#rrggbb`。
//! 选项：`shadow` 带阴影，`floating` 放在浮动面板的层上，`glass` 背景透明、只铺三成的颜色（窗口的不透明度仍是 1）。
//! 窗口编号逐行打印到标准输出。标准输入上一行一个命令：`page N` 换内容，`quit` 或输入结束时退出。
//! 窗口不激活、不接收鼠标事件，不打断正在使用电脑的人。

#[cfg(not(target_os = "macos"))]
fn main() {}

#[cfg(target_os = "macos")]
fn main() {
    stage::run();
}

#[cfg(target_os = "macos")]
#[path = "../tests/mac_screen_support/page.rs"]
#[allow(dead_code)]
mod page;

#[cfg(target_os = "macos")]
mod stage {
    use std::cell::Cell;
    use std::io::Write;

    use dispatch2::DispatchQueue;
    use objc2::rc::Retained;
    use objc2::{DefinedClass, MainThreadOnly, define_class, msg_send};
    use objc2_app_kit::{
        NSApplication, NSApplicationActivationPolicy, NSBackingStoreType, NSColor, NSFloatingWindowLevel, NSScreen,
        NSView, NSWindow, NSWindowAnimationBehavior, NSWindowStyleMask,
    };
    use objc2_foundation::{MainThreadMarker, NSPoint, NSRect, NSSize, NSString};

    use super::page;

    #[derive(Clone, Copy)]
    enum Content {
        Page,
        Solid([u8; 3]),
        /// 由窗口的背景画。
        Nothing,
    }

    struct Ivars {
        content: Content,
        index: Cell<usize>,
    }

    define_class!(
        // SAFETY: NSView 可以继承；没有实现 `Drop`。
        #[unsafe(super(NSView))]
        #[thread_kind = MainThreadOnly]
        #[ivars = Ivars]
        struct StageView;

        impl StageView {
            #[unsafe(method(isFlipped))]
            fn is_flipped(&self) -> bool {
                true
            }

            #[unsafe(method(drawRect:))]
            fn draw_rect(&self, _dirty: NSRect) {
                match self.ivars().content {
                    Content::Page => page::draw(self.ivars().index.get()),
                    Content::Solid(color) => {
                        let size = self.bounds().size;
                        page::fill([0.0, 0.0, size.width, size.height], color);
                    }
                    Content::Nothing => {}
                }
            }
        }
    );

    fn window(mtm: MainThreadMarker, spec: &str, primary_height: f64) -> (Retained<NSWindow>, Retained<StageView>) {
        let parts: Vec<&str> = spec.split(',').collect();
        let [title, x, y, width, height, content, ref options @ ..] = parts[..] else { panic!("bad window: {spec}") };
        let number = |text: &str| text.parse::<f64>().expect("number");
        let (x, y, width, height) = (number(x), number(y), number(width), number(height));
        let content = match content.strip_prefix('#') {
            Some(hex) => {
                let value = u32::from_str_radix(hex, 16).expect("color");
                Content::Solid([(value >> 16) as u8, (value >> 8) as u8, value as u8])
            }
            None => Content::Page,
        };
        // AppKit 的原点在主屏左下。
        let frame = NSRect::new(NSPoint::new(x, primary_height - y - height), NSSize::new(width, height));
        // SAFETY: 参数有效；引用计数由 `Retained` 管理，所以关掉关闭时的自动释放。
        let window = unsafe {
            let window = NSWindow::initWithContentRect_styleMask_backing_defer(
                NSWindow::alloc(mtm),
                frame,
                NSWindowStyleMask::Borderless,
                NSBackingStoreType::Buffered,
                false,
            );
            window.setReleasedWhenClosed(false);
            window
        };
        window.setTitle(&NSString::from_str(title));
        if options.contains(&"floating") {
            window.setLevel(NSFloatingWindowLevel);
        }
        window.setBackgroundColor(Some(&NSColor::whiteColor()));
        let content = match content {
            Content::Solid(color) if options.contains(&"glass") => {
                let [red, green, blue] = color.map(|value| f64::from(value) / 255.0);
                window.setOpaque(false);
                window.setBackgroundColor(Some(&NSColor::colorWithSRGBRed_green_blue_alpha(red, green, blue, 0.3)));
                Content::Nothing
            }
            content => content,
        };
        window.setHasShadow(options.contains(&"shadow"));
        // 出现时的缩放动画会让最初几帧的位置与大小都不对。
        window.setAnimationBehavior(NSWindowAnimationBehavior::None);
        window.setIgnoresMouseEvents(true);
        let view = StageView::alloc(mtm).set_ivars(Ivars { content, index: Cell::new(0) });
        // SAFETY: 调用父类的指定初始化方法。
        let view: Retained<StageView> =
            unsafe { msg_send![super(view), initWithFrame: NSRect::new(NSPoint::ZERO, frame.size)] };
        window.setContentView(Some(&view));
        window.orderFrontRegardless();
        view.displayIfNeeded();
        (window, view)
    }

    pub fn run() {
        let mtm = MainThreadMarker::new().expect("main thread");
        let app = NSApplication::sharedApplication(mtm);
        app.setActivationPolicy(NSApplicationActivationPolicy::Accessory);
        let primary_height = NSScreen::screens(mtm).firstObject().map_or(0.0, |screen| screen.frame().size.height);
        let windows: Vec<_> = std::env::args().skip(1).map(|spec| window(mtm, &spec, primary_height)).collect();
        for (window, _) in &windows {
            println!("{}", window.windowNumber());
        }
        println!("ready {}", std::process::id());
        std::io::stdout().flush().expect("stdout");

        std::thread::spawn(|| {
            for line in std::io::stdin().lines().map_while(Result::ok) {
                match line.split_once(' ') {
                    Some(("page", index)) => {
                        let index: usize = index.trim().parse().expect("page index");
                        DispatchQueue::main().exec_async(move || show(index));
                    }
                    _ => break,
                }
            }
            std::process::exit(0);
        });
        VIEWS.with(|views| views.replace(windows.iter().map(|(_, view)| view.clone()).collect()));
        app.run();
    }

    thread_local! {
        static VIEWS: std::cell::RefCell<Vec<Retained<StageView>>> = const { std::cell::RefCell::new(Vec::new()) };
    }

    fn show(index: usize) {
        VIEWS.with(|views| {
            for view in views.borrow().iter() {
                view.ivars().index.set(index);
                view.setNeedsDisplay(true);
                view.displayIfNeeded();
            }
        });
        println!("page {index}");
        std::io::stdout().flush().expect("stdout");
    }
}
