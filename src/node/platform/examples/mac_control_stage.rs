//! 在真的桌面上检查点击、滚动与按键：只对自己打开的一个合成窗口操作。
//!
//! ```text
//! cargo run -p amai-node-platform --example mac_control_stage -- [选项]
//!
//! （没有选项）   打开合成窗口并操作它，约 10 秒。这期间不要碰鼠标与键盘；全部通过时以 0 退出
//! --look        不发出任何输入：屏幕是否锁着、权限、键盘布局。锁屏时也能运行
//! ```
//!
//! 需要辅助功能权限（算在执行这条命令的终端头上），没有时以 2 退出；锁屏时以 3 退出，不发出任何输入。
//! 每次操作之前都核对：那个位置最前面的是合成窗口，前台应用也是它。对不上就停下，不会点到别的窗口上。

#[cfg(not(target_os = "macos"))]
fn main() {}

#[cfg(target_os = "macos")]
#[path = "../tests/mac_system_support/front.rs"]
mod front;

#[cfg(target_os = "macos")]
fn main() -> std::process::ExitCode {
    if std::env::args().nth(1).as_deref() == Some("--fixture") {
        fixture::run();
        return std::process::ExitCode::SUCCESS;
    }
    checks::main()
}

#[cfg(target_os = "macos")]
mod checks {
    use std::io::{BufRead, BufReader, Write};
    use std::process::{Child, ChildStdin, Command, ExitCode, Stdio};
    use std::sync::mpsc::{Receiver, channel};
    use std::time::{Duration, Instant};

    use amai_node_core::control::keys::{KeyStroke, TypingStep};
    use amai_node_core::geometry::{Point, Rect};
    use amai_node_core::platform::{
        FrontmostAppSource, InputPoster, MouseButton, Permission, PermissionSource, RawWindow, SessionLock,
        WindowListSource,
    };
    use amai_node_platform::macos::control::{SystemInputPoster, SystemSessionLock, layout_key};
    use amai_node_platform::macos::{
        SystemFrontmostAppSource, SystemPermissionSource, SystemWindowListSource, main_loop,
    };

    use objc2::MainThreadMarker;
    use objc2_app_kit::NSApplication;

    use super::front::bring_to_front;

    pub fn main() -> ExitCode {
        let runtime = tokio::runtime::Runtime::new().expect("starting the runtime");
        let only_looks = match std::env::args().nth(1).as_deref() {
            None => false,
            Some("--look") => true,
            Some(_) => {
                eprintln!("options: --look");
                return ExitCode::from(64);
            }
        };
        // 没有连上窗口服务器的进程问不出一个位置上是哪个窗口，点击会全部被拒绝。
        NSApplication::sharedApplication(MainThreadMarker::new().expect("main thread"));
        // 输入法与"前台应用是谁"都要主线程的 run loop。
        main_loop::block_on(&runtime, async move { if only_looks { look() } else { operate() } })
    }

    fn look() -> ExitCode {
        println!("locked: {}", SystemSessionLock.is_locked());
        println!("accessibility: {:?}", SystemPermissionSource.status(Permission::Accessibility));
        println!("screen recording: {:?}", SystemPermissionSource.status(Permission::ScreenRecording));
        for character in ['a', 'A', '1', '!', '/', '+', '你'] {
            println!("{character:?} is on {:?}", layout_key(character));
        }
        let plain = |character| layout_key(character).expect("the keyboard layout").map(|(_, shift)| shift);
        let is_right = (plain('a'), plain('A'), plain('你')) == (Some(false), Some(true), None);
        println!("{}", if is_right { "ok" } else { "FAILED: the layout is not understood" });
        if is_right { ExitCode::SUCCESS } else { ExitCode::FAILURE }
    }

    /// 合成窗口的程序。它把收到的每个事件打印成一行。
    struct Stage {
        child: Child,
        input: ChildStdin,
        lines: Receiver<String>,
        frame: Rect,
    }

    impl Stage {
        fn launch() -> Self {
            let own = std::env::current_exe().expect("this program");
            let mut child = Command::new(own)
                .arg("--fixture")
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()
                .expect("the window starts");
            let (input, output) = (child.stdin.take().expect("stdin"), child.stdout.take().expect("stdout"));
            let (sender, lines) = channel();
            std::thread::spawn(move || {
                for line in BufReader::new(output).lines().map_while(Result::ok) {
                    let _ = sender.send(line);
                }
            });
            let ready: String = lines.recv_timeout(Duration::from_secs(20)).expect("the window opens");
            let numbers: Vec<f64> = ready.split(' ').filter_map(|part| part.parse().ok()).collect();
            let [x, y, width, height] = numbers[..] else { panic!("{ready}") };
            Self { child, input, lines, frame: Rect::new(x, y, width, height) }
        }

        fn point(&self, x: f64, y: f64) -> Point {
            Point::new(self.frame.x + x, self.frame.y + y)
        }

        /// 可以操作：那个位置最前面的窗口是它的，它也是前台应用。
        fn is_in_front(&self, at: Point) -> bool {
            let list = SystemWindowListSource.snapshot().expect("the window list");
            // 程序坞与通知中心各有一个铺满屏幕、让鼠标穿过的窗口，层级比普通窗口高。
            let is_ordinary = |window: &&RawWindow| window.layer == 0 && window.alpha > 0.0;
            let top = list.windows.iter().filter(is_ordinary).find(|window| window.frame.contains(at));
            top.is_some_and(|window| window.pid == self.child.id()) && self.has_keyboard()
        }

        fn has_keyboard(&self) -> bool {
            SystemFrontmostAppSource.frontmost_app().is_some_and(|app| app.pid == self.child.id())
        }

        /// 之后一秒里收到的、以 `prefixes` 开头的事件；够 `count` 个就不再等。
        fn events(&self, prefix: &str, count: usize) -> Vec<String> {
            let deadline = Instant::now() + Duration::from_secs(1);
            let mut found = Vec::new();
            while found.len() < count {
                let left = deadline.saturating_duration_since(Instant::now());
                let Ok(line) = self.lines.recv_timeout(left) else { break };
                if line.starts_with(prefix) {
                    found.push(line);
                }
            }
            found
        }

        fn ask(&mut self, command: &str) -> String {
            writeln!(self.input, "{command}").expect("the window is open");
            self.events(command, 1).pop().unwrap_or_default()
        }
    }

    impl Drop for Stage {
        fn drop(&mut self) {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }

    fn operate() -> ExitCode {
        if !SystemPermissionSource.status(Permission::Accessibility).allows() {
            eprintln!(
                "Accessibility permission is missing. Allow the application this command runs in under System Settings → \
                 Privacy & Security → Accessibility (系统设置 → 隐私与安全性 → 辅助功能), then run the command again."
            );
            return ExitCode::from(2);
        }
        if SystemSessionLock.is_locked() {
            eprintln!("The screen is locked. Nothing was sent.");
            return ExitCode::from(3);
        }
        let mut stage = Stage::launch();
        let middle = stage.point(200.0, 150.0);
        bring_to_front(stage.child.id());
        // 窗口列表比"前台应用是谁"晚一点跟上。
        std::thread::sleep(Duration::from_millis(300));
        if !stage.is_in_front(middle) {
            eprintln!("The synthetic window did not come to the front. Nothing was sent.");
            return ExitCode::FAILURE;
        }
        let mut failed = 0;
        let mut check = |what: &str, is_right: bool, seen: String| {
            println!("{} {what}: {seen}", if is_right { "ok    " } else { "FAILED" });
            failed += u32::from(!is_right);
        };
        let input = SystemInputPoster;
        let may_act = |stage: &Stage| {
            assert!(stage.is_in_front(middle), "another window came to the front; stopped before touching it");
        };

        for (button, name) in [(MouseButton::Left, "left"), (MouseButton::Right, "right")] {
            may_act(&stage);
            input.click(middle, button, 1).expect("a click");
            let seen = stage.events(name, 2);
            check(
                "a click",
                seen == [format!("{name} down 200 150 1"), format!("{name} up 200 150 1")],
                format!("{seen:?}"),
            );
        }
        may_act(&stage);
        input.click(middle, MouseButton::Left, 2).expect("a double click");
        let seen = stage.events("left", 4);
        check("a double click", seen.last().is_some_and(|last| last == "left up 200 150 2"), format!("{seen:?}"));
        // 自己的窗口不点；让鼠标穿过的不算在内。
        may_act(&stage);
        let own = stage.ask("own");
        check("a program does not click its own window", own == "own Err(OwnWindow) Err(OwnWindow)", own);
        let seen = stage.events("left", 1);
        check("nothing reached it", seen.is_empty(), format!("{seen:?}"));
        let through = stage.ask("through");
        check("a window that lets the mouse through is not in the way", through == "through true false", through);
        may_act(&stage);
        input.scroll(middle, 0, 3).expect("scrolling");
        let seen = stage.events("scroll", 1);
        check("scrolling down", seen == ["scroll 0 -3"], format!("{seen:?}"));

        // 按下⌘A 选中全部，再输入就替换掉原来的。
        let press = |stage: &Stage, keys: &str| {
            assert!(stage.has_keyboard(), "another application came to the front; stopped before typing");
            input.press(stage.child.id(), &KeyStroke::parse(keys).expect("a key")).expect("a key press");
            std::thread::sleep(Duration::from_millis(100));
        };
        let write = |stage: &Stage, text: &str| {
            let done = input.type_text(stage.child.id(), &TypingStep::steps(text), &|| stage.has_keyboard());
            done.expect("typing");
            std::thread::sleep(Duration::from_millis(300));
        };
        press(&stage, "cmd+a");
        let text = "Hello, wide world — 你好，世界 👋🏽 café\n\tsecond line";
        write(&stage, text);
        let expected = format!("text {text:?}");
        let seen = stage.ask("text");
        check("typing", seen == expected, seen);
        press(&stage, "shift+left");
        press(&stage, "shift+left");
        write(&stage, "X!");
        let seen = stage.ask("text");
        check("selecting and replacing", seen == format!("text {:?}", format!("{}X!", &text[..text.len() - 2])), seen);
        press(&stage, "backspace");
        let seen = stage.ask("text");
        check("backspace", seen.ends_with("liX\""), seen);
        let held = stage.ask("modifiers");
        check("no modifier is left pressed", held == "modifiers 0", held);
        println!("{failed} failed");
        if failed == 0 { ExitCode::SUCCESS } else { ExitCode::FAILURE }
    }
}

/// 一个窗口，里面是一个文本框。
#[cfg(target_os = "macos")]
mod fixture {
    use std::cell::OnceCell;

    use amai_node_core::geometry::Point;
    use amai_node_core::platform::{InputPoster, MouseButton};
    use amai_node_platform::macos::control::SystemInputPoster;
    use dispatch2::DispatchQueue;
    use objc2::rc::Retained;
    use objc2::{MainThreadMarker, MainThreadOnly, define_class, msg_send};
    use objc2_app_kit::{
        NSApplication, NSApplicationActivationPolicy, NSBackingStoreType, NSColor, NSEvent, NSEventModifierFlags,
        NSEventType, NSScreen, NSTextView, NSWindow, NSWindowStyleMask,
    };
    use objc2_foundation::{NSDate, NSPoint, NSRect, NSRunLoop, NSSize, NSString};

    const SIZE: (f64, f64) = (400.0, 300.0);

    define_class!(
        // SAFETY: NSWindow 可以继承；没有实现 `Drop`。
        #[unsafe(super(NSWindow))]
        #[thread_kind = MainThreadOnly]
        struct StageWindow;

        impl StageWindow {
            #[unsafe(method(sendEvent:))]
            fn send_event(&self, event: &NSEvent) {
                report(event);
                let kind = event.r#type();
                // 右键不交给文本框：它会弹出菜单。
                if kind != NSEventType::RightMouseDown && kind != NSEventType::RightMouseUp {
                    // SAFETY: 调用父类的同一个方法。
                    unsafe { msg_send![super(self), sendEvent: event] }
                }
            }
        }
    );

    /// 事件的位置换成窗口左上角起的坐标。
    fn report(event: &NSEvent) {
        let at = event.locationInWindow();
        let place = || format!("{} {}", at.x.round(), (SIZE.1 - at.y).round());
        match event.r#type() {
            NSEventType::LeftMouseDown => println!("left down {} {}", place(), event.clickCount()),
            NSEventType::LeftMouseUp => println!("left up {} {}", place(), event.clickCount()),
            NSEventType::RightMouseDown => println!("right down {} {}", place(), event.clickCount()),
            NSEventType::RightMouseUp => println!("right up {} {}", place(), event.clickCount()),
            NSEventType::ScrollWheel => println!("scroll {} {}", event.scrollingDeltaX(), event.scrollingDeltaY()),
            _ => {}
        }
    }

    thread_local! {
        static TEXT: OnceCell<Retained<NSTextView>> = const { OnceCell::new() };
    }

    pub fn run() {
        let mtm = MainThreadMarker::new().expect("main thread");
        let app = NSApplication::sharedApplication(mtm);
        app.setActivationPolicy(NSApplicationActivationPolicy::Regular);
        let screen = NSScreen::mainScreen(mtm).expect("a display").visibleFrame();
        let primary = NSScreen::screens(mtm).firstObject().expect("a display").frame().size.height;
        let origin = NSPoint::new(
            (screen.origin.x + (screen.size.width - SIZE.0) / 2.0).round(),
            (screen.origin.y + (screen.size.height - SIZE.1) / 2.0).round(),
        );
        let frame = NSRect::new(origin, NSSize::new(SIZE.0, SIZE.1));
        // SAFETY: 参数有效；引用计数由 `Retained` 管理，所以关掉关闭时的自动释放。
        let window: Retained<StageWindow> = unsafe {
            msg_send![
                StageWindow::alloc(mtm),
                initWithContentRect: frame,
                styleMask: NSWindowStyleMask::Titled,
                backing: NSBackingStoreType::Buffered,
                defer: false,
            ]
        };
        // SAFETY: 同上。
        unsafe { window.setReleasedWhenClosed(false) };
        window.setTitle(&NSString::from_str("Amai synthetic control stage"));
        window.setBackgroundColor(Some(&NSColor::whiteColor()));
        let text = NSTextView::initWithFrame(NSTextView::alloc(mtm), NSRect::new(NSPoint::ZERO, frame.size));
        text.setString(&NSString::from_str("synthetic"));
        // 自动更正与智能标点会改掉输入的内容。
        text.setAutomaticSpellingCorrectionEnabled(false);
        text.setAutomaticQuoteSubstitutionEnabled(false);
        text.setAutomaticDashSubstitutionEnabled(false);
        text.setAutomaticTextReplacementEnabled(false);
        window.setContentView(Some(&text));
        // ⌘A 平时由菜单交给文本框，这个程序没有菜单。
        window.makeFirstResponder(Some(&text));
        app.setMainMenu(Some(&menu(mtm)));
        TEXT.with(|slot| slot.set(text).ok());
        window.makeKeyAndOrderFront(None);
        app.activate();
        println!("ready {} {} {} {}", origin.x, primary - origin.y - SIZE.1, SIZE.0, SIZE.1);

        std::thread::spawn(|| {
            for line in std::io::stdin().lines().map_while(Result::ok) {
                DispatchQueue::main().exec_async(move || answer(&line));
            }
            std::process::exit(0);
        });
        app.run();
    }

    fn menu(mtm: MainThreadMarker) -> Retained<objc2_app_kit::NSMenu> {
        use objc2_app_kit::{NSMenu, NSMenuItem};
        let (bar, edit) = (NSMenu::new(mtm), NSMenu::new(mtm));
        // SAFETY: 选择子由文本框实现，没有别的参数。
        unsafe {
            edit.addItemWithTitle_action_keyEquivalent(
                &NSString::from_str("Select All"),
                Some(objc2::sel!(selectAll:)),
                &NSString::from_str("a"),
            );
        }
        let item = NSMenuItem::new(mtm);
        item.setSubmenu(Some(&edit));
        bar.addItem(&item);
        bar
    }

    /// 窗口与它正中的位置（AppKit 的坐标）。
    fn own_window() -> (Retained<NSWindow>, NSPoint) {
        let window = TEXT.with(|text| text.get().and_then(|text| text.window())).expect("the window");
        let origin = window.frame().origin;
        (window, NSPoint::new(origin.x + SIZE.0 / 2.0, origin.y + SIZE.1 / 2.0))
    }

    fn answer(command: &str) {
        match command {
            "text" => TEXT.with(|text| {
                println!("text {:?}", text.get().expect("the text view").string().to_string());
            }),
            "own" => {
                let (window, _) = own_window();
                let frame = window.frame();
                let primary = NSScreen::screens(window.mtm()).firstObject().expect("a display").frame().size.height;
                let middle = Point::new(frame.origin.x + SIZE.0 / 2.0, primary - frame.origin.y - SIZE.1 / 2.0);
                // 确认落点要用主线程：不能在这里等。
                std::thread::spawn(move || {
                    let click = SystemInputPoster.click(middle, MouseButton::Left, 1);
                    println!("own {click:?} {:?}", SystemInputPoster.scroll(middle, 0, 1));
                });
            }
            "through" => {
                let (window, middle) = own_window();
                let is_hit = |window: &NSWindow| {
                    let hit = NSWindow::windowNumberAtPoint_belowWindowWithWindowNumber(middle, 0, window.mtm());
                    hit == window.windowNumber()
                };
                let before = is_hit(&window);
                window.setIgnoresMouseEvents(true);
                // 主循环把改动交给窗口服务器，过一会儿才生效。
                NSRunLoop::currentRunLoop().runUntilDate(&NSDate::dateWithTimeIntervalSinceNow(0.2));
                let after = is_hit(&window);
                window.setIgnoresMouseEvents(false);
                println!("through {before} {after}");
            }
            "modifiers" => {
                let held = NSEvent::modifierFlags_class() & NSEventModifierFlags::DeviceIndependentFlagsMask;
                println!("modifiers {}", (held & !NSEventModifierFlags::CapsLock).0);
            }
            _ => {}
        }
    }
}
