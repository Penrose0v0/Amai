//! 助手用的实时上下文：用户正在用哪个应用、选中了什么、屏幕上是什么，以及最近几分钟看过的几屏。
//!
//! 只在用户发起时读，结果只留在内存里。与后台采集共用平台接口与排除规则，每一条出口都经过判定：
//!
//! - 前台是被排除的应用、用户正在输入密码（或判断不了）时拒绝。用户暂停后台采集不影响读取：那是用户当下主动发起的。
//! - 前台窗口被窗口级规则排除时拒绝，**不退回整屏**：用户问的就是这个窗口。
//! - 窗口清单、无痕窗口的核对、整屏画面的涂黑与后台采集是同一段代码，留在内存里的画面都是涂黑之后的。
//! - 窗口清单读不到、画面涂不了、读到一半规则改了时，不返回任何画面与文字。

mod capture;
mod elements;
#[cfg(test)]
mod fixtures;
mod focus;
mod target;
#[cfg(test)]
mod tests;

use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use bytes::Bytes;
use futures::FutureExt;
use futures::future::BoxFuture;
use jiff::Timestamp;
use tokio_util::task::AbortOnDropHandle;
use unicode_segmentation::UnicodeSegmentation;

pub use target::TargetApp;

use self::capture::{ReadContext, Shot};
use super::capturer::{CaptureObserver, CapturedScreen};
use super::fingerprint::ScreenFingerprint;
use super::privacy::ExclusionRules;
use super::recent::{RecentScreens, SeenScreen, is_within};
use super::windows::{PixelView, PrivateWindows, WindowInfo, WindowPrivacyPolicy, downscaled};
use crate::blocking::BlockingLane;
use crate::capture::AxSnapshot;
use crate::clock::Clock;
use crate::image::PixelImage;
use crate::platform::{
    AccessibilityReader, AxReadLimits, AxTarget, EncodeError, PermissionSource, Platform, ScreenSource,
    SecureInputDetector, SelectionSource, TextRecognizer, WindowListError, WindowListSnapshot, WindowListSource,
};
use crate::rules::{ExactSecrets, Redaction, guarded, redact, redact_recognized};

/// 送去识别文字的截图最高这么多像素。
const TEXT_IMAGE_HEIGHT: u32 = 1440;
/// 当前屏幕文字的上限（字素簇）。
const SCREEN_TEXT_LIMIT: usize = 6000;
/// 识别结果里把握低于它的行多半是图标被认成的。引擎不给把握时不过滤。
const MINIMUM_CONFIDENCE: f32 = 0.3;

/// 画面与得出上一次文字的那张相同时沿用文字：版式最多差这么多位、没有成片变化，并且隔得不太久——
/// 指纹看不出很小的改动（在编辑器里多打了几个字）。
const SAME_LAYOUT_DISTANCE: u32 = 3;
const SAME_SCREEN_REUSE: Duration = Duration::from_secs(90);
/// 最近的整屏画面留这么久，比任何一次读取要求的都长。一张有几十 MB，不留到下一次采集。
const LATEST_FRAME_LIFETIME: Duration = Duration::from_secs(5);

/// 最近几屏的画面缩到这个高度保存；一屏的文字上限足够看出当时屏幕上是什么，又不至于把上下文撑大。
const RECENT_IMAGE_HEIGHT: u32 = 1080;
const RECENT_TEXT_LIMIT: usize = 1200;

/// 等控件树的时限：再久就不比识别文字快了。
const TREE_LIMIT: Duration = Duration::from_millis(600);
const RECOGNITION_LIMIT: Duration = Duration::from_secs(15);

// MARK: 类型

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ScreenScope {
    /// 用户正在操作的那块显示器的完整画面。
    Desktop,
    /// 前台应用的主窗口。
    FocusedWindow,
}

/// 一张即时截图。
#[derive(Clone, PartialEq)]
pub struct ScreenImage {
    pub jpeg: Bytes,
    /// 截图时在前台的应用。
    pub app_id: Option<String>,
    /// 画面的版式，用来判断屏幕变没变。
    pub fingerprint: u64,
    /// 实际截到的范围：要的是窗口、前台应用却没有可以单独截的窗口时，给的是整屏。
    pub scope: ScreenScope,
    /// 整屏的画面是哪一块显示器的。
    pub display_id: Option<u32>,
    pub captured_at: Timestamp,
    /// 用的是刚截过的画面（通常来自后台采集），没有为这次读取另截。
    pub reused_background_frame: bool,
}

impl fmt::Debug for ScreenImage {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "ScreenImage({:?}, {} bytes)", self.scope, self.jpeg.len())
    }
}

/// 用户当前的焦点。被隐私规则拦下时，应用、标题与选区都是空的。
#[derive(Clone, PartialEq)]
pub struct FocusSnapshot {
    pub app_name: Option<String>,
    pub app_id: Option<String>,
    pub pid: Option<u32>,
    /// 与选区一样，没有辅助功能权限时读不到。
    pub window_title: Option<String>,
    pub selected_text: Option<String>,
    /// 选区是经"复制"读到的：之后的只读刷新读不到它。
    pub selection_is_copied: bool,
    pub accessibility_granted: bool,
    pub captured_at: Timestamp,
}

/// 不带应用、标题与选区。
impl fmt::Debug for FocusSnapshot {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let (title, selection) = (self.window_title.is_some(), self.selected_text.is_some());
        write!(f, "FocusSnapshot(app: {}, title: {title}, selection: {selection})", self.pid.is_some())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RecentTextSource {
    Ocr,
    Accessibility,
}

/// 最近出现过的一屏：某个应用、某一屏的文字。
#[derive(Clone, PartialEq)]
pub struct RecentTextState {
    pub first_seen: Timestamp,
    pub last_seen: Timestamp,
    pub app_name: Option<String>,
    pub window_title: Option<String>,
    pub text: String,
    pub source: RecentTextSource,
}

impl fmt::Debug for RecentTextState {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "RecentTextState({} to {}, {} bytes)", self.first_seen, self.last_seen, self.text.len())
    }
}

#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
pub enum LiveContextError {
    /// 隐私规则不允许读。这是给模型看的原因代码，不区分是哪一条窗口规则。
    #[error("blocked: {0}")]
    Blocked(String),
    #[error("screen recording permission denied")]
    ScreenRecordingDenied,
    /// 简短的错误代码，不含内容。
    #[error("unavailable: {0}")]
    Unavailable(String),
}

impl LiveContextError {
    fn unavailable(reason: &str) -> Self {
        Self::Unavailable(reason.to_owned())
    }
}

/// 读取用到的平台能力，与后台采集是同一批。
#[derive(Clone)]
pub struct LiveSources {
    pub screen: Arc<dyn ScreenSource>,
    pub windows: Arc<dyn WindowListSource>,
    pub accessibility: Arc<dyn AccessibilityReader>,
    pub recognizer: Arc<dyn TextRecognizer>,
    pub selection: Arc<dyn SelectionSource>,
    pub secure_input: Arc<dyn SecureInputDetector>,
    pub permissions: Arc<dyn PermissionSource>,
    pub clock: Arc<dyn Clock>,
}

impl LiveSources {
    pub fn new(platform: &Platform, clock: Arc<dyn Clock>) -> Self {
        Self {
            screen: platform.screen.clone(),
            windows: platform.windows.clone(),
            accessibility: platform.accessibility.clone(),
            recognizer: platform.recognizer.clone(),
            selection: platform.selection.clone(),
            secure_input: platform.secure_input.clone(),
            permissions: platform.permissions.clone(),
            clock,
        }
    }
}

// MARK: 读取

/// 所有方法都可以并发调用。
pub struct LiveContext {
    sources: LiveSources,
    target: Arc<TargetApp>,
    private_windows: PrivateWindows,
    state: Arc<Mutex<State>>,
    /// 要目标应用回应的读取：焦点、控件树。
    target_reads: Arc<BlockingLane>,
    /// 判定用的读取：窗口清单、无痕窗口的核对、密码输入。与上面的分开：目标应用卡住时，它们不跟着排队，
    /// 不会因此被当作判断不了。
    checks: Arc<BlockingLane>,
    /// 同时来的几次读取依次进行，后一次用得上前一次的结果：面板打开时的准备与用户提问常常紧挨着。
    text_reads: tokio::sync::Mutex<()>,
    recent_reads: tokio::sync::Mutex<()>,
    _preparing: AbortOnDropHandle<()>,
}

struct State {
    rules: Arc<ExclusionRules>,
    /// 规则每换一次加一。进行中的读取发现它变了就作废：判定用的是旧规则。
    rules_version: u64,
    /// 每清空一次加一。清空之前开始的读取照常交出结果，但不再留在内存里。
    cache_version: u64,
    background_active: bool,
    latest: Option<LatestFrame>,
    frames_kept: u64,
    last_text: Option<LastText>,
    recent: RecentScreens,
}

/// 最近一张整屏画面，已经涂黑。
struct LatestFrame {
    number: u64,
    image: PixelImage,
    pid: Option<u32>,
    display_id: u32,
    captured_at: Timestamp,
}

#[derive(Clone)]
struct LastText {
    text: String,
    /// 得出文字的那张画面。
    fingerprint: ScreenFingerprint,
    scope: ScreenScope,
    read_at: Timestamp,
    /// 单独截的是哪个窗口：编号与当时的标题。标题变了说明换了内容（换了标签页、打开了另一份文件）。
    window: Option<(u32, Option<String>)>,
    /// 最近一次截图确认画面没变的时刻。
    confirmed_at: Timestamp,
}

impl State {
    fn forget(&mut self) {
        self.cache_version += 1;
        self.latest = None;
        self.last_text = None;
        self.recent.clear();
    }
}

impl LiveContext {
    /// 要在异步运行时里创建：从此刻起，每个来到前台的应用都会为读取选区做准备。
    pub fn new(sources: LiveSources, target: Arc<TargetApp>, rules: ExclusionRules) -> Self {
        let state = Arc::new(Mutex::new(State {
            rules: Arc::new(rules),
            rules_version: 0,
            cache_version: 0,
            background_active: false,
            latest: None,
            frames_kept: 0,
            last_text: None,
            recent: RecentScreens::default(),
        }));
        let target_reads = Arc::new(BlockingLane::new("live target"));
        let checks = Arc::new(BlockingLane::new("live checks"));
        let preparing =
            focus::prepare_apps(target.watch(), state.clone(), sources.selection.clone(), target_reads.clone());
        Self {
            private_windows: PrivateWindows::new(sources.accessibility.clone(), checks.clone(), sources.clock.clone()),
            sources,
            target,
            state,
            target_reads,
            checks,
            text_reads: tokio::sync::Mutex::default(),
            recent_reads: tokio::sync::Mutex::default(),
            _preparing: AbortOnDropHandle::new(tokio::spawn(preparing)),
        }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap()
    }

    // MARK: 与后台采集的衔接

    /// 换排除规则。内存里的画面与文字是按旧规则留下的，一并丢弃；正在进行的读取作废。
    ///
    /// 先给后台采集换（[`super::capturer::ScreenCapturer::apply`]），再换这里的：反过来的话，它按旧规则截的画面
    /// 可能在清空之后才交过来。
    pub fn set_rules(&self, rules: ExclusionRules) {
        let mut state = self.state();
        state.rules = Arc::new(rules);
        state.rules_version += 1;
        state.forget();
    }

    /// 后台采集是否在运行（没有停止，也没有被用户暂停）。只有运行时才积累最近几屏；停下时已有的一并清空。
    pub fn set_background_active(&self, active: bool) {
        let mut state = self.state();
        state.background_active = active;
        if !active {
            state.forget();
        }
    }

    /// 丢掉内存里的画面与文字：用户删除数据时。
    pub fn forget(&self) {
        self.state().forget();
    }

    /// 后台采集截到了一屏。
    async fn keep(&self, screen: CapturedScreen) {
        let CapturedScreen { image, fingerprint, app, window_title, display_id, captured_at } = screen;
        let (pid, app_id, app_name) = app.map_or((None, None, None), |app| (Some(app.pid), app.app_id, app.name));
        // Amai 自己在前台（主窗口，Windows 上还有助手面板）：画面上是它后面的窗口，不是用户刚在看的一屏。
        if pid.is_some_and(|pid| self.target.is_own(pid)) {
            return;
        }
        let cache_version = {
            let mut state = self.state();
            // 暂停或停止时才到的，不留。
            if !state.background_active {
                return;
            }
            self.keep_latest(&mut state, image.clone(), pid, display_id, captured_at);
            if state.recent.touch(&fingerprint, app_id.as_deref(), captured_at) {
                return;
            }
            state.cache_version
        };
        let jpeg = compute(move || encoded(&image, RECENT_IMAGE_HEIGHT)).await;
        let Ok(Ok(jpeg)) = jpeg else {
            tracing::warn!("a recent screen could not be encoded");
            return;
        };
        let mut state = self.state();
        if state.cache_version == cache_version {
            state.recent.record(SeenScreen { seen_at: captured_at, app_name, app_id, window_title, fingerprint, jpeg });
        }
    }

    fn keep_latest(
        &self,
        state: &mut State,
        image: PixelImage,
        pid: Option<u32>,
        display_id: u32,
        captured_at: Timestamp,
    ) {
        state.frames_kept += 1;
        let number = state.frames_kept;
        state.latest = Some(LatestFrame { number, image, pid, display_id, captured_at });
        let state = Arc::downgrade(&self.state);
        let expiry = tokio::time::sleep(LATEST_FRAME_LIFETIME);
        tokio::spawn(async move {
            expiry.await;
            let Some(state) = state.upgrade() else { return };
            state.lock().unwrap().latest.take_if(|latest| latest.number == number);
        });
    }

    /// 屏幕上的窗口（无痕窗口已经认了出来），与现在生效的窗口规则。操作桌面之前据此核对（`crate::control`）。
    pub async fn windows(&self) -> Result<(WindowListSnapshot, Arc<WindowPrivacyPolicy>), WindowListError> {
        let rules = self.state().rules.clone();
        Ok((self.list_windows(&rules).await?, rules.windows.clone()))
    }

    // MARK: 屏幕

    /// 即时截图，高度不超过 `max_height`。
    ///
    /// 要整屏时，`max_age` 之内截过同一个应用在前台的画面就直接用它；要窗口时总是现截。
    pub async fn screen(
        &self,
        scope: ScreenScope,
        max_age: Duration,
        max_height: u32,
    ) -> Result<ScreenImage, LiveContextError> {
        let read = self.begin_screen().await?;
        let mut shot = None;
        if scope == ScreenScope::FocusedWindow
            && let Some(window) = self.front_window(&read).await?
        {
            let captured_at = self.sources.clock.now();
            if let Some(image) = self.capture_window(&window, max_height).await?
                && self.is_still_allowed(&read, &window).await?
            {
                shot = Some(Shot { image, scope, display_id: None, captured_at, reused: false });
            }
        }
        let shot = match shot {
            Some(shot) => shot,
            None => self.capture_display(&read, max_age, max_height).await?,
        };
        let Shot { image, scope, display_id, captured_at, reused } = shot;
        let (jpeg, fingerprint) = compute(move || {
            let view = PixelView::whole(downscaled(&image, max_height)?);
            Ok::<_, EncodeError>((view.to_recognition_jpeg()?, ScreenFingerprint::of(&view).layout_hash()))
        })
        .await?
        .map_err(|_| LiveContextError::unavailable("encode failed"))?;
        self.ensure_current(&read)?;
        let app_id = read.app.and_then(|app| app.app_id);
        Ok(ScreenImage { jpeg, app_id, fingerprint, scope, display_id, captured_at, reused_background_frame: reused })
    }

    /// 屏幕上的文字，凭据已经脱敏。
    ///
    /// 同一个窗口在 `max_age` 之内读过、画面与上次相同时直接用上次的文字。优先用控件树的文字（没有认错的字，也快得多），
    /// 它没有覆盖画面上的内容时才识别截图。
    pub async fn screen_text(&self, scope: ScreenScope, max_age: Duration) -> Result<String, LiveContextError> {
        let _reading = self.text_reads.lock().await;
        let read = self.begin_screen().await?;
        if scope == ScreenScope::FocusedWindow
            && let Some(window) = self.front_window(&read).await?
        {
            let captured_at = self.sources.clock.now();
            if let Some(text) = self.recent_text(&window, max_age, captured_at) {
                return Ok(text);
            }
            let (image, tree) =
                tokio::join!(self.capture_window(&window, TEXT_IMAGE_HEIGHT), self.read_elements(&window));
            if let Some(image) = image?
                && self.is_still_allowed(&read, &window).await?
            {
                let shot = Shot { image, scope, display_id: None, captured_at, reused: false };
                return self.text_of(&read, shot, Some((window, tree))).await;
            }
        }
        let shot = self.capture_display(&read, max_age, TEXT_IMAGE_HEIGHT).await?;
        self.text_of(&read, shot, None).await
    }

    fn recent_text(&self, window: &WindowInfo, max_age: Duration, now: Timestamp) -> Option<String> {
        let state = self.state();
        let last = state.last_text.as_ref()?;
        let (window_id, title) = last.window.as_ref()?;
        let is_same = *window_id == window.window_id && *title == window.title;
        (is_same && is_within(now, last.confirmed_at, max_age)).then(|| last.text.clone())
    }

    async fn text_of(
        &self,
        read: &ReadContext,
        shot: Shot,
        window: Option<(WindowInfo, Option<AxSnapshot>)>,
    ) -> Result<String, LiveContextError> {
        enum Found {
            /// 画面没变。
            Same(LastText),
            Text(String),
            /// 要识别的画面，与控件树里的凭据。
            Unread(Result<Bytes, EncodeError>, ExactSecrets),
        }
        let Shot { image, scope, captured_at, .. } = shot;
        let last = self.state().last_text.clone();
        let last = last.filter(|last| last.scope == scope && is_within(captured_at, last.read_at, SAME_SCREEN_REUSE));
        let (window, tree) = match window {
            Some((window, tree)) => (Some((window.window_id, window.title)), tree.map(|tree| (tree, window.frame))),
            None => (None, None),
        };
        let (fingerprint, found) = compute(move || {
            let fingerprint = ScreenFingerprint::of(&PixelView::whole(image.clone()));
            let is_same = |last: &LastText| {
                last.fingerprint.layout_distance(&fingerprint) <= SAME_LAYOUT_DISTANCE
                    && last.fingerprint.is_same_screen(&fingerprint)
            };
            let tree = tree.as_ref();
            let complete =
                || tree.and_then(|(tree, frame)| elements::complete_text(tree, &image, frame, SCREEN_TEXT_LIMIT));
            let found = if let Some(last) = last.filter(is_same) {
                Found::Same(last)
            } else if let Some(text) = complete() {
                Found::Text(clipped(redact(&text), SCREEN_TEXT_LIMIT))
            } else {
                let exact = tree.map(|(tree, _)| tree.secrets()).unwrap_or_default();
                Found::Unread(encoded(&image, TEXT_IMAGE_HEIGHT), exact)
            };
            (fingerprint, found)
        })
        .await?;
        let fresh =
            |text| LastText { text, fingerprint, scope, read_at: captured_at, window: None, confirmed_at: captured_at };
        let (source, text) = match found {
            Found::Same(last) => ("the last read", last),
            Found::Text(text) => ("the control tree", fresh(text)),
            Found::Unread(jpeg, exact) => {
                let jpeg = jpeg.map_err(|_| LiveContextError::unavailable("encode failed"))?;
                let text = self.recognize(jpeg, &exact, SCREEN_TEXT_LIMIT).await;
                let text = text.ok_or_else(|| LiveContextError::unavailable("recognition failed"))?;
                ("recognition", fresh(text))
            }
        };
        self.ensure_current(read)?;
        let last = LastText { window, confirmed_at: captured_at, ..text };
        let text = last.text.clone();
        tracing::debug!(source, length = text.chars().count(), "read the screen text");
        self.remember(read, |state| state.last_text = Some(last));
        Ok(text)
    }

    /// 前台窗口的控件树。读不到（没有权限、应用没有回应）时为 `None`，改用文字识别。
    async fn read_elements(&self, window: &WindowInfo) -> Option<AxSnapshot> {
        let target = AxTarget {
            window_id: window.window_id,
            pid: window.pid,
            title: window.title.clone(),
            frame: window.frame,
            // 与单独截下来的画面同一个范围，包括被别的窗口盖住的部分：助手面板自己就常常盖着它。
            visible_region: vec![window.frame],
        };
        let reader = self.sources.accessibility.clone();
        self.target_reads.call(TREE_LIMIT, move || reader.read(&target, &AxReadLimits::default())).await?.ok()
    }

    // MARK: 最近几屏

    /// 最近几分钟看过的几屏，从旧到新。文字在这里才识别，识别过的不再识别。
    pub async fn recent_states(&self) -> Vec<RecentTextState> {
        let _reading = self.recent_reads.lock().await;
        let unread = {
            let mut state = self.state();
            state.recent.prune(self.sources.clock.now());
            state.recent.unread()
        };
        for (id, jpeg) in unread {
            if let Some(text) = self.recognize(jpeg, &ExactSecrets::default(), RECENT_TEXT_LIMIT).await {
                self.state().recent.set_text(id, text);
            }
        }
        self.state().recent.distinct()
    }

    /// 识别不了、脱敏没有做成时为 `None`，与画面上没有文字（空的结果）不同。
    async fn recognize(&self, jpeg: Bytes, exact: &ExactSecrets, limit: usize) -> Option<String> {
        let result =
            tokio::time::timeout(RECOGNITION_LIMIT, self.sources.recognizer.recognize(jpeg)).await.ok()?.ok()?;
        let is_certain = |confidence: Option<f32>| confidence.is_none_or(|value| value >= MINIMUM_CONFIDENCE);
        let lines: Vec<_> = result.lines.iter().filter(|line| is_certain(line.confidence)).collect();
        let text = lines.into_iter().map(|line| line.text.as_str()).collect::<Vec<_>>().join("\n");
        guarded(|| clipped(redact_recognized(&text, exact), limit))
    }
}

impl CaptureObserver for LiveContext {
    fn did_capture(&self, screen: CapturedScreen) -> BoxFuture<'_, ()> {
        self.keep(screen).boxed()
    }

    fn did_not_capture(&self) {
        self.state().latest = None;
    }
}

// MARK: 计算

/// 涂黑、缩放、比较、编码要几毫秒到几十毫秒，不占用执行异步任务的线程。
async fn compute<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static) -> Result<T, LiveContextError> {
    tokio::task::spawn_blocking(work).await.map_err(|_| LiveContextError::unavailable("interrupted"))
}

fn encoded(image: &PixelImage, max_height: u32) -> Result<Bytes, EncodeError> {
    PixelView::whole(downscaled(image, max_height)?).to_recognition_jpeg()
}

/// 先换掉凭据再截短：反过来的话，正好被截断的凭据认不出来。
fn clipped(Redaction { text, .. }: Redaction<'_>, limit: usize) -> String {
    match text.grapheme_indices(true).nth(limit) {
        Some((end, _)) => text[..end].to_owned(),
        None => text.into_owned(),
    }
}
