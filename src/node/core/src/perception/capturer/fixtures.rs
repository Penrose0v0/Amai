//! 假的桌面：窗口、画面与用户的操作，供采集器与协调器的测试共用。

use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Mutex, mpsc};

use futures::future::BoxFuture;
use tokio::sync::Semaphore;
use tokio::task::spawn_blocking;

use super::{CaptureObserver, CaptureSources, CapturedScreen};
use crate::capture::{AxCapture, AxNode, AxSnapshot, AxUnavailable};
use crate::clock::Clock;
use crate::geometry::{DisplayGeometry, Rect};
use crate::image::PixelImage;
use crate::perception::live::TargetApp;
use crate::perception::spool::fixtures::PlainCodec;
use crate::perception::windows::PixelRect;
use crate::perception::windows::fixtures::{Color, DESKTOP, GREEN, MAIN, RED, SECRET, VAULT, fill, window};
use crate::platform::{
    AccessibilityReader, AxReadLimits, AxTarget, CapturedFrame, ExcludedWindow, FrameCodec, FrameCodecError,
    FrontmostApp, FrontmostAppSource, IdleTimeSource, RawWindow, ScreenCapture, ScreenCaptureError,
    ScreenCaptureRequest, ScreenSource, SecureInput, SecureInputDetector, SegmentSettings, SegmentWriter, Subscription,
    TextRecognizer, WindowListError, WindowListSnapshot, WindowListSource,
};

/// 采集依次经过的步骤。测试可以让它停在某一步，或趁它走到那里改变桌面。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) enum Step {
    /// 一次采集里依次有三次：截图前、截图后，以及读完控件树之后核对焦点。
    WindowList,
    /// 画面还没有截下来。
    Screenshot,
    /// 只看控件树最上面的几个元素，核对浏览器窗口的标题。
    TitleCheck,
    /// 读一个窗口的控件树。
    ControlTree,
    /// 往分段里写一帧。
    FrameWrite,
}

/// 屏幕上的一个窗口，连同它画在截图上的样子。
#[derive(Clone)]
pub(crate) struct Painted {
    pub raw: RawWindow,
    pub color: Color,
    /// 画面的内容：不同的数画出不同的图案，0 是纯色。
    pub content: u64,
}

impl Painted {
    pub fn new(raw: RawWindow, color: Color) -> Self {
        Self { raw, color, content: 0 }
    }
}

/// 编辑器的一个窗口（进程 100）。
pub(crate) fn editor(window_id: u32, frame: Rect) -> Painted {
    Painted::new(window(window_id, frame), RED)
}

/// 浏览器的一个窗口（进程 200）。
pub(crate) fn browser(window_id: u32, frame: Rect) -> Painted {
    let raw = RawWindow {
        pid: 200,
        app_id: Some("com.google.Chrome".into()),
        app_name: Some("Google Chrome".into()),
        title: Some("News".into()),
        ..window(window_id, frame)
    };
    Painted::new(raw, GREEN)
}

/// 被排除的应用的窗口（进程 300）。
pub(crate) fn vault(window_id: u32, frame: Rect) -> Painted {
    let raw = RawWindow {
        pid: 300,
        app_id: Some(VAULT.into()),
        app_name: Some("Vault".into()),
        title: Some("Every password".into()),
        ..window(window_id, frame)
    };
    Painted::new(raw, SECRET)
}

/// 此刻屏幕上与系统里的一切。
pub(crate) struct Scene {
    pub displays: Vec<DisplayGeometry>,
    /// 从前到后。
    pub windows: Vec<Painted>,
    pub focus_display_id: Option<u32>,
    pub frontmost: Option<FrontmostApp>,
    pub secure_input: SecureInput,
    pub idle_seconds: f64,
    pub window_list_error: Option<WindowListError>,
    pub screenshot_error: Option<ScreenCaptureError>,
    /// 系统会在合成时去掉请求里列出的应用（macOS）。
    pub removes_excluded_apps: bool,
    /// 读不到控件树的原因。为 `None` 时每个窗口有一段自己的文字。
    pub tree_error: Option<AxUnavailable>,
    /// 控件树里窗口的标题，与清单里的不同时写在这里。
    pub tree_titles: HashMap<u32, String>,
}

impl Scene {
    /// 前台应用的窗口也就是焦点窗口：最靠前的那一个。
    pub fn focus(&mut self, pid: u32) {
        let owner = self.windows.iter().map(|window| &window.raw).find(|raw| raw.pid == pid).unwrap();
        self.frontmost = Some(FrontmostApp { name: owner.app_name.clone(), app_id: owner.app_id.clone(), pid });
    }

    pub fn window(&mut self, window_id: u32) -> &mut Painted {
        self.windows.iter_mut().find(|window| window.raw.window_id == window_id).unwrap()
    }

    fn picture(&self, display: &DisplayGeometry, removed: &ScreenCaptureRequest) -> PixelImage {
        let bounds = display.bounds;
        let mut image = PixelImage::filled(bounds.width as u32, bounds.height as u32, DESKTOP);
        let is_removed = |raw: &RawWindow| {
            let app_id = raw.app_id.as_deref().unwrap_or_default();
            let is_excluded_app = removed.excluded_app_ids.iter().any(|id| id.eq_ignore_ascii_case(app_id));
            let is_excluded = |window: &ExcludedWindow| window.window_id == raw.window_id;
            self.removes_excluded_apps
                && (is_excluded_app || removed.exclusions.excluded_windows.iter().any(is_excluded))
        };
        for painted in self.windows.iter().rev().filter(|window| !is_removed(&window.raw)) {
            for (tile, color) in painted.tiles() {
                let Some(visible) = tile.intersection(&bounds) else { continue };
                let (x, y) = ((visible.x - bounds.x) as u32, (visible.y - bounds.y) as u32);
                fill(&mut image, PixelRect::new(x, y, visible.width as u32, visible.height as u32), color);
            }
        }
        image
    }
}

impl Painted {
    /// 8×8 的格子，`content` 里为 1 的位画成深一档的颜色。
    fn tiles(&self) -> Vec<(Rect, Color)> {
        let frame = self.raw.frame;
        let mut tiles = vec![(frame, self.color)];
        for bit in (0..64u32).filter(|bit| self.content >> bit & 1 == 1) {
            let (width, height) = ((frame.width / 8.0).floor(), (frame.height / 8.0).floor());
            let (x, y) = (f64::from(bit % 8) * width, f64::from(bit / 8) * height);
            tiles.push((Rect::new(frame.x + x, frame.y + y, width, height), self.color.map(|value| value / 3)));
        }
        tiles
    }
}

type Action = Box<dyn FnOnce(&Desk) + Send>;

struct Plan {
    step: Step,
    /// 还要走到这一步几次。
    remaining: u32,
    action: Action,
}

#[derive(Default)]
struct Trace {
    plans: Vec<Plan>,
    counts: HashMap<Step, u32>,
    screenshots: Vec<ScreenCaptureRequest>,
    trees: Vec<u32>,
}

type ActivationHandler = Arc<dyn Fn(FrontmostApp) + Send + Sync>;

#[derive(Clone)]
pub(crate) struct Desk {
    scene: Arc<Mutex<Scene>>,
    trace: Arc<Mutex<Trace>>,
    activations: Arc<Mutex<Vec<ActivationHandler>>>,
}

impl Desk {
    /// Amai 自己的进程。
    pub const OWN_PID: u32 = 1;

    /// 主屏上一个编辑器窗口，它在前台。
    pub fn new() -> Self {
        let mut scene = Scene {
            displays: vec![MAIN],
            windows: vec![editor(1, Rect::new(100.0, 100.0, 600.0, 400.0))],
            focus_display_id: Some(MAIN.display_id),
            frontmost: None,
            secure_input: SecureInput::Inactive,
            idle_seconds: 1.0,
            window_list_error: None,
            screenshot_error: None,
            removes_excluded_apps: false,
            tree_error: None,
            tree_titles: HashMap::new(),
        };
        scene.focus(100);
        Self { scene: Arc::new(Mutex::new(scene)), trace: Arc::default(), activations: Arc::default() }
    }

    pub fn sources(&self, recognizer: Arc<dyn TextRecognizer>, clock: Arc<dyn Clock>) -> CaptureSources {
        CaptureSources {
            screen: Arc::new(self.clone()),
            windows: Arc::new(self.clone()),
            accessibility: Arc::new(self.clone()),
            recognizer,
            idle: Arc::new(self.clone()),
            secure_input: Arc::new(self.clone()),
            frontmost: Arc::new(self.clone()),
            target: Arc::new(TargetApp::follow(self, Self::OWN_PID)),
            clock,
        }
    }

    pub fn change<T>(&self, change: impl FnOnce(&mut Scene) -> T) -> T {
        change(&mut self.scene.lock().unwrap())
    }

    /// 用户切换到这个进程（或它的另一个窗口），系统随之通知。
    pub fn activate(&self, pid: u32) {
        let app = self.change(|scene| {
            scene.focus(pid);
            scene.frontmost.clone().unwrap()
        });
        let handlers = self.activations.lock().unwrap().clone();
        handlers.iter().for_each(|handler| handler(app.clone()));
    }

    /// 从现在起第 `nth` 次走到 `step` 时先执行 `action`，只执行一次。
    pub fn on(&self, step: Step, nth: u32, action: impl FnOnce(&Desk) + Send + 'static) {
        self.trace.lock().unwrap().plans.push(Plan { step, remaining: nth, action: Box::new(action) });
    }

    /// 从现在起第 `nth` 次走到 `step` 时停住，直到放开返回值。
    pub fn hold(&self, step: Step, nth: u32) -> Hold {
        let reached = Arc::new(Semaphore::new(0));
        let (release, released) = mpsc::channel::<()>();
        let signal = reached.clone();
        self.on(step, nth, move |_| {
            signal.add_permits(1);
            let _ = released.recv();
        });
        Hold { reached, _release: release }
    }

    /// 走到过多少次。
    pub fn count(&self, step: Step) -> u32 {
        self.trace.lock().unwrap().counts.get(&step).copied().unwrap_or_default()
    }

    pub fn last_screenshot(&self) -> ScreenCaptureRequest {
        self.trace.lock().unwrap().screenshots.last().unwrap().clone()
    }

    /// 取走到现在为止读过控件树的窗口，按读的顺序。
    pub fn take_trees(&self) -> Vec<u32> {
        std::mem::take(&mut self.trace.lock().unwrap().trees)
    }

    fn reach(&self, step: Step) {
        let due: Vec<Action> = {
            let mut trace = self.trace.lock().unwrap();
            *trace.counts.entry(step).or_default() += 1;
            trace.plans.iter_mut().filter(|plan| plan.step == step).for_each(|plan| plan.remaining -= 1);
            trace.plans.extract_if(.., |plan| plan.remaining == 0).map(|plan| plan.action).collect()
        };
        due.into_iter().for_each(|action| action(self));
    }
}

/// 停在某一步的采集，释放后继续。
pub(crate) struct Hold {
    reached: Arc<Semaphore>,
    _release: mpsc::Sender<()>,
}

impl Hold {
    /// 等到采集停在那里。
    pub async fn reached(&self) {
        self.reached.acquire().await.unwrap().forget();
    }
}

impl WindowListSource for Desk {
    fn snapshot(&self) -> Result<WindowListSnapshot, WindowListError> {
        self.reach(Step::WindowList);
        self.change(|scene| match scene.window_list_error {
            Some(error) => Err(error),
            None => Ok(WindowListSnapshot {
                windows: scene.windows.iter().map(|window| window.raw.clone()).collect(),
                displays: scene.displays.clone(),
            }),
        })
    }
}

impl ScreenSource for Desk {
    fn removes_excluded_apps(&self) -> bool {
        self.change(|scene| scene.removes_excluded_apps)
    }

    fn capture_displays(
        &self,
        request: ScreenCaptureRequest,
    ) -> BoxFuture<'_, Result<ScreenCapture, ScreenCaptureError>> {
        let desk = self.clone();
        Box::pin(async move {
            let screenshot = move || {
                desk.trace.lock().unwrap().screenshots.push(request.clone());
                desk.reach(Step::Screenshot);
                desk.change(|scene| match &scene.screenshot_error {
                    Some(error) => Err(error.clone()),
                    None => {
                        let displays = scene.displays.iter();
                        let frames = displays.map(|display| CapturedFrame {
                            display_id: display.display_id,
                            image: scene.picture(display, &request),
                        });
                        Ok(ScreenCapture { frames: frames.collect(), focus_display_id: scene.focus_display_id })
                    }
                })
            };
            spawn_blocking(screenshot).await.unwrap()
        })
    }

    /// 只有纯色的一块，大小不看 `max_height`。
    fn capture_window(&self, id: u32, _: u32) -> BoxFuture<'_, Result<Option<PixelImage>, ScreenCaptureError>> {
        let found = self.change(|scene| {
            let window = scene.windows.iter().find(|window| window.raw.window_id == id)?;
            let frame = window.raw.frame;
            Some(PixelImage::filled(frame.width as u32, frame.height as u32, window.color))
        });
        Box::pin(std::future::ready(Ok(found)))
    }
}

impl AccessibilityReader for Desk {
    fn read(&self, target: &AxTarget, limits: &AxReadLimits) -> AxCapture {
        if limits.max_depth > 1 {
            self.trace.lock().unwrap().trees.push(target.window_id);
            self.reach(Step::ControlTree);
        } else {
            self.reach(Step::TitleCheck);
        }
        let (error, title) = self.change(|scene| (scene.tree_error, scene.tree_titles.get(&target.window_id).cloned()));
        if let Some(reason) = error {
            return Err(reason);
        }
        let node = AxNode {
            platform_role: "AXWindow".into(),
            editable: None,
            title: title.or_else(|| target.title.clone()),
            value: Some(format!("text of window {}", target.window_id)),
            description: None,
            frame: Some(target.frame),
            depth: 0,
            child_count: 0,
            is_focused: false,
        };
        Ok(AxSnapshot { nodes: vec![node], ..Default::default() })
    }
}

impl IdleTimeSource for Desk {
    fn seconds_since_last_input(&self) -> f64 {
        self.change(|scene| scene.idle_seconds)
    }

    fn seconds_since_last_key_down(&self) -> Option<f64> {
        Some(self.change(|scene| scene.idle_seconds * 2.0))
    }
}

impl SecureInputDetector for Desk {
    fn secure_input(&self) -> SecureInput {
        self.change(|scene| scene.secure_input)
    }
}

impl FrontmostAppSource for Desk {
    fn frontmost_app(&self) -> Option<FrontmostApp> {
        self.change(|scene| scene.frontmost.clone())
    }

    fn on_activation(&self, handler: ActivationHandler) -> Subscription {
        self.activations.lock().unwrap().push(handler.clone());
        let activations = self.activations.clone();
        Subscription::new(move || activations.lock().unwrap().retain(|other| !Arc::ptr_eq(other, &handler)))
    }
}

/// 逐帧原样写下的分段，写每一帧之前经过 [`Step::FrameWrite`]。
pub(crate) struct DeskCodec {
    pub desk: Desk,
    pub plain: PlainCodec,
}

struct DeskSegment {
    desk: Desk,
    plain: Box<dyn SegmentWriter>,
}

impl FrameCodec for DeskCodec {
    fn extension(&self) -> &'static str {
        self.plain.extension()
    }

    fn create(
        &self,
        path: &Path,
        width: u32,
        height: u32,
        settings: &SegmentSettings,
    ) -> Result<Box<dyn SegmentWriter>, FrameCodecError> {
        let plain = self.plain.create(path, width, height, settings)?;
        Ok(Box::new(DeskSegment { desk: self.desk.clone(), plain }))
    }

    fn read(&self, path: &Path, index: u32) -> Result<PixelImage, FrameCodecError> {
        self.plain.read(path, index)
    }

    fn recover(&self, path: &Path) -> Result<u32, FrameCodecError> {
        self.plain.recover(path)
    }
}

impl SegmentWriter for DeskSegment {
    fn append(&mut self, image: &PixelImage) -> Result<(), FrameCodecError> {
        self.desk.reach(Step::FrameWrite);
        self.plain.append(image)
    }

    fn finish(self: Box<Self>) -> Result<(), FrameCodecError> {
        self.plain.finish()
    }
}

/// 记下交来的画面。
#[derive(Default)]
pub(crate) struct RecordingObserver {
    screens: Mutex<Vec<CapturedScreen>>,
    /// 最近一次通知是"有画面"。
    pub has_latest: Mutex<bool>,
}

impl RecordingObserver {
    pub fn take(&self) -> Vec<CapturedScreen> {
        std::mem::take(&mut self.screens.lock().unwrap())
    }

    pub fn has_latest(&self) -> bool {
        *self.has_latest.lock().unwrap()
    }
}

impl CaptureObserver for RecordingObserver {
    fn did_capture(&self, screen: CapturedScreen) -> BoxFuture<'_, ()> {
        Box::pin(async move {
            self.screens.lock().unwrap().push(screen);
            *self.has_latest.lock().unwrap() = true;
        })
    }

    fn did_not_capture(&self) {
        *self.has_latest.lock().unwrap() = false;
    }
}
