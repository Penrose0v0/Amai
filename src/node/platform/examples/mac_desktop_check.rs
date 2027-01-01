//! 要在解锁的桌面上、由系统的各部分一起完成的几件事：换应用、互相遮挡的窗口、真的浏览器与编辑器、打开文件与网址。
//! 需要屏幕录制与辅助功能权限（算在执行这条命令的终端头上）。
//!
//! ```text
//! cargo build -p amai-node-platform --examples
//! mac_desktop_check [--out <目录>] [switching windows opening browser editor]
//! mac_desktop_check --ready        现在能不能做：2 是没有权限，3 是锁着屏或熄了屏
//! ```
//!
//! 只看自己打开的窗口。Chrome 与 VS Code 用临时的配置目录另开一份，不碰用户自己的；没有安装时跳过。
//! 整屏的画面只在内存里核对合成窗口所在的区域。`--out` 时把编辑器那个窗口的图存下来，看它有没有弹出读屏的提示。
//! 运行期间不要动鼠标与键盘。

#[cfg(not(target_os = "macos"))]
fn main() {}

#[cfg(target_os = "macos")]
#[path = "../tests/mac_system_support/front.rs"]
mod front;
#[cfg(target_os = "macos")]
#[path = "../tests/mac_screen_support/mod.rs"]
mod mac_screen_support;

#[cfg(target_os = "macos")]
fn main() -> std::process::ExitCode {
    // 被系统当作"打开文件的应用"启动时没有参数，从自己的名字认出来。
    if std::env::current_exe().is_ok_and(|path| path.ends_with(receiver::PROGRAM)) {
        receiver::run();
    }
    checks::main()
}

#[cfg(target_os = "macos")]
mod checks {
    use std::fmt::Debug;
    use std::path::{Path, PathBuf};
    use std::process::{Child, Command, ExitCode, Stdio};
    use std::sync::{Arc, Mutex};
    use std::time::{Duration, Instant};

    use amai_node_core::blocking::BlockingLane;
    use amai_node_core::clock::SystemClock;
    use amai_node_core::control::keys::KeyStroke;
    use amai_node_core::image::PixelImage;
    use amai_node_core::perception::privacy::ExcludedApps;
    use amai_node_core::perception::windows::{
        DisplayMapping, PrivateWindows, WindowDecision, WindowExclusionReason, WindowFilter, WindowInfo,
        WindowInventory, WindowPrivacyPolicy, WindowPrivacyRule, crop_window,
    };
    use amai_node_core::platform::{
        FrontmostApp, FrontmostAppSource, InputPoster, InstalledApp, OpenTarget, Permission, PermissionSource,
        RawWindow, ScreenCaptureRequest, ScreenSource, SelectionSource, WindowListSource, Workspace,
    };
    use amai_node_platform::macos::control::{SystemInputPoster, SystemWorkspace};
    use amai_node_platform::macos::{
        ScreenCaptureKitSource, SystemAccessibilityReader, SystemFrontmostAppSource, SystemPermissionSource,
        SystemSelectionSource, SystemWindowListSource, main_loop,
    };
    use objc2_app_kit::NSPasteboard;
    use tempfile::TempDir;

    use super::front::{bring_to_front, clipboard_is_from_another_device, is_in_front};
    use super::mac_screen_support::images;
    use super::mac_screen_support::stage::{Stage, unavailable};
    use super::receiver;

    const GREEN: [u8; 3] = [30, 200, 160];
    const PINK: [u8; 3] = [255, 0, 170];
    const ALL: [&str; 5] = ["switching", "windows", "opening", "browser", "editor"];

    pub fn main() -> ExitCode {
        let mut names: Vec<String> = std::env::args().skip(1).collect();
        let out = names.iter().position(|name| name == "--out").map(|at| {
            names.remove(at);
            PathBuf::from(names.remove(at))
        });
        if let Some(reason) = unavailable() {
            eprintln!("{reason}");
            return ExitCode::from(3);
        }
        if !SystemPermissionSource.status(Permission::Accessibility).allows() {
            eprintln!("no accessibility permission (系统设置 → 隐私与安全性 → 辅助功能)");
            return ExitCode::from(2);
        }
        if names == ["--ready"] {
            return ExitCode::SUCCESS;
        }
        tracing_subscriber::fmt().with_env_filter("amai_node_platform=debug").with_writer(std::io::stderr).init();
        if names.is_empty() {
            names = ALL.map(str::to_owned).into();
        }
        let runtime = tokio::runtime::Runtime::new().expect("starting the runtime");
        main_loop::block_on(&runtime, async move {
            let mut report = Report::default();
            for name in names {
                println!("# {name}");
                match name.as_str() {
                    "switching" => switching(&mut report),
                    "windows" => windows(&mut report).await,
                    "opening" => opening(&mut report),
                    "browser" => browser(&mut report).await,
                    "editor" => editor(&mut report, out.as_deref()).await,
                    _ => report.check("a known check", false, name),
                }
            }
            println!("{} passed, {} failed", report.passed, report.failed);
            if report.failed == 0 { ExitCode::SUCCESS } else { ExitCode::FAILURE }
        })
    }

    #[derive(Default)]
    struct Report {
        passed: u32,
        failed: u32,
    }

    impl Report {
        fn check(&mut self, what: &str, holds: bool, seen: impl Debug) {
            println!("{} {what}  {seen:?}", if holds { "ok    " } else { "FAILED" });
            *(if holds { &mut self.passed } else { &mut self.failed }) += 1;
        }
    }

    fn eventually(limit: Duration, holds: impl Fn() -> bool) -> bool {
        let deadline = Instant::now() + limit;
        while !holds() {
            if Instant::now() > deadline {
                return false;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        true
    }

    fn policy(rules: Vec<WindowPrivacyRule>) -> WindowPrivacyPolicy {
        let excluded_apps = ExcludedApps::new::<&str>([], []);
        WindowPrivacyPolicy { excluded_apps, rules, excludes_private_browsing: true }
    }

    fn inventory(policy: &WindowPrivacyPolicy) -> WindowInventory {
        let snapshot = SystemWindowListSource.snapshot().expect("the window list");
        let front = SystemFrontmostAppSource.frontmost_app().map(|app| app.pid);
        WindowInventory::build(&snapshot, front, &WindowFilter::default(), policy, true)
    }

    /// 在两个应用之间来回换：每次都报告一次，焦点窗口跟着换。
    fn switching(report: &mut Report) {
        let first = Stage::launch_app(
            "com.amai.node-test.desktop.first",
            &["Amai synthetic back,200,200,400,300,#1ec8a0", "Amai synthetic front,260,240,300,200,#3366cc"],
        );
        let second =
            Stage::launch_app("com.amai.node-test.desktop.second", &["Amai synthetic second,700,200,400,300,#ff00aa"]);
        let reported = Arc::new(Mutex::new(Vec::new()));
        let seen = reported.clone();
        let activations = SystemFrontmostAppSource.on_activation(Arc::new(move |app: FrontmostApp| {
            seen.lock().unwrap().push(app.pid);
        }));
        let order = [&first, &second, &first, &second];
        for stage in order {
            let is_front = bring_to_front(stage.pid);
            std::thread::sleep(Duration::from_millis(300));
            // 应用最靠前的窗口：第一个应用有两个。
            let expected = stage.windows.last().copied();
            let focused = inventory(&policy(Vec::new())).focused_window().map(|window| window.window_id);
            report.check("the window of the app in front is the focused one", is_front && focused == expected, focused);
        }
        drop(activations);
        let reported = reported.lock().unwrap().clone();
        report.check("every switch is reported once", reported == order.map(|stage| stage.pid), &reported);
    }

    /// 被盖住的部分是黑的；按标题排除的窗口一个像素都不留下。
    async fn windows(report: &mut Report) {
        let beneath = Stage::launch_app(
            "com.amai.node-test.desktop.beneath",
            &["Amai synthetic beneath,300,200,500,400,#1ec8a0"],
        );
        let cover = Stage::launch_app(
            "com.amai.node-test.desktop.cover",
            &["Amai synthetic ＳＥＣＲＥＴ cover,400,300,300,200,#ff00aa"],
        );
        bring_to_front(beneath.pid);
        // 换到前台时它可能被提到最上面，再把另一个换回来。
        bring_to_front(cover.pid);
        std::thread::sleep(Duration::from_millis(300));

        let plain = inventory(&policy(Vec::new()));
        let (Some(below), Some(above)) = (plain.window(beneath.windows[0]), plain.window(cover.windows[0])) else {
            return report.check("both windows are listed", false, plain.windows.len());
        };
        let fraction = below.visible_fraction;
        report.check("the visible part is known", (fraction - 0.7).abs() < 0.001, fraction);
        let image = capture(&plain, below).await;
        let mapping = DisplayMapping::new(*plain.display(below.display_id.expect("a display")).unwrap(), &image);
        let scale = f64::from(image.width()) / mapping.display.bounds.width;
        let cropped = crop_window(below, &image, &mapping).expect("a picture").view.to_image();
        let sized = [500.0, 400.0].map(|side| (side * scale) as u32) == [cropped.width(), cropped.height()];
        report.check("the picture is as large as the window", sized, (cropped.width(), cropped.height(), scale));
        // 离边缘两个像素的不算：缩放会混合相邻的颜色。
        let at = |x: f64, y: f64| images::pixel(&cropped, x * scale, y * scale);
        let shown = [(10.0, 10.0), (95.0, 200.0), (405.0, 200.0), (250.0, 305.0)].map(|(x, y)| at(x, y));
        report.check("what is visible is in it", shown.iter().all(|pixel| images::is_close(*pixel, GREEN, 3)), shown);
        let hidden = [(105.0, 105.0), (250.0, 200.0), (395.0, 295.0)].map(|(x, y)| at(x, y));
        report.check("what is covered is black", hidden == [[0; 3]; 3], hidden);
        let pink = images::pixels(&cropped).filter(|pixel| images::is_close(*pixel, PINK, 40)).count();
        report.check("nothing of the window above is in it", pink == 0, pink);
        let cropped = crop_window(above, &image, &mapping).expect("a picture").view.to_image();
        let is_whole = images::pixels(&cropped).filter(|pixel| images::is_close(*pixel, PINK, 3)).count() as f64;
        let whole = f64::from(cropped.width() * cropped.height());
        report.check("the window above is complete", is_whole > whole * 0.99, is_whole / whole);

        // 规则写的是小写半角，标题是全角大写。
        let rule = WindowPrivacyRule { app_id: None, title_contains: "secret".into() };
        let filtered = inventory(&policy(vec![rule]));
        let is_excluded = filtered.window(cover.windows[0]).is_none() && filtered.frontmost_window_excluded;
        report.check("a title rule excludes it, also as the focused window", is_excluded, filtered.focused_window());
        let image = capture(&filtered, filtered.window(beneath.windows[0]).expect("listed")).await;
        let pink = images::pixels(&image).filter(|pixel| images::is_close(*pixel, PINK, 3)).count();
        report.check("no pixel of it is on the whole screen", pink == 0, pink);
    }

    /// `window` 所在的那块屏幕。
    async fn capture(inventory: &WindowInventory, window: &WindowInfo) -> PixelImage {
        let request = ScreenCaptureRequest {
            exclusions: inventory.exclusion_plan(),
            target_height: 100_000,
            frontmost_pid: Some(window.pid),
            ..Default::default()
        };
        let frames = ScreenCaptureKitSource.capture_displays(request).await.expect("a capture").frames;
        frames.into_iter().find(|frame| Some(frame.display_id) == window.display_id).expect("the display").image
    }

    /// 文件与网址真的交给了指定的应用。
    fn opening(report: &mut Report) {
        let app = receiver::Installed::new();
        let file = app.folder().join("合成 的文件.txt");
        std::fs::write(&file, "synthetic").expect("a file");
        let address = "https://example.com/amai-synthetic?a=1#b";
        let installed = InstalledApp {
            name: "Amai Synthetic Receiver".into(),
            file_name: None,
            app_id: None,
            location: app.path().to_string_lossy().into_owned(),
        };
        for target in [OpenTarget::File(file.clone()), OpenTarget::Web(address.into())] {
            let opened = SystemWorkspace.open(Some(&target), &installed);
            report.check("it says it opened", opened.is_ok(), &target);
        }
        let file = url_of(&file);
        eventually(Duration::from_secs(5), || app.received().len() == 2);
        report.check("the app received both", app.received() == [file, address.to_owned()], app.received());
        app.quit();
        let opened = SystemWorkspace.open(None, &installed);
        let is_running = eventually(Duration::from_secs(5), || app.starts() == 2);
        report.check("opening an app starts it", opened.is_ok() && is_running, app.starts());
        app.quit();
        let missing = InstalledApp { location: "/Applications/Amai Synthetic Missing.app".into(), ..installed };
        report.check("one that is not there is an error", SystemWorkspace.open(None, &missing).is_err(), "");
    }

    fn url_of(path: &Path) -> String {
        let path = objc2_foundation::NSString::from_str(path.to_str().expect("a path"));
        objc2_foundation::NSURL::fileURLWithPath(&path).absoluteString().expect("an address").to_string()
    }

    // MARK: 真的应用

    /// 用临时的配置目录另开的一份。丢弃时退出。
    struct Running {
        process: Child,
        profile: TempDir,
    }

    impl Running {
        fn start(program: &Path, arguments: impl FnOnce(&Path) -> Vec<String>) -> Self {
            let profile = tempfile::tempdir().expect("a temporary directory");
            let process = Command::new(program)
                .args(arguments(profile.path()))
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .expect("the application starts");
            Self { process, profile }
        }

        fn identity(&self, app_id: &str) -> FrontmostApp {
            FrontmostApp { name: None, app_id: Some(app_id.into()), pid: self.process.id() }
        }

        /// 标题含 `title` 的窗口。
        fn window(&self, title: &str) -> Option<RawWindow> {
            let shows = |window: &RawWindow| {
                window.pid == self.process.id()
                    && window.title.as_ref().is_some_and(|shown| shown.contains(title))
                    && window.layer == 0
            };
            SystemWindowListSource.snapshot().ok()?.windows.into_iter().find(shows)
        }

        fn wait_for(&self, title: &str) -> Option<RawWindow> {
            eventually(Duration::from_secs(40), || self.window(title).is_some());
            self.window(title)
        }
    }

    impl Drop for Running {
        fn drop(&mut self) {
            // 正常退出，它自己的辅助进程才会一起结束。
            let _ = Command::new("kill").arg(self.process.id().to_string()).status();
            let deadline = Instant::now() + Duration::from_secs(10);
            while matches!(self.process.try_wait(), Ok(None)) && Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(50));
            }
            let _ = self.process.kill();
            let _ = self.process.wait();
            // 辅助进程写完最后的文件，配置目录才删得掉。
            std::thread::sleep(Duration::from_millis(500));
            let _ = std::fs::remove_dir_all(self.profile.path());
        }
    }

    const PAGE: &str = "Amai Test Page";
    const PARAGRAPH: &str = "synthetic paragraph 合成的一段";
    const FIELD: &str = "synthetic field";

    async fn browser(report: &mut Report) {
        const APP_ID: &str = "com.google.Chrome";
        let program = Path::new("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome");
        if !program.exists() {
            return println!("skipped: Chrome is not installed");
        }
        let open = |language: &str, is_private: bool, selects: &str| {
            let page = format!(
                "data:text/html;charset=utf-8,<title>{PAGE}</title><p id=p>{PARAGRAPH}</p><textarea id=t>{FIELD}</textarea>\
                 <script>onfocus=onload=()=>{{{selects}}}</script>"
            );
            Running::start(program, |profile| {
                let mut arguments = vec![format!("--user-data-dir={}", profile.display())];
                // 不碰登录钥匙串。
                arguments
                    .extend(["--use-mock-keychain", "--no-first-run", "--no-default-browser-check"].map(Into::into));
                arguments.extend(["--disable-sync", "--disable-extensions"].map(Into::into));
                arguments.extend(is_private.then(|| "--incognito".into()));
                arguments.extend([page, "-AppleLanguages".into(), format!("({language})")]);
                arguments
            })
        };

        // 第一次问就要认得出来，窗口不用到过前台。
        let policy = policy(Vec::new());
        for language in ["en", "zh-Hans", "ja"] {
            for is_private in [true, false] {
                let browser = open(language, is_private, "");
                let Some(window) = browser.wait_for(PAGE) else {
                    report.check("the browser opens", false, language);
                    continue;
                };
                let lane = Arc::new(BlockingLane::new("test"));
                let private = PrivateWindows::new(Arc::new(SystemAccessibilityReader), lane, Arc::new(SystemClock));
                let mut snapshot = SystemWindowListSource.snapshot().expect("the window list");
                snapshot.windows.retain(|listed| listed.window_id == window.window_id);
                let started = Instant::now();
                private.reveal(&mut snapshot, &policy).await;
                let took = started.elapsed();
                let decision = policy.decide(&snapshot.windows[0]);
                let expected = match is_private {
                    true => WindowDecision::Excluded(WindowExclusionReason::PrivateBrowsing),
                    false => WindowDecision::Allowed,
                };
                let what = if is_private { "a private window is excluded" } else { "an ordinary window is kept" };
                let seen = (language, &window.title, &snapshot.windows[0].title, took);
                report.check(what, decision == expected, seen);
            }
        }

        // 网页里的选区：浏览器到前台时预热过，按快捷键时直接读得到，不用复制。
        let selections = [
            (PARAGRAPH, "getSelection().selectAllChildren(document.getElementById('p'))"),
            (FIELD, "document.getElementById('t').focus();document.getElementById('t').select()"),
        ];
        for (expected, script) in selections {
            let browser = open("en", false, script);
            let is_open = browser.wait_for(PAGE).is_some() && bring_to_front(browser.process.id());
            let app = browser.identity(APP_ID);
            let source = SystemSelectionSource::default();
            source.prepare(&app);
            let started = Instant::now();
            let read = || source.read(&app, false).selected_text.as_deref().map(str::trim) == Some(expected);
            let is_read = is_open && eventually(Duration::from_secs(5), read);
            report.check("the selection in a page is read", is_read, (expected, started.elapsed()));
            let changes = clipboard_changes();
            let reading = source.read(&app, true);
            let is_direct = !reading.selection_is_copied && clipboard_changes() == changes;
            let title = reading.window_title.as_deref().is_some_and(|title| title.contains(PAGE));
            report.check("without copying it", is_direct && title, "");
        }
    }

    /// Electron 应用：到前台时不能让它以为有读屏软件，选区经它自己的"拷贝"取得，剪贴板还原。
    async fn editor(report: &mut Report, out: Option<&Path>) {
        const APP_ID: &str = "com.microsoft.VSCode";
        const TEXT: &str = "synthetic line one\nsynthetic line two";
        let programs = Path::new("/Applications/Visual Studio Code.app/Contents/MacOS");
        let Some(program) = ["Code", "Electron"].map(|name| programs.join(name)).into_iter().find(|it| it.exists())
        else {
            return println!("skipped: VS Code is not installed");
        };
        let editor = Running::start(&program, |profile| {
            let (user, file) = (profile.join("data/User"), profile.join("amai-synthetic.txt"));
            std::fs::create_dir_all(&user).expect("a directory");
            std::fs::write(&file, TEXT).expect("a file");
            let settings = r#"{"telemetry.telemetryLevel":"off","update.mode":"none","workbench.startupEditor":"none",
                "security.workspace.trust.enabled":false,"extensions.autoUpdate":false,"chat.disableAIFeatures":true}"#;
            std::fs::write(user.join("settings.json"), settings).expect("settings");
            vec![
                format!("--user-data-dir={}", profile.join("data").display()),
                format!("--extensions-dir={}", profile.join("extensions").display()),
                "--use-mock-keychain".into(),
                "--skip-welcome".into(),
                "--skip-release-notes".into(),
                "--new-window".into(),
                file.to_string_lossy().into_owned(),
            ]
        });
        let pid = editor.process.id();
        let window = editor.wait_for("amai-synthetic");
        let Some(window) = window.filter(|_| bring_to_front(pid)) else {
            return report.check("the editor opens", false, "");
        };
        let app = editor.identity(APP_ID);
        let source = SystemSelectionSource::default();
        source.prepare(&app);
        std::thread::sleep(Duration::from_secs(4));
        if !is_in_front(pid) {
            return report.check("the editor stays in front", false, "");
        }
        SystemInputPoster.press(pid, &KeyStroke::parse("cmd+a").expect("a key")).expect("a key press");
        std::thread::sleep(Duration::from_millis(500));
        let before = clipboard();
        let started = Instant::now();
        let reading = source.read(&app, true);
        let text = reading.selected_text.as_deref().map(str::trim_end);
        let seen = (text.map(str::len), reading.selection_is_copied, started.elapsed());
        if clipboard_is_from_another_device() {
            println!("skipped: the selection in the editor; the clipboard was copied on another device");
        } else {
            report.check("the selection in the editor is read", text == Some(TEXT), seen);
        }
        std::thread::sleep(Duration::from_millis(500));
        report.check("the clipboard is as before", clipboard() == before, "");
        if let Some(out) = out {
            std::thread::sleep(Duration::from_secs(2));
            let image = ScreenCaptureKitSource.capture_window(window.window_id, 900).await.expect("a capture");
            let path = out.join("editor.jpg");
            std::fs::write(&path, images::jpeg(&image.expect("on screen"), 0.8)).expect("a file");
            println!("look for a prompt about screen readers: {}", path.display());
        }
    }

    fn clipboard_changes() -> isize {
        NSPasteboard::generalPasteboard().changeCount()
    }

    /// 每一项的每种格式与内容的散列：用户的剪贴板不留在这里，也不打印。
    fn clipboard() -> Vec<(String, u64)> {
        use std::hash::{DefaultHasher, Hash, Hasher};
        let items = NSPasteboard::generalPasteboard().pasteboardItems();
        let mut found = Vec::new();
        for item in items.iter().flatten() {
            for kind in item.types() {
                let mut hasher = DefaultHasher::new();
                item.dataForType(&kind).map(|data| data.to_vec()).hash(&mut hasher);
                found.push((kind.to_string(), hasher.finish()));
            }
        }
        found
    }
}

/// 一个能打开文件与网址的应用：由系统启动，把收到的地址写进自己旁边的文件，一行一个。
#[cfg(target_os = "macos")]
mod receiver {
    use std::fs::{File, OpenOptions};
    use std::io::Write;
    use std::path::{Path, PathBuf};
    use std::process::Command;
    use std::time::Duration;

    use objc2::rc::Retained;
    use objc2::runtime::ProtocolObject;
    use objc2::{MainThreadMarker, MainThreadOnly, define_class, msg_send};
    use objc2_app_kit::{NSApplication, NSApplicationDelegate};
    use objc2_foundation::{NSArray, NSObject, NSObjectProtocol, NSURL};

    pub const PROGRAM: &str = "amai-synthetic-receiver";
    const APP_ID: &str = "com.amai.node-test.desktop.receiver";
    const LSREGISTER: &str = "/System/Library/Frameworks/CoreServices.framework/Frameworks/\
        LaunchServices.framework/Support/lsregister";

    pub struct Installed(tempfile::TempDir);

    impl Installed {
        pub fn new() -> Self {
            let own = std::env::current_exe().expect("this program");
            let folder = tempfile::tempdir_in(own.parent().expect("a directory")).expect("a temporary directory");
            let app = Self(folder);
            let contents = app.path().join("Contents");
            std::fs::create_dir_all(contents.join("MacOS")).expect("creating the bundle");
            let info = format!(
                r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>{APP_ID}</string>
<key>CFBundleName</key><string>Amai Synthetic Receiver</string>
<key>CFBundleExecutable</key><string>{PROGRAM}</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>"#
            );
            std::fs::write(contents.join("Info.plist"), info).expect("writing Info.plist");
            std::fs::copy(own, contents.join("MacOS").join(PROGRAM)).expect("copying this program");
            app
        }

        pub fn folder(&self) -> &Path {
            self.0.path()
        }

        pub fn path(&self) -> PathBuf {
            self.folder().join("Amai Synthetic Receiver.app")
        }

        pub fn received(&self) -> Vec<String> {
            self.lines("received")
        }

        pub fn starts(&self) -> usize {
            self.lines("started").len()
        }

        /// 只停止由它自己写下进程号的那一个。
        pub fn quit(&self) {
            if let Some(pid) = self.lines("started").last() {
                let _ = Command::new("kill").arg(pid).status();
                std::thread::sleep(Duration::from_millis(500));
            }
        }

        fn lines(&self, name: &str) -> Vec<String> {
            let text = std::fs::read_to_string(self.folder().join(name)).unwrap_or_default();
            text.lines().map(str::to_owned).collect()
        }
    }

    impl Drop for Installed {
        fn drop(&mut self) {
            // 启动过的应用包会留在系统的登记里，只删掉文件去不掉它。
            let _ = Command::new(LSREGISTER).arg("-u").arg(self.path()).status();
        }
    }

    /// 应用包所在的目录里的记录。
    fn record(name: &str) -> File {
        let own = std::env::current_exe().expect("this program");
        let folder = own.ancestors().nth(4).expect("the folder of the bundle");
        OpenOptions::new().create(true).append(true).open(folder.join(name)).expect("a file")
    }

    define_class!(
        // SAFETY: NSObject 可以继承；没有实例变量，没有实现 `Drop`。
        #[unsafe(super(NSObject))]
        #[thread_kind = MainThreadOnly]
        struct Receiver;

        // SAFETY: 协议没有额外的要求。
        unsafe impl NSObjectProtocol for Receiver {}

        // SAFETY: 签名与协议一致。
        unsafe impl NSApplicationDelegate for Receiver {
            #[unsafe(method(application:openURLs:))]
            fn open(&self, _: &NSApplication, urls: &NSArray<NSURL>) {
                let mut file = record("received");
                for url in urls {
                    let _ = writeln!(file, "{}", url.absoluteString().map(|url| url.to_string()).unwrap_or_default());
                }
            }
        }
    );

    pub fn run() -> ! {
        let mtm = MainThreadMarker::new().expect("the main thread");
        let app = NSApplication::sharedApplication(mtm);
        // SAFETY: 没有额外的参数。
        let receiver: Retained<Receiver> = unsafe { msg_send![Receiver::alloc(mtm), init] };
        app.setDelegate(Some(ProtocolObject::from_ref(&*receiver)));
        let _ = writeln!(record("started"), "{}", std::process::id());
        // 检查中途失败时不留下它。
        std::thread::spawn(|| {
            std::thread::sleep(Duration::from_secs(60));
            std::process::exit(0);
        });
        app.run();
        std::process::exit(0)
    }
}
