//! 实时上下文测试用的假平台，以及合成的一屏：主屏 1000×800，左边是前台应用的窗口，右边是另一个应用的窗口。

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use bytes::Bytes;
use futures::FutureExt;
use futures::future::BoxFuture;
use zune_jpeg::JpegDecoder;
use zune_jpeg::zune_core::bytestream::ZCursor;
use zune_jpeg::zune_core::colorspace::ColorSpace;
use zune_jpeg::zune_core::options::DecoderOptions;

use super::{BackgroundFrame, LiveContext, LiveSources, TargetApp};
use crate::blocking::BlockingLane;
use crate::capture::{AxCapture, AxUnavailable, OcrLine, OcrResult};
use crate::clock::{Clock, ManualClock};
use crate::geometry::Rect;
use crate::image::PixelImage;
use crate::perception::fingerprint::ScreenFingerprint;
use crate::perception::privacy::{ExcludedApps, ExclusionRules};
use crate::perception::windows::fixtures::{Color, MAIN, RED, SECRET, canvas, window};
use crate::perception::windows::{PixelRect, PixelView, PrivateWindows, WindowPrivacyRule};
use crate::platform::{
    AccessibilityReader, AxReadLimits, AxTarget, CapturedFrame, FocusReading, FrontmostApp, FrontmostAppSource,
    Permission, PermissionSource, PermissionStatus, RawWindow, RecognizeError, ScreenCapture, ScreenCaptureError,
    ScreenCaptureRequest, ScreenSource, SecureInput, SecureInputDetector, SelectionSource, Subscription,
    TextRecognizer, WindowListError, WindowListSnapshot, WindowListSource,
};

pub(super) const OWN_PID: u32 = 1;
pub(super) const FRONT_ID: u32 = 21;
pub(super) const FRONT_PID: u32 = 7;
pub(super) const FRONT_FRAME: Rect = Rect::new(0.0, 0.0, 600.0, 800.0);
pub(super) const OTHER_FRAME: Rect = Rect::new(650.0, 100.0, 300.0, 300.0);
/// 画面里还看得到"秘密"色块时，假的识别器报出这一行。
pub(super) const SECRET_TEXT: &str = "SECRET-CONTENT";

pub(super) fn app(name: &str, pid: u32) -> FrontmostApp {
    FrontmostApp { name: Some(name.into()), app_id: Some(format!("com.example.{}", name.to_lowercase())), pid }
}

/// 前台应用（Editor）的窗口。
pub(super) fn front(title: &str) -> RawWindow {
    RawWindow { pid: FRONT_PID, title: Some(title.into()), ..window(FRONT_ID, FRONT_FRAME) }
}

pub(super) fn other(name: &str) -> RawWindow {
    let FrontmostApp { name, app_id, pid } = app(name, 8);
    RawWindow { pid, app_id, app_name: name.clone(), title: name, ..window(22, OTHER_FRAME) }
}

pub(super) fn list(windows: &[RawWindow]) -> WindowListSnapshot {
    WindowListSnapshot { windows: windows.to_vec(), displays: vec![MAIN] }
}

/// 整屏画面：两个窗口各一种颜色。
pub(super) fn desktop(front: Color, other: Color) -> PixelImage {
    canvas(1000, 800, &[(PixelRect::new(0, 0, 600, 800), front), (PixelRect::new(650, 100, 300, 300), other)])
}

/// 单独截下来的前台窗口。
pub(super) fn window_image(color: Color) -> PixelImage {
    PixelImage::filled(600, 800, color)
}

pub(super) fn decode(jpeg: &Bytes) -> PixelImage {
    let options = DecoderOptions::default().jpeg_set_out_colorspace(ColorSpace::BGRA);
    let mut decoder = JpegDecoder::new_with_options(ZCursor::new(jpeg), options);
    let pixels = decoder.decode().unwrap();
    let info = decoder.info().unwrap();
    PixelImage::from_bgra(info.width.into(), info.height.into(), usize::from(info.width) * 4, pixels).unwrap()
}

/// 画面上属于这种颜色的像素数。JPEG 有损，按接近程度算。
pub(super) fn count_near(image: &PixelImage, color: Color) -> usize {
    let is_near = |pixel: &&[u8; 4]| pixel.iter().zip(color).all(|(value, wanted)| value.abs_diff(wanted) <= 24);
    (0..image.height()).map(|y| image.row(y).as_chunks::<4>().0.iter().filter(is_near).count()).sum()
}

// MARK: 平台

type Handler = Arc<dyn Fn(FrontmostApp) + Send + Sync>;

#[derive(Default)]
pub(super) struct FakeFrontmost {
    app: Mutex<Option<FrontmostApp>>,
    handlers: Arc<Mutex<Vec<Handler>>>,
}

impl FakeFrontmost {
    pub fn new(app: Option<FrontmostApp>) -> Arc<Self> {
        Arc::new(Self { app: Mutex::new(app), handlers: Arc::default() })
    }

    pub fn activate(&self, app: FrontmostApp) {
        *self.app.lock().unwrap() = Some(app.clone());
        for handler in self.handlers.lock().unwrap().iter() {
            handler(app.clone());
        }
    }

    pub fn handlers(&self) -> usize {
        self.handlers.lock().unwrap().len()
    }
}

impl FrontmostAppSource for FakeFrontmost {
    fn frontmost_app(&self) -> Option<FrontmostApp> {
        self.app.lock().unwrap().clone()
    }

    fn on_activation(&self, handler: Handler) -> Subscription {
        self.handlers.lock().unwrap().push(handler.clone());
        let handlers = self.handlers.clone();
        Subscription::new(move || handlers.lock().unwrap().retain(|other| !Arc::ptr_eq(other, &handler)))
    }
}

/// 在某个调用"进行中"执行一次，模拟这期间发生的事。
#[derive(Default)]
pub(super) struct Meanwhile(Mutex<Option<Box<dyn FnOnce() + Send>>>);

impl Meanwhile {
    pub fn set(&self, event: impl FnOnce() + Send + 'static) {
        *self.0.lock().unwrap() = Some(Box::new(event));
    }

    fn happens(&self) {
        let event = self.0.lock().unwrap().take();
        if let Some(event) = event {
            event();
        }
    }
}

#[derive(Default)]
pub(super) struct FakeScreen {
    pub displays: Mutex<Vec<(u32, PixelImage)>>,
    pub focus: Mutex<Option<u32>>,
    /// 单独截前台窗口时的画面；`None` 表示屏幕上找不到它。
    pub window: Mutex<Option<PixelImage>>,
    pub error: Mutex<Option<ScreenCaptureError>>,
    pub display_requests: Mutex<Vec<ScreenCaptureRequest>>,
    pub window_requests: Mutex<Vec<(u32, u32)>>,
    pub during_capture: Meanwhile,
}

impl FakeScreen {
    /// 截整屏、截窗口的次数。
    pub fn calls(&self) -> (usize, usize) {
        (self.display_requests.lock().unwrap().len(), self.window_requests.lock().unwrap().len())
    }

    pub fn show_window(&self, image: PixelImage) {
        *self.window.lock().unwrap() = Some(image);
    }
}

impl ScreenSource for FakeScreen {
    fn capture_displays(
        &self,
        request: ScreenCaptureRequest,
    ) -> BoxFuture<'_, Result<ScreenCapture, ScreenCaptureError>> {
        async move {
            self.display_requests.lock().unwrap().push(request);
            self.during_capture.happens();
            if let Some(error) = self.error.lock().unwrap().clone() {
                return Err(error);
            }
            let displays = self.displays.lock().unwrap().clone();
            let frames = displays.into_iter().map(|(display_id, image)| CapturedFrame { display_id, image }).collect();
            Ok(ScreenCapture { frames, focus_display_id: *self.focus.lock().unwrap() })
        }
        .boxed()
    }

    fn capture_window(
        &self,
        window_id: u32,
        max_height: u32,
    ) -> BoxFuture<'_, Result<Option<PixelImage>, ScreenCaptureError>> {
        async move {
            self.window_requests.lock().unwrap().push((window_id, max_height));
            self.during_capture.happens();
            match self.error.lock().unwrap().clone() {
                Some(error) => Err(error),
                None => Ok(self.window.lock().unwrap().clone()),
            }
        }
        .boxed()
    }
}

type WindowListResult = Result<WindowListSnapshot, WindowListError>;

/// `queued` 里的结果先各用一次，之后一直给出 `current`。
pub(super) struct FakeWindowList {
    current: Mutex<WindowListResult>,
    queued: Mutex<VecDeque<WindowListResult>>,
    calls: Mutex<usize>,
}

impl FakeWindowList {
    pub fn set(&self, result: WindowListResult) {
        *self.current.lock().unwrap() = result;
    }

    pub fn queue<const N: usize>(&self, results: [WindowListResult; N]) {
        self.queued.lock().unwrap().extend(results);
    }

    pub fn calls(&self) -> usize {
        *self.calls.lock().unwrap()
    }
}

impl WindowListSource for FakeWindowList {
    fn snapshot(&self) -> WindowListResult {
        *self.calls.lock().unwrap() += 1;
        let queued = self.queued.lock().unwrap().pop_front();
        queued.unwrap_or_else(|| self.current.lock().unwrap().clone())
    }
}

/// 有脚本时按顺序给出脚本里的文字；没有时报出画面上看得到什么（[`SECRET_TEXT`]）。
#[derive(Default)]
pub(super) struct FakeRecognizer {
    pub script: Mutex<VecDeque<Result<OcrResult, RecognizeError>>>,
    calls: Mutex<usize>,
    pub during_recognition: Meanwhile,
}

impl FakeRecognizer {
    pub fn say(&self, text: &str) {
        let line = |text: &str| OcrLine { text: text.into(), confidence: Some(0.9), bounds: None };
        self.script.lock().unwrap().push_back(Ok(OcrResult { lines: text.lines().map(line).collect() }));
    }

    pub fn calls(&self) -> usize {
        *self.calls.lock().unwrap()
    }
}

impl TextRecognizer for FakeRecognizer {
    fn recognize(&self, jpeg: Bytes) -> BoxFuture<'_, Result<OcrResult, RecognizeError>> {
        async move {
            *self.calls.lock().unwrap() += 1;
            self.during_recognition.happens();
            if let Some(result) = self.script.lock().unwrap().pop_front() {
                return result;
            }
            let shows_secret = count_near(&decode(&jpeg), SECRET) > 0;
            let lines = ["public text"].into_iter().chain(shows_secret.then_some(SECRET_TEXT));
            let line = |text: &str| OcrLine { text: text.into(), confidence: None, bounds: None };
            Ok(OcrResult { lines: lines.map(line).collect() })
        }
        .boxed()
    }
}

pub(super) struct FakeSelection {
    pub title: Mutex<Option<String>>,
    /// 控件树读得到的选区。
    pub selected: Mutex<Option<String>>,
    /// 只能经"复制"读到的选区。
    pub copyable: Mutex<Option<String>>,
    /// 每次读取的进程与是否允许复制。
    pub calls: Mutex<Vec<(u32, bool)>>,
    pub during_read: Meanwhile,
}

impl SelectionSource for FakeSelection {
    fn read(&self, app: &FrontmostApp, may_copy: bool) -> FocusReading {
        self.calls.lock().unwrap().push((app.pid, may_copy));
        self.during_read.happens();
        let selected = self.selected.lock().unwrap().clone();
        let copied = self.copyable.lock().unwrap().clone().filter(|_| may_copy && selected.is_none());
        FocusReading {
            window_title: self.title.lock().unwrap().clone(),
            selection_is_copied: copied.is_some(),
            selected_text: selected.or(copied),
        }
    }
}

pub(super) struct FakeAccessibility {
    pub tree: Mutex<AxCapture>,
    pub targets: Mutex<Vec<AxTarget>>,
    pub during_read: Meanwhile,
}

impl AccessibilityReader for FakeAccessibility {
    fn read(&self, target: &AxTarget, _: &AxReadLimits) -> AxCapture {
        self.targets.lock().unwrap().push(target.clone());
        self.during_read.happens();
        self.tree.lock().unwrap().clone()
    }
}

/// 状态类的来源：测试直接改这里的值。
pub(super) struct FakeStatus {
    pub secure_input: Mutex<SecureInput>,
    pub denied: Mutex<Vec<Permission>>,
}

impl SecureInputDetector for FakeStatus {
    fn secure_input(&self) -> SecureInput {
        *self.secure_input.lock().unwrap()
    }
}

impl PermissionSource for FakeStatus {
    fn status(&self, permission: Permission) -> PermissionStatus {
        let is_denied = self.denied.lock().unwrap().contains(&permission);
        if is_denied { PermissionStatus::Denied } else { PermissionStatus::Granted }
    }

    fn request(&self, permission: Permission) -> bool {
        self.status(permission).allows()
    }

    fn open_settings(&self, _: Permission) {}
}

// MARK: 组装

pub(super) struct Harness {
    pub live: Arc<LiveContext>,
    pub frontmost: Arc<FakeFrontmost>,
    pub screen: Arc<FakeScreen>,
    pub windows: Arc<FakeWindowList>,
    pub recognizer: Arc<FakeRecognizer>,
    pub selection: Arc<FakeSelection>,
    pub accessibility: Arc<FakeAccessibility>,
    pub status: Arc<FakeStatus>,
    pub clock: Arc<ManualClock>,
}

pub(super) fn title_rule(app_id: Option<&str>, title_contains: &str) -> WindowPrivacyRule {
    WindowPrivacyRule { app_id: app_id.map(Into::into), title_contains: title_contains.into() }
}

/// 名为 Vault 的应用按名字排除：系统只能按标识去掉应用，它只能靠窗口清单涂黑。
pub(super) fn rules(window_rules: Vec<WindowPrivacyRule>) -> ExclusionRules {
    let apps = ExcludedApps::new(["com.example.passwords"], ["Vault"]);
    ExclusionRules::new(apps, window_rules, true, ["com.example.amai"])
}

impl Harness {
    /// `windows` 从前到后，第一个属于前台应用（Editor）。画面里 Editor 是红的，另一个窗口是"秘密"色。
    pub fn new(windows: &[RawWindow], rules: ExclusionRules) -> Self {
        let front = &windows[0];
        let frontmost = FakeFrontmost::new(Some(FrontmostApp {
            name: front.app_name.clone(),
            app_id: front.app_id.clone(),
            pid: front.pid,
        }));
        let screen = Arc::new(FakeScreen {
            displays: Mutex::new(vec![(1, desktop(RED, SECRET))]),
            focus: Mutex::new(Some(1)),
            window: Mutex::new(Some(window_image(RED))),
            ..Default::default()
        });
        let windows = Arc::new(FakeWindowList {
            current: Mutex::new(Ok(list(windows))),
            queued: Mutex::default(),
            calls: Mutex::default(),
        });
        let recognizer = Arc::new(FakeRecognizer::default());
        let selection = Arc::new(FakeSelection {
            title: Mutex::new(front.title.clone()),
            selected: Mutex::new(Some("selected in the front window".into())),
            copyable: Mutex::default(),
            calls: Mutex::default(),
            during_read: Meanwhile::default(),
        });
        let accessibility = Arc::new(FakeAccessibility {
            tree: Mutex::new(Err(AxUnavailable::WindowNotFound)),
            targets: Mutex::default(),
            during_read: Meanwhile::default(),
        });
        let status = Arc::new(FakeStatus { secure_input: Mutex::new(SecureInput::Inactive), denied: Mutex::default() });
        let clock = Arc::new(ManualClock::new("2026-12-26T08:00:00Z".parse().unwrap()));
        let sources = LiveSources {
            screen: screen.clone(),
            windows: windows.clone(),
            accessibility: accessibility.clone(),
            recognizer: recognizer.clone(),
            selection: selection.clone(),
            secure_input: status.clone(),
            permissions: status.clone(),
            clock: clock.clone(),
        };
        let target = Arc::new(TargetApp::follow(&*frontmost, OWN_PID));
        let private_windows =
            Arc::new(PrivateWindows::new(accessibility.clone(), Arc::new(BlockingLane::new("private windows"))));
        let live = Arc::new(LiveContext::new(sources, target, private_windows, rules));
        live.set_background_active(true);
        Self { live, frontmost, screen, windows, recognizer, selection, accessibility, status, clock }
    }

    /// 只有前台应用的一个窗口，没有规则命中。
    pub fn plain() -> Self {
        Self::new(&[front("Draft.md")], rules(Vec::new()))
    }

    /// 后台采集截到了一屏：`image` 是涂黑之后的。
    pub async fn background_capture(&self, image: PixelImage, window_title: Option<&str>) {
        let frame = BackgroundFrame {
            fingerprint: ScreenFingerprint::of(&PixelView::whole(image.clone())),
            image,
            app: self.frontmost.frontmost_app(),
            window_title: window_title.map(Into::into),
            captured_at: self.clock.now(),
        };
        self.live.did_capture(frame).await;
    }
}
