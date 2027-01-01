//! 已封装的数据与契约消息（`amai.v1`）的互转。
//!
//! 只在采集设备上有意义的 [`SealedSurface::local`] 与 [`SealedText::withheld`] 不进契约：编码时丢掉，解码得到默认值。
//! 图像本体也不在消息里：契约只带引用，字节另经 `PUT /v1/blobs/{sha256}` 上传。契约里空字符串等于"没有"。
//!
//! 编码是格式上的最后一道关：Hub 对不合格式的字段（时区名、角色名、原因、坐标、过长的名字）**永久拒绝整条记录**，
//! 而这些取值来自操作系统与各个应用。它们只是元数据，这里改成合格的取值或当作没有，不让一个怪异的控件丢掉一整批文字。
//! 正文的长度上限不在这里：截断要如实标记（`truncated`），由封装负责。

use std::collections::HashMap;

use amai_contract::hub::{self, sealed_batch, surface, text_content};
use buffa::MessageField;
use bytes::Bytes;
use jiff::Timestamp;
use uuid::Uuid;

use crate::capture::{CaptureTrigger, CapturedDisplay, EditableRole, ImageState, SurfaceScope, TriggerKind};
use crate::geometry::{Rect, UnitRect};
use crate::sealed::{
    EncodedImage, ImageDescription, ImageFormat, ImageRedactionState, ImageWithheldReason, LocalOnly,
    RecognitionCompletion, SealedAccessibility, SealedAccessibilityBlock, SealedAccessibilityState, SealedBatch,
    SealedFocus, SealedImage, SealedSurface, SealedText, SealedTextBlock, SealedTextState, SealedWindowGeometry,
};

pub(crate) type WireTimestamp = buffa_types::google::protobuf::Timestamp;

/// 消息里引用的图像：内容哈希 → 文件字节。
pub type Images = HashMap<String, Bytes>;

/// 契约消息不是一份有效的已封装数据。只说是哪个字段，不含内容。
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
#[error("invalid {0} in a sealed message")]
pub struct InvalidMessage(pub &'static str);

// Hub 的格式上限（src/hub/internal/ingest/convert.go）。
const MAX_SURFACES: usize = 256;
const MAX_DISPLAYS: usize = 64;
const MAX_TITLE_BYTES: usize = 8 * 1024;
const MAX_NAME_BYTES: usize = 1024;
const MAX_DETAIL_BYTES: usize = 4 * 1024;
const MAX_TOKEN_BYTES: usize = 64;
const MAX_ACCESSIBILITY_BLOCKS: u32 = 2000;
/// 归一化坐标允许伸出面外多远（控件可以只有一部分在窗口里）。
const MAX_BOX_COORDINATE: f64 = 8.0;

// MARK: 批次

/// 编码一个批次。`platform` 是契约里的平台名（[`crate::platform::Platform::name`]）。
pub fn encode_batch(batch: &SealedBatch, platform: &str) -> hub::SealedBatch {
    let surfaces = &batch.surfaces[..batch.surfaces.len().min(MAX_SURFACES)];
    let displays = &batch.displays[..batch.displays.len().min(MAX_DISPLAYS)];
    if surfaces.len() < batch.surfaces.len() || displays.len() < batch.displays.len() {
        tracing::warn!(
            surfaces = batch.surfaces.len(),
            displays = batch.displays.len(),
            "a capture exceeds what the hub accepts; the rest is dropped"
        );
    }
    hub::SealedBatch {
        batch_id: id_text(batch.id),
        time: some(hub::DeviceTime {
            wall_time: some(timestamp(batch.wall_time)),
            time_zone: time_zone(&batch.time_zone),
            utc_offset_seconds: batch.utc_offset_seconds,
            monotonic_nanos: batch.mono_time,
            boot_id: batch.boot_id.clone(),
            ..Default::default()
        }),
        trigger: some(hub::Trigger {
            kind: batch.trigger.kind.as_str().to_owned(),
            detail: clip(batch.trigger.detail.as_deref().unwrap_or_default(), MAX_DETAIL_BYTES),
            ..Default::default()
        }),
        idle_seconds: idle(batch.idle_seconds),
        key_idle_seconds: idle(batch.key_idle_seconds),
        skip_reason: token(batch.skip_reason.as_deref().unwrap_or_default()),
        surfaces: surfaces.iter().map(|surface| encode_surface(surface, platform)).collect(),
        displays: displays.iter().map(encode_display).collect(),
        excluded_window_count: int32(batch.excluded_window_count),
        redaction_version: int32(batch.redaction_version),
        l4_rules_version: batch.l4_rules_version.clone().unwrap_or_default(),
        modality: sealed_batch::Modality::Screen.into(),
        ..Default::default()
    }
}

/// 从契约消息还原一个批次。引用了 `images` 里没有的图像时报错：不能当作没有图像。
pub fn decode_batch(message: hub::SealedBatch, images: &Images) -> Result<SealedBatch, InvalidMessage> {
    match message.modality.as_known() {
        Some(sealed_batch::Modality::Unspecified | sealed_batch::Modality::Screen) => {}
        None => return Err(InvalidMessage("modality")),
    }
    let time = message.time.into_option().ok_or(InvalidMessage("time"))?;
    let trigger = message.trigger.into_option().ok_or(InvalidMessage("trigger"))?;
    let kind = TriggerKind::ALL.into_iter().find(|kind| kind.as_str() == trigger.kind);
    Ok(SealedBatch {
        id: parse_id(&message.batch_id).ok_or(InvalidMessage("batch_id"))?,
        wall_time: time.wall_time.as_option().and_then(from_timestamp).ok_or(InvalidMessage("wall_time"))?,
        mono_time: time.monotonic_nanos,
        time_zone: time.time_zone,
        utc_offset_seconds: time.utc_offset_seconds,
        boot_id: time.boot_id,
        trigger: CaptureTrigger { kind: kind.ok_or(InvalidMessage("trigger"))?, detail: present(trigger.detail) },
        idle_seconds: message.idle_seconds,
        key_idle_seconds: message.key_idle_seconds,
        skip_reason: present(message.skip_reason),
        surfaces: message
            .surfaces
            .into_iter()
            .map(|surface| decode_surface(surface, images))
            .collect::<Result<_, _>>()?,
        displays: message.displays.into_iter().map(decode_display).collect(),
        excluded_window_count: uint32(message.excluded_window_count),
        redaction_version: uint32(message.redaction_version),
        l4_rules_version: present(message.l4_rules_version),
    })
}

/// 批次里要上传的图像。
pub fn images(batch: &SealedBatch) -> impl Iterator<Item = &EncodedImage> {
    batch.surfaces.iter().filter_map(|surface| encoded(surface.image.as_ref()))
}

pub(crate) fn encoded(image: Option<&SealedImage>) -> Option<&EncodedImage> {
    match image {
        Some(SealedImage::Encoded(image)) => Some(image),
        Some(SealedImage::Withheld(_)) | None => None,
    }
}

fn encode_display(display: &CapturedDisplay) -> hub::Display {
    hub::Display {
        display_id: display.display_id,
        bounds: some(device_rect(display.bounds)),
        pixel_width: int32(display.pixel_width),
        pixel_height: int32(display.pixel_height),
        ..Default::default()
    }
}

fn decode_display(display: hub::Display) -> CapturedDisplay {
    CapturedDisplay {
        display_id: display.display_id,
        bounds: display.bounds.as_option().map(rect).unwrap_or_default(),
        pixel_width: uint32(display.pixel_width),
        pixel_height: uint32(display.pixel_height),
    }
}

// MARK: 面

fn encode_surface(surface: &SealedSurface, platform: &str) -> hub::Surface {
    let app = (surface.app_name.is_some() || surface.app_id.is_some()).then(|| hub::AppIdentity {
        platform: platform.to_owned(),
        app_id: clip(surface.app_id.as_deref().unwrap_or_default(), MAX_NAME_BYTES),
        name: clip(surface.app_name.as_deref().unwrap_or_default(), MAX_NAME_BYTES),
        ..Default::default()
    });
    hub::Surface {
        surface_id: id_text(surface.id),
        scope: scope(surface.scope).into(),
        display_id: surface.display_id,
        window_id: surface.window_id,
        app: app.into(),
        // `optional`：空标题与没有标题不同。
        window_title: surface.window_title.as_deref().map(|title| clip(title, MAX_TITLE_BYTES)),
        title_l4: surface.title_l4,
        is_focused: surface.is_focused,
        text: some(encode_text(&surface.text)),
        accessibility: some(encode_accessibility(&surface.accessibility)),
        window: surface.window.as_ref().map(encode_window).into(),
        image: surface.image.as_ref().map(encode_image).into(),
        secure_fields_checked: surface.secure_fields_checked,
        ..Default::default()
    }
}

fn decode_surface(message: hub::Surface, images: &Images) -> Result<SealedSurface, InvalidMessage> {
    let app = message.app.into_option().unwrap_or_default();
    Ok(SealedSurface {
        id: parse_id(&message.surface_id).ok_or(InvalidMessage("surface_id"))?,
        scope: match message.scope.as_known() {
            Some(surface::Scope::Display) => SurfaceScope::Display,
            Some(surface::Scope::Window) => SurfaceScope::Window,
            Some(surface::Scope::App) => SurfaceScope::App,
            Some(surface::Scope::Unspecified) | None => return Err(InvalidMessage("scope")),
        },
        display_id: message.display_id,
        window_id: message.window_id,
        app_name: present(app.name),
        app_id: present(app.app_id),
        window_title: message.window_title,
        title_l4: message.title_l4,
        is_focused: message.is_focused,
        text: match message.text.into_option() {
            Some(text) => decode_text(text)?,
            None => SealedText::new(SealedTextState::Skipped, "none"),
        },
        accessibility: match message.accessibility.into_option() {
            Some(accessibility) => decode_accessibility(accessibility)?,
            None => SealedAccessibility::new(SealedAccessibilityState::Skipped, "none"),
        },
        window: message.window.into_option().map(decode_window).transpose()?,
        image: message.image.into_option().map(|image| decode_image(image, images)).transpose()?,
        secure_fields_checked: message.secure_fields_checked,
        local: LocalOnly::default(),
    })
}

fn scope(scope: SurfaceScope) -> surface::Scope {
    match scope {
        SurfaceScope::Display => surface::Scope::Display,
        SurfaceScope::Window => surface::Scope::Window,
        SurfaceScope::App => surface::Scope::App,
    }
}

fn encode_window(window: &SealedWindowGeometry) -> hub::WindowGeometry {
    let frame = window.frame;
    let is_finite = [frame.x, frame.y, frame.width, frame.height].into_iter().all(f64::is_finite);
    let visible = window.visible_fraction;
    hub::WindowGeometry {
        frame: is_finite.then(|| device_rect(frame)).into(),
        layer: window.layer,
        z_order: int32(window.z_order),
        visible_fraction: if visible.is_nan() { 0.0 } else { visible.clamp(0.0, 1.0) },
        image_state: match window.image_state {
            ImageState::Changed => "changed",
            ImageState::Unchanged => "unchanged",
        }
        .to_owned(),
        ..Default::default()
    }
}

fn decode_window(window: hub::WindowGeometry) -> Result<SealedWindowGeometry, InvalidMessage> {
    Ok(SealedWindowGeometry {
        frame: window.frame.as_option().map(rect).unwrap_or_default(),
        layer: window.layer,
        z_order: uint32(window.z_order),
        visible_fraction: window.visible_fraction,
        image_state: match window.image_state.as_str() {
            "changed" => ImageState::Changed,
            "unchanged" => ImageState::Unchanged,
            _ => return Err(InvalidMessage("image_state")),
        },
    })
}

// MARK: 识别文字

fn encode_text(text: &SealedText) -> hub::TextContent {
    let blocks: Vec<hub::TextBlock> = text
        .blocks
        .iter()
        .map(|block| hub::TextBlock {
            text: block.text.clone(),
            r#box: normalized_box(block.bounds).into(),
            confidence: block.confidence.map(|percent| i32::from(percent.min(100))),
            l4: block.l4,
            ..Default::default()
        })
        .collect();
    hub::TextContent {
        state: match text.state {
            SealedTextState::Fresh => text_content::State::Fresh,
            SealedTextState::Reused => text_content::State::Reused,
            SealedTextState::Empty => text_content::State::Empty,
            SealedTextState::Skipped => text_content::State::Skipped,
            SealedTextState::Failed => text_content::State::Failed,
            SealedTextState::Deferred => text_content::State::Deferred,
        }
        .into(),
        reason: token(&text.reason),
        // 按写出去的块计算：上面去掉的坐标同样意味着位置不全。
        layout_complete: blocks.iter().all(|block| block.r#box.is_set()),
        blocks,
        redaction_count: int32(text.redaction_count),
        truncated: text.truncated,
        ..Default::default()
    }
}

fn decode_text(text: hub::TextContent) -> Result<SealedText, InvalidMessage> {
    Ok(SealedText {
        state: match text.state.as_known() {
            Some(text_content::State::Fresh) => SealedTextState::Fresh,
            Some(text_content::State::Reused) => SealedTextState::Reused,
            Some(text_content::State::Empty) => SealedTextState::Empty,
            Some(text_content::State::Skipped) => SealedTextState::Skipped,
            Some(text_content::State::Failed) => SealedTextState::Failed,
            Some(text_content::State::Deferred) => SealedTextState::Deferred,
            Some(text_content::State::Unspecified) | None => return Err(InvalidMessage("text state")),
        },
        reason: text.reason,
        blocks: text
            .blocks
            .into_iter()
            .map(|block| {
                Ok(SealedTextBlock {
                    text: block.text,
                    bounds: block.r#box.as_option().map(unit_rect),
                    confidence: block
                        .confidence
                        .map(u8::try_from)
                        .transpose()
                        .map_err(|_| InvalidMessage("confidence"))?,
                    l4: block.l4,
                })
            })
            .collect::<Result<_, _>>()?,
        redaction_count: uint32(text.redaction_count),
        truncated: text.truncated,
        withheld: false,
    })
}

// MARK: 辅助功能

/// 角色名本身就说明可以编辑的（契约 `AccessibilityBlock.role` 的说明）。它们不另外填中立的角色。
const EDITABLE_PLATFORM_ROLES: [(&str, EditableRole); 4] = [
    ("AXTextField", EditableRole::TextField),
    ("AXTextArea", EditableRole::TextArea),
    ("AXComboBox", EditableRole::ComboBox),
    ("AXSearchField", EditableRole::SearchField),
];

const EDITABLE_ROLES: [EditableRole; 4] =
    [EditableRole::TextField, EditableRole::TextArea, EditableRole::ComboBox, EditableRole::SearchField];

fn implied_role(platform_role: &str) -> Option<EditableRole> {
    EDITABLE_PLATFORM_ROLES.iter().find(|(name, _)| *name == platform_role).map(|(_, role)| *role)
}

/// 平台原始的角色名与中立的可编辑角色。
fn encode_role(platform_role: &str, editable: Option<EditableRole>) -> (String, String) {
    let neutral = editable.filter(|_| implied_role(platform_role).is_none());
    (token(platform_role), neutral.map(|role| role.as_str().to_owned()).unwrap_or_default())
}

fn decode_editable(platform_role: &str, neutral: &str) -> Option<EditableRole> {
    EDITABLE_ROLES.into_iter().find(|role| role.as_str() == neutral).or_else(|| implied_role(platform_role))
}

const ACCESSIBILITY_STATES: [(SealedAccessibilityState, &str); 6] = [
    (SealedAccessibilityState::Fresh, "fresh"),
    (SealedAccessibilityState::Reused, "reused"),
    (SealedAccessibilityState::Empty, "empty"),
    (SealedAccessibilityState::Skipped, "skipped"),
    (SealedAccessibilityState::Unavailable, "unavailable"),
    (SealedAccessibilityState::Failed, "failed"),
];

fn encode_accessibility(accessibility: &SealedAccessibility) -> hub::AccessibilityContent {
    // 两种角色都没有就不知道焦点在什么上面，等于没有；Hub 也不收。
    let focus = accessibility.focus.as_ref().map(|focus| (encode_role(&focus.platform_role, focus.editable), focus));
    let focus = focus.filter(|((platform, neutral), _)| !platform.is_empty() || !neutral.is_empty());
    hub::AccessibilityContent {
        state: ACCESSIBILITY_STATES
            .iter()
            .find(|(state, _)| *state == accessibility.state)
            .map(|(_, name)| (*name).to_owned())
            .unwrap_or_default(),
        reason: token(&accessibility.reason),
        blocks: accessibility
            .blocks
            .iter()
            .map(|block| {
                let (platform_role, role) =
                    encode_role(block.platform_role.as_deref().unwrap_or_default(), block.editable);
                hub::AccessibilityBlock {
                    text: block.text.clone(),
                    r#box: normalized_box(block.bounds).into(),
                    role,
                    platform_role,
                    l4: block.l4,
                    ..Default::default()
                }
            })
            .collect(),
        truncated: accessibility.truncated,
        focus_ordinal: focus
            .as_ref()
            .and_then(|(_, focus)| focus.ordinal)
            .filter(|ordinal| *ordinal < MAX_ACCESSIBILITY_BLOCKS)
            .map(int32),
        focus_role: focus.as_ref().map(|((platform, _), _)| platform.clone()),
        focus_editable_role: focus.map(|((_, neutral), _)| neutral).unwrap_or_default(),
        redaction_count: int32(accessibility.redaction_count),
        ..Default::default()
    }
}

fn decode_accessibility(accessibility: hub::AccessibilityContent) -> Result<SealedAccessibility, InvalidMessage> {
    let state = ACCESSIBILITY_STATES.iter().find(|(_, name)| *name == accessibility.state);
    Ok(SealedAccessibility {
        state: state.map(|(state, _)| *state).ok_or(InvalidMessage("accessibility state"))?,
        reason: accessibility.reason,
        blocks: accessibility
            .blocks
            .into_iter()
            .map(|block| SealedAccessibilityBlock {
                text: block.text,
                bounds: block.r#box.as_option().map(unit_rect),
                editable: decode_editable(&block.platform_role, &block.role),
                platform_role: present(block.platform_role),
                l4: block.l4,
            })
            .collect(),
        redaction_count: uint32(accessibility.redaction_count),
        truncated: accessibility.truncated,
        focus: accessibility.focus_role.map(|platform_role| SealedFocus {
            editable: decode_editable(&platform_role, &accessibility.focus_editable_role),
            platform_role,
            ordinal: accessibility.focus_ordinal.and_then(|ordinal| u32::try_from(ordinal).ok()),
        }),
    })
}

// MARK: 图像

fn encode_image(image: &SealedImage) -> hub::ImageRef {
    let image = match image {
        SealedImage::Encoded(image) => image,
        SealedImage::Withheld(reason) => {
            return hub::ImageRef { withheld_reason: reason.as_str().to_owned(), ..Default::default() };
        }
    };
    let about = image.describe();
    hub::ImageRef {
        sha256: about.sha256,
        content_type: about.format.content_type().to_owned(),
        width: int32(about.width),
        height: int32(about.height),
        bytes: i64::try_from(image.data().len()).unwrap_or(i64::MAX),
        redaction_version: int32(about.redaction_version),
        redaction_regions: int32(about.redaction_regions),
        redaction_state: about.redaction_state.as_str().to_owned(),
        pixel_digest: about.pixel_digest,
        ..Default::default()
    }
}

fn decode_image(image: hub::ImageRef, images: &Images) -> Result<SealedImage, InvalidMessage> {
    if !image.withheld_reason.is_empty() {
        return ImageWithheldReason::ALL
            .into_iter()
            .find(|reason| reason.as_str() == image.withheld_reason)
            .map(SealedImage::Withheld)
            .ok_or(InvalidMessage("withheld_reason"));
    }
    let data = images.get(&image.sha256).ok_or(InvalidMessage("image bytes"))?;
    let redaction_state = [ImageRedactionState::NoneNeeded, ImageRedactionState::Masked]
        .into_iter()
        .find(|state| state.as_str() == image.redaction_state)
        .ok_or(InvalidMessage("redaction_state"))?;
    // 已封装的批次声明它的图像已经永久脱敏（契约的约定）。
    Ok(SealedImage::Encoded(EncodedImage::already_redacted(
        data.clone(),
        ImageDescription {
            format: ImageFormat::from_content_type(&image.content_type).ok_or(InvalidMessage("content_type"))?,
            width: uint32(image.width),
            height: uint32(image.height),
            sha256: image.sha256,
            pixel_digest: image.pixel_digest,
            redaction_state,
            redaction_version: uint32(image.redaction_version),
            redaction_regions: uint32(image.redaction_regions),
        },
    )))
}

// MARK: 事后识别的补写

pub fn encode_completion(completion: &RecognitionCompletion) -> hub::RecognitionCompletion {
    hub::RecognitionCompletion {
        surface_id: id_text(completion.surface_id),
        text: some(encode_text(&completion.text)),
        image: completion.image.as_ref().map(encode_image).into(),
        l4_rules_version: completion.l4_rules_version.clone().unwrap_or_default(),
        redaction_version: completion.redaction_version.map_or(0, int32),
        ..Default::default()
    }
}

pub fn decode_completion(
    message: hub::RecognitionCompletion,
    images: &Images,
) -> Result<RecognitionCompletion, InvalidMessage> {
    Ok(RecognitionCompletion {
        surface_id: parse_id(&message.surface_id).ok_or(InvalidMessage("surface_id"))?,
        text: decode_text(message.text.into_option().ok_or(InvalidMessage("text"))?)?,
        image: message.image.into_option().map(|image| decode_image(image, images)).transpose()?,
        l4_rules_version: present(message.l4_rules_version),
        redaction_version: Some(uint32(message.redaction_version)).filter(|version| *version > 0),
    })
}

// MARK: 取值

/// 契约与发件箱里的标识一律是大写的 UUID：发件箱按文本比较，同一个标识只能有一种写法。
pub(crate) fn id_text(id: Uuid) -> String {
    id.hyphenated().encode_upper(&mut Uuid::encode_buffer()).to_owned()
}

fn parse_id(text: &str) -> Option<Uuid> {
    Uuid::try_parse(text).ok()
}

/// 纳秒总是非负，1970 年之前的时刻也一样。
pub(crate) fn timestamp(time: Timestamp) -> WireTimestamp {
    const NANOS_PER_SECOND: i128 = 1_000_000_000;
    let nanos = time.as_nanosecond();
    WireTimestamp {
        seconds: i64::try_from(nanos.div_euclid(NANOS_PER_SECOND)).unwrap_or_default(),
        nanos: i32::try_from(nanos.rem_euclid(NANOS_PER_SECOND)).unwrap_or_default(),
        ..Default::default()
    }
}

/// 超出可表示范围的时刻是 `None`。
pub(crate) fn from_timestamp(time: &WireTimestamp) -> Option<Timestamp> {
    Timestamp::new(time.seconds, time.nanos).ok()
}

fn some<T: Default>(value: T) -> MessageField<T, buffa::Inline<T>> {
    Some(value).into()
}

fn present(text: String) -> Option<String> {
    (!text.is_empty()).then_some(text)
}

fn int32(value: u32) -> i32 {
    i32::try_from(value).unwrap_or(i32::MAX)
}

fn uint32(value: i32) -> u32 {
    u32::try_from(value).unwrap_or_default()
}

fn idle(seconds: Option<f64>) -> Option<f64> {
    seconds.filter(|seconds| seconds.is_finite() && *seconds >= 0.0)
}

fn device_rect(rect: Rect) -> hub::DeviceRect {
    hub::DeviceRect { x: rect.x, y: rect.y, width: rect.width, height: rect.height, ..Default::default() }
}

fn rect(rect: &hub::DeviceRect) -> Rect {
    Rect::new(rect.x, rect.y, rect.width, rect.height)
}

/// 离谱的坐标当作没有位置：位置不全的图像不会按权限遮挡后给出，比遮错地方安全。
fn normalized_box(bounds: Option<UnitRect>) -> Option<hub::NormalizedBox> {
    let bounds = bounds?;
    let is_plausible =
        [bounds.x, bounds.y, bounds.width, bounds.height].iter().all(|value| value.abs() <= MAX_BOX_COORDINATE);
    is_plausible.then(|| hub::NormalizedBox {
        x: bounds.x,
        y: bounds.y,
        width: bounds.width,
        height: bounds.height,
        ..Default::default()
    })
}

fn unit_rect(bounds: &hub::NormalizedBox) -> UnitRect {
    UnitRect::new(bounds.x, bounds.y, bounds.width, bounds.height)
}

/// 不是 IANA 时区名的（带空格的 Windows 时区名）当作不知道。
fn time_zone(name: &str) -> String {
    let is_valid = name.len() <= MAX_TOKEN_BYTES
        && name.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"._+/-".contains(&byte));
    if is_valid { name.to_owned() } else { String::new() }
}

/// 原因、角色这类短标识：Hub 只收 ASCII 的字母、数字与 `._:-`，最长 64 个。其余字符换成下划线。
fn token(text: &str) -> String {
    text.chars()
        .take(MAX_TOKEN_BYTES)
        .map(|c| if c.is_ascii_alphanumeric() || "._:-".contains(c) { c } else { '_' })
        .collect()
}

/// 截到不超过 `limit` 字节，不切开字符。
fn clip(text: &str, limit: usize) -> String {
    let mut end = text.len().min(limit);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    text[..end].to_owned()
}
