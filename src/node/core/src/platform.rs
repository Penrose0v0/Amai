//! 平台适配接口：核心需要系统做的全部事情。每个平台在 `amai-node-platform` 里实现并注入，测试用假实现。
//!
//! 约定：
//!
//! - 适配层**只取数据，不做决定**。排除、脱敏、是否保存、是否上传一律由核心判断；适配层不得自行放行或丢弃。
//! - **读不到就报错**，不返回看上去正常的空结果：空的窗口清单会被当成"没有需要排除的窗口"。
//! - 同步方法可以阻塞，由核心放到专用线程上调用；可能很慢的（控件树、文字识别）由核心加总时限，迟到的结果丢弃。
//! - 回调可能来自任意线程，必须很快返回。
//! - 错误与日志里不带窗口标题、文字或路径中的用户内容。

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use bytes::Bytes;
use futures::future::BoxFuture;

use crate::capture::{AxCapture, AxUnavailable, OcrResult};
use crate::control::keys::{KeyStroke, TypingStep};
use crate::geometry::{DisplayGeometry, Point, Rect};
use crate::image::PixelImage;
use crate::sealed::ImageFormat;

/// 一个平台的全部适配器。
#[derive(Clone)]
pub struct Platform {
    /// 契约里的平台名：`macos`、`windows`。
    pub name: &'static str,
    pub screen: Arc<dyn ScreenSource>,
    pub windows: Arc<dyn WindowListSource>,
    pub accessibility: Arc<dyn AccessibilityReader>,
    pub recognizer: Arc<dyn TextRecognizer>,
    pub images: Arc<dyn ImageEncoder>,
    pub frames: Arc<dyn FrameCodec>,
    pub counters: Arc<dyn EventCounterSource>,
    pub idle: Arc<dyn IdleTimeSource>,
    pub secure_input: Arc<dyn SecureInputDetector>,
    pub frontmost: Arc<dyn FrontmostAppSource>,
    pub system: Arc<dyn SystemEventSource>,
    pub power: Arc<dyn PowerSource>,
    pub permissions: Arc<dyn PermissionSource>,
    pub selection: Arc<dyn SelectionSource>,
    pub secrets: Arc<dyn SecretStore>,
    pub apps: Arc<dyn AppCatalog>,
    pub control: ControlSources,
    /// 没有 Unix socket，同机的 Hub 在命名管道上。
    #[cfg(windows)]
    pub pipes: Arc<dyn PipeConnector>,
}

/// 订阅的凭据：释放时取消订阅。
#[must_use = "dropping the subscription cancels it"]
pub struct Subscription(Option<Box<dyn FnOnce() + Send + Sync>>);

impl Subscription {
    pub fn new(cancel: impl FnOnce() + Send + Sync + 'static) -> Self {
        Self(Some(Box::new(cancel)))
    }
}

impl Drop for Subscription {
    fn drop(&mut self) {
        if let Some(cancel) = self.0.take() {
            cancel();
        }
    }
}

// MARK: 窗口清单

/// 系统窗口列表里的一项，尚未过滤。
#[derive(Clone, PartialEq)]
pub struct RawWindow {
    pub window_id: u32,
    pub pid: u32,
    /// 所属进程是否解析成了应用。解析不出来时无法确认它不是被排除的应用，窗口按排除处理。
    pub is_owner_known: bool,
    /// 平台内的应用标识。macOS 是 bundle id；Windows 是可执行文件名（`chrome.exe`），打包应用是 AUMID。
    /// 比较时不区分大小写。
    pub app_id: Option<String>,
    pub app_name: Option<String>,
    /// `None` 表示读不到，与空标题不同。
    pub title: Option<String>,
    pub frame: Rect,
    /// 0 是普通窗口；浮动面板、任务栏、菜单在更高的层。
    pub layer: i32,
    /// 整体不透明度，0–1。
    pub alpha: f64,
}

impl std::fmt::Debug for RawWindow {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "RawWindow({}, pid {}, layer {}, {:?})", self.window_id, self.pid, self.layer, self.frame)
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct WindowListSnapshot {
    /// 屏幕上的窗口，**从前到后**。
    pub windows: Vec<RawWindow>,
    pub displays: Vec<DisplayGeometry>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum WindowListError {
    /// 系统没有给出窗口列表，或列表明显不完整。
    #[error("window list unavailable")]
    Unavailable,
    #[error("no display")]
    NoDisplay,
}

pub trait WindowListSource: Send + Sync {
    /// 读不到、或有条目缺少判断排除所需的字段时必须报错。
    fn snapshot(&self) -> Result<WindowListSnapshot, WindowListError>;
}

// MARK: 截图

/// 一个允许采集的窗口在屏幕上露出来的部分。
#[derive(Clone, Debug, PartialEq)]
pub struct VisibleWindow {
    pub window_id: u32,
    pub frame: Rect,
    pub visible_region: Vec<Rect>,
}

/// 一个不能进入画面的窗口。
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ExcludedWindow {
    pub window_id: u32,
    pub frame: Rect,
}

/// 截图之前的窗口清单里与排除有关的部分。
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ExclusionPlan {
    /// 屏幕上被排除的窗口，**包括完全被别的窗口盖住的**：系统只给得出窗口整体的不透明度，背景透明的窗口（半透明的终端、
    /// 毛玻璃）看起来和不透明的一样，盖在下面的内容会透过它进入画面，核心也不知道要涂哪里。
    pub excluded_windows: Vec<ExcludedWindow>,
    /// 允许采集的窗口，从前到后。
    pub allowed: Vec<VisibleWindow>,
}

#[derive(Clone, Debug, Default)]
pub struct ScreenCaptureRequest {
    /// 由系统在合成时从画面里去掉的应用（macOS 支持）。
    pub excluded_app_ids: BTreeSet<String>,
    /// 其中的窗口也不能进入画面。系统能按窗口去掉的（macOS）交给系统；不能的（Windows），那块屏幕只由允许的窗口
    /// 逐个截取拼成。无论平台怎样做，核心都会在截图前后各取一次清单，把露出来的部分再涂黑一遍。
    pub exclusions: ExclusionPlan,
    /// 像素高度超过它时等比缩小（宽高取偶数）。
    pub target_height: u32,
    pub frontmost_pid: Option<u32>,
}

#[derive(Clone, Debug)]
pub struct CapturedFrame {
    pub display_id: u32,
    pub image: PixelImage,
}

#[derive(Clone, Debug, Default)]
pub struct ScreenCapture {
    /// 按显示器编号排序。
    pub frames: Vec<CapturedFrame>,
    /// 前台应用主窗口所在的显示器，取不到时为鼠标所在的显示器。只说明用户在哪块屏幕上操作。
    pub focus_display_id: Option<u32>,
}

#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
pub enum ScreenCaptureError {
    #[error("screen recording permission denied")]
    PermissionDenied,
    #[error("no display")]
    NoDisplay,
    /// 简短的错误代码，不含内容。
    #[error("capture failed: {0}")]
    Failed(String),
}

pub trait ScreenSource: Send + Sync {
    /// `excluded_app_ids` 里的应用是否由系统在合成时去掉（macOS）：它们所有层上的窗口都不会出现在画面里。
    /// 为 `false` 时，核心把这些应用的浮动窗口（不在普通层上的）也算进 `exclusions` 并涂黑。
    fn removes_excluded_apps(&self) -> bool {
        false
    }

    /// 截取当前连接的所有显示器。部分失败时返回其余的画面；全部失败才报错。
    fn capture_displays(
        &self,
        request: ScreenCaptureRequest,
    ) -> BoxFuture<'_, Result<ScreenCapture, ScreenCaptureError>>;

    /// 单独截取一个窗口（不含遮住它的窗口）。屏幕上找不到它时返回 `None`。只按编号截图，截哪个由核心决定。
    fn capture_window(
        &self,
        window_id: u32,
        max_height: u32,
    ) -> BoxFuture<'_, Result<Option<PixelImage>, ScreenCaptureError>>;
}

// MARK: 文字识别

#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
#[error("text recognition failed: {0}")]
pub struct RecognizeError(pub String);

pub trait TextRecognizer: Send + Sync {
    /// 识别一张 JPEG 里的文字，行按从上到下、从左到右排列。
    fn recognize(&self, jpeg: Bytes) -> BoxFuture<'_, Result<OcrResult, RecognizeError>>;
}

// MARK: 辅助功能

/// 一次控件树读取的上限。缺省值按 E3 的测量定。
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct AxReadLimits {
    /// 整次读取的时限。到时就停，已读到的部分照常返回并标记。
    pub time_limit: Duration,
    /// 快照里最多保留的节点数。
    pub max_nodes: u32,
    /// 最多访问的元素数（含被可见区域过滤掉的）：屏幕外有几万行的列表时，过滤本身也要逐个询问位置。
    pub max_visited: u32,
    pub max_depth: u32,
    /// 单段文字的上限（字素簇），超出截短。
    pub max_text_length: u32,
    /// 整个快照的文字总量上限（字素簇），到达后停止读取。
    pub max_total_text_length: u32,
}

impl Default for AxReadLimits {
    fn default() -> Self {
        Self {
            time_limit: Duration::from_millis(250),
            max_nodes: 5000,
            max_visited: 15_000,
            max_depth: 64,
            max_text_length: 10_000,
            max_total_text_length: 300_000,
        }
    }
}

/// 要读的窗口：编号、进程与可见区域。
#[derive(Clone, Debug, PartialEq)]
pub struct AxTarget {
    pub window_id: u32,
    pub pid: u32,
    pub title: Option<String>,
    pub frame: Rect,
    pub visible_region: Vec<Rect>,
}

/// 读一个窗口的控件树。阻塞调用，核心在专用线程上执行并另加总时限。
///
/// 必须是**只读**的：不设置属性、不执行动作，也不得为了读到更多而打开目标应用的辅助功能模式。
/// 遍历、裁剪与密码框的保护在 [`crate::ax::read_tree`] 里，平台实现 [`crate::ax::AxTreeSource`] 后调用它。
pub trait AccessibilityReader: Send + Sync {
    fn read(&self, target: &AxTarget, limits: &AxReadLimits) -> AxCapture;

    /// 窗口自己在辅助功能里的名字：有的浏览器只在这里注明这是无痕窗口。读一个窗口的控件树会打开什么的平台，要用更轻的办法。
    fn window_name(&self, target: &AxTarget, time_limit: Duration) -> Result<Option<String>, AxUnavailable> {
        let limits = AxReadLimits { time_limit, max_nodes: 1, max_visited: 1, max_depth: 0, ..AxReadLimits::default() };
        Ok(self.read(target, &limits)?.nodes.into_iter().next().and_then(|window| window.title))
    }
}

// MARK: 图像编码

#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
#[error("image encoding failed: {0}")]
pub struct EncodeError(pub String);

/// 保存用的图像编码。每个平台选自己最合适的格式（macOS HEIC，其他平台 JPEG）。
pub trait ImageEncoder: Send + Sync {
    fn format(&self) -> ImageFormat;
    /// `image` 已经永久脱敏。编码后的文件不得带任何元数据（时间、设备、色彩之外的标记）。
    fn encode(&self, image: &PixelImage) -> Result<Bytes, EncodeError>;
}

// MARK: 原始缓冲的画面分段

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct SegmentSettings {
    /// 0–1。
    pub quality: f64,
    /// 关键帧间隔，也是分片间隔：崩溃时最多丢失这么多帧。
    pub key_frame_interval: u32,
    /// 编码器不支持质量模式时的码率。
    pub fallback_bit_rate: u32,
}

#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
#[error("frame segment: {0}")]
pub struct FrameCodecError(pub String);

/// 原始缓冲里画面分段的读写。设备私有的格式，不进契约；轮换、命名、清理由核心负责。
pub trait FrameCodec: Send + Sync {
    /// 分段文件的扩展名（不含点）。
    fn extension(&self) -> &'static str;
    fn create(
        &self,
        path: &Path,
        width: u32,
        height: u32,
        settings: &SegmentSettings,
    ) -> Result<Box<dyn SegmentWriter>, FrameCodecError>;
    /// 取回第 `index` 帧。
    fn read(&self, path: &Path, index: u32) -> Result<PixelImage, FrameCodecError>;
    /// 异常退出留下的、没有正常收尾的分段还能不能读；能读时原地修好，返回帧数。
    fn recover(&self, path: &Path) -> Result<u32, FrameCodecError>;
}

pub trait SegmentWriter: Send {
    fn append(&mut self, image: &PixelImage) -> Result<(), FrameCodecError>;
    fn finish(self: Box<Self>) -> Result<(), FrameCodecError>;
}

// MARK: 输入

/// 输入事件的累计次数与鼠标位置。没有键值、修饰键或任何内容。
///
/// 计数从哪里开始没有意义，只比较相邻两次读数。
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct EventCounterSample {
    pub key_down: u32,
    pub left_mouse_down: u32,
    pub right_mouse_down: u32,
    pub other_mouse_down: u32,
    pub scroll_wheel: u32,
    pub mouse_location: Option<Point>,
}

/// 平台能拿到键值时（Raw Input），适配器必须在取到的同一处丢掉它，只加计数。
pub trait EventCounterSource: Send + Sync {
    fn sample(&self) -> EventCounterSample;
    /// 计数更新的最长延迟（秒）。"静默了多久"的阈值必须大于它。
    fn update_interval(&self) -> f64;
}

pub trait IdleTimeSource: Send + Sync {
    fn seconds_since_last_input(&self) -> f64;
    fn seconds_since_last_key_down(&self) -> Option<f64> {
        None
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SecureInput {
    Inactive,
    /// 用户正在密码框里输入。
    Active,
    /// 判断不了（读不到焦点控件）。按 `Active` 处理：宁可不采集。
    Unknown,
}

pub trait SecureInputDetector: Send + Sync {
    fn secure_input(&self) -> SecureInput;
}

// MARK: 应用与系统状态

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FrontmostApp {
    pub name: Option<String>,
    pub app_id: Option<String>,
    pub pid: u32,
}

pub trait FrontmostAppSource: Send + Sync {
    fn frontmost_app(&self) -> Option<FrontmostApp>;
    /// 前台应用（或前台窗口）换了。
    fn on_activation(&self, handler: Arc<dyn Fn(FrontmostApp) + Send + Sync>) -> Subscription;
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SystemEvent {
    WillSleep,
    DidWake,
    ScreenLocked,
    ScreenUnlocked,
    ScreensaverStarted,
    ScreensaverStopped,
    /// 网络换了或恢复了：连接马上重试，不等退避。
    NetworkChanged,
}

pub trait SystemEventSource: Send + Sync {
    /// 订阅时已经处在锁屏状态的，立即补发一次 `ScreenLocked`。
    fn subscribe(&self, handler: Arc<dyn Fn(SystemEvent) + Send + Sync>) -> Subscription;
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum ThermalLevel {
    Nominal,
    Fair,
    Serious,
    Critical,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PowerSnapshot {
    pub on_ac_power: bool,
    /// 没有电池的机器为 `None`。
    pub battery_percent: Option<u8>,
    pub low_power_mode: bool,
    /// 平台没有公开的热状态时恒为 `Nominal`。
    pub thermal: ThermalLevel,
}

pub trait PowerSource: Send + Sync {
    fn snapshot(&self) -> PowerSnapshot;
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Permission {
    ScreenRecording,
    Accessibility,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PermissionStatus {
    Granted,
    Denied,
    /// 这个平台没有这项权限。
    NotRequired,
}

impl PermissionStatus {
    pub fn allows(self) -> bool {
        self != Self::Denied
    }
}

pub trait PermissionSource: Send + Sync {
    /// 只查询，不弹窗。
    fn status(&self, permission: Permission) -> PermissionStatus;
    /// 由系统弹出授权提示。返回现在是否已经授权。
    fn request(&self, permission: Permission) -> bool;
    fn open_settings(&self, permission: Permission);
}

// MARK: 选区

/// 用户发起助手时读到的焦点。
#[derive(Clone, Default, PartialEq)]
pub struct FocusReading {
    pub window_title: Option<String>,
    pub selected_text: Option<String>,
    /// 经"复制"读到的：控件树看不到这个选区，之后的只读刷新也读不到。
    pub selection_is_copied: bool,
}

impl std::fmt::Debug for FocusReading {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "FocusReading(title: {}, selection: {})", self.window_title.is_some(), self.selected_text.is_some())
    }
}

/// 读前台应用的窗口标题与选中的文字。阻塞调用，只在用户主动发起时使用。
pub trait SelectionSource: Send + Sync {
    /// 每次有应用来到前台时调用，让它开始提供网页内容的控件树：浏览器与 Electron 应用平时不提供，打开之后要过一会儿
    /// 才读得到，等用户发起时就晚了。**会改变目标应用的状态**，对核心不允许读取的应用不要调用。同样是阻塞调用。
    fn prepare(&self, _app: &FrontmostApp) {}

    /// 密码框里的选区不返回。
    ///
    /// `may_copy`：控件树给不出选区时，允许用目标应用自己的"复制"读取并还原剪贴板；只在能确认有选区时才做。
    fn read(&self, app: &FrontmostApp, may_copy: bool) -> FocusReading;
}

// MARK: 凭据与应用信息

#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
#[error("credential store: {0}")]
pub struct SecretStoreError(pub String);

/// 系统的凭据存储（钥匙串、Credential Manager）。只供这台设备上的当前用户读取，不同步到别的设备。
pub trait SecretStore: Send + Sync {
    fn get(&self, service: &str, account: &str) -> Result<Option<Vec<u8>>, SecretStoreError>;
    fn set(&self, service: &str, account: &str, value: &[u8]) -> Result<(), SecretStoreError>;
    fn delete(&self, service: &str, account: &str) -> Result<(), SecretStoreError>;
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AppInfo {
    pub name: String,
    /// PNG。
    pub icon: Option<Bytes>,
}

pub trait AppCatalog: Send + Sync {
    /// 这台设备上装着这个应用时，它的显示名与图标。`icon_size` 是边长（像素），为 0 时只查名字。
    fn info(&self, app_id: &str, icon_size: u32) -> Option<AppInfo>;
}

// MARK: 设备操控

/// 操作这台设备要系统做的事（ADR-0031）。该不该做由核心判断（`control`），这里只管做；都可以阻塞。
#[derive(Clone)]
pub struct ControlSources {
    pub session: Arc<dyn SessionLock>,
    pub input: Arc<dyn InputPoster>,
    pub workspace: Arc<dyn Workspace>,
    pub commands: Arc<dyn CommandHost>,
}

pub trait SessionLock: Send + Sync {
    /// 屏幕锁着、这个登录会话不在屏幕上，或系统正在一个只有用户能回答的桌面上（Windows 的 UAC）。判断不了时算锁着。
    fn is_locked(&self) -> bool;
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MouseButton {
    Left,
    Right,
}

/// 输入没有做成。除了 `Interrupted`，都是什么也没有输入。
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum InputError {
    #[error("no such key")]
    NoSuchKey,
    /// 目标的权限比 Amai 高（Windows）：系统会不出声地丢掉发给它的输入。
    #[error("the target is more privileged")]
    MorePrivileged,
    /// 会收到点击的是 Amai 自己的窗口，或者查不出是谁的。批准的按钮在自己的窗口里。
    #[error("the target may be one of our own windows")]
    OwnWindow,
    /// 键盘在别处：系统的菜单、搜索框等不算前台应用，却收得到按键。
    #[error("the keyboard is elsewhere")]
    Elsewhere,
    /// 用户正按着修饰键，混在一起会变成别的快捷键。
    #[error("the user is holding a modifier key")]
    ModifierHeld,
    /// 打字打到一半停下了。
    #[error("interrupted")]
    Interrupted,
    #[error("the input could not be sent")]
    Failed,
}

/// 合成鼠标与键盘的输入。坐标是全局坐标（与 [`RawWindow::frame`] 相同）。
///
/// 每个方法要么没有开始，要么做完一整套动作才返回：按下的键与鼠标一定已经松开，换过的输入法已经换回来。
pub trait InputPoster: Send + Sync {
    /// 按下之前再确认一次收到它的不是本进程的窗口（[`InputError::OwnWindow`]），滚动也一样：核心已经让自己的窗口让开，
    /// 但系统替我们开的对话框与菜单不一定在内。
    fn click(&self, at: Point, button: MouseButton, count: u32) -> Result<(), InputError>;
    /// 单位是行，正数向右、向下。
    fn scroll(&self, at: Point, right: i32, down: i32) -> Result<(), InputError>;
    /// 向前台进程 `into` 输入文字。每一步之前问一次 `may_continue`，不能继续时停下，返回 `Interrupted`。
    fn type_text(&self, into: u32, steps: &[TypingStep], may_continue: &dyn Fn() -> bool) -> Result<(), InputError>;
    fn press(&self, into: u32, stroke: &KeyStroke) -> Result<(), InputError>;
}

/// 一个可以打开的应用。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InstalledApp {
    /// 界面语言下的名字。
    pub name: String,
    /// 另一个也认得的名字：文件名（不带扩展名）。
    pub file_name: Option<String>,
    pub app_id: Option<String>,
    /// 适配层据此打开它，核心只用来判断是不是同一个。
    pub location: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum OpenTarget {
    File(PathBuf),
    /// http 或 https 的地址。
    Web(String),
}

/// 系统认为它是什么。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FileKind {
    /// 打开它会执行什么，或会转到别处。
    Runnable,
    Document,
    /// 系统不认得这种文件。
    Unknown,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FileFacts {
    /// 沿着链接找到的真正的位置。
    pub path: PathBuf,
    pub is_folder: bool,
    /// 有执行权限。没有这种权限的系统总是 `false`。
    pub is_executable: bool,
    pub kind: FileKind,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
#[error("could not be opened")]
pub struct OpenError;

pub trait Workspace: Send + Sync {
    /// 可以按名字打开的应用：装在系统认可的位置的，加上正在运行的。
    fn applications(&self) -> Vec<InstalledApp>;
    /// 系统会用哪个应用打开它。
    fn default_application(&self, target: &OpenTarget) -> Option<InstalledApp>;
    /// 打开应用，或用它打开 `target`。不向用户弹出询问。
    fn open(&self, target: Option<&OpenTarget>, app: &InstalledApp) -> Result<(), OpenError>;
    /// 那里没有东西时是 `NotFound`。
    fn inspect(&self, path: &Path) -> std::io::Result<FileFacts>;
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OutputStream {
    Stdout,
    Stderr,
}

/// 运行命令的 shell。
pub trait CommandHost: Send + Sync {
    /// 契约里的名称：`zsh`、`powershell`。
    fn shell(&self) -> &'static str;
    /// 启动一条命令：没有终端，标准输入是空的，不带 Amai 进程自己的环境变量。它与它启动的进程可以一起结束。
    fn start(&self, command: &str, directory: &Path) -> std::io::Result<Box<dyn RunningCommand>>;
}

/// 正在运行的一条命令，由一个线程独占。
pub trait RunningCommand: Send {
    /// 等到有输出、有一端关闭或过了 `wait`，把现有的输出交给 `sink`。两个流都结束之后是 `false`。
    fn read(&mut self, wait: Duration, sink: &mut dyn FnMut(OutputStream, &[u8])) -> bool;
    /// 命令自己退出了没有。它留在后台的进程不算。
    fn has_exited(&mut self) -> bool;
    /// 结束命令与它启动的全部进程。`force` 为 `false` 时先请它们自己退出；系统没有这一步的，立即结束。
    fn stop(&mut self, force: bool);
    /// 等命令自己的进程结束。被外力结束的没有退出码。
    fn finish(&mut self) -> Option<i32>;
}

// MARK: 同机的 Hub

/// 连接 Windows 的命名管道。
#[cfg(windows)]
pub trait PipeConnector: Send + Sync {
    /// 管道的实例都被占用时等到有空的为止。
    ///
    /// 只交出当前用户自己建的管道，否则是 `PermissionDenied`：名字可能被别的用户抢先占用，而随后要把引导令牌交给它。
    fn connect<'a>(
        &'a self,
        name: &'a str,
    ) -> BoxFuture<'a, std::io::Result<tokio::net::windows::named_pipe::NamedPipeClient>>;
}
