//! 已封装的感知数据（ADR-0020）：标题、识别文字、控件文字都已脱敏，每块带 L4 的规则判定，图像已永久遮挡并编码。
//! 可以落盘、可以离开进程。只有 `seal` 产生它。
//!
//! 与契约的 `SealedBatch` 一一对应，例外是 [`SealedSurface::local`] 与 [`SealedText::withheld`]：
//! 它们只在采集设备上有意义，编码时丢掉。契约里空字符串等于"没有"。

use bytes::Bytes;
use jiff::Timestamp;
use uuid::Uuid;

use crate::capture::{CaptureTrigger, CapturedDisplay, DeferredRecognition, EditableRole, ImageState, SurfaceScope};
use crate::geometry::{Rect, UnitRect};

#[derive(Clone, Debug, PartialEq)]
pub struct SealedBatch {
    /// UUIDv7，幂等键。
    pub id: Uuid,
    pub wall_time: Timestamp,
    pub mono_time: u64,
    /// 采集时的 IANA 时区名；不知道时为空（Hub 按格式校验，不能填 Windows 的时区名）。
    pub time_zone: String,
    pub utc_offset_seconds: i32,
    pub boot_id: String,
    pub trigger: CaptureTrigger,
    pub idle_seconds: Option<f64>,
    pub key_idle_seconds: Option<f64>,
    pub skip_reason: Option<String>,
    pub surfaces: Vec<SealedSurface>,
    pub displays: Vec<CapturedDisplay>,
    pub excluded_window_count: u32,
    pub redaction_version: u32,
    /// `None` 表示**没有做 L4 判定**：Hub 把这一批的全部内容按 L4 保存。
    pub l4_rules_version: Option<String>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct SealedSurface {
    /// 成为感知数据的标识。
    pub id: Uuid,
    pub scope: SurfaceScope,
    pub display_id: Option<u32>,
    pub window_id: Option<u32>,
    pub app_name: Option<String>,
    pub app_id: Option<String>,
    /// 脱敏失败时为 `None`：标题不保存。
    pub window_title: Option<String>,
    pub title_l4: bool,
    pub is_focused: bool,
    pub text: SealedText,
    pub accessibility: SealedAccessibility,
    pub window: Option<SealedWindowGeometry>,
    /// `None`：这个面没有交出图像（不是窗口级的面，或这一批没有重新识别）。
    pub image: Option<SealedImage>,
    /// 图像是否确认检查过密码框；`false` 表示不知道。
    pub secure_fields_checked: bool,
    pub local: LocalOnly,
}

/// 只在采集设备上有意义的位置信息，不进入契约。
#[derive(Clone, Debug, Default, PartialEq)]
pub struct LocalOnly {
    pub raw_ref: Option<String>,
    pub deferral: Option<DeferredRecognition>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct SealedWindowGeometry {
    pub frame: Rect,
    pub layer: i32,
    pub z_order: u32,
    pub visible_fraction: f64,
    pub image_state: ImageState,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SealedTextState {
    Fresh,
    Reused,
    /// 识别了，没有文字。
    Empty,
    Skipped,
    /// 识别失败或脱敏失败；事后识别放弃时 `reason` 给出原因。
    Failed,
    /// 留待事后识别，随后由 [`RecognitionCompletion`] 补上。
    Deferred,
}

#[derive(Clone, Debug, PartialEq)]
pub struct SealedText {
    pub state: SealedTextState,
    /// `Skipped`、`Deferred`、`Failed` 的原因；没有时为空。
    pub reason: String,
    pub blocks: Vec<SealedTextBlock>,
    /// 脱敏替换的次数。
    pub redaction_count: u32,
    /// 内容因超长被截断。
    pub truncated: bool,
    /// 本机统计用，不进入契约：因脱敏失败没有保存。
    pub withheld: bool,
}

impl SealedText {
    pub fn new(state: SealedTextState, reason: &str) -> Self {
        Self {
            state,
            reason: reason.to_owned(),
            blocks: Vec::new(),
            redaction_count: 0,
            truncated: false,
            withheld: false,
        }
    }

    /// 每个块都有坐标。为 `false` 时无法生成按权限遮挡的图像。
    pub fn is_layout_complete(&self) -> bool {
        self.blocks.iter().all(|block| block.bounds.is_some())
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct SealedTextBlock {
    pub text: String,
    /// 相对所在面的完整范围。
    pub bounds: Option<UnitRect>,
    /// 百分数。
    pub confidence: Option<u8>,
    /// L4 的块照常包含在内，由 Hub 执行访问控制。
    pub l4: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SealedAccessibilityState {
    Fresh,
    Reused,
    Empty,
    Skipped,
    Unavailable,
    /// 脱敏失败：这份内容不保存。
    Failed,
}

#[derive(Clone, Debug, PartialEq)]
pub struct SealedAccessibility {
    pub state: SealedAccessibilityState,
    pub reason: String,
    pub blocks: Vec<SealedAccessibilityBlock>,
    pub redaction_count: u32,
    pub truncated: bool,
    /// 有键盘焦点的元素。
    pub focus: Option<SealedFocus>,
}

impl SealedAccessibility {
    pub fn new(state: SealedAccessibilityState, reason: &str) -> Self {
        Self { state, reason: reason.to_owned(), blocks: Vec::new(), redaction_count: 0, truncated: false, focus: None }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct SealedFocus {
    pub platform_role: String,
    pub editable: Option<EditableRole>,
    /// 对应的块在 `blocks` 里的位置；没有文字或对不上时为 `None`。
    pub ordinal: Option<u32>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct SealedAccessibilityBlock {
    pub text: String,
    pub bounds: Option<UnitRect>,
    /// 平台原始的角色名。
    pub platform_role: Option<String>,
    /// 平台无关的可编辑类别。
    pub editable: Option<EditableRole>,
    pub l4: bool,
}

// MARK: 图像

/// 图像永久脱敏的结论。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ImageRedactionState {
    /// 检查过，没有需要遮挡的内容。
    NoneNeeded,
    Masked,
}

impl ImageRedactionState {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::NoneNeeded => "none_needed",
            Self::Masked => "masked",
        }
    }
}

/// 一张图像没有保存的原因。只有枚举值，不含任何内容。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ImageWithheldReason {
    /// 有需要遮挡的内容，但不知道它在图上的位置。
    UnlocatedSecret,
    MaskingFailed,
    /// 没有可用的文字识别结果，无从判断上面有没有该遮的内容。
    TextUnavailable,
    EncodingFailed,
    /// 规则升级后的回扫判定这张已存的图像不能保留。
    RescanRejected,
}

impl ImageWithheldReason {
    pub const ALL: [Self; 5] =
        [Self::UnlocatedSecret, Self::MaskingFailed, Self::TextUnavailable, Self::EncodingFailed, Self::RescanRejected];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::UnlocatedSecret => "unlocated_secret",
            Self::MaskingFailed => "masking_failed",
            Self::TextUnavailable => "text_unavailable",
            Self::EncodingFailed => "encoding_failed",
            Self::RescanRejected => "rescan_rejected",
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum SealedImage {
    Encoded(EncodedImage),
    Withheld(ImageWithheldReason),
}

/// Hub 接受的图像格式。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ImageFormat {
    Heic,
    Jpeg,
    Png,
}

impl ImageFormat {
    pub const fn content_type(self) -> &'static str {
        match self {
            Self::Heic => "image/heic",
            Self::Jpeg => "image/jpeg",
            Self::Png => "image/png",
        }
    }

    pub fn from_content_type(content_type: &str) -> Option<Self> {
        [Self::Heic, Self::Jpeg, Self::Png].into_iter().find(|format| format.content_type() == content_type)
    }

    pub const fn file_extension(self) -> &'static str {
        match self {
            Self::Heic => "heic",
            Self::Jpeg => "jpg",
            Self::Png => "png",
        }
    }
}

/// 一张**已经永久脱敏**、编码好的图像（凭据行与密码框已涂黑；L4 的内容由 Hub 在读取时按主体遮挡）。
///
/// 字段不公开构造，唯一的入口是 [`EncodedImage::already_redacted`]：名字就是调用者作出的声明。
#[derive(Clone, PartialEq)]
pub struct EncodedImage {
    data: Bytes,
    format: ImageFormat,
    width: u32,
    height: u32,
    sha256: String,
    pixel_digest: Vec<u8>,
    redaction_state: ImageRedactionState,
    redaction_version: u32,
    redaction_regions: u32,
}

/// [`EncodedImage`] 的描述部分。
#[derive(Clone, Debug, PartialEq)]
pub struct ImageDescription {
    pub format: ImageFormat,
    pub width: u32,
    pub height: u32,
    /// 文件字节的 SHA-256（十六进制），契约里图像的标识。
    pub sha256: String,
    /// 对脱敏之后的像素计算，只用来在同一设备的同一个面内去重。
    pub pixel_digest: Vec<u8>,
    pub redaction_state: ImageRedactionState,
    pub redaction_version: u32,
    /// 涂黑了几处。
    pub redaction_regions: u32,
}

impl EncodedImage {
    /// 声明这些字节是已经做完永久脱敏的图像。**调用者对这句话负责**：字节会原样落盘并上传。
    pub fn already_redacted(data: Bytes, about: ImageDescription) -> Self {
        let regions = if about.redaction_state == ImageRedactionState::Masked { about.redaction_regions } else { 0 };
        Self {
            data,
            format: about.format,
            width: about.width,
            height: about.height,
            sha256: about.sha256,
            pixel_digest: about.pixel_digest,
            redaction_state: about.redaction_state,
            redaction_version: about.redaction_version,
            redaction_regions: regions,
        }
    }

    pub fn data(&self) -> &Bytes {
        &self.data
    }

    pub fn sha256(&self) -> &str {
        &self.sha256
    }

    pub fn format(&self) -> ImageFormat {
        self.format
    }

    pub fn describe(&self) -> ImageDescription {
        ImageDescription {
            format: self.format,
            width: self.width,
            height: self.height,
            sha256: self.sha256.clone(),
            pixel_digest: self.pixel_digest.clone(),
            redaction_state: self.redaction_state,
            redaction_version: self.redaction_version,
            redaction_regions: self.redaction_regions,
        }
    }
}

impl std::fmt::Debug for EncodedImage {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "EncodedImage({:?} {}x{}, {} bytes)", self.format, self.width, self.height, self.data.len())
    }
}

/// 事后识别的补写：之前以 `Deferred` 入库的面，现在补上文字，或报告放弃的原因。
#[derive(Clone, Debug, PartialEq)]
pub struct RecognitionCompletion {
    pub surface_id: Uuid,
    pub text: SealedText,
    pub image: Option<SealedImage>,
    /// `None`：没有做 L4 判定，Hub 把补上的内容按 L4 保存。
    pub l4_rules_version: Option<String>,
    pub redaction_version: Option<u32>,
}
