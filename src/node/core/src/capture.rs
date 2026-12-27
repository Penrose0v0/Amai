//! 刚采到、**未脱敏**的感知数据：感知侧交给封装（`seal`）的内容。
//!
//! 只存在于内存里，不得落盘、不得离开进程、不得写日志。这些类型因此都不实现 `Serialize`，
//! 带内容的类型的 `Debug` 只给出数量。

use std::fmt;

use bytes::Bytes;
use jiff::Timestamp;
use uuid::Uuid;

use crate::geometry::{Rect, UnitRect};
use crate::rules::ExactSecrets;

/// 一次感知的全部产物：同一时刻的若干个"面"共用一个批次标识。
#[derive(Clone, Debug, PartialEq)]
pub struct CaptureBatch {
    /// UUIDv7，按时间有序，也是上传的幂等键。
    pub id: Uuid,
    pub wall_time: Timestamp,
    /// 单调钟（纳秒），只在同一次开机内可比较。
    pub mono_time: u64,
    pub trigger: CaptureTrigger,
    /// 距上次任意输入的秒数。
    pub idle_seconds: Option<f64>,
    /// 距上次按键的秒数（没有键值，也没有次数）；平台读不到时为 `None`。
    /// 屏幕上出现一段文字而这段时间没有按键，说明它不是本人此刻在这台设备上键入的。
    pub key_idle_seconds: Option<f64>,
    /// 被隐私策略跳过的原因。此时 `surfaces` 为空：不含任何内容与应用信息。
    pub skip_reason: Option<String>,
    pub surfaces: Vec<CapturedSurface>,
    pub displays: Vec<CapturedDisplay>,
    /// 被隐私规则排除的窗口个数。只有个数，不留其他元数据。
    pub excluded_window_count: u32,
}

impl CaptureBatch {
    pub fn new(id: Uuid, wall_time: Timestamp, mono_time: u64, trigger: CaptureTrigger) -> Self {
        Self {
            id,
            wall_time,
            mono_time,
            trigger,
            idle_seconds: None,
            key_idle_seconds: None,
            skip_reason: None,
            surfaces: Vec::new(),
            displays: Vec::new(),
            excluded_window_count: 0,
        }
    }

    /// 时间有序的批次标识：前 48 位是 `wall_time` 的毫秒数。
    pub fn make_id(wall_time: Timestamp) -> Uuid {
        let millis = u64::try_from(wall_time.as_millisecond()).unwrap_or(0);
        uuid::Builder::from_unix_timestamp_millis(millis, &rand::random()).into_uuid()
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct CapturedDisplay {
    pub display_id: u32,
    pub bounds: Rect,
    /// 识别文字所用截图的像素尺寸。
    pub pixel_width: u32,
    pub pixel_height: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CaptureTrigger {
    pub kind: TriggerKind,
    pub detail: Option<String>,
}

impl From<TriggerKind> for CaptureTrigger {
    fn from(kind: TriggerKind) -> Self {
        Self { kind, detail: None }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum TriggerKind {
    Timer,
    AppSwitch,
    WindowFocus,
    Click,
    TypingPause,
    ScrollStop,
    Clipboard,
    VisualChange,
    Manual,
}

impl TriggerKind {
    pub const ALL: [Self; 9] = [
        Self::Timer,
        Self::AppSwitch,
        Self::WindowFocus,
        Self::Click,
        Self::TypingPause,
        Self::ScrollStop,
        Self::Clipboard,
        Self::VisualChange,
        Self::Manual,
    ];

    /// 契约里的名字。
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Timer => "timer",
            Self::AppSwitch => "appSwitch",
            Self::WindowFocus => "windowFocus",
            Self::Click => "click",
            Self::TypingPause => "typingPause",
            Self::ScrollStop => "scrollStop",
            Self::Clipboard => "clipboard",
            Self::VisualChange => "visualChange",
            Self::Manual => "manual",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SurfaceScope {
    /// 整块显示器：只带前台应用与画面在原始缓冲里的位置，文字按窗口提取。
    Display,
    Window,
    /// 没有内容，只记录此刻前台是哪个应用。
    App,
}

#[derive(Clone, PartialEq)]
pub struct CapturedSurface {
    pub id: Uuid,
    pub scope: SurfaceScope,
    pub display_id: Option<u32>,
    pub window_id: Option<u32>,
    pub app_name: Option<String>,
    /// 平台内的应用标识，见 [`crate::platform::RawWindow::app_id`]。
    pub app_id: Option<String>,
    pub window_title: Option<String>,
    pub is_focused: bool,
    /// 窗口级的面：坐标相对窗口的完整范围。
    pub text: TextExtraction,
    /// 这一面的画面在原始缓冲中的位置（`分段#帧号`）。
    pub raw_ref: Option<String>,
    pub window: Option<WindowSurface>,
    pub accessibility: AccessibilityExtraction,
    /// 这个窗口的控件树里出现过的凭据。这一次没有读到树时，画面上残缺的那一截仍然认得出来。
    pub known_secrets: ExactSecrets,
    /// 识别文字所用的画面。只有这一批**重新识别**过文字的窗口才带：图像与文字必须出自同一张图，永久脱敏才有依据。
    pub image: Option<CapturedImage>,
}

impl CapturedSurface {
    pub fn new(id: Uuid, scope: SurfaceScope) -> Self {
        Self {
            id,
            scope,
            display_id: None,
            window_id: None,
            app_name: None,
            app_id: None,
            window_title: None,
            is_focused: false,
            text: TextExtraction::Skipped("none".into()),
            raw_ref: None,
            window: None,
            accessibility: AccessibilityExtraction::Skipped("none".into()),
            known_secrets: ExactSecrets::default(),
            image: None,
        }
    }

    /// 图像上必须遮挡的密码框（全局坐标）。
    ///
    /// `None` 表示**不知道**：没有读到控件树、没读完，或有密码框没有报告位置。它与"确认没有"（空列表）不同，
    /// 为 `None` 时不能把图像当作检查过密码框的。
    pub fn secure_field_frames(&self) -> Option<&[Rect]> {
        let snapshot = self.accessibility.snapshot()?;
        (!snapshot.has_unlocated_secure_field && !snapshot.is_truncated()).then_some(&snapshot.secure_field_frames)
    }
}

impl fmt::Debug for CapturedSurface {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CapturedSurface")
            .field("id", &self.id)
            .field("scope", &self.scope)
            .field("text", &self.text)
            .field("accessibility", &self.accessibility)
            .finish_non_exhaustive()
    }
}

/// 窗口级的面的几何。坐标都是全局坐标。
#[derive(Clone, Debug, PartialEq)]
pub struct WindowSurface {
    pub pid: u32,
    pub frame: Rect,
    pub layer: i32,
    /// 同一批里的前后次序，0 最靠前。
    pub z_order: u32,
    /// 没有被上层窗口遮挡、也在屏幕之内的部分，互不重叠。
    pub visible_region: Vec<Rect>,
    /// 可见区域占窗口面积的比例，0–1。
    pub visible_fraction: f64,
    pub image_state: ImageState,
    /// 这一批里窗口图像覆盖的范围；窗口在截图上不可见时为 `None`。
    pub image_coverage: Option<Rect>,
}

/// 窗口的画面相对于得出文字的那张画面是否变化。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ImageState {
    Changed,
    Unchanged,
}

/// 从整屏截图按可见区域裁出的窗口画面（被排除的窗口与上层窗口盖住的部分已涂黑），就是送去识别文字的那份 JPEG。
#[derive(Clone, PartialEq)]
pub struct CapturedImage {
    pub jpeg: Bytes,
    /// 截图所在显示器的像素高度。封装据此把存储用的图像缩到固定的清晰度。
    pub display_pixel_height: u32,
}

impl fmt::Debug for CapturedImage {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "CapturedImage({} bytes)", self.jpeg.len())
    }
}

// MARK: 文字识别

#[derive(Clone, PartialEq)]
pub struct OcrLine {
    pub text: String,
    /// 0–1。识别引擎不给置信度时为 `None`（Windows）：不参与按置信度的过滤，也不填进契约。
    pub confidence: Option<f32>,
    pub bounds: Option<UnitRect>,
}

/// 从上到下、从左到右排列。
#[derive(Clone, Default, PartialEq)]
pub struct OcrResult {
    pub lines: Vec<OcrLine>,
}

impl OcrResult {
    pub fn text(&self) -> String {
        self.lines.iter().map(|line| line.text.as_str()).collect::<Vec<_>>().join("\n")
    }
}

impl fmt::Debug for OcrResult {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "OcrResult({} lines)", self.lines.len())
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum TextExtraction {
    Fresh(OcrResult),
    /// 画面未变，沿用上一次的结果。**带着值**：上一次是否写入成功不影响这一次的完整性。
    Reused(OcrResult),
    Skipped(String),
    Failed,
    /// 现在不能识别（省电、积压），留待从原始缓冲里那一帧补做。
    Deferred(DeferredRecognition),
}

impl TextExtraction {
    pub fn result(&self) -> Option<&OcrResult> {
        match self {
            Self::Fresh(result) | Self::Reused(result) => Some(result),
            Self::Skipped(_) | Self::Failed | Self::Deferred(_) => None,
        }
    }
}

/// 事后识别所需的信息：指向原始缓冲里**已经保存**的那一帧整屏画面，不含图像。
///
/// 那一帧的分辨率低于实时识别所用的，识别质量会低一些；超过原始缓冲保留期仍未补做的，文字就没有了。
#[derive(Clone, Debug, PartialEq)]
pub struct DeferredRecognition {
    /// `deferred`（现在不允许做重活）或 `backlog`（识别积压）。
    pub reason: String,
    /// `分段#帧号`。
    pub raw_ref: String,
    /// 窗口画面在整屏图像上的范围。
    pub region: UnitRect,
    /// `region` 里真正属于这个窗口的部分（相对 `region`）；其余部分识别前涂黑。为空表示整块都是。
    pub visible_parts: Vec<UnitRect>,
    /// `region` 对应的全局坐标范围，识别出的坐标经它换回窗口的完整范围。
    pub coverage: Rect,
    /// 同一个窗口、画面没变的更早的那个面（它也在等）：只识别一次，结果一并填上。
    pub same_as: Option<Uuid>,
}

impl DeferredRecognition {
    /// 由窗口的可见区域、画面覆盖范围与显示器的范围算出。覆盖范围不在这块显示器上时没有结果。
    pub fn locate(
        reason: &str,
        raw_ref: &str,
        coverage: Rect,
        visible_region: &[Rect],
        display: &Rect,
        same_as: Option<Uuid>,
    ) -> Option<Self> {
        if !display.intersects(&coverage) {
            return None;
        }
        let pieces: Vec<Rect> = visible_region.iter().filter_map(|part| part.intersection(&coverage)).collect();
        // 只有一块、且基本铺满时不需要涂黑，与实时裁剪一致。
        let covers = matches!(pieces.as_slice(), [only]
            if only.width >= coverage.width - 1.0 && only.height >= coverage.height - 1.0);
        let visible_parts = if covers {
            Vec::new()
        } else {
            pieces.iter().filter_map(|part| UnitRect::of(part, &coverage)).map(|part| part.clamped()).collect()
        };
        Some(Self {
            reason: reason.to_owned(),
            raw_ref: raw_ref.to_owned(),
            region: UnitRect::of(&coverage, display)?.clamped(),
            visible_parts,
            coverage,
            same_as,
        })
    }
}

// MARK: 辅助功能

/// 可编辑文字控件的类别，平台无关（契约 `role` 的取值）。
///
/// 其中的文字是可以由键盘改写的内容（没发出的草稿、编辑中的文档、终端），下游据此与"屏幕上显示的内容"区分。
/// 只按系统的标准角色判断，不针对任何应用。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EditableRole {
    TextField,
    TextArea,
    ComboBox,
    SearchField,
}

impl EditableRole {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::TextField => "text_field",
            Self::TextArea => "text_area",
            Self::ComboBox => "combo_box",
            Self::SearchField => "search_field",
        }
    }
}

#[derive(Clone, PartialEq)]
pub struct AxNode {
    /// 平台原始的角色名，稳定的英文标识（`AXStaticText`、`UIA.Edit`），不是本地化的控件名。
    pub platform_role: String,
    pub editable: Option<EditableRole>,
    pub title: Option<String>,
    /// 只保留文字类型的值。密码框永远为 `None`。
    pub value: Option<String>,
    pub description: Option<String>,
    /// 全局坐标。
    pub frame: Option<Rect>,
    /// 在树里的深度，窗口为 0。
    pub depth: u32,
    /// 元素报告的子元素个数（不是快照里保留下来的个数）。
    pub child_count: u32,
    /// 有键盘焦点：可编辑的焦点元素里的文字是"正在输入、尚未提交"的内容。
    pub is_focused: bool,
}

impl AxNode {
    /// 标题、值、描述里不重复的部分。
    pub fn texts(&self) -> Vec<&str> {
        let mut texts: Vec<&str> = Vec::new();
        for text in [&self.title, &self.value, &self.description].into_iter().flatten() {
            if !text.is_empty() && !texts.contains(&text.as_str()) {
                texts.push(text);
            }
        }
        texts
    }
}

/// 一个窗口的控件树快照：先序（文档顺序）排列，只有与窗口可见区域相交的节点。
#[derive(Clone, Default, PartialEq)]
pub struct AxSnapshot {
    pub nodes: Vec<AxNode>,
    /// 密码框的位置（全局坐标）。快照里没有它们的任何文字；下游据此在图像上强制遮挡。
    pub secure_field_frames: Vec<Rect>,
    /// 有密码框没有报告位置：无法遮挡它，这个窗口的图像不能保存。
    pub has_unlocated_secure_field: bool,
    /// 没有读完整棵树的原因。
    pub truncations: Vec<AxTruncation>,
    /// 实际访问的元素个数（含被过滤掉的）。
    pub visited_count: u32,
    pub elapsed_ms: u32,
}

impl AxSnapshot {
    pub fn is_truncated(&self) -> bool {
        !self.truncations.is_empty()
    }

    pub fn text(&self) -> String {
        self.nodes.iter().flat_map(AxNode::texts).collect::<Vec<_>>().join("\n")
    }

    /// 文字里的凭据，元素的次序与 [`Self::nodes`] 相同。
    pub fn secrets(&self) -> ExactSecrets {
        ExactSecrets::of(&self.nodes.iter().map(|node| node.texts().join("\n")).collect::<Vec<_>>())
    }
}

impl fmt::Debug for AxSnapshot {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "AxSnapshot({} nodes, {:?})", self.nodes.len(), self.truncations)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AxTruncation {
    NodeLimit,
    TimeLimit,
    DepthLimit,
    /// 单个节点的文字超过上限，被截短。
    TextLimit,
    /// 读到一半目标应用不再回应。
    Unresponsive,
    /// 有的元素还在，却读不出来。
    Unreadable,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AxUnavailable {
    NotTrusted,
    WindowNotFound,
    Unresponsive,
    TimedOut,
}

impl AxUnavailable {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::NotTrusted => "notTrusted",
            Self::WindowNotFound => "windowNotFound",
            Self::Unresponsive => "unresponsive",
            Self::TimedOut => "timedOut",
        }
    }
}

pub type AxCapture = Result<AxSnapshot, AxUnavailable>;

#[derive(Clone, Debug, PartialEq)]
pub enum AccessibilityExtraction {
    Fresh(AxSnapshot),
    /// 沿用上一次的结果，**带着值**。
    Reused(AxSnapshot),
    /// 没有读：`budget`（预算）、`unpaired`（截图与读取之间焦点变了）、`none`（这类面不读）。
    Skipped(String),
    Unavailable(AxUnavailable),
}

impl AccessibilityExtraction {
    pub fn snapshot(&self) -> Option<&AxSnapshot> {
        match self {
            Self::Fresh(snapshot) | Self::Reused(snapshot) => Some(snapshot),
            Self::Skipped(_) | Self::Unavailable(_) => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn batch_ids_are_uuid_v7_and_sort_by_time() {
        let early = CaptureBatch::make_id("2026-12-26T00:00:00Z".parse().unwrap());
        let late = CaptureBatch::make_id("2026-12-26T00:00:00.002Z".parse().unwrap());
        assert_eq!(early.get_version_num(), 7);
        assert!(early < late);
    }

    #[test]
    fn unknown_password_fields_are_not_the_same_as_none() {
        let mut surface = CapturedSurface::new(Uuid::nil(), SurfaceScope::Window);
        assert_eq!(surface.secure_field_frames(), None);
        surface.accessibility = AccessibilityExtraction::Fresh(AxSnapshot::default());
        assert_eq!(surface.secure_field_frames(), Some(&[][..]));
        surface.accessibility =
            AccessibilityExtraction::Fresh(AxSnapshot { has_unlocated_secure_field: true, ..Default::default() });
        assert_eq!(surface.secure_field_frames(), None);
        surface.accessibility = AccessibilityExtraction::Reused(AxSnapshot {
            truncations: vec![AxTruncation::TimeLimit],
            ..Default::default()
        });
        assert_eq!(surface.secure_field_frames(), None);
    }

    #[test]
    fn deferred_region_lists_visible_parts_only_when_partly_covered() {
        let display = Rect::new(0.0, 0.0, 1000.0, 500.0);
        let window = Rect::new(100.0, 100.0, 400.0, 200.0);
        let whole = DeferredRecognition::locate("deferred", "a#0", window, &[window], &display, None).unwrap();
        assert!(whole.visible_parts.is_empty());
        assert_eq!(whole.region, UnitRect::new(0.1, 0.2, 0.4, 0.4));
        let half = Rect::new(100.0, 100.0, 200.0, 200.0);
        let partly = DeferredRecognition::locate("deferred", "a#0", window, &[half], &display, None).unwrap();
        assert_eq!(partly.visible_parts, vec![UnitRect::new(0.0, 0.0, 0.5, 1.0)]);
        let elsewhere = Rect::new(2000.0, 0.0, 10.0, 10.0);
        assert!(DeferredRecognition::locate("deferred", "a#0", elsewhere, &[], &display, None).is_none());
    }

    #[test]
    fn debug_output_never_contains_content() {
        let mut surface = CapturedSurface::new(Uuid::nil(), SurfaceScope::Window);
        surface.window_title = Some("机密标题".into());
        surface.text = TextExtraction::Fresh(OcrResult {
            lines: vec![OcrLine { text: "机密文字".into(), confidence: None, bounds: None }],
        });
        let printed = format!("{surface:?}");
        assert!(!printed.contains("机密"), "{printed}");
    }
}
