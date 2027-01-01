//! 截图：Windows.Graphics.Capture。
//!
//! 每次截图开一次会话，取一帧就关，不持续接收画面。设备与一个常驻的采集项跨多次截图保留（见 [`Engine`]）。
//!
//! 系统不能在合成时去掉指定的应用或窗口，所以某块屏幕上有被排除的窗口时，这块屏幕改由允许的窗口逐个截取、按可见区域拼成
//! （[`Capturer::composed`]），其余的地方是黑的：被排除窗口的像素不进入本进程。完全被盖住的也算：盖住它的窗口可能背景透明。

use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Condvar, Mutex, PoisonError};
use std::time::{Duration, Instant};

use amai_node_core::geometry::Rect;
use amai_node_core::image::PixelImage;
use amai_node_core::platform::{
    CapturedFrame, ScreenCapture, ScreenCaptureError, ScreenCaptureRequest, ScreenSource, VisibleWindow,
};
use fast_image_resize::images::{Image, ImageRef};
use fast_image_resize::{FilterType, PixelType, ResizeAlg, ResizeOptions, Resizer};
use futures::future::BoxFuture;
use windows::Foundation::TypedEventHandler;
use windows::Graphics::Capture::{
    Direct3D11CaptureFrame, Direct3D11CaptureFramePool, GraphicsCaptureItem, GraphicsCaptureSession,
};
use windows::Graphics::DirectX::DirectXPixelFormat;
use windows::Win32::Devices::Display::{
    DISPLAYCONFIG_DEVICE_INFO_GET_ADVANCED_COLOR_INFO, DISPLAYCONFIG_DEVICE_INFO_GET_SDR_WHITE_LEVEL,
    DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME, DISPLAYCONFIG_DEVICE_INFO_HEADER, DISPLAYCONFIG_GET_ADVANCED_COLOR_INFO,
    DISPLAYCONFIG_MODE_INFO, DISPLAYCONFIG_PATH_INFO, DISPLAYCONFIG_SDR_WHITE_LEVEL, DISPLAYCONFIG_SOURCE_DEVICE_NAME,
    DisplayConfigGetDeviceInfo, GetDisplayConfigBufferSizes, QDC_ONLY_ACTIVE_PATHS, QueryDisplayConfig,
};
use windows::Win32::Foundation::{E_ACCESSDENIED, ERROR_SUCCESS, HWND, POINT};
use windows::Win32::Graphics::Gdi::{HMONITOR, MONITOR_DEFAULTTONEAREST, MonitorFromWindow};
use windows::Win32::System::WinRT::Graphics::Capture::IGraphicsCaptureItemInterop;
use windows::Win32::UI::WindowsAndMessaging::GetCursorPos;
use windows::core::{Error, factory};

use super::d3d::{Gpu, PixelArea, Pixels};
use super::windows::{
    CaptureProtection, Monitor, PhysicalPixels, capture_protection, capture_target, frame, is_normal, is_on_screen,
    monitors, top_level_windows, window_handle, window_process,
};
use super::worker::Worker;

/// 等第一帧的时限。会话一开始系统就会送来当前的画面，实测 20–50 毫秒；显示器睡眠或锁屏时一帧也没有。
const DISPLAY_LIMIT: Duration = Duration::from_secs(2);
/// 等不到画面的屏幕隔多久再试。每试一次，这次截图就要多花一个时限。
const RETRY_AFTER: Duration = Duration::from_secs(60);
/// 连续这么多次等不到画面才换一套设备：多半是显示器睡了或锁着屏，换设备没有用；但也可能是与采集服务的连接坏了。
const TIMEOUTS_BEFORE_RENEWAL: u32 = 3;
/// 拼接时每一批窗口的时限。截不到画面的窗口（刚刚挂起、正在关闭）留成黑的，不拖住其余的。
const WINDOWS_LIMIT: Duration = Duration::from_millis(500);
/// 拼接时同时开的会话数。每个会话要占两份窗口大小的内存；同时开能让等待重叠，12 个窗口从 0.6 秒降到 0.15 秒。
const PARALLEL_WINDOWS: usize = 4;

/// 用 Windows.Graphics.Capture 截图。系统调用都在自己的一条线程上，可以从任何线程使用。
pub struct GraphicsCapture {
    worker: Worker<Capturer>,
}

impl GraphicsCapture {
    pub fn new() -> Self {
        Self { worker: Worker::new("amai-screen", Capturer::default) }
    }

    fn run<T: Send + 'static>(
        &self,
        work: impl FnOnce(&mut Capturer) -> Result<T, ScreenCaptureError> + Send + 'static,
    ) -> BoxFuture<'_, Result<T, ScreenCaptureError>> {
        let result = self.worker.run(work);
        Box::pin(async move { result.await.unwrap_or_else(|error| Err(ScreenCaptureError::Failed(error.to_string()))) })
    }
}

impl Default for GraphicsCapture {
    fn default() -> Self {
        Self::new()
    }
}

impl ScreenSource for GraphicsCapture {
    fn capture_displays(
        &self,
        request: ScreenCaptureRequest,
    ) -> BoxFuture<'_, Result<ScreenCapture, ScreenCaptureError>> {
        self.run(move |capturer| capturer.displays(&request))
    }

    fn capture_window(
        &self,
        window_id: u32,
        max_height: u32,
    ) -> BoxFuture<'_, Result<Option<PixelImage>, ScreenCaptureError>> {
        self.run(move |capturer| capturer.window(window_id, max_height))
    }
}

/// 采集线程的状态。
#[derive(Default)]
struct Capturer {
    engine: Option<Engine>,
    /// 连续几次没有等到画面。
    timeouts: u32,
    /// 等不到画面的屏幕，以及什么时候再试。
    resting: HashMap<u32, Instant>,
}

impl Capturer {
    fn displays(&mut self, request: &ScreenCaptureRequest) -> Result<ScreenCapture, ScreenCaptureError> {
        let _pixels = PhysicalPixels::enter();
        let monitors = monitors();
        if monitors.is_empty() {
            return Err(ScreenCaptureError::NoDisplay);
        }
        let id = |monitor: &Monitor| monitor.geometry.display_id;
        let now = Instant::now();
        self.resting.retain(|display, until| *until > now && monitors.iter().any(|monitor| id(monitor) == *display));
        let mut targets: Vec<&Monitor> =
            monitors.iter().filter(|monitor| !self.resting.contains_key(&id(monitor))).collect();
        if targets.is_empty() {
            targets = monitors.iter().collect();
        }
        let exclusions = &request.exclusions;
        let shots = in_turn(targets, |monitor| {
            let has_excluded =
                exclusions.excluded_windows.iter().any(|window| window.frame.intersects(&monitor.geometry.bounds));
            if has_excluded {
                self.composed(monitor, &exclusions.allowed)
            } else {
                self.whole(monitor, &exclusions.allowed)
            }
        });
        // 一块也没截到时是锁屏、睡眠之类，由调用方退避；个别屏幕才在这里隔一段时间再试。
        if !shots.taken.is_empty() {
            self.resting.extend(shots.silent.into_iter().map(|monitor| (id(monitor), now + RETRY_AFTER)));
        }
        let mut failure = shots.failure.map(ScreenCaptureError::from);
        let mut frames = Vec::with_capacity(shots.taken.len());
        for (monitor, canvas) in shots.taken {
            match canvas.into_image(request.target_height) {
                Ok(image) => frames.push(CapturedFrame { display_id: id(monitor), image }),
                Err(error) => _ = failure.get_or_insert(error),
            }
        }
        if frames.is_empty() {
            return Err(failure.unwrap_or(ScreenCaptureError::NoDisplay));
        }
        frames.sort_by_key(|frame| frame.display_id);
        Ok(ScreenCapture { frames, focus_display_id: focused_display(&monitors, request.frontmost_pid) })
    }

    /// 整块屏幕一次截下来。
    ///
    /// 不进入截图的窗口在画面里不存在，它的位置露出下面的窗口。核心按窗口的位置把文字归给窗口，所以要涂黑，
    /// 否则别的窗口的内容会记到它名下。
    fn whole(&mut self, monitor: &Monitor, allowed: &[VisibleWindow]) -> Result<Canvas, Failure> {
        let bounds = monitor.geometry.bounds;
        // 前后各看一次：截图期间才设置或才取消的都算。
        let absent = || allowed.iter().filter(|window| protection(window) == CaptureProtection::Absent);
        let mut hidden: Vec<&VisibleWindow> = absent().collect();
        let mode = ColorMode::of(monitor);
        let mut canvas = self.attempt(|engine| {
            let mut canvas = Canvas::black(bounds.width as u32, bounds.height as u32);
            let shot = Shot::whole(engine.monitor_item(monitor.handle)?, canvas.width, canvas.height);
            engine.shoot_one(shot, mode, &mut canvas)?;
            Ok(canvas)
        })?;
        hidden.extend(absent());
        for region in hidden.iter().flat_map(|window| &window.visible_region) {
            canvas.black_out(region, &bounds);
        }
        Ok(canvas)
    }

    /// 只由允许的窗口拼成。`allowed` 的可见区域互不重叠，次序无关紧要。
    fn composed(&mut self, monitor: &Monitor, allowed: &[VisibleWindow]) -> Result<Canvas, Failure> {
        let bounds = monitor.geometry.bounds;
        let mode = ColorMode::of(monitor);
        self.attempt(|engine| {
            let mut canvas = Canvas::black(bounds.width as u32, bounds.height as u32);
            let mut shots = Vec::new();
            for window in allowed {
                let patches = patches(window, &bounds);
                if patches.is_empty() || protection(window) != CaptureProtection::None {
                    continue;
                }
                let hwnd = capture_target(window_handle(window.window_id));
                // 清单之后移动、改了大小、关掉或藏起来的窗口：可见区域已经对不上，留成黑的。
                if !is_on_screen(hwnd) || frame(hwnd) != Some(window.frame) {
                    continue;
                }
                let (width, height) = (window.frame.width as u32, window.frame.height as u32);
                shots.push(engine.window_item(hwnd).map(|item| Shot { item, width, height, patches }));
            }
            let mut first_error = None;
            let mut captured = 0;
            let mut ready = Vec::with_capacity(PARALLEL_WINDOWS);
            let mut waiting = shots.into_iter().peekable();
            while let Some(shot) = waiting.next() {
                match shot {
                    Ok(shot) => ready.push(shot),
                    Err(error) => _ = first_error.get_or_insert(error),
                }
                if ready.len() < PARALLEL_WINDOWS && waiting.peek().is_some() {
                    continue;
                }
                for result in engine.shoot(std::mem::take(&mut ready), mode, WINDOWS_LIMIT, &mut canvas) {
                    match result {
                        Ok(()) => captured += 1,
                        Err(error) => _ = first_error.get_or_insert(error),
                    }
                }
            }
            match first_error {
                // 一个也没截到不是"屏幕上没有允许的窗口"，不能当作一张全黑的画面交出去。
                Some(error) if captured == 0 => Err(error),
                _ => Ok(canvas),
            }
        })
    }

    fn window(&mut self, window_id: u32, max_height: u32) -> Result<Option<PixelImage>, ScreenCaptureError> {
        let _pixels = PhysicalPixels::enter();
        let hwnd = window_handle(window_id);
        if !is_on_screen(hwnd) {
            return Ok(None);
        }
        if capture_protection(hwnd) != CaptureProtection::None {
            return Err(Failure::Protected.into());
        }
        let hwnd = capture_target(hwnd);
        // SAFETY: 句柄可以无效，这时返回最近的显示器。
        let on = unsafe { MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST) };
        let mode = monitors().iter().find(|monitor| monitor.handle == on).map_or(ColorMode::Standard, ColorMode::of);
        let canvas = self.attempt(|engine| {
            let item = engine.window_item(hwnd)?;
            let size = item.Size()?;
            let mut canvas = Canvas::black(size.Width.max(0) as u32, size.Height.max(0) as u32);
            engine.shoot_one(Shot::whole(item, canvas.width, canvas.height), mode, &mut canvas)?;
            Ok(canvas)
        });
        match canvas {
            Ok(canvas) => canvas.into_image(max_height).map(Some),
            // 正好在截图时关掉了。
            Err(_) if !is_on_screen(hwnd) => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    /// 用保留着的设备做 `work`。
    ///
    /// 失效的设备、断开的采集服务都不会自己恢复，要把设备与采集项一起换掉。用旧的一套失败的，立即换一套新的再试一次；
    /// 新的一套也失败时问题不在设备上，留着它，不在每次截图时都重建。
    fn attempt<T>(&mut self, work: impl Fn(&mut Engine) -> Result<T, Failure>) -> Result<T, Failure> {
        loop {
            let (mut engine, is_new) = match self.engine.take() {
                Some(engine) => (engine, false),
                None => (Engine::new()?, true),
            };
            let result = work(&mut engine);
            let is_lost = engine.gpu.is_lost();
            match &result {
                Err(Failure::Timeout) => {
                    self.timeouts += 1;
                    if !is_lost && self.timeouts < TIMEOUTS_BEFORE_RENEWAL {
                        self.engine = Some(engine);
                    } else {
                        self.timeouts = 0;
                    }
                    // 已经等了一个时限，不再等一遍。
                    return result;
                }
                Err(Failure::System(_)) if !is_new => continue,
                Ok(_) => self.timeouts = 0,
                Err(_) => {}
            }
            if !is_lost {
                self.engine = Some(engine);
                return result;
            }
            if is_new {
                return result;
            }
        }
    }
}

struct Shots<M, T> {
    taken: Vec<(M, T)>,
    /// 时限内没有送来画面的屏幕。
    silent: Vec<M>,
    failure: Option<Failure>,
}

/// 逐块屏幕截取。
///
/// 等满时限的那一块会让先截好的几块停在一两秒之前：核心靠截图前后的两次窗口清单找出要涂黑的窗口，相隔越久，
/// 中间出现又消失的窗口越可能漏掉。所以先截好的要重截。每块屏幕至多让别的重截一次。
fn in_turn<M: Copy, T>(targets: Vec<M>, mut shoot: impl FnMut(M) -> Result<T, Failure>) -> Shots<M, T> {
    let mut waiting = VecDeque::from(targets);
    let mut shots = Shots { taken: Vec::new(), silent: Vec::new(), failure: None };
    while let Some(target) = waiting.pop_front() {
        match shoot(target) {
            Ok(shot) => shots.taken.push((target, shot)),
            Err(error) => {
                if matches!(error, Failure::Timeout) {
                    shots.silent.push(target);
                    waiting.extend(shots.taken.drain(..).map(|(earlier, _)| earlier));
                }
                // 权限问题要让用户知道，优先于其他原因。
                if shots.failure.is_none() || error.is_denied() {
                    shots.failure = Some(error);
                }
            }
        }
    }
    shots
}

enum Failure {
    NoDisplay,
    /// 时限内没有收到画面。
    Timeout,
    /// 目标的尺寸变了，与清单对不上。
    Resized,
    /// 窗口要求不进入截图。
    Protected,
    System(Error),
}

impl Failure {
    fn is_denied(&self) -> bool {
        matches!(self, Self::System(error) if error.code() == E_ACCESSDENIED)
    }
}

impl From<Error> for Failure {
    fn from(error: Error) -> Self {
        Self::System(error)
    }
}

impl From<Failure> for ScreenCaptureError {
    fn from(failure: Failure) -> Self {
        match failure {
            Failure::NoDisplay => Self::NoDisplay,
            Failure::Timeout => Self::Failed("no frame within the time limit".into()),
            Failure::Resized => Self::Failed("target was resized".into()),
            Failure::Protected => Self::Failed("window is protected from capture".into()),
            Failure::System(_) if failure.is_denied() => Self::PermissionDenied,
            Failure::System(error) => Self::Failed(format!("0x{:08X}", error.code().0)),
        }
    }
}

// MARK: 采集

/// 跨多次截图保留的部分。
struct Engine {
    gpu: Gpu,
    items: IGraphicsCaptureItemInterop,
    /// 常驻的采集项，不用来截图。进程里一个采集项都没有时，与采集服务的连接会断开；下一次新建采集项重新连接，
    /// 每次漏掉一个句柄（ALPC 端口）。留住一个就不再增长，它指向的显示器拔掉了也一样有效。
    _connection: GraphicsCaptureItem,
    tone: Option<ToneCurve>,
}

impl Engine {
    fn new() -> Result<Self, Failure> {
        let items = factory::<GraphicsCaptureItem, IGraphicsCaptureItemInterop>()?;
        let handle = monitors().first().ok_or(Failure::NoDisplay)?.handle;
        // SAFETY: 显示器句柄可以已经失效，返回错误。
        let connection = unsafe { items.CreateForMonitor(handle) }?;
        Ok(Self { gpu: Gpu::new()?, items, _connection: connection, tone: None })
    }

    fn monitor_item(&self, monitor: HMONITOR) -> Result<GraphicsCaptureItem, Failure> {
        // SAFETY: 句柄可以已经失效，返回错误。
        Ok(unsafe { self.items.CreateForMonitor(monitor) }?)
    }

    fn window_item(&self, hwnd: HWND) -> Result<GraphicsCaptureItem, Failure> {
        // SAFETY: 句柄可以已经失效，返回错误。
        Ok(unsafe { self.items.CreateForWindow(hwnd) }?)
    }

    fn shoot_one(&mut self, shot: Shot, mode: ColorMode, canvas: &mut Canvas) -> Result<(), Failure> {
        self.shoot(vec![shot], mode, DISPLAY_LIMIT, canvas).into_iter().collect()
    }

    /// 同时截取 `shots`，把各自的部分画进 `canvas`。结果与 `shots` 一一对应。
    fn shoot(
        &mut self,
        shots: Vec<Shot>,
        mode: ColorMode,
        limit: Duration,
        canvas: &mut Canvas,
    ) -> Vec<Result<(), Failure>> {
        if let ColorMode::Advanced { white } = mode
            && self.tone.as_ref().is_none_or(|tone| tone.white != white)
        {
            self.tone = Some(ToneCurve::new(white));
        }
        let tone = self.tone.as_ref().filter(|_| mode != ColorMode::Standard);
        let deadline = Instant::now() + limit;
        let arrivals = Arc::new(Arrivals::default());
        let mut results: Vec<Result<(), Failure>> = Vec::with_capacity(shots.len());
        let mut sessions: Vec<Option<Session>> = Vec::with_capacity(shots.len());
        for shot in &shots {
            let session = Session::start(&self.gpu, &shot.item, mode, &arrivals);
            results.push(session.as_ref().map(|_| ()).map_err(|error| error.clone().into()));
            sessions.push(session.ok());
        }
        loop {
            let seen = arrivals.count();
            for ((shot, session), result) in shots.iter().zip(&mut sessions).zip(&mut results) {
                let Some(frame) = session.as_ref().and_then(Session::next_frame) else { continue };
                *result = shot.draw(&self.gpu, &frame, tone, canvas);
                // 这一帧已经够了，会话不留到其余的都到齐。
                *session = None;
            }
            if sessions.iter().all(Option::is_none) {
                return results;
            }
            if !arrivals.wait_beyond(seen, deadline) {
                for (session, result) in sessions.iter().zip(&mut results) {
                    if session.is_some() {
                        *result = Err(Failure::Timeout);
                    }
                }
                return results;
            }
        }
    }
}

/// 要截的一个目标，以及它的画面有哪些部分画到画布的哪里。
struct Shot {
    item: GraphicsCaptureItem,
    /// 预期的尺寸。送来的画面不是这么大时位置就对不上，不用它。
    width: u32,
    height: u32,
    patches: Vec<Patch>,
}

impl Shot {
    fn whole(item: GraphicsCaptureItem, width: u32, height: u32) -> Self {
        let source = PixelArea { left: 0, top: 0, right: width, bottom: height };
        Self { item, width, height, patches: vec![Patch { source, x: 0, y: 0 }] }
    }

    fn draw(&self, gpu: &Gpu, frame: &Frame, tone: Option<&ToneCurve>, canvas: &mut Canvas) -> Result<(), Failure> {
        let size = frame.0.ContentSize()?;
        if (size.Width, size.Height) != (self.width as i32, self.height as i32) {
            return Err(Failure::Resized);
        }
        let Some(area) = self.patches.iter().map(|patch| patch.source).reduce(union) else { return Ok(()) };
        let surface = frame.0.Surface()?;
        gpu.read(&surface, area, |pixels| {
            for patch in &self.patches {
                canvas.draw(pixels, area, patch, tone);
            }
        })?;
        Ok(())
    }
}

fn union(a: PixelArea, b: PixelArea) -> PixelArea {
    PixelArea {
        left: a.left.min(b.left),
        top: a.top.min(b.top),
        right: a.right.max(b.right),
        bottom: a.bottom.max(b.bottom),
    }
}

/// 一次采集会话，释放时关闭。
struct Session {
    pool: Direct3D11CaptureFramePool,
    session: GraphicsCaptureSession,
    arrived: i64,
}

impl Session {
    fn start(
        gpu: &Gpu,
        item: &GraphicsCaptureItem,
        mode: ColorMode,
        arrivals: &Arc<Arrivals>,
    ) -> windows::core::Result<Self> {
        let format = match mode {
            ColorMode::Standard => DirectXPixelFormat::B8G8R8A8UIntNormalized,
            ColorMode::Advanced { .. } => DirectXPixelFormat::R16G16B16A16Float,
        };
        let pool = Direct3D11CaptureFramePool::CreateFreeThreaded(gpu.winrt(), format, 1, item.Size()?)?;
        let arrivals = arrivals.clone();
        let arrived = pool.FrameArrived(&TypedEventHandler::new(move |_, _| {
            arrivals.notify();
            Ok(())
        }))?;
        let session = pool.CreateCaptureSession(item)?;
        let started = Self { pool, session, arrived };
        // 光标不是内容；边框是系统给正在采集的窗口画的提示，会在每次截图时闪一下。较早的系统没有这两个开关，照常截图。
        let _ = started.session.SetIsCursorCaptureEnabled(false);
        let _ = started.session.SetIsBorderRequired(false);
        started.session.StartCapture()?;
        Ok(started)
    }

    fn next_frame(&self) -> Option<Frame> {
        self.pool.TryGetNextFrame().ok().map(Frame)
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        let _ = self.pool.RemoveFrameArrived(self.arrived);
        let _ = self.session.Close();
        let _ = self.pool.Close();
    }
}

/// 送来的一帧，释放时还给帧池。
struct Frame(Direct3D11CaptureFrame);

impl Drop for Frame {
    fn drop(&mut self) {
        let _ = self.0.Close();
    }
}

/// 新的一帧到了的通知，来自系统的线程池。
#[derive(Default)]
struct Arrivals {
    count: Mutex<u64>,
    changed: Condvar,
}

impl Arrivals {
    fn notify(&self) {
        *self.count.lock().unwrap_or_else(PoisonError::into_inner) += 1;
        self.changed.notify_all();
    }

    fn count(&self) -> u64 {
        *self.count.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// 等到总数超过 `seen`。过了 `deadline` 返回假。
    fn wait_beyond(&self, seen: u64, deadline: Instant) -> bool {
        let count = self.count.lock().unwrap_or_else(PoisonError::into_inner);
        let remaining = deadline.saturating_duration_since(Instant::now());
        let waited = self.changed.wait_timeout_while(count, remaining, |count| *count <= seen);
        !waited.unwrap_or_else(PoisonError::into_inner).1.timed_out()
    }
}

// MARK: 画布

/// 画面里的一块画到画布的 (`x`, `y`)。
#[derive(Debug, PartialEq, Eq)]
struct Patch {
    source: PixelArea,
    x: u32,
    y: u32,
}

fn protection(window: &VisibleWindow) -> CaptureProtection {
    capture_protection(window_handle(window.window_id))
}

/// 窗口露在 `bounds` 这块屏幕上的部分。
fn patches(window: &VisibleWindow, bounds: &Rect) -> Vec<Patch> {
    let on_display = |region: &Rect| region.intersection(&window.frame)?.intersection(bounds);
    window
        .visible_region
        .iter()
        .filter_map(on_display)
        .map(|part| Patch {
            source: PixelArea {
                left: (part.x - window.frame.x) as u32,
                top: (part.y - window.frame.y) as u32,
                right: (part.max_x() - window.frame.x) as u32,
                bottom: (part.max_y() - window.frame.y) as u32,
            },
            x: (part.x - bounds.x) as u32,
            y: (part.y - bounds.y) as u32,
        })
        .filter(|patch| patch.source.left < patch.source.right && patch.source.top < patch.source.bottom)
        .collect()
}

/// 一块屏幕（或一个窗口）的画面，紧密排列的 BGRA。
struct Canvas {
    width: u32,
    height: u32,
    pixels: Vec<u8>,
}

const BYTES: usize = PixelImage::BYTES_PER_PIXEL;

impl Canvas {
    fn black(width: u32, height: u32) -> Self {
        Self { width, height, pixels: vec![0; width as usize * height as usize * BYTES] }
    }

    fn row(&mut self, x: usize, y: usize, width: usize) -> &mut [u8] {
        let start = (y * self.width as usize + x) * BYTES;
        &mut self.pixels[start..start + width * BYTES]
    }

    /// 把 `pixels`（目标画面里的 `area`）中属于 `patch` 的部分画上来。
    fn draw(&mut self, pixels: &Pixels<'_>, area: PixelArea, patch: &Patch, tone: Option<&ToneCurve>) {
        let bytes = if tone.is_some() { ToneCurve::SOURCE_BYTES } else { BYTES };
        let left = (patch.source.left - area.left) as usize;
        let top = (patch.source.top - area.top) as usize;
        // 画布与画面都按同一份几何算出，不会越界；仍以两者较小的为准，几何有误时少画而不是崩溃。
        let width = (patch.source.width() as usize)
            .min(pixels.width.saturating_sub(left))
            .min((self.width as usize).saturating_sub(patch.x as usize));
        let height = (patch.source.height() as usize)
            .min(pixels.height.saturating_sub(top))
            .min((self.height as usize).saturating_sub(patch.y as usize));
        for y in 0..height {
            let source = &pixels.row(top + y, bytes)[left * bytes..][..width * bytes];
            let target = self.row(patch.x as usize, patch.y as usize + y, width);
            match tone {
                Some(tone) => tone.convert(source, target),
                None => target.copy_from_slice(source),
            }
        }
    }

    /// 涂黑全局坐标里的 `region`，`bounds` 是这块画布对应的范围。
    fn black_out(&mut self, region: &Rect, bounds: &Rect) {
        let Some(part) = region.intersection(bounds) else { return };
        let part = part.integral();
        let (left, right) = ((part.x - bounds.x) as usize, (part.max_x() - bounds.x) as usize);
        let (top, bottom) = ((part.y - bounds.y) as usize, (part.max_y() - bounds.y) as usize);
        let right = right.min(self.width as usize);
        for y in top..bottom.min(self.height as usize) {
            self.row(left, y, right.saturating_sub(left)).fill(0);
        }
    }

    /// 高度超过 `max_height` 时等比缩小。宽高取偶数：视频编码要求如此。
    fn into_image(self, max_height: u32) -> Result<PixelImage, ScreenCaptureError> {
        let failed = |what: &str| ScreenCaptureError::Failed(what.to_owned());
        let (width, height) = scaled_size(self.width, self.height, max_height);
        let tight = self.width as usize * BYTES;
        if width > self.width || height > self.height {
            return Err(failed("empty image"));
        }
        // 只为凑成偶数而少一行或一列时裁掉，不重采样：那会让整幅画面变模糊。
        if self.width - width < 2 && self.height - height < 2 {
            return PixelImage::from_bgra(width, height, tight, self.pixels).map_err(|_| failed("empty image"));
        }
        let source = ImageRef::new(self.width, self.height, &self.pixels, PixelType::U8x4);
        let source = source.map_err(|_| failed("resize"))?;
        let mut target = Image::new(width, height, PixelType::U8x4);
        let options = ResizeOptions::new().resize_alg(ResizeAlg::Convolution(FilterType::Lanczos3)).use_alpha(false);
        Resizer::new().resize(&source, &mut target, &options).map_err(|_| failed("resize"))?;
        PixelImage::from_bgra(width, height, width as usize * BYTES, target.into_vec()).map_err(|_| failed("resize"))
    }
}

fn scaled_size(width: u32, height: u32, max_height: u32) -> (u32, u32) {
    let (kept, whole) = if height > max_height { (max_height, height) } else { (1, 1) };
    let even = |length: u32| ((u64::from(length) * u64::from(kept) / u64::from(whole)) as u32 & !1).max(2);
    (even(width), even(height))
}

// MARK: 颜色

/// 显示器的合成方式。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ColorMode {
    /// 8 位 sRGB。
    Standard,
    /// HDR 或自动色彩管理：桌面用 scRGB 浮点数合成，普通内容的白色在 `white / 1000` 处（用户调节的 SDR 亮度）。
    /// 按 8 位截会把比它亮的部分都截成纯白，画面整体过曝。
    Advanced { white: u32 },
}

impl ColorMode {
    fn of(monitor: &Monitor) -> Self {
        advanced_color_white(&monitor.device).map_or(Self::Standard, |white| Self::Advanced { white })
    }
}

/// `device` 这块显示器开着高级颜色时，普通内容的白色在哪里。没有开、或查不到时没有结果。
fn advanced_color_white(device: &[u16; 32]) -> Option<u32> {
    for path in active_display_paths()? {
        let mut source = DISPLAYCONFIG_SOURCE_DEVICE_NAME::default();
        source.header = DISPLAYCONFIG_DEVICE_INFO_HEADER {
            r#type: DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME,
            size: size_of_val(&source) as u32,
            adapterId: path.sourceInfo.adapterId,
            id: path.sourceInfo.id,
        };
        // SAFETY: 请求以 header 开头，其中的类型与大小与结构相符。以下两处相同。
        if unsafe { DisplayConfigGetDeviceInfo(&mut source.header) } != 0 || source.viewGdiDeviceName != *device {
            continue;
        }
        let header = |r#type, size: usize| DISPLAYCONFIG_DEVICE_INFO_HEADER {
            r#type,
            size: size as u32,
            adapterId: path.targetInfo.adapterId,
            id: path.targetInfo.id,
        };
        let mut color = DISPLAYCONFIG_GET_ADVANCED_COLOR_INFO::default();
        color.header = header(DISPLAYCONFIG_DEVICE_INFO_GET_ADVANCED_COLOR_INFO, size_of_val(&color));
        // SAFETY: 同上。
        let known = unsafe { DisplayConfigGetDeviceInfo(&mut color.header) } == 0;
        // SAFETY: 联合体的两种读法都是同一个整数。第 1 位是 `advancedColorEnabled`。
        if !known || unsafe { color.Anonymous.value } & 0b10 == 0 {
            return None;
        }
        let mut level = DISPLAYCONFIG_SDR_WHITE_LEVEL::default();
        level.header = header(DISPLAYCONFIG_DEVICE_INFO_GET_SDR_WHITE_LEVEL, size_of_val(&level));
        // SAFETY: 同上。
        let known = unsafe { DisplayConfigGetDeviceInfo(&mut level.header) } == 0;
        return Some(if known && level.SDRWhiteLevel > 0 { level.SDRWhiteLevel } else { 1000 });
    }
    None
}

fn active_display_paths() -> Option<Vec<DISPLAYCONFIG_PATH_INFO>> {
    // 两次调用之间显示器变了时要重来。
    for _ in 0..3 {
        let (mut path_count, mut mode_count) = (0, 0);
        // SAFETY: 输出指针有效；第二次调用的两个数组长度由前一次给出，返回时改为实际的个数。
        unsafe {
            if GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &mut path_count, &mut mode_count) != ERROR_SUCCESS {
                return None;
            }
            let mut paths = vec![DISPLAYCONFIG_PATH_INFO::default(); path_count as usize];
            let mut modes = vec![DISPLAYCONFIG_MODE_INFO::default(); mode_count as usize];
            let status = QueryDisplayConfig(
                QDC_ONLY_ACTIVE_PATHS,
                &mut path_count,
                paths.as_mut_ptr(),
                &mut mode_count,
                modes.as_mut_ptr(),
                None,
            );
            if status == ERROR_SUCCESS {
                paths.truncate(path_count as usize);
                return Some(paths);
            }
        }
    }
    None
}

/// scRGB 半精度浮点数到 8 位 sRGB：普通内容的白色映射到 255，更亮的截掉。
struct ToneCurve {
    white: u32,
    /// 按半精度浮点数的 16 位直接查。
    table: Vec<u8>,
}

impl ToneCurve {
    /// R16G16B16A16。
    const SOURCE_BYTES: usize = 8;

    fn new(white: u32) -> Self {
        let scale = 1000.0 / white.max(1) as f32;
        let encode = |bits: u16| {
            let linear = (half_to_f32(bits) * scale).clamp(0.0, 1.0);
            let encoded = if linear <= 0.003_130_8 { linear * 12.92 } else { 1.055 * linear.powf(1.0 / 2.4) - 0.055 };
            (encoded * 255.0 + 0.5) as u8
        };
        Self { white, table: (0..=u16::MAX).map(encode).collect() }
    }

    fn convert(&self, source: &[u8], target: &mut [u8]) {
        let look_up = |low: u8, high: u8| self.table[usize::from(u16::from_le_bytes([low, high]))];
        let source = source.as_chunks::<{ Self::SOURCE_BYTES }>().0;
        for ([r0, r1, g0, g1, b0, b1, ..], target) in source.iter().zip(target.as_chunks_mut::<BYTES>().0) {
            *target = [look_up(*b0, *b1), look_up(*g0, *g1), look_up(*r0, *r1), 255];
        }
    }
}

/// 非数按 0 处理。
fn half_to_f32(bits: u16) -> f32 {
    let fraction = f32::from(bits & 0x3FF);
    let magnitude = match (bits >> 10) & 0x1F {
        0 => fraction * 2f32.powi(-24),
        31 if fraction == 0.0 => f32::INFINITY,
        31 => return 0.0,
        exponent => (1.0 + fraction / 1024.0) * 2f32.powi(i32::from(exponent) - 15),
    };
    if bits >> 15 == 1 { -magnitude } else { magnitude }
}

// MARK: 焦点

/// 前台应用面积最大的窗口所在的显示器；没有窗口时是鼠标所在的显示器。
fn focused_display(monitors: &[Monitor], frontmost_pid: Option<u32>) -> Option<u32> {
    let main_window = frontmost_pid.and_then(|pid| {
        top_level_windows()?
            .into_iter()
            .filter(|hwnd| is_on_screen(*hwnd) && window_process(*hwnd) == pid && is_normal(*hwnd))
            .filter_map(frame)
            .max_by(|a, b| a.area().total_cmp(&b.area()))
    });
    let overlap =
        |monitor: &Monitor, rect: &Rect| monitor.geometry.bounds.intersection(rect).map_or(0.0, |part| part.area());
    let of_window = main_window.and_then(|rect| {
        let largest = monitors.iter().max_by(|a, b| overlap(a, &rect).total_cmp(&overlap(b, &rect)))?;
        (overlap(largest, &rect) > 0.0).then_some(largest)
    });
    let of_cursor = || {
        let mut cursor = POINT::default();
        // SAFETY: 输出指针有效。安全桌面上没有权限，返回错误。
        unsafe { GetCursorPos(&mut cursor) }.ok()?;
        let cursor = amai_node_core::geometry::Point::new(cursor.x.into(), cursor.y.into());
        monitors.iter().find(|monitor| monitor.geometry.bounds.contains(cursor))
    };
    of_window.or_else(of_cursor).map(|monitor| monitor.geometry.display_id)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_window_across_displays_is_cut_at_the_edges() {
        let window = VisibleWindow {
            window_id: 1,
            frame: Rect::new(-100.0, 50.0, 300.0, 200.0),
            visible_region: vec![Rect::new(-100.0, 50.0, 300.0, 100.0), Rect::new(-100.0, 150.0, 150.0, 100.0)],
        };
        let main = Rect::new(0.0, 0.0, 1000.0, 800.0);
        assert_eq!(
            patches(&window, &main),
            [
                Patch { source: PixelArea { left: 100, top: 0, right: 300, bottom: 100 }, x: 0, y: 50 },
                Patch { source: PixelArea { left: 100, top: 100, right: 150, bottom: 200 }, x: 0, y: 150 },
            ]
        );
        let left = Rect::new(-1600.0, -200.0, 1600.0, 900.0);
        assert_eq!(
            patches(&window, &left),
            [
                Patch { source: PixelArea { left: 0, top: 0, right: 100, bottom: 100 }, x: 1500, y: 250 },
                Patch { source: PixelArea { left: 0, top: 100, right: 100, bottom: 200 }, x: 1500, y: 350 },
            ]
        );
        assert!(patches(&window, &Rect::new(1000.0, 0.0, 1000.0, 800.0)).is_empty());
    }

    #[test]
    fn a_display_without_a_picture_leaves_no_stale_ones_behind() {
        let mut order = Vec::new();
        let shots = in_turn(vec![1, 2, 3], |display| {
            order.push(display);
            if display == 2 { Err(Failure::Timeout) } else { Ok(order.len()) }
        });
        // 第 1 块在等第 2 块之前截的，重截一次；第 3 块在那之后，不用。
        assert_eq!(shots.taken, [(3, 3), (1, 4)]);
        assert_eq!((shots.silent, order), (vec![2], vec![1, 2, 3, 1]));

        let silent = in_turn(vec![1, 2], |_| Err::<(), _>(Failure::Timeout));
        assert!(silent.taken.is_empty() && silent.failure.is_some());
        assert_eq!(silent.silent, [1, 2]);

        // 立即失败的不耽误别的。
        let mut count = 0;
        let resized = in_turn(vec![1, 2], |display| {
            count += 1;
            if display == 2 { Err(Failure::Resized) } else { Ok(()) }
        });
        assert_eq!((resized.taken, resized.silent, count), (vec![(1, ())], vec![], 2));
    }

    #[test]
    fn sizes_are_even_and_never_enlarged() {
        assert_eq!(scaled_size(2560, 1440, 2160), (2560, 1440));
        assert_eq!(scaled_size(3840, 2160, 1080), (1920, 1080));
        assert_eq!(scaled_size(687, 497, 2160), (686, 496));
        assert_eq!(scaled_size(5120, 2880, 2160), (3840, 2160));
        assert_eq!(scaled_size(4000, 3, 1), (1332, 2));
    }

    #[test]
    fn cropping_to_even_keeps_the_pixels_and_downscaling_averages_them() {
        let mut canvas = Canvas::black(5, 3);
        for (index, pixel) in canvas.pixels.as_chunks_mut::<BYTES>().0.iter_mut().enumerate() {
            pixel.fill(index as u8);
        }
        let image = canvas.into_image(100).unwrap();
        assert_eq!((image.width(), image.height()), (4, 2));
        assert_eq!(image.row(1), [5, 5, 5, 5, 6, 6, 6, 6, 7, 7, 7, 7, 8, 8, 8, 8]);

        let mut canvas = Canvas::black(64, 64);
        canvas.pixels.fill(200);
        let image = canvas.into_image(32).unwrap();
        assert_eq!((image.width(), image.height()), (32, 32));
        assert!((0..32).all(|y| image.row(y).iter().all(|value| *value == 200)));
        assert!(Canvas::black(0, 0).into_image(100).is_err());
    }

    #[test]
    fn blacking_out_is_clipped_to_the_canvas() {
        let mut canvas = Canvas::black(4, 4);
        canvas.pixels.fill(9);
        let bounds = Rect::new(-4.0, 0.0, 4.0, 4.0);
        canvas.black_out(&Rect::new(-2.0, 2.0, 100.0, 100.0), &bounds);
        canvas.black_out(&Rect::new(10.0, 0.0, 5.0, 5.0), &bounds);
        let black = |canvas: &Canvas, x: usize, y: usize| canvas.pixels[(y * 4 + x) * BYTES] == 0;
        assert!(black(&canvas, 2, 2) && black(&canvas, 3, 3));
        assert!(!black(&canvas, 1, 2) && !black(&canvas, 2, 1));
    }

    #[test]
    fn half_floats_decode_to_their_values() {
        for (bits, value) in
            [(0x0000, 0.0), (0x3C00, 1.0), (0xC000, -2.0), (0x3555, 0.333_251_95), (0x0001, 5.960_464_5e-8)]
        {
            assert_eq!(half_to_f32(bits), value);
        }
        assert_eq!(half_to_f32(0x7C00), f32::INFINITY);
        assert_eq!(half_to_f32(0x7E00), 0.0);
    }

    #[test]
    fn standard_white_maps_to_255_at_any_brightness_and_highlights_are_clipped() {
        let curve = ToneCurve::new(1000);
        assert_eq!(curve.table[0x3C00], 255);
        assert_eq!(curve.table[0x4400], 255);
        assert_eq!(curve.table[0xBC00], 0);
        // 线性 0.2158 是 sRGB 的中灰。
        assert_eq!(curve.table[0x32E8], 128);
        // 用户把普通内容调到 200 尼特：白色在 2.5。
        let bright = ToneCurve::new(2500);
        assert_eq!(bright.table[0x4100], 255);
        assert_eq!(bright.table[0x3C00], 170);
        let mut target = [0; 4];
        curve.convert(&[0x00, 0x3C, 0, 0, 0xE8, 0x32, 0x00, 0x3C], &mut target);
        assert_eq!(target, [128, 0, 255, 255]);
    }

    /// 在自己画的小窗口上，浮点画面换算之后应与 8 位画面一致。SDR 桌面上白色在 1.0，与没有调亮的 HDR 桌面相同；
    /// 真正的 HDR 显示器没有条件测试。
    #[test]
    #[ignore = "needs a signed-in desktop"]
    fn floating_point_frames_match_eight_bit_ones() {
        use windows::Win32::Foundation::{COLORREF, RECT};
        use windows::Win32::Graphics::Gdi::{CreateSolidBrush, DeleteObject, FillRect, GetDC, ReleaseDC, UpdateWindow};
        use windows::Win32::UI::WindowsAndMessaging::{
            CreateWindowExW, DestroyWindow, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_POPUP, WS_VISIBLE,
        };
        use windows::core::w;

        const WIDTH: u32 = 512;
        const HEIGHT: u32 = 64;
        super::super::apartment::join_multithreaded();
        let _pixels = PhysicalPixels::enter();
        let ex_style = WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE;
        let (width, height) = (WIDTH as i32, HEIGHT as i32);
        // SAFETY: 窗口在这条线程上创建、绘制、销毁，画笔用完即释放。
        let hwnd = unsafe {
            let (class, style) = (w!("STATIC"), WS_POPUP | WS_VISIBLE);
            let hwnd = CreateWindowExW(ex_style, class, None, style, 100, 100, width, height, None, None, None, None);
            let hwnd = hwnd.unwrap();
            let _ = UpdateWindow(hwnd);
            let context = GetDC(Some(hwnd));
            for x in 0..width {
                let level = x as u32 / 2;
                let brush = CreateSolidBrush(COLORREF(level | (255 - level) << 8 | (level / 2) << 16));
                FillRect(context, &RECT { left: x, top: 0, right: x + 1, bottom: height }, brush);
                let _ = DeleteObject(brush.into());
            }
            ReleaseDC(Some(hwnd), context);
            hwnd
        };
        std::thread::sleep(Duration::from_millis(300));
        let mut engine = Engine::new().map_err(ScreenCaptureError::from).unwrap();
        let mut shoot = |mode| {
            let item = engine.window_item(hwnd).map_err(ScreenCaptureError::from).unwrap();
            let mut canvas = Canvas::black(WIDTH, HEIGHT);
            let shot = engine.shoot_one(Shot::whole(item, WIDTH, HEIGHT), mode, &mut canvas);
            shot.map_err(ScreenCaptureError::from).unwrap();
            canvas.pixels
        };
        let standard = shoot(ColorMode::Standard);
        let converted = shoot(ColorMode::Advanced { white: 1000 });
        // SAFETY: 同上。
        let _ = unsafe { DestroyWindow(hwnd) };
        let row = |pixels: &[u8], x: usize| [pixels[x * BYTES], pixels[x * BYTES + 1], pixels[x * BYTES + 2]];
        assert_eq!([row(&standard, 0), row(&standard, 400)], [[0, 255, 0], [100, 55, 200]]);
        let difference = standard.iter().zip(&converted).map(|(a, b)| a.abs_diff(*b)).max();
        assert!(difference <= Some(1), "{difference:?}");
    }

    #[test]
    #[ignore = "needs a signed-in desktop"]
    fn a_broken_device_is_replaced_and_the_capture_retried_once() {
        use std::cell::Cell;
        use windows::Win32::Graphics::Dxgi::DXGI_ERROR_DEVICE_REMOVED;

        super::super::apartment::join_multithreaded();
        let mut capturer = Capturer::default();
        assert_eq!(capturer.attempt(|_| Ok(1)).ok(), Some(1));
        assert!(capturer.engine.is_some());
        let broken = || Failure::System(DXGI_ERROR_DEVICE_REMOVED.into());
        let calls = Cell::new(0);
        let recovered = capturer.attempt(|_| {
            calls.set(calls.get() + 1);
            if calls.get() == 1 { Err(broken()) } else { Ok(calls.get()) }
        });
        assert_eq!(recovered.ok(), Some(2));

        // 新建的一套也失败：报错，不无限重试。问题不在设备上，新的一套留着。
        let calls = Cell::new(0);
        let failed: Result<(), _> = capturer.attempt(|_| {
            calls.set(calls.get() + 1);
            Err(broken())
        });
        let failed = failed.map_err(ScreenCaptureError::from);
        assert_eq!(failed, Err(ScreenCaptureError::Failed("0x887A0005".into())));
        assert_eq!(calls.get(), 2);
        assert!(capturer.engine.is_some());
        assert_eq!(capturer.attempt(|_| Ok(3)).ok(), Some(3));

        // 没有画面时不再等一遍，连续几次才换设备；尺寸对不上与设备无关，设备留着。
        for round in 1..=TIMEOUTS_BEFORE_RENEWAL {
            let calls = Cell::new(0);
            let dark: Result<(), _> = capturer.attempt(|_| {
                calls.set(calls.get() + 1);
                Err(Failure::Timeout)
            });
            assert!(dark.is_err() && calls.get() == 1);
            assert_eq!(capturer.engine.is_some(), round < TIMEOUTS_BEFORE_RENEWAL);
        }
        assert_eq!(capturer.attempt(|_| Ok(4)).ok(), Some(4));
        assert!(capturer.attempt(|_| -> Result<(), _> { Err(Failure::Resized) }).is_err());
        assert!(capturer.engine.is_some());
    }

    #[test]
    fn waiting_for_a_frame_ends_at_the_deadline_or_at_the_next_arrival() {
        let arrivals = Arc::new(Arrivals::default());
        assert!(!arrivals.wait_beyond(0, Instant::now() + Duration::from_millis(5)));
        arrivals.notify();
        assert!(arrivals.wait_beyond(0, Instant::now()));
        let other = arrivals.clone();
        let notifier = std::thread::spawn(move || other.notify());
        assert!(arrivals.wait_beyond(1, Instant::now() + Duration::from_secs(5)));
        notifier.join().unwrap();
    }
}
