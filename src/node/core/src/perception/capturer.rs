//! 采一次屏幕：从"现在能不能采"到画面写进原始缓冲、窗口交给提取队列。
//!
//! 1. 系统状态、档位、失败之后的退避：不该采就什么都不看。
//! 2. 隐私：用户暂停、正在输入密码（或判断不了）、被排除的应用在前台、读不到窗口清单——整次跳过，只留下原因。
//! 3. 截图，前后各取一次窗口清单，两次里被排除的窗口都涂黑。**此后的每一步用的都是涂黑之后的画面。**
//! 4. 逐窗口裁剪、算指纹、读控件树。紧跟着截图做：读到的才与画面是同一个时刻的。
//! 5. 各屏的画面缩小之后写进原始缓冲，窗口交给提取队列，不等识别。
//!
//! 暂停、停止、改规则、删除数据可以发生在任何一步：做到一半的采集当即作废，画面不写入，也不交出去。

#[cfg(test)]
pub(crate) mod fixtures;
mod shot;
mod store;
#[cfg(test)]
mod tests;
#[cfg(test)]
mod timing;

use std::collections::HashMap;
use std::fmt;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures::future::BoxFuture;
use jiff::Timestamp;
use tokio::sync::watch;
use tokio::task::spawn_blocking;
use tokio::time::{Instant, timeout};
use uuid::Uuid;

use self::shot::{Prepared, Screen, Shot, windows_with_events};
use self::store::{FrameContext, LastFrame, Stored};
use super::extraction::{
    BatchSink, ExtractionQueue, ExtractionStats, Generation, PendingBatch, PendingWindow, RecognitionGate, Superseded,
    unless_superseded,
};
use super::fingerprint::ScreenFingerprint;
use super::live::TargetApp;
use super::power::PowerProfile;
use super::privacy::{ExclusionRules, SkipReason};
use super::spool::{RawSpool, SpoolError, SpoolEvent, SpoolEventContent, SpoolWriter};
use super::system_state::CaptureGate;
use super::trigger::{CaptureFeedback, CaptureRequest};
use super::windows::{
    AccessibilityStats, PrivateWindows, TreeRequest, WindowExclusionPass, WindowFilter, WindowInventory,
    WindowPrivacyPolicy, WindowTrees,
};
use crate::blocking::BlockingLane;
use crate::capture::{CaptureBatch, CaptureTrigger, CapturedSurface, SurfaceScope, TextExtraction};
use crate::clock::Clock;
use crate::geometry::Point;
use crate::image::PixelImage;
use crate::platform::{
    AccessibilityReader, FrontmostApp, FrontmostAppSource, IdleTimeSource, Platform, RawWindow, ScreenCaptureError,
    ScreenSource, SecureInputDetector, TextRecognizer, WindowListError, WindowListSnapshot, WindowListSource,
};

// MARK: 依赖

/// 采集用到的平台能力。
#[derive(Clone)]
pub struct CaptureSources {
    pub screen: Arc<dyn ScreenSource>,
    pub windows: Arc<dyn WindowListSource>,
    pub accessibility: Arc<dyn AccessibilityReader>,
    pub recognizer: Arc<dyn TextRecognizer>,
    pub idle: Arc<dyn IdleTimeSource>,
    pub secure_input: Arc<dyn SecureInputDetector>,
    pub frontmost: Arc<dyn FrontmostAppSource>,
    /// 助手面板在前台时，用户在用的是它后面的哪个应用。
    pub target: Arc<TargetApp>,
    pub clock: Arc<dyn Clock>,
}

impl CaptureSources {
    pub fn new(platform: &Platform, target: Arc<TargetApp>, clock: Arc<dyn Clock>) -> Self {
        Self {
            screen: platform.screen.clone(),
            windows: platform.windows.clone(),
            accessibility: platform.accessibility.clone(),
            recognizer: platform.recognizer.clone(),
            idle: platform.idle.clone(),
            secure_input: platform.secure_input.clone(),
            frontmost: platform.frontmost.clone(),
            target,
            clock,
        }
    }

    /// 用户正在用的应用：一般就是系统报告的前台应用。
    ///
    /// 助手面板除外。它在 Windows 上要成为前台窗口才能打字（托盘菜单也是），而用户在用的仍是它后面的应用：谁是焦点窗口、
    /// 要不要整个跳过，都按那个应用来。Amai 的主窗口与设置不同，用户确实在看它们，前台就是 Amai。
    fn app_in_use(&self, frontmost: Option<FrontmostApp>, windows: &[RawWindow]) -> Option<FrontmostApp> {
        match frontmost {
            Some(app) if self.target.is_own(app.pid) && !is_in_normal_window(app.pid, windows) => self.target.current(),
            frontmost => frontmost,
        }
    }
}

/// 这个进程在前台时，前台的是它的普通窗口，还是只有浮在别的窗口上面的面板。
fn is_in_normal_window(pid: u32, windows: &[RawWindow]) -> bool {
    let frontmost_own = windows.iter().find(|window| window.pid == pid);
    let frontmost_normal = windows.iter().find(|window| window.layer == 0);
    // 面板钉在最前面时，主窗口在前台也排在它后面；别的窗口钉在最前面时，主窗口不是第一个普通窗口。
    frontmost_own.is_some_and(|window| window.layer == 0) || frontmost_normal.is_some_and(|window| window.pid == pid)
}

/// 采集接到哪里。
pub struct CaptureOutputs {
    pub spool: Arc<RawSpool>,
    pub sink: Arc<dyn BatchSink>,
    pub observer: Option<Arc<dyn CaptureObserver>>,
}

/// 此刻能不能采、能不能识别。
pub struct CaptureConditions {
    pub power: watch::Receiver<PowerProfile>,
    pub gate: watch::Receiver<CaptureGate>,
    pub may_recognize: RecognitionGate,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CaptureSettings {
    /// 原始缓冲里画面的高度上限。
    pub target_height: u32,
    /// 识别文字用的画面的高度上限。
    pub recognition_height: u32,
}

/// 每次采集的结果还有谁要知道：助手的实时上下文据此复用刚截到的画面，不必另截。
pub trait CaptureObserver: Send + Sync {
    fn did_capture(&self, screen: CapturedScreen) -> BoxFuture<'_, ()>;
    /// 这一次没有截图（被排除的应用在前台、正在输入密码、暂停、睡眠等）：之前的画面不能再当作现在的。
    fn did_not_capture(&self);
}

/// 用户正在操作的那块显示器，已经涂黑，缩小到原始缓冲的尺寸。
#[derive(Clone)]
pub struct CapturedScreen {
    pub image: PixelImage,
    pub fingerprint: ScreenFingerprint,
    pub app: Option<FrontmostApp>,
    /// 前台窗口的标题。那个窗口被排除、或没有标题时为 `None`。
    pub window_title: Option<String>,
    /// 画面是哪一块显示器的。
    pub display_id: u32,
    pub captured_at: Timestamp,
}

/// 不带应用与标题。
impl fmt::Debug for CapturedScreen {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "CapturedScreen({:?} at {})", self.image, self.captured_at)
    }
}

// MARK: 结果

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CaptureOutcome {
    /// 写进原始缓冲的各屏（索引里的编号），按显示器编号排序。
    Captured(Vec<Uuid>),
    Skipped(SkipReason),
    Blocked(BlockReason),
    /// 上一次截图失败，还没到再试的时候。
    BackingOff,
    Failed(ScreenCaptureError),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BlockReason {
    /// 睡眠、锁屏、屏保。
    SystemState,
    PowerProfile,
    /// 屏幕熄灭，或显示器都断开了：没有什么可截的。不算失败，也不退避，重新亮起之后的第一次采集就会恢复。
    NoDisplay,
    /// 采到一半时停止、锁屏、改了规则或删除了数据：这次的画面丢弃。
    Interrupted,
    /// 已经停止（[`ScreenCapturer::stop`]）。
    Stopped,
}

impl CaptureOutcome {
    /// 触发调度需要知道的部分。
    pub fn feedback(&self) -> CaptureFeedback {
        match self {
            Self::Captured(_) => CaptureFeedback::Captured,
            Self::Failed(_) => CaptureFeedback::Failed,
            Self::Skipped(_) | Self::Blocked(_) | Self::BackingOff => CaptureFeedback::Skipped,
        }
    }
}

/// 只有数量。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct CaptureStats {
    /// 写进原始缓冲的帧数，每块屏幕各算一帧。
    pub captured: u64,
    /// 其中与同一块屏幕上一帧相同的。
    pub duplicates: u64,
    /// 最近一次采到的显示器数。
    pub displays: u32,
    pub skipped: u64,
    pub failures: u64,
    pub consecutive_failures: u32,
    pub last_capture_at: Option<Timestamp>,
    /// 最近一次没有截成的原因，采到之后清掉。
    pub last_error: Option<ScreenCaptureError>,
    pub permission_denied: bool,
    /// 读不到窗口清单、因此整次跳过的次数。
    pub window_list_failures: u64,
    /// 无法确认已经涂黑（或缩放失败）而丢弃的画面。
    pub discarded_frames: u64,
    /// 没有写进原始缓冲的帧与占位。
    pub store_failures: u64,
    pub accessibility: AccessibilityStats,
}

// MARK: 采集器

/// 做采集的一方。同一时刻只有一次采集在进行。
///
/// 采集之外的方法都可以随时从别处调用：它们先让正在进行的采集作废，不等它做完。
pub struct ScreenCapturer {
    sources: CaptureSources,
    outputs: CaptureOutputs,
    power: watch::Receiver<PowerProfile>,
    gate: watch::Receiver<CaptureGate>,
    /// 窗口清单、前台应用与输入状态。与控件树分开排队：别的应用不回应时，不会因此被当作读不到清单。
    checks: BlockingLane,
    private_windows: PrivateWindows,
    generation: Arc<Generation>,
    control: Mutex<Control>,
    progress: tokio::sync::Mutex<Progress>,
    queue: ExtractionQueue,
    stats: Mutex<CaptureStats>,
}

struct Control {
    is_paused: bool,
    is_stopped: bool,
    rules: Arc<ExclusionRules>,
    settings: CaptureSettings,
}

/// 从一次采集留到下一次的。
struct Progress {
    generation: u64,
    /// 每块显示器的上一帧。各屏分开比较：一块在放视频，不会让另一块静止的屏幕被当作有变化。
    last_frames: HashMap<u32, LastFrame>,
    /// 单调钟，纳秒。
    backoff_until: Option<u64>,
    trees: WindowTrees,
}

impl Progress {
    /// 发生过控制操作：之前的画面与控件树不带到之后；恢复之后也不必等满失败的退避。
    fn follow(&mut self, generation: u64) {
        if self.generation != generation {
            self.generation = generation;
            self.last_frames.clear();
            self.backoff_until = None;
            self.trees.reset();
        }
    }
}

/// 一次采集开始时的条件。之后改了什么都不影响这一次：它会整个作废。
struct Attempt {
    generation: u64,
    is_paused: bool,
    is_stopped: bool,
    rules: Arc<ExclusionRules>,
    settings: CaptureSettings,
    trigger: CaptureTrigger,
    pointer_locations: Vec<Point>,
    wall_time: Timestamp,
    mono_time: u64,
}

/// 到此为止，没有画面。
enum Halt {
    Skip { reason: SkipReason, idle_seconds: Option<f64> },
    NoDisplay,
    Fail(ScreenCaptureError),
}

impl Halt {
    fn failed(code: &str) -> Self {
        Self::Fail(ScreenCaptureError::Failed(code.to_owned()))
    }

    /// 哪些窗口必须抹掉要先知道。读不到清单就无从确认屏幕上没有它们。
    fn without_window_list(error: Option<WindowListError>, idle_seconds: Option<f64>) -> Self {
        match error {
            Some(WindowListError::NoDisplay) => Self::NoDisplay,
            Some(WindowListError::Unavailable) | None => {
                Self::Skip { reason: SkipReason::PolicyUnavailable, idle_seconds }
            }
        }
    }
}

impl From<ScreenCaptureError> for Halt {
    fn from(error: ScreenCaptureError) -> Self {
        match error {
            ScreenCaptureError::NoDisplay => Self::NoDisplay,
            ScreenCaptureError::PermissionDenied | ScreenCaptureError::Failed(_) => Self::Fail(error),
        }
    }
}

/// 失败之后隔多久再试，一直失败就越隔越久。触发调度有同样的一份；按固定间隔采集时没有它，只能靠这里。
const FAILURE_BACKOFF: [Duration; 4] =
    [Duration::from_secs(60), Duration::from_secs(120), Duration::from_secs(300), Duration::from_secs(600)];

impl ScreenCapturer {
    /// 取窗口清单等查询平时几毫秒。到时按判断不了处理。
    const CHECK_LIMIT: Duration = Duration::from_secs(2);
    /// 平台自己也有时限，这里防的是它没有守住。
    const SCREENSHOT_LIMIT: Duration = Duration::from_secs(20);

    /// 在 tokio 运行时里创建：提取队列随之开始运行，释放时停止。
    pub fn new(
        settings: CaptureSettings,
        rules: ExclusionRules,
        sources: CaptureSources,
        outputs: CaptureOutputs,
        conditions: CaptureConditions,
    ) -> Self {
        let CaptureConditions { power, gate, may_recognize } = conditions;
        let generation = Arc::new(Generation::default());
        let queue =
            ExtractionQueue::spawn(sources.recognizer.clone(), outputs.sink.clone(), may_recognize, &generation);
        // 同一时刻只有一次读取在打扰别的应用。
        let accessibility = Arc::new(BlockingLane::new("amai-accessibility"));
        let progress = Progress {
            generation: generation.current(),
            last_frames: HashMap::new(),
            backoff_until: None,
            trees: WindowTrees::new(sources.accessibility.clone(), accessibility.clone(), sources.clock.clone()),
        };
        Self {
            private_windows: PrivateWindows::new(sources.accessibility.clone(), accessibility, sources.clock.clone()),
            checks: BlockingLane::new("amai-window-list"),
            control: Mutex::new(Control { is_paused: false, is_stopped: false, rules: Arc::new(rules), settings }),
            progress: tokio::sync::Mutex::new(progress),
            stats: Mutex::default(),
            sources,
            outputs,
            power,
            gate,
            generation,
            queue,
        }
    }

    /// 在后台让系统加载识别文字的模型（macOS 上十几秒）：不等到第一次采集之后才开始。
    pub fn warm_up_recognizer(&self) {
        self.queue.warm_up();
    }

    // MARK: 控制

    /// 用户暂停或继续。暂停时与 [`Self::interrupt`] 相同；此后的采集只留下"暂停"的占位，不看屏幕上有什么。
    pub async fn set_paused(&self, paused: bool) {
        {
            let mut control = self.control.lock().unwrap();
            control.is_paused = paused;
            if paused {
                self.generation.advance();
            }
        }
        if paused {
            self.wind_down().await;
        }
    }

    /// 作废正在进行的采集与还没有交出去的批次，丢掉最新的画面，收尾写入中的分段。
    /// 返回之后没有打开着的分段，这之前截到的画面也不会再写入。
    ///
    /// 锁屏、睡眠、进入不采集的档位时调用：之后没有采集来做这些事了。
    pub async fn interrupt(&self) {
        self.generation.advance();
        self.wind_down().await;
    }

    /// 与 [`Self::interrupt`] 相同，而且不再采集：之后的 [`Self::capture`] 什么都不做。
    pub async fn stop(&self) {
        {
            let mut control = self.control.lock().unwrap();
            control.is_stopped = true;
            self.generation.advance();
        }
        self.wind_down().await;
    }

    /// 换设置与排除规则。规则变了时，按旧规则截到、还没有写入或交出去的都作废。
    pub fn apply(&self, settings: CaptureSettings, rules: ExclusionRules) {
        let mut control = self.control.lock().unwrap();
        control.settings = settings;
        if *control.rules != rules {
            control.rules = Arc::new(rules);
            self.generation.advance();
        }
    }

    /// 删除一段时间的画面与记录，返回删掉的文件数。
    ///
    /// 返回时，这之前截到的批次要么已经交给下游，要么作废：调用方接着删除下游的数据，不会漏掉还在路上的。
    pub async fn erase(&self, from: Timestamp, to: Timestamp) -> Result<u32, SpoolError> {
        self.generation.advance();
        let _no_capture = self.progress.lock().await;
        self.did_not_capture();
        self.queue.flush().await;
        let spool = self.outputs.spool.clone();
        let erased = spawn_blocking(move || spool.writer().erase(from, to)).await;
        erased.unwrap_or_else(|_| Err(std::io::Error::other("erasing ended abnormally").into()))
    }

    /// 等已经截到的批次都交给下游。停止之前想把它们送完时用：停止本身会丢弃它们。
    pub async fn flush(&self) {
        self.queue.flush().await;
    }

    pub fn stats(&self) -> CaptureStats {
        self.stats.lock().unwrap().clone()
    }

    pub fn extraction_stats(&self) -> ExtractionStats {
        self.queue.stats()
    }

    /// 等作废的那次采集退出来再收尾：它不会在这之后又交出画面。
    async fn wind_down(&self) {
        let _no_capture = self.progress.lock().await;
        self.put_away().await;
    }

    async fn put_away(&self) {
        self.did_not_capture();
        let spool = self.outputs.spool.clone();
        // 拿到写入权时，正在进行的写入已经做完；之后要写的会发现代次变了。
        if spawn_blocking(move || spool.writer().finish_segments()).await.is_err() {
            tracing::error!("finishing the raw frame segments ended abnormally");
        }
    }

    fn did_not_capture(&self) {
        if let Some(observer) = &self.outputs.observer {
            observer.did_not_capture();
        }
    }

    fn update<T>(&self, change: impl FnOnce(&mut CaptureStats) -> T) -> T {
        change(&mut self.stats.lock().unwrap())
    }

    // MARK: 一次采集

    /// 采一次。返回时画面已经写进原始缓冲、窗口已经交给提取队列；文字识别与交给下游还没有做完。
    pub async fn capture(&self, request: CaptureRequest) -> CaptureOutcome {
        let mut guard = self.progress.lock().await;
        let progress = &mut *guard;
        let attempt = self.begin(request);
        progress.follow(attempt.generation);

        if attempt.is_stopped {
            return CaptureOutcome::Blocked(BlockReason::Stopped);
        }
        if let Some(reason) = self.block_reason() {
            return self.blocked(reason, progress).await;
        }
        if progress.backoff_until.is_some_and(|until| attempt.mono_time < until) {
            return CaptureOutcome::BackingOff;
        }
        let shot = self.take(&attempt, &mut progress.trees);
        let shot = unless_superseded(self.generation.watch(), attempt.generation, shot).await;
        self.update(|stats| stats.accessibility = progress.trees.stats);
        match shot {
            Ok(Ok(shot)) => self.keep(&attempt, shot, progress).await,
            Ok(Err(Halt::Skip { reason, idle_seconds })) => self.skip(&attempt, reason, idle_seconds, progress).await,
            Ok(Err(Halt::NoDisplay)) => self.blocked(BlockReason::NoDisplay, progress).await,
            Ok(Err(Halt::Fail(error))) => self.fail(&attempt, error, progress),
            Err(Superseded) => self.interrupted(progress),
        }
    }

    fn begin(&self, request: CaptureRequest) -> Attempt {
        let control = self.control.lock().unwrap();
        Attempt {
            generation: self.generation.current(),
            is_paused: control.is_paused,
            is_stopped: control.is_stopped,
            rules: control.rules.clone(),
            settings: control.settings,
            trigger: request.trigger,
            pointer_locations: request.pointer_locations,
            wall_time: self.sources.clock.now(),
            mono_time: self.sources.clock.monotonic_nanos(),
        }
    }

    fn block_reason(&self) -> Option<BlockReason> {
        // 不再有人更新系统状态时按不允许处理：锁屏了也不会知道。
        let is_open = self.gate.has_changed().is_ok() && self.gate.borrow().is_open(Instant::now());
        if !is_open {
            Some(BlockReason::SystemState)
        } else if !self.power.borrow().captures_screen() {
            Some(BlockReason::PowerProfile)
        } else {
            None
        }
    }

    /// 截图之前要知道的一切。
    async fn survey(&self, attempt: &Attempt) -> Result<Survey, Halt> {
        let sources = self.sources.clone();
        let (rules, is_paused) = (attempt.rules.clone(), attempt.is_paused);
        let survey = self.checks.call(Self::CHECK_LIMIT, move || {
            let idle_seconds = sources.idle.seconds_since_last_input();
            let skip = |reason| Halt::Skip { reason, idle_seconds: Some(idle_seconds) };
            if is_paused {
                return Err(skip(SkipReason::UserPaused));
            }
            let secure_input = sources.secure_input.secure_input();
            let check = |app: Option<&FrontmostApp>| {
                rules.apps.skip_reason(app, secure_input, false).map_or(Ok(()), |reason| Err(skip(reason)))
            };
            let frontmost = sources.frontmost.frontmost_app();
            check(frontmost.as_ref())?;
            let windows = sources.windows.snapshot();
            let windows = windows.map_err(|error| Halt::without_window_list(Some(error), Some(idle_seconds)))?;
            let frontmost = sources.app_in_use(frontmost, &windows.windows);
            check(frontmost.as_ref())?;
            let key_idle_seconds = sources.idle.seconds_since_last_key_down();
            Ok(Survey { idle_seconds, key_idle_seconds, frontmost, windows })
        });
        survey.await.unwrap_or(Err(Halt::without_window_list(None, None)))
    }

    /// 截图、涂黑、裁剪、读控件树。没有任何东西离开内存。
    async fn take(&self, attempt: &Attempt, trees: &mut WindowTrees) -> Result<Shot, Halt> {
        let Survey { idle_seconds, key_idle_seconds, frontmost, windows: mut before } = self.survey(attempt).await?;
        let policy = &attempt.rules.windows;
        self.private_windows.reveal(&mut before, policy).await;
        let frontmost_pid = frontmost.as_ref().map(|app| app.pid);
        let removed_by_system = self.sources.screen.removes_excluded_apps();
        let filter = WindowFilter::default();
        let pass = WindowExclusionPass::begin(&before, frontmost_pid, filter, policy.clone(), removed_by_system);

        let CaptureSettings { target_height, recognition_height } = attempt.settings;
        let request = pass.capture_request(target_height.max(recognition_height));
        let captured = timeout(Self::SCREENSHOT_LIMIT, self.sources.screen.capture_displays(request)).await;
        let captured = captured.map_err(|_| Halt::failed("timeout"))??;
        if captured.frames.is_empty() {
            return Err(Halt::NoDisplay);
        }
        let focus_display_id = captured.focus_display_id;

        let windows = self.sources.windows.clone();
        let after = match self.checks.call(Self::CHECK_LIMIT, move || windows.snapshot()).await {
            Some(Ok(after)) => Ok(after),
            Some(Err(error)) => Err(Some(error)),
            None => Err(None),
        };
        let mut after = after.map_err(|error| Halt::without_window_list(error, Some(idle_seconds)))?;
        self.private_windows.reveal(&mut after, policy).await;
        let prepared = spawn_blocking(move || Prepared::new(pass, captured, &after, target_height)).await;
        let Prepared { inventory, screens, displays, windows, discarded } =
            prepared.map_err(|_| Halt::failed("processing"))?;
        self.note_discarded(discarded);
        if screens.is_empty() {
            return Err(Halt::failed("redaction"));
        }

        let with_events = windows_with_events(&inventory, attempt);
        let requests: Vec<_> = windows
            .iter()
            .map(|window| TreeRequest {
                info: &window.info,
                fingerprint: &window.fingerprint,
                event_in_window: with_events.contains(&window.info.window_id),
            })
            .collect();
        let is_paired = self.is_unchanged(&inventory, &windows, frontmost_pid, policy);
        let accessibility = trees.read(&requests, is_paired).await;
        trees.prune(&windows.iter().map(|window| window.info.window_id).collect());
        let windows = windows
            .into_iter()
            .zip(accessibility)
            .map(|(window, accessibility)| {
                let known_secrets = trees.known_secrets(window.info.window_id);
                PendingWindow { accessibility, known_secrets, ..window }
            })
            .collect::<Vec<_>>();
        let focused = windows.iter().find(|window| window.info.is_focused);
        let window_title = focused.and_then(|window| window.info.title.clone());

        Ok(Shot {
            idle_seconds,
            key_idle_seconds,
            window_title,
            frontmost,
            focus_display_id,
            screens,
            displays,
            windows,
            excluded_window_count: u32::try_from(inventory.excluded_windows.len()).unwrap_or(u32::MAX),
        })
    }

    /// 截图之后到现在，前台应用与焦点窗口都没有变，读过的窗口也没有变成要排除的（浏览器跳到了命中规则的网页）。
    /// 读不到时按变了处理。
    async fn is_unchanged(
        &self,
        inventory: &WindowInventory,
        windows: &[PendingWindow],
        frontmost_pid: Option<u32>,
        policy: &WindowPrivacyPolicy,
    ) -> bool {
        let sources = self.sources.clone();
        let look = move || {
            let frontmost = sources.frontmost.frontmost_app();
            let snapshot = sources.windows.snapshot().ok()?;
            Some((sources.app_in_use(frontmost, &snapshot.windows).map(|app| app.pid), snapshot))
        };
        let Some((pid, mut snapshot)) = self.checks.call(Self::CHECK_LIMIT, look).await.flatten() else {
            return false;
        };
        self.private_windows.apply(&mut snapshot, policy);
        // 最后一个参数只影响要涂黑的范围，与哪个窗口是焦点无关。
        let now = WindowInventory::build(&snapshot, pid, &WindowFilter::default(), policy, false);
        let focused = |inventory: &WindowInventory| inventory.focused_window().map(|window| window.window_id);
        let excluded = policy.excluded_ids(&snapshot);
        pid == frontmost_pid
            && focused(&now) == focused(inventory)
            && !windows.iter().any(|window| excluded.contains(&window.info.window_id))
    }

    fn note_discarded(&self, frames: u32) {
        if frames > 0 {
            let total = self.update(|stats| {
                stats.discarded_frames += u64::from(frames);
                stats.discarded_frames
            });
            tracing::error!(frames, total, "discarded screenshots whose excluded windows could not be masked");
        }
    }

    // MARK: 写入与交出

    /// 写进原始缓冲，再交给提取队列与观察者。
    async fn keep(&self, attempt: &Attempt, shot: Shot, progress: &mut Progress) -> CaptureOutcome {
        // 只有一块屏幕时不记哪块是焦点。
        let focus_display_id = shot.focus_display_id.filter(|_| shot.screens.len() > 1);
        let context = FrameContext {
            wall_time: attempt.wall_time,
            mono_time: attempt.mono_time,
            idle_seconds: shot.idle_seconds,
            trigger: attempt.trigger.kind,
            focus_display_id,
            app: shot.frontmost.clone(),
        };
        let screens = shot.screens.clone();
        let last_frames = std::mem::take(&mut progress.last_frames);
        let stored = self.with_writer(attempt.generation, move |writer, is_current| {
            context.store(screens, last_frames, writer, is_current)
        });
        let Stored { frames, last_frames, errors, is_index_broken } = stored.await.unwrap_or_default();
        progress.last_frames = last_frames;
        errors.iter().for_each(|error| self.note_store_failure(error));
        let ids: Vec<Uuid> = frames.iter().map(|frame| frame.event_id).collect();
        self.update(|stats| {
            stats.captured += frames.len() as u64;
            stats.duplicates += frames.iter().filter(|frame| frame.is_duplicate).count() as u64;
        });

        if self.generation.current() != attempt.generation {
            // 在那之前已经写下的屏幕保留。
            let outcome = self.interrupted(progress);
            return if ids.is_empty() { outcome } else { CaptureOutcome::Captured(ids) };
        }
        if is_index_broken {
            return self.fail(attempt, ScreenCaptureError::Failed("spool".into()), progress);
        }
        if ids.is_empty() {
            return self.fail(attempt, ScreenCaptureError::Failed("frame store".into()), progress);
        }
        progress.backoff_until = None;
        self.update(|stats| {
            stats.displays = u32::try_from(ids.len()).unwrap_or(u32::MAX);
            stats.consecutive_failures = 0;
            stats.last_capture_at = Some(attempt.wall_time);
            stats.last_error = None;
            stats.permission_denied = false;
        });

        let mut batch = attempt.batch(Some(shot.idle_seconds));
        batch.key_idle_seconds = shot.key_idle_seconds;
        batch.displays = shot.displays;
        batch.excluded_window_count = shot.excluded_window_count;
        let app = shot.frontmost.as_ref();
        // 整屏的面只说明此刻前台是哪个应用、画面在原始缓冲的哪里：文字按窗口提取，不在整屏上再识别一遍。
        batch.surfaces = frames
            .into_iter()
            .map(|frame| CapturedSurface {
                display_id: Some(frame.display_id),
                app_name: app.and_then(|app| app.name.clone()),
                app_id: app.and_then(|app| app.app_id.clone()),
                is_focused: focus_display_id.is_none_or(|focus| focus == frame.display_id),
                text: TextExtraction::Skipped("windows".into()),
                raw_ref: Some(frame.reference.to_string()),
                ..CapturedSurface::new(frame.event_id, SurfaceScope::Display)
            })
            .collect();
        self.queue.submit(PendingBatch { batch, windows: shot.windows, generation: attempt.generation });

        if let Some(observer) = &self.outputs.observer {
            let mut screens = shot.screens;
            let focus = screens.iter().position(|screen| Some(screen.display_id) == shot.focus_display_id).unwrap_or(0);
            let Screen { display_id, image, fingerprint, .. } = screens.swap_remove(focus);
            let (app, window_title) = (shot.frontmost, shot.window_title);
            let captured_at = attempt.wall_time;
            let screen = CapturedScreen { image, fingerprint, app, window_title, display_id, captured_at };
            let _ = unless_superseded(self.generation.watch(), attempt.generation, observer.did_capture(screen)).await;
        }
        CaptureOutcome::Captured(ids)
    }

    /// 此后可能很久没有下一次采集：分段现在就收尾，写入不跨越睡眠，写完的也立即可读。
    async fn blocked(&self, reason: BlockReason, progress: &mut Progress) -> CaptureOutcome {
        progress.last_frames.clear();
        if reason == BlockReason::NoDisplay {
            // 正在连续失败时，要留着的是失败的原因。
            self.update(|stats| {
                if stats.consecutive_failures == 0 {
                    stats.last_error = Some(ScreenCaptureError::NoDisplay);
                }
            });
        }
        self.put_away().await;
        CaptureOutcome::Blocked(reason)
    }

    /// 被隐私规则跳过的一次：只留下占位与原因，看不出被排除的应用在什么时段出现过。
    async fn skip(
        &self,
        attempt: &Attempt,
        reason: SkipReason,
        idle_seconds: Option<f64>,
        progress: &mut Progress,
    ) -> CaptureOutcome {
        progress.last_frames.clear();
        self.did_not_capture();
        let window_list_failures = self.update(|stats| {
            stats.skipped += 1;
            stats.window_list_failures += u64::from(reason == SkipReason::PolicyUnavailable);
            stats.window_list_failures
        });
        // 反复发生的错误只在次数到 1、2、4、8……时写日志。
        if reason == SkipReason::PolicyUnavailable && window_list_failures.is_power_of_two() {
            tracing::error!(failures = window_list_failures, "the window list is unavailable; nothing was captured");
        }
        let event = SpoolEvent {
            id: Uuid::new_v4(),
            wall_time: attempt.wall_time,
            mono_time: attempt.mono_time,
            idle_seconds,
            content: SpoolEventContent::Skipped(reason),
        };
        let stored = self.with_writer(attempt.generation, move |writer, _| writer.append_event(&event)).await;
        if let Some(Err(error)) = stored {
            self.note_store_failure(&error);
        }
        let mut batch = attempt.batch(idle_seconds);
        batch.skip_reason = Some(reason.as_str().to_owned());
        self.queue.submit(PendingBatch { batch, windows: Vec::new(), generation: attempt.generation });
        CaptureOutcome::Skipped(reason)
    }

    fn fail(&self, attempt: &Attempt, error: ScreenCaptureError, progress: &mut Progress) -> CaptureOutcome {
        let failures = self.update(|stats| {
            stats.failures += 1;
            stats.consecutive_failures += 1;
            stats.permission_denied |= error == ScreenCaptureError::PermissionDenied;
            stats.last_error = Some(error.clone());
            stats.consecutive_failures
        });
        let delay = FAILURE_BACKOFF[(failures as usize - 1).min(FAILURE_BACKOFF.len() - 1)];
        progress.last_frames.clear();
        progress.backoff_until = Some(attempt.mono_time + delay.as_nanos() as u64);
        tracing::error!(%error, failures, retry_after_seconds = delay.as_secs(), "a screen capture failed");
        CaptureOutcome::Failed(error)
    }

    fn interrupted(&self, progress: &mut Progress) -> CaptureOutcome {
        progress.last_frames.clear();
        self.did_not_capture();
        tracing::info!("a capture was discarded: capture was paused, stopped or reconfigured meanwhile");
        if self.control.lock().unwrap().is_paused {
            CaptureOutcome::Skipped(SkipReason::UserPaused)
        } else {
            CaptureOutcome::Blocked(BlockReason::Interrupted)
        }
    }

    /// 独占写入权执行 `work`，它可以随时问这次采集是不是还算数。已经作废时不执行，返回 `None`。
    async fn with_writer<T: Send + 'static>(
        &self,
        started: u64,
        work: impl FnOnce(&mut SpoolWriter<'_>, &dyn Fn() -> bool) -> T + Send + 'static,
    ) -> Option<T> {
        let (spool, generation) = (self.outputs.spool.clone(), self.generation.clone());
        let work = move || {
            let is_current = || generation.current() == started;
            let mut writer = spool.writer();
            // 拿到写入权之后才看：控制操作先改代次、再拿写入权收尾，所以它返回之后不会再有画面写进来。
            is_current().then(|| work(&mut writer, &is_current))
        };
        spawn_blocking(work).await.unwrap_or_else(|_| {
            tracing::error!("writing to the raw spool ended abnormally");
            None
        })
    }

    fn note_store_failure(&self, error: &SpoolError) {
        let failures = self.update(|stats| {
            stats.store_failures += 1;
            stats.store_failures
        });
        if failures.is_power_of_two() {
            tracing::error!(%error, failures, "writing to the raw spool failed");
        }
    }
}

impl Attempt {
    fn batch(&self, idle_seconds: Option<f64>) -> CaptureBatch {
        let id = CaptureBatch::make_id(self.wall_time);
        CaptureBatch { idle_seconds, ..CaptureBatch::new(id, self.wall_time, self.mono_time, self.trigger.clone()) }
    }
}

// MARK: 截图之前

struct Survey {
    idle_seconds: f64,
    key_idle_seconds: Option<f64>,
    frontmost: Option<FrontmostApp>,
    windows: WindowListSnapshot,
}
