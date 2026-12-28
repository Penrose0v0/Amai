//! 在真实的应用上检查控件树与选区的读取。需要辅助功能权限：没有时说明怎么授权并以 2 退出，不弹授权框。
//!
//! ```text
//! cargo run -p amai-node-platform --example mac_system_ax -- [选项]
//!
//! （没有选项）          只读自己启动的合成应用，不打断使用；全部通过时以 0 退出
//! --front              再检查要它在前台的部分：网页（看不见的网页会被系统挂起），与"复制"的后备。它会自己到前台，
//!                      期间不要动鼠标与键盘；短暂借用剪贴板并还原
//! --app <应用标识>      读一个正在运行的应用最前面的窗口，并像正式运行时那样让它提供网页内容；只打印数量与耗时
//! --selection [秒]     过几秒读一次你在别的应用里选中的文字，读不到时会让它复制一次；只打印长度与来源
//! ```
//!
//! 权限算在执行这条命令的应用（终端）头上。

#[cfg(not(target_os = "macos"))]
fn main() {}

#[cfg(target_os = "macos")]
#[path = "../tests/mac_system_support/fixture.rs"]
mod fixture;
#[cfg(target_os = "macos")]
#[path = "../tests/mac_system_support/front.rs"]
mod front;

#[cfg(target_os = "macos")]
fn main() -> std::process::ExitCode {
    checks::main()
}

#[cfg(target_os = "macos")]
mod checks {
    use std::fmt::{self, Display, Formatter};
    use std::io::{BufRead, BufReader, Write};
    use std::process::{Child, ChildStdout, Command, ExitCode, Stdio};
    use std::time::{Duration, Instant};

    use amai_node_core::capture::{AxCapture, AxNode, AxSnapshot, AxTruncation, AxUnavailable, EditableRole};
    use amai_node_core::geometry::Rect;
    use amai_node_core::platform::{
        AccessibilityReader, AxReadLimits, AxTarget, FocusReading, FrontmostApp, FrontmostAppSource, Permission,
        PermissionSource, SecureInput, SecureInputDetector, SelectionSource, WindowListSource,
    };
    use amai_node_platform::macos::{
        SystemAccessibilityReader, SystemFrontmostAppSource, SystemPermissionSource, SystemSecureInputDetector,
        SystemSelectionSource, SystemWindowListSource, main_loop,
    };
    use dispatch2::DispatchQueue;
    use objc2_app_kit::NSPasteboard;

    use super::fixture::{self, TWIN_TITLES};
    use super::front;

    const HOW_TO_GRANT: &str = "Accessibility permission is missing. Allow the application this command runs in \
        (Terminal, iTerm, …) under System Settings → Privacy & Security → Accessibility \
        (系统设置 → 隐私与安全性 → 辅助功能), then run the command again.";

    pub fn main() -> ExitCode {
        let arguments: Vec<String> = std::env::args().skip(1).collect();
        let arguments: Vec<&str> = arguments.iter().map(String::as_str).collect();
        if arguments == ["--fixture"] {
            fixture::run();
            return ExitCode::SUCCESS;
        }
        let mode = match arguments[..] {
            [] => Mode::Synthetic { in_front: false },
            ["--front"] => Mode::Synthetic { in_front: true },
            ["--app", app_id] => Mode::App(app_id.to_owned()),
            ["--selection"] => Mode::Selection(Duration::from_secs(5)),
            ["--selection", seconds] => {
                Mode::Selection(Duration::from_secs(seconds.parse().expect("a number of seconds")))
            }
            _ => {
                eprintln!("options: --front | --app <bundle id> | --selection [seconds]");
                return ExitCode::from(64);
            }
        };
        if !SystemPermissionSource.status(Permission::Accessibility).allows() {
            eprintln!("{HOW_TO_GRANT}");
            return ExitCode::from(2);
        }
        // 没有复制的原因只写在日志里，不含内容。
        tracing_subscriber::fmt().with_env_filter("amai_node_platform=debug").with_writer(std::io::stderr).init();
        let runtime = tokio::runtime::Runtime::new().expect("starting the runtime");
        // 复制要在主线程上操作剪贴板，"前台应用是谁"也靠主线程的 run loop 更新。
        main_loop::block_on(&runtime, async move {
            match mode {
                Mode::Synthetic { in_front } => check_synthetic(in_front),
                Mode::App(app_id) => read_app(&app_id),
                Mode::Selection(delay) => read_selection(delay),
            }
        })
    }

    enum Mode {
        Synthetic { in_front: bool },
        App(String),
        Selection(Duration),
    }

    // MARK: 合成应用

    fn check_synthetic(in_front: bool) -> ExitCode {
        let mut report = Report::default();
        let mut app = Fixture::launch("Synthetic.framework");
        let before = app.signals();
        check_tree(&mut report, &mut app);
        check_windows(&mut report, &mut app);
        check_limits(&mut report, &mut app);
        let source = SystemSelectionSource::default();
        check_selection(&mut report, &mut app, &source);
        source.prepare(&app.identity);
        let after = app.signals();
        report.check("an ordinary application is never alerted", after == before, format!("{after:?}"));
        check_web_engines(&mut report);
        if in_front {
            if bring_to_front(&mut app) {
                check_web_page(&mut report, &mut app);
                check_web_selection(&mut report, &mut app, &source);
                check_clipboard(&mut report, &mut app, &source);
            } else {
                report.skip("the application in front", "the system did not bring it there");
            }
        }
        println!("{} failed", report.failed);
        if report.failed == 0 { ExitCode::SUCCESS } else { ExitCode::FAILURE }
    }

    fn check_tree(report: &mut Report, app: &mut Fixture) {
        let target = app.target(0, fixture::TITLE);
        let capture = read(&target);
        report.check("the window is found", capture.is_ok(), describe(&capture));
        let Ok(snapshot) = capture else { return };
        let controls = [
            ("AXWindow", fixture::TITLE, None),
            ("AXStaticText", fixture::LABEL, None),
            ("AXTextField", fixture::FIELD, Some(EditableRole::TextField)),
            ("AXTextField", fixture::SEARCH, Some(EditableRole::SearchField)),
            ("AXComboBox", fixture::COMBO, Some(EditableRole::ComboBox)),
            ("AXCheckBox", fixture::CHECKBOX, None),
        ];
        check_controls(report, &snapshot, &target, &controls);

        // 控件报告的范围比视图略大一圈。
        let field = app.secure_field;
        let is_located = matches!(snapshot.secure_field_frames[..], [frame]
            if covers(&frame, &field) && covers(&field.outset(4.0, 4.0), &frame));
        check_password(report, &snapshot, is_located);

        check_visible_lines(report, "before scrolling", &target, 0);
        app.send("scroll end");
        check_visible_lines(report, "after scrolling", &target, fixture::LINE_COUNT - 1);

        let rows = row_count(&snapshot);
        let is_short = (1..50).contains(&rows) && snapshot.visited_count < 300;
        let detail = format!("{rows} of {} rows, {} elements visited", fixture::ROW_COUNT, snapshot.visited_count);
        report.check("only the visible rows of a table are read", is_short, detail);

        let mut covered = target.clone();
        covered.visible_region[0].width = fixture::SIZE.0 / 2.0;
        let capture = read(&covered);
        let is_clipped =
            capture.as_ref().is_ok_and(|snapshot| row_count(snapshot) == 0 && snapshot.text().contains(fixture::LABEL));
        report.check("covered parts of a window are left out", is_clipped, describe(&capture));
    }

    fn check_controls(
        report: &mut Report,
        snapshot: &AxSnapshot,
        target: &AxTarget,
        controls: &[(&str, &str, Option<EditableRole>)],
    ) {
        for (role, text, editable) in controls {
            let node = snapshot.nodes.iter().find(|node| node.platform_role == *role && node.texts().contains(text));
            let is_placed = node.and_then(|node| node.frame).is_some_and(|frame| frame.intersects(&target.frame));
            report.check(text, node.is_some_and(|node| node.editable == *editable) && is_placed, role);
        }
    }

    fn check_password(report: &mut Report, snapshot: &AxSnapshot, is_located: bool) {
        report.check("the password field is located", is_located, format!("{:?}", snapshot.secure_field_frames));
        let text = snapshot.text();
        let is_hidden = !text.contains(fixture::SECRET) && !text.contains(['\u{2022}', '\u{25CF}']);
        report.check("the password is not read, not even its length", is_hidden, "");
    }

    /// 文本区里只有可见的一段，其中有第 `expected` 行。滚动之后排版要过一会儿才更新。
    fn check_visible_lines(report: &mut Report, when: &str, target: &AxTarget, expected: usize) {
        let expected = fixture::line(expected);
        let mut count = 0;
        let is_visible_part = eventually(Duration::from_secs(3), || {
            let Ok(snapshot) = read(target) else { return false };
            let area = snapshot.nodes.iter().find(|node| node.editable == Some(EditableRole::TextArea));
            let text = area.and_then(|area| area.value.clone()).unwrap_or_default();
            count = text.lines().count();
            (1..50).contains(&count) && text.lines().any(|line| line == expected)
        });
        let detail = format!("{count} of {} lines", fixture::LINE_COUNT);
        report.check(&format!("only the visible lines of a text area are read, {when}"), is_visible_part, detail);
    }

    fn check_windows(report: &mut Report, app: &mut Fixture) {
        let targets = [app.target(1, TWIN_TITLES[0]), app.target(2, TWIN_TITLES[1])];
        for (index, target) in targets.iter().enumerate() {
            let text = read(target).map(|snapshot| snapshot.text()).unwrap_or_default();
            let is_right = text.contains(TWIN_TITLES[index]) && !text.contains(TWIN_TITLES[1 - index]);
            report.check("stacked windows are told apart by title", is_right, TWIN_TITLES[index]);
        }
        app.send(&format!("rename {}", TWIN_TITLES[0]));
        let capture = read(&targets[0]);
        let is_refused = capture == Err(AxUnavailable::WindowNotFound);
        report.check("indistinguishable windows are not read", is_refused, describe(&capture));
        let mut moved = targets[1].clone();
        moved.frame.x += 400.0;
        let capture = read(&moved);
        report.check("a window that moved away is not read", capture == Err(AxUnavailable::WindowNotFound), "");
    }

    fn check_limits(report: &mut Report, app: &mut Fixture) {
        let target = app.target(0, fixture::TITLE);
        let capture = SystemAccessibilityReader.read(&target, &AxReadLimits::default());
        let is_complete = capture.as_ref().is_ok_and(|snapshot| !snapshot.is_truncated());
        report.check("the window is read within the default limits", is_complete, describe(&capture));

        let limits = AxReadLimits { time_limit: Duration::from_millis(1), ..AxReadLimits::default() };
        let capture = SystemAccessibilityReader.read(&target, &limits);
        let is_partial = capture.as_ref().is_ok_and(|snapshot| snapshot.truncations == [AxTruncation::TimeLimit]);
        report.check("a read that takes too long is cut short", is_partial, describe(&capture));

        app.send("block 1500");
        let (capture, elapsed) = timed(|| SystemAccessibilityReader.read(&target, &AxReadLimits::default()));
        let is_given_up = capture == Err(AxUnavailable::Unresponsive) && elapsed < Duration::from_millis(400);
        report.check("an application that hangs is given up", is_given_up, format!("{elapsed:.0?}"));
        // 应用恢复之后才会回答。
        app.send("signals");
        report.check("it is read again once it answers", read(&target).is_ok(), "");
    }

    fn check_selection(report: &mut Report, app: &mut Fixture, source: &SystemSelectionSource) {
        if SystemSecureInputDetector.secure_input() != SecureInput::Inactive {
            report
                .skip("selections", "secure input is active: the screen is locked, or a password field has the focus");
            return;
        }
        for (focus, expected) in [
            ("field", Some(fixture::SELECTED_IN_FIELD)),
            ("text", Some(fixture::SELECTED_IN_TEXT)),
            ("empty", None),
            ("nothing", None),
            ("editor", None),
            ("secure", None),
        ] {
            app.send(&format!("focus {focus}"));
            let (reading, elapsed) = timed(|| source.read(&app.identity, false));
            let is_right = reading.selected_text.as_deref() == expected && !reading.selection_is_copied;
            let detail = format!("{expected:?}, {elapsed:.0?}");
            report.check(&format!("the selection with the focus on: {focus}"), is_right, detail);
        }

        app.send("focus editor");
        let changes = clipboard_changes();
        let reading = source.read(&app.identity, true);
        let is_untouched = reading.selected_text.is_none() && clipboard_changes() == changes;
        report.check("nothing is copied from an application in the background", is_untouched, "");

        app.send("block 3000");
        let (reading, elapsed) = timed(|| source.read(&app.identity, false));
        let is_bounded = reading == FocusReading::default() && elapsed < Duration::from_millis(1400);
        report.check("a selection is not waited for", is_bounded, format!("{elapsed:.0?}"));
        app.send("focus nothing");
    }

    /// 网页引擎得知有辅助技术在场的两种方式：应用的角色被读到，或者开关被打开。
    fn check_web_engines(report: &mut Report) {
        for framework in ["Electron Framework.framework", "Chromium Embedded Framework.framework"] {
            let mut app = Fixture::launch(framework);
            let source = SystemSelectionSource::default();
            let before = app.signals();
            let is_read = read(&app.target(0, fixture::TITLE)).is_ok();
            source.read(&app.identity, false);
            let after = app.signals();
            report.check(&format!("reading does not alert {framework}"), is_read && after == before, "");

            source.prepare(&app.identity);
            let now = app.signals();
            let [role, manual, enhanced] = std::array::from_fn(|index| now[index] - after[index]);
            // 开关在 Electron 那里等于有屏幕阅读器，不能用。
            let is_prepared = if framework.starts_with("Electron") { role > 0 && manual == 0 } else { manual > 0 };
            let detail = format!("role {role}, manual {manual}, enhanced {enhanced}");
            report.check(&format!("preparing alerts {framework}"), is_prepared && enhanced == 0, detail);
        }
    }

    fn bring_to_front(app: &mut Fixture) -> bool {
        app.send("show");
        front::bring_to_front(app.identity.pid)
    }

    fn check_web_page(report: &mut Report, app: &mut Fixture) {
        app.send("page");
        let target = app.target(0, fixture::TITLE);
        let [paragraph, textarea, editable, _] = fixture::WEB_TEXTS.map(|(_, text)| text);
        // 要等它载入。WebKit 还在第一次被问到时才建立网页的控件树。
        let is_loaded = eventually(Duration::from_secs(10), || {
            read(&target).is_ok_and(|snapshot| snapshot.text().contains(paragraph))
        });
        let capture = SystemAccessibilityReader.read(&target, &AxReadLimits::default());
        let is_complete = capture.as_ref().is_ok_and(|snapshot| !snapshot.is_truncated());
        report.check("a web page is read within the default limits", is_loaded && is_complete, describe(&capture));
        let Ok(snapshot) = capture else { return };
        let controls = [
            ("AXStaticText", paragraph, None),
            ("AXTextArea", textarea, Some(EditableRole::TextArea)),
            ("AXTextArea", editable, Some(EditableRole::TextArea)),
        ];
        check_controls(report, &snapshot, &target, &controls);
        let page = snapshot.nodes.iter().find(|node| node.platform_role == "AXWebArea").and_then(|page| page.frame);
        // 另一个是窗口里原来的密码框。
        let in_page = |frame: &&Rect| page.is_some_and(|page| covers(&page, frame));
        let is_located = snapshot.secure_field_frames.iter().filter(in_page).count() == 1;
        check_password(report, &snapshot, is_located);
    }

    /// 网页的选区以不透明的标记给出，走的是另一条路。
    fn check_web_selection(report: &mut Report, app: &mut Fixture, source: &SystemSelectionSource) {
        let becomes = |state| eventually(Duration::from_secs(2), || SystemSecureInputDetector.secure_input() == state);
        let changes = clipboard_changes();
        for (id, text) in fixture::WEB_TEXTS {
            let is_selected = app.send(&format!("select {id}")) == text;
            let expected = (text != fixture::SECRET).then_some(text);
            // 网页的控件树比页面更新得晚。
            let is_shown = eventually(Duration::from_secs(2), || {
                source.read(&app.identity, false).selected_text.as_deref() == expected
            });
            let reading = source.read(&app.identity, true);
            let is_right = is_shown && reading.selected_text.as_deref() == expected && !reading.selection_is_copied;
            report.check(&format!("the selection in the web page: {id}"), is_selected && is_right, "");
        }
        report.check("nothing was copied for it", clipboard_changes() == changes, "");
        // 最后选中的是密码框。
        report.check("a password field turns on secure input", becomes(SecureInput::Active), "");
        app.send("focus nothing");
        report.check("secure input ends when it loses the focus", becomes(SecureInput::Inactive), "");
    }

    fn check_clipboard(report: &mut Report, app: &mut Fixture, source: &SystemSelectionSource) {
        if front::clipboard_is_from_another_device() {
            return report.skip("the copy", "the clipboard was copied on another device; it is left alone");
        }
        let original = clipboard();
        app.send("focus editor");

        let (reading, elapsed) = timed(|| source.read(&app.identity, true));
        let is_copied = reading.selection_is_copied && reading.selected_text.as_deref() == Some(fixture::COPIED);
        report.check("a selection the control tree does not show is copied", is_copied, format!("{elapsed:.0?}"));
        let title = reading.window_title.as_deref() == Some(fixture::TITLE);
        report.check("the title of the window in front", title, "");
        report.check("the clipboard is restored", clipboard() == original, original.to_string());

        app.send("copy late");
        let reading = source.read(&app.identity, true);
        report.check("a copy that arrives late is not returned", reading.selected_text.is_none(), "");
        std::thread::sleep(Duration::from_millis(1500));
        report.check("the clipboard is restored after a late copy", clipboard() == original, "");

        app.send("copy never");
        let changes = clipboard_changes();
        let (reading, elapsed) = timed(|| source.read(&app.identity, true));
        report.check("nothing copied, nothing returned", reading.selected_text.is_none(), format!("{elapsed:.0?}"));
        app.send("copy now");
        for (focus, expected) in [("nothing", None), ("secure", None), ("field", Some(fixture::SELECTED_IN_FIELD))] {
            app.send(&format!("focus {focus}"));
            let reading = source.read(&app.identity, true);
            let is_right = reading.selected_text.as_deref() == expected && !reading.selection_is_copied;
            report.check(&format!("no copy with the focus on: {focus}"), is_right, "");
        }
        report.check("the clipboard was not touched in between", clipboard_changes() == changes, "");
    }

    const BUNDLE_NAME: &str = "Amai Synthetic Controls.app";

    /// 自己启动的合成应用。释放时退出。
    struct Fixture {
        child: Child,
        output: BufReader<ChildStdout>,
        identity: FrontmostApp,
        windows: [u32; 3],
        secure_field: Rect,
        bundle: tempfile::TempDir,
    }

    impl Fixture {
        /// 装成一个应用包再启动：用什么引擎显示网页，是按包里自带的框架判断的。
        fn launch(framework: &str) -> Self {
            const APP_ID: &str = "com.amai.node-test.mac-system.controls";
            let program = std::env::current_exe().expect("this program");
            // 从系统的临时目录启动应用包，系统会抱怨不能授权别的进程读它。
            let bundle = tempfile::tempdir_in(program.parent().expect("a directory")).expect("a temporary directory");
            let contents = bundle.path().join(BUNDLE_NAME).join("Contents");
            let executable = contents.join("MacOS/controls");
            let directories = [contents.join("MacOS"), contents.join("Frameworks").join(framework)];
            directories.iter().try_for_each(std::fs::create_dir_all).expect("creating the bundle");
            let info = format!(
                r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>{APP_ID}</string>
<key>CFBundleName</key><string>Amai Synthetic Controls</string>
<key>CFBundleExecutable</key><string>controls</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>"#
            );
            std::fs::write(contents.join("Info.plist"), info).expect("writing Info.plist");
            std::fs::copy(program, &executable).expect("copying this program");

            let mut child = Command::new(&executable)
                .arg("--fixture")
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()
                .expect("starting the synthetic application");
            let output = BufReader::new(child.stdout.take().expect("a pipe"));
            let identity = FrontmostApp { name: None, app_id: Some(APP_ID.into()), pid: child.id() };
            let (windows, secure_field) = ([0; 3], Rect::new(0.0, 0.0, 0.0, 0.0));
            let mut fixture = Self { child, output, identity, windows, secure_field, bundle };
            let ready = fixture.line();
            let numbers: Vec<f64> = ready.split(' ').skip(1).map(|part| part.parse().expect("a number")).collect();
            let [a, b, c, x, y, width, height] = numbers[..] else { panic!("unexpected output: {ready}") };
            fixture.windows = [a, b, c].map(|number| number as u32);
            fixture.secure_field = Rect::new(x, y, width, height);
            // 窗口要过一两帧才出现在系统的窗口清单里，表格与文本区也要排好版。
            std::thread::sleep(Duration::from_millis(700));
            fixture
        }

        /// 与核心一样，位置从系统的窗口清单得到。
        fn target(&self, index: usize, title: &str) -> AxTarget {
            let snapshot = SystemWindowListSource.snapshot().expect("listing the windows");
            let window = snapshot.windows.iter().find(|window| window.window_id == self.windows[index]);
            let window = window.expect("the synthetic window is on the screen");
            AxTarget {
                window_id: window.window_id,
                pid: window.pid,
                title: Some(title.into()),
                frame: window.frame,
                visible_region: vec![window.frame],
            }
        }

        fn signals(&mut self) -> [i64; 3] {
            let counts = self.send("signals");
            let counts: Vec<_> = counts.split(' ').map(|count| count.parse().expect("a count")).collect();
            counts.try_into().expect("three counts")
        }

        fn send(&mut self, command: &str) -> String {
            let input = self.child.stdin.as_mut().expect("a pipe");
            writeln!(input, "{command}").expect("the synthetic application is running");
            self.line()
        }

        fn line(&mut self) -> String {
            let mut line = String::new();
            let length = self.output.read_line(&mut line).expect("reading from the synthetic application");
            assert!(length > 0, "the synthetic application stopped");
            line.trim_end().to_owned()
        }
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            const LSREGISTER: &str = "/System/Library/Frameworks/CoreServices.framework/Frameworks/\
                LaunchServices.framework/Support/lsregister";
            let _ = self.child.kill();
            let _ = self.child.wait();
            // 启动过的应用包会留在系统的登记里，只删掉文件去不掉它。
            let _ = Command::new(LSREGISTER).arg("-u").arg(self.bundle.path().join(BUNDLE_NAME)).status();
        }
    }

    // MARK: 用户自己的应用。只打印数量，不打印内容

    fn read_app(app_id: &str) -> ExitCode {
        let snapshot = SystemWindowListSource.snapshot().expect("listing the windows");
        let is_wanted = |window: &&amai_node_core::platform::RawWindow| {
            window.layer == 0 && window.app_id.as_deref().is_some_and(|id| id.eq_ignore_ascii_case(app_id))
        };
        let Some(window) = snapshot.windows.iter().find(is_wanted) else {
            eprintln!("{app_id} has no window on the screen");
            return ExitCode::FAILURE;
        };
        let target = AxTarget {
            window_id: window.window_id,
            pid: window.pid,
            title: window.title.clone(),
            frame: window.frame,
            visible_region: vec![window.frame],
        };
        let read = || describe(&SystemAccessibilityReader.read(&target, &AxReadLimits::default()));
        println!("as it is:       {}", read());
        let app = FrontmostApp { name: None, app_id: window.app_id.clone(), pid: window.pid };
        SystemSelectionSource::default().prepare(&app);
        std::thread::sleep(Duration::from_secs(3));
        println!("after preparing: {}", read());
        ExitCode::SUCCESS
    }

    fn read_selection(delay: Duration) -> ExitCode {
        println!("Select some text in another application. Reading in {} s.", delay.as_secs());
        let source = SystemSelectionSource::default();
        let deadline = Instant::now() + delay;
        let mut prepared = None;
        while Instant::now() < deadline {
            let app = SystemFrontmostAppSource.frontmost_app();
            if let Some(app) = app.filter(|app| prepared != Some(app.pid)) {
                source.prepare(&app);
                prepared = Some(app.pid);
            }
            std::thread::sleep(Duration::from_millis(200));
        }
        let Some(app) = SystemFrontmostAppSource.frontmost_app() else {
            eprintln!("no application is in front");
            return ExitCode::FAILURE;
        };
        let before = clipboard();
        let (reading, elapsed) = timed(|| source.read(&app, true));
        let after = clipboard();
        let length = |text: &Option<String>| text.as_ref().map(|text| text.chars().count());
        println!(
            "title: {:?} characters, selection: {:?} characters, copied: {}, {elapsed:.0?}",
            length(&reading.window_title),
            length(&reading.selected_text),
            reading.selection_is_copied,
        );
        println!("the clipboard is unchanged: {} ({before})", after == before);
        ExitCode::SUCCESS
    }

    // MARK: 工具

    #[derive(Default)]
    struct Report {
        failed: u32,
    }

    impl Report {
        fn check(&mut self, what: &str, passed: bool, detail: impl Display) {
            println!("{} {what}  ({detail})", if passed { "[ok]    " } else { "[FAILED]" });
            self.failed += u32::from(!passed);
        }

        /// 没有检查到的不算通过。
        fn skip(&mut self, what: &str, reason: &str) {
            println!("[SKIPPED] {what}  ({reason})");
            self.failed += 1;
        }
    }

    /// 内容的检查不应当受机器此刻快慢的影响，时限给得宽。
    fn read(target: &AxTarget) -> AxCapture {
        let limits = AxReadLimits { time_limit: Duration::from_secs(5), ..AxReadLimits::default() };
        SystemAccessibilityReader.read(target, &limits)
    }

    fn describe(capture: &AxCapture) -> String {
        let snapshot = match capture {
            Ok(snapshot) => snapshot,
            Err(reason) => return reason.as_str().to_owned(),
        };
        format!(
            "{} nodes, {} visited, {} characters, {} editable, {} password fields, {} ms, {:?}",
            snapshot.nodes.len(),
            snapshot.visited_count,
            snapshot.nodes.iter().flat_map(AxNode::texts).map(|text| text.chars().count()).sum::<usize>(),
            snapshot.nodes.iter().filter(|node| node.editable.is_some()).count(),
            snapshot.secure_field_frames.len(),
            snapshot.elapsed_ms,
            snapshot.truncations,
        )
    }

    fn row_count(snapshot: &AxSnapshot) -> usize {
        let is_row = |node: &&AxNode| node.texts().iter().any(|text| text.starts_with("row "));
        snapshot.nodes.iter().filter(is_row).count()
    }

    fn covers(outer: &Rect, inner: &Rect) -> bool {
        outer.intersection(inner).as_ref() == Some(inner)
    }

    fn eventually(limit: Duration, mut is_true: impl FnMut() -> bool) -> bool {
        let deadline = Instant::now() + limit;
        loop {
            if is_true() {
                return true;
            }
            if Instant::now() >= deadline {
                return false;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    fn timed<R>(work: impl FnOnce() -> R) -> (R, Duration) {
        let started = Instant::now();
        let result = work();
        (result, started.elapsed())
    }

    /// 剪贴板变过几次。不读内容：系统可以要求每次读内容都先问用户。
    fn clipboard_changes() -> isize {
        let mut changes = 0;
        DispatchQueue::main().exec_sync(|| changes = NSPasteboard::generalPasteboard().changeCount());
        changes
    }

    /// 剪贴板的内容，只用来比较前后是否一样。
    #[derive(PartialEq)]
    struct Clipboard(Vec<Vec<(String, Vec<u8>)>>);

    impl Display for Clipboard {
        fn fmt(&self, f: &mut Formatter<'_>) -> fmt::Result {
            write!(f, "{} items, {} types", self.0.len(), self.0.iter().map(Vec::len).sum::<usize>())
        }
    }

    fn clipboard() -> Clipboard {
        let mut contents = Vec::new();
        DispatchQueue::main().exec_sync(|| {
            for item in NSPasteboard::generalPasteboard().pasteboardItems().iter().flatten() {
                let types = item.types();
                let data = types.iter().filter_map(|kind| Some((kind.to_string(), item.dataForType(&kind)?.to_vec())));
                contents.push(data.collect());
            }
        });
        Clipboard(contents)
    }
}
