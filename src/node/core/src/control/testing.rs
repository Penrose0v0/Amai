//! 假的系统（[`FakeSystem`]）与假的桌面：一台 2000×1000 的显示器，在主显示器的左边，上面有几个窗口。测试里改 [`Scene`] 就等于屏幕变了。

use std::collections::BTreeMap;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bytes::Bytes;
use futures::future::{BoxFuture, ready};

use super::desktop::{Desktop, ScreenWindows};
use super::keys::{KeyStroke, TypingStep};
use crate::capture::{OcrLine, OcrResult};
use crate::clock::ManualClock;
use crate::geometry::{DisplayGeometry, Point, Rect, UnitRect};
use crate::image::PixelImage;
use crate::node::screen_context::{LiveScreen, ScreenReader, testing as screens};
use crate::node::shell::{NoShell, Reveal, Shell, ShellError};
use crate::perception::live::{FocusSnapshot, LiveContextError, RecentTextState, ScreenImage, ScreenScope};
use crate::perception::privacy::ExcludedApps;
use crate::perception::windows::WindowPrivacyPolicy;
use crate::platform::{
    CommandHost, FileFacts, FileKind, FrontmostApp, FrontmostAppSource, InputError, InputPoster, InstalledApp,
    MouseButton, OpenError, OpenTarget, OutputStream, Permission, PermissionSource, PermissionStatus, RawWindow,
    RecognizeError, RunningCommand, SecureInput, SecureInputDetector, SessionLock, Subscription, TextRecognizer,
    WindowListError, WindowListSnapshot, Workspace,
};
use crate::seal::egress::EgressGate;
use crate::seal::pixels;

pub(super) const OWN_PID: u32 = 99;
pub(super) const DISPLAY: DisplayGeometry =
    DisplayGeometry { display_id: 7, bounds: Rect::new(-2000.0, 100.0, 2000.0, 1000.0) };

#[derive(Clone)]
pub(crate) struct Scene {
    pub windows: Vec<RawWindow>,
    pub displays: Vec<DisplayGeometry>,
    pub front: Option<FrontmostApp>,
    pub focus: FocusSnapshot,
    pub lines: Vec<String>,
    pub unreadable: Option<LiveContextError>,
    pub secure_input: SecureInput,
    pub locked: bool,
    pub yields_keyboard: bool,
    pub makes_way: bool,
    pub privacy: WindowPrivacyPolicy,
    /// 打字打到第几步时前台换掉。
    pub switches_after: Option<usize>,
    pub input_error: Option<InputError>,
    /// 一次点击要多久。
    pub click_takes: Duration,
    /// 截图要多久。
    pub screen_takes: Duration,
    pub posted: Vec<String>,
}

pub(super) fn app(name: &str, app_id: &str, pid: u32) -> FrontmostApp {
    FrontmostApp { name: Some(name.into()), app_id: Some(app_id.into()), pid }
}

pub(super) fn window(window_id: u32, pid: u32, app_id: Option<&str>, frame: Rect) -> RawWindow {
    RawWindow {
        window_id,
        pid,
        is_owner_known: app_id.is_some(),
        app_id: app_id.map(str::to_owned),
        app_name: app_id.map(str::to_owned),
        title: Some(String::new()),
        frame,
        layer: 0,
        alpha: 1.0,
    }
}

pub(super) fn excluding(app_ids: &[&str]) -> WindowPrivacyPolicy {
    let excluded_apps = ExcludedApps::new(app_ids.iter().copied(), []);
    WindowPrivacyPolicy { excluded_apps, rules: Vec::new(), excludes_private_browsing: false }
}

pub(crate) struct FakeScreen {
    scene: Mutex<Scene>,
    pub clock: Arc<ManualClock>,
}

impl FakeScreen {
    pub fn new() -> Arc<Self> {
        let panel = Rect::new(-1900.0, 200.0, 300.0, 300.0);
        let scene = Scene {
            windows: vec![
                // Amai 自己的面板在最上面，盖着 Notes 的一部分。
                RawWindow { layer: 3, ..window(1, OWN_PID, Some("com.amai.app"), panel) },
                window(2, 10, Some("com.apple.Notes"), Rect::new(-2000.0, 130.0, 1000.0, 900.0)),
                window(3, 11, Some("com.apple.Safari"), Rect::new(-1500.0, 130.0, 1500.0, 900.0)),
                window(4, 12, Some("com.apple.Terminal"), Rect::new(-300.0, 1030.0, 200.0, 60.0)),
            ],
            displays: vec![DISPLAY],
            front: Some(app("Notes", "com.apple.Notes", 10)),
            focus: FocusSnapshot {
                app_id: Some("com.apple.Notes".into()),
                pid: Some(10),
                ..screens::focus("Notes", "Plan", None)
            },
            lines: Vec::new(),
            unreadable: None,
            secure_input: SecureInput::Inactive,
            locked: false,
            yields_keyboard: true,
            makes_way: true,
            privacy: excluding(&["com.secret.app"]),
            switches_after: None,
            input_error: None,
            click_takes: Duration::ZERO,
            screen_takes: Duration::ZERO,
            posted: Vec::new(),
        };
        Arc::new(Self { scene: Mutex::new(scene), clock: Arc::new(ManualClock::new(screens::at())) })
    }

    pub fn scene(&self) -> Scene {
        self.scene.lock().unwrap().clone()
    }

    pub fn change<T>(&self, change: impl FnOnce(&mut Scene) -> T) -> T {
        change(&mut self.scene.lock().unwrap())
    }

    pub fn posted(&self) -> Vec<String> {
        self.scene().posted
    }

    fn post(&self, what: String) -> Result<(), InputError> {
        self.change(|scene| match scene.input_error {
            Some(error) => Err(error),
            None => {
                scene.posted.push(what);
                Ok(())
            }
        })
    }

    pub(super) fn desktop(self: &Arc<Self>) -> Desktop {
        Desktop {
            reader: ScreenReader {
                live: self.clone(),
                gate: EgressGate::default(),
                recognizer: self.clone(),
                clock: self.clock.clone(),
            },
            windows: self.clone(),
            frontmost: self.clone(),
            secure_input: self.clone(),
            session: self.clone(),
            input: self.clone(),
            shell: self.clone(),
            own_pid: OWN_PID,
            settle: Duration::ZERO,
            ledger: Default::default(),
        }
    }
}

impl LiveScreen for FakeScreen {
    fn focus(&self) -> BoxFuture<'_, FocusSnapshot> {
        Box::pin(ready(self.scene().focus))
    }

    fn focus_for_opening(&self) -> BoxFuture<'_, FocusSnapshot> {
        self.focus()
    }

    fn screen(
        &self,
        scope: ScreenScope,
        max_age: Duration,
        max_height: u32,
    ) -> BoxFuture<'_, Result<ScreenImage, LiveContextError>> {
        assert_eq!((scope, max_age, max_height), (ScreenScope::Desktop, Duration::ZERO, 1080));
        Box::pin(async {
            let scene = self.scene();
            tokio::time::sleep(scene.screen_takes).await;
            match scene.unreadable {
                Some(error) => Err(error),
                None => Ok(ScreenImage {
                    jpeg: pixels::encode_jpeg(&PixelImage::filled(2000, 1000, [230; 3]), 80).unwrap(),
                    app_id: scene.focus.app_id,
                    fingerprint: 0,
                    scope: ScreenScope::Desktop,
                    display_id: scene.displays.first().map(|display| display.display_id),
                    captured_at: screens::at(),
                    reused_background_frame: false,
                }),
            }
        })
    }

    fn screen_text(&self, _: ScreenScope, _: Duration) -> BoxFuture<'_, Result<String, LiveContextError>> {
        Box::pin(ready(Ok("what is on the screen".into())))
    }

    fn recent_states(&self) -> BoxFuture<'_, Vec<RecentTextState>> {
        Box::pin(ready(Vec::new()))
    }
}

impl ScreenWindows for FakeScreen {
    fn windows(&self) -> BoxFuture<'_, Result<(WindowListSnapshot, Arc<WindowPrivacyPolicy>), WindowListError>> {
        let Scene { windows, displays, privacy, .. } = self.scene();
        let list = if displays.is_empty() {
            Err(WindowListError::NoDisplay)
        } else {
            Ok((WindowListSnapshot { windows, displays }, Arc::new(privacy)))
        };
        Box::pin(ready(list))
    }
}

impl FrontmostAppSource for FakeScreen {
    fn frontmost_app(&self) -> Option<FrontmostApp> {
        self.scene().front
    }

    fn on_activation(&self, _: Arc<dyn Fn(FrontmostApp) + Send + Sync>) -> Subscription {
        Subscription::new(|| {})
    }
}

impl SecureInputDetector for FakeScreen {
    fn secure_input(&self) -> SecureInput {
        self.scene().secure_input
    }
}

impl SessionLock for FakeScreen {
    fn is_locked(&self) -> bool {
        self.scene().locked
    }
}

impl TextRecognizer for FakeScreen {
    fn recognize(&self, _: Bytes) -> BoxFuture<'_, Result<OcrResult, RecognizeError>> {
        let line = |text| OcrLine { text, confidence: Some(1.0), bounds: Some(UnitRect::new(0.1, 0.1, 0.2, 0.1)) };
        Box::pin(ready(Ok(OcrResult { lines: self.scene().lines.into_iter().map(line).collect() })))
    }
}

impl InputPoster for FakeScreen {
    fn click(&self, at: Point, button: MouseButton, count: u32) -> Result<(), InputError> {
        std::thread::sleep(self.scene().click_takes);
        self.post(format!("{button:?}×{count} at {},{}", at.x as i32, at.y as i32))
    }

    fn scroll(&self, at: Point, right: i32, down: i32) -> Result<(), InputError> {
        self.post(format!("scroll {right},{down} at {},{}", at.x as i32, at.y as i32))
    }

    fn type_text(&self, into: u32, steps: &[TypingStep], may_continue: &dyn Fn() -> bool) -> Result<(), InputError> {
        for (index, step) in steps.iter().enumerate() {
            self.change(|scene| {
                if scene.switches_after == Some(index) {
                    scene.front = Some(app("Safari", "com.apple.Safari", 11));
                }
            });
            if !may_continue() {
                return Err(InputError::Interrupted);
            }
            self.post(format!("{step:?} into {into}"))?;
        }
        Ok(())
    }

    fn press(&self, into: u32, stroke: &KeyStroke) -> Result<(), InputError> {
        self.post(format!("{:?} into {into}", stroke.key))
    }
}

impl Shell for FakeScreen {
    fn set_mouse_transparent(&self, transparent: bool) -> BoxFuture<'static, bool> {
        let done = self.change(|scene| {
            scene.posted.push(if transparent { "make way" } else { "come back" }.into());
            scene.makes_way
        });
        Box::pin(ready(done))
    }

    fn yield_keyboard(&self) -> BoxFuture<'static, bool> {
        Box::pin(ready(self.scene().yields_keyboard))
    }

    fn show_window(&self, window: amai_contract::node::Window) {
        NoShell.show_window(window);
    }
    fn show_onboarding(&self) {}
    fn close_onboarding(&self) {}
    fn hide_panel(&self) {}
    fn show_panel_for_approvals(&self) {}
    fn approvals_settled(&self) {}
    fn choose_folder(&self) -> BoxFuture<'static, Option<PathBuf>> {
        NoShell.choose_folder()
    }
    fn reveal(&self, what: Reveal) -> Result<(), ShellError> {
        NoShell.reveal(what)
    }
    fn open_url(&self, url: &str) -> Result<(), ShellError> {
        NoShell.open_url(url)
    }
    fn open_at_login(&self) -> amai_contract::node::OpenAtLogin {
        NoShell.open_at_login()
    }
    fn set_open_at_login(&self, enabled: bool) -> Result<amai_contract::node::OpenAtLogin, ShellError> {
        NoShell.set_open_at_login(enabled)
    }
    fn open_login_item_settings(&self) -> Result<(), ShellError> {
        NoShell.open_login_item_settings()
    }
    fn relaunch(&self) {}
}

/// 命令、应用与权限。
#[derive(Default)]
pub(crate) struct FakeSystem {
    pub permissions: Mutex<BTreeMap<&'static str, PermissionStatus>>,
    /// 命令启动的次数，与还没有结束的。
    pub commands: Arc<Mutex<(Vec<String>, usize)>>,
    pub opens_slowly: Mutex<Duration>,
}

impl PermissionSource for FakeSystem {
    fn status(&self, permission: Permission) -> PermissionStatus {
        let name = if permission == Permission::ScreenRecording { "screen" } else { "input" };
        self.permissions.lock().unwrap().get(name).copied().unwrap_or(PermissionStatus::Granted)
    }
    fn request(&self, _: Permission) -> bool {
        false
    }
    fn open_settings(&self, _: Permission) {}
}

impl Workspace for FakeSystem {
    fn applications(&self) -> Vec<InstalledApp> {
        vec![InstalledApp { name: "Notes".into(), file_name: None, app_id: None, location: "notes".into() }]
    }
    fn default_application(&self, _: &OpenTarget) -> Option<InstalledApp> {
        None
    }
    fn open(&self, _: Option<&OpenTarget>, _: &InstalledApp) -> Result<(), OpenError> {
        std::thread::sleep(*self.opens_slowly.lock().unwrap());
        Ok(())
    }
    fn inspect(&self, path: &Path) -> io::Result<FileFacts> {
        Ok(FileFacts { path: path.into(), is_folder: true, is_executable: false, kind: FileKind::Document })
    }
}

/// 打印命令本身与所在的目录；`sleep` 一直运行到被结束。
struct Echo {
    output: Option<String>,
    sleeps: bool,
    commands: Arc<Mutex<(Vec<String>, usize)>>,
}

impl CommandHost for FakeSystem {
    fn shell(&self) -> &'static str {
        "zsh"
    }
    fn start(&self, command: &str, _: &Path) -> io::Result<Box<dyn RunningCommand>> {
        if command == "missing" {
            return Err(io::ErrorKind::NotFound.into());
        }
        let mut commands = self.commands.lock().unwrap();
        commands.0.push(command.into());
        commands.1 += 1;
        let output = Some(format!("{command}\n"));
        Ok(Box::new(Echo { output, sleeps: command == "sleep", commands: self.commands.clone() }))
    }
}

impl RunningCommand for Echo {
    fn read(&mut self, _: Duration, sink: &mut dyn FnMut(OutputStream, &[u8])) -> bool {
        match self.output.take() {
            Some(output) => sink(OutputStream::Stderr, output.as_bytes()),
            None => std::thread::sleep(Duration::from_millis(1)),
        }
        self.sleeps
    }
    fn has_exited(&mut self) -> bool {
        !self.sleeps
    }
    fn stop(&mut self, _: bool) {
        self.sleeps = false;
    }
    fn finish(&mut self) -> Option<i32> {
        self.commands.lock().unwrap().1 -= 1;
        Some(0)
    }
}
