//! 与评测进程（amai-bench）之间的消息。另一边是 `AmaiBenchmark/NodeProcess/NodeProtocol.swift`。
//!
//! 一帧：`头的字节数 u32 | 二进制的字节数 u32 | JSON 头 | 二进制`，整数是小端。像素、protobuf 与图像放在二进制里，按头里
//! 写明的长度依次拼接。
//!
//! 命令一条一条地来：评测等到上一条的结束消息才发下一条。执行一条命令的途中，这边可以同时有多个请求在等回答
//! （要画面、要控件树、交批次），按 `id` 对应。两边各有一个线程只管读，两个方向同时写大块数据也不会互相堵死。
//!
//! 头里有场景的文字。它们是合成的，但仍按未脱敏的内容对待：只走这条管道，不落盘、不进日志，类型不实现 `Debug`。

use std::collections::BTreeMap;
use std::io::{self, Read, Write};
use std::path::PathBuf;
use std::sync::Arc;

use amai_node_core::capture::{
    AccessibilityExtraction, AxNode, AxSnapshot, AxUnavailable, CaptureBatch, CaptureTrigger, CapturedDisplay,
    CapturedSurface, EditableRole, ImageState, OcrLine, OcrResult, SurfaceScope, TextExtraction, TriggerKind,
    WindowSurface,
};
use amai_node_core::geometry::{DisplayGeometry, Point, Rect, UnitRect};
use amai_node_core::image::{PixelImage, PixelStorage};
use amai_node_core::platform::{EventCounterSample, FrontmostApp, RawWindow};
use bytes::Bytes;
use jiff::Timestamp;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

/// 任何一边的消息变了就加一：评测见到不认识的版本直接报错，而不是带着缺了的字段跑完。
pub const VERSION: u32 = 1;

// MARK: 帧

/// 远大于实际用到的（几万行控件文字约 10 MB，两块 4K 屏幕约 66 MB）。超过说明流已经错位，按它去分配内存只会更糟。
const MAX_HEADER: u32 = 64 << 20;
const MAX_BODY: u32 = 512 << 20;

pub struct Frame {
    pub header: Vec<u8>,
    pub body: Bytes,
}

/// 对方在两帧之间关闭时返回 `None`；在一帧的中途关闭是错误。
pub fn read_frame(input: &mut impl Read) -> io::Result<Option<Frame>> {
    let mut lengths = [0; 8];
    let mut filled = 0;
    while filled < lengths.len() {
        match input.read(&mut lengths[filled..]) {
            Ok(0) if filled == 0 => return Ok(None),
            Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
            Ok(count) => filled += count,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    let [a, b, c, d, e, f, g, h] = lengths;
    let (header, body) = (u32::from_le_bytes([a, b, c, d]), u32::from_le_bytes([e, f, g, h]));
    if header > MAX_HEADER || body > MAX_BODY {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "a frame exceeds the size limit"));
    }
    Ok(Some(Frame { header: read_exactly(input, header)?, body: read_exactly(input, body)?.into() }))
}

fn read_exactly(input: &mut impl Read, count: u32) -> io::Result<Vec<u8>> {
    let mut bytes = Vec::with_capacity(count as usize);
    let read = input.take(u64::from(count)).read_to_end(&mut bytes)?;
    if read == count as usize { Ok(bytes) } else { Err(io::ErrorKind::UnexpectedEof.into()) }
}

pub fn write_frame(output: &mut impl Write, header: &[u8], body: &[Bytes]) -> io::Result<()> {
    let length = |bytes: usize, limit: u32| {
        u32::try_from(bytes)
            .ok()
            .filter(|length| *length <= limit)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "a frame exceeds the size limit"))
    };
    let header_length = length(header.len(), MAX_HEADER)?;
    let body_length = length(body.iter().map(Bytes::len).sum(), MAX_BODY)?;
    output.write_all(&header_length.to_le_bytes())?;
    output.write_all(&body_length.to_le_bytes())?;
    output.write_all(header)?;
    for part in body {
        output.write_all(part)?;
    }
    output.flush()
}

// MARK: 评测 → Node

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum FromBench {
    // 命令。
    Start(Start),
    Beat(Beat),
    Finish,
    /// 封装一批按构造生成的数据（没有画面）。
    Seal {
        batch: BatchInput,
    },
    Redact {
        texts: Vec<String>,
    },
    /// 识别一张 JPEG，在二进制里。
    Recognize,

    // 回答。
    /// 像素（BGRA）按 `frames` 的顺序在二进制里。
    Screen {
        id: u64,
        frames: Vec<FrameShape>,
        focus_display_id: Option<u32>,
    },
    /// 屏幕上找不到这个窗口时没有 `image`。
    Window {
        id: u64,
        image: Option<ImageShape>,
    },
    Accessibility {
        id: u64,
        reading: AxReading,
    },
    /// 一批交给 Hub 的结果。
    Stored {
        id: u64,
        error: Option<String>,
    },
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Start {
    /// 场景开始的时刻，Unix 毫秒。
    pub start_ms: i64,
    pub time_zone: String,
    pub interval_seconds: f64,
    /// 场景在产品的缺省名单之外追加的。
    pub excluded_app_ids: Vec<String>,
    pub spool_directory: PathBuf,
    pub stores_images: bool,
}

/// 场景的时钟走到 `ms`，以及这一刻系统的样子。
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Beat {
    /// 距场景开始的毫秒数，不倒退。
    pub ms: u64,
    pub idle_seconds: f64,
    pub key_idle_seconds: Option<f64>,
    pub counters: Counters,
    pub is_secure_input: bool,
    pub is_locked: bool,
    /// 与上一拍相同时不带。
    pub desktop: Option<Desktop>,
    /// 这一刻的通知，按顺序。
    pub notices: Vec<Notice>,
    /// 用户暂停期间，产品按采集间隔写一条"已暂停"的占位。
    pub is_placeholder_due: bool,
}

#[derive(Clone, Copy, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Counters {
    pub key_down: u32,
    pub left_mouse_down: u32,
    pub scroll_wheel: u32,
    pub mouse: Option<Point>,
}

impl From<Counters> for EventCounterSample {
    fn from(counters: Counters) -> Self {
        Self {
            key_down: counters.key_down,
            left_mouse_down: counters.left_mouse_down,
            scroll_wheel: counters.scroll_wheel,
            mouse_location: counters.mouse,
            ..Self::default()
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Desktop {
    /// 从前到后。
    pub windows: Vec<WindowInput>,
    pub displays: Vec<DisplayInput>,
    pub frontmost: Option<AppInput>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowInput {
    pub id: u32,
    pub pid: u32,
    pub app_id: Option<String>,
    pub app_name: Option<String>,
    pub title: Option<String>,
    pub frame: Rect,
    pub layer: i32,
}

impl From<WindowInput> for RawWindow {
    fn from(window: WindowInput) -> Self {
        Self {
            window_id: window.id,
            pid: window.pid,
            is_owner_known: true,
            app_id: window.app_id,
            app_name: window.app_name,
            title: window.title,
            frame: window.frame,
            layer: window.layer,
            alpha: 1.0,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DisplayInput {
    pub id: u32,
    pub bounds: Rect,
}

impl From<DisplayInput> for DisplayGeometry {
    fn from(display: DisplayInput) -> Self {
        Self { display_id: display.id, bounds: display.bounds }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppInput {
    pub id: Option<String>,
    pub name: Option<String>,
    pub pid: u32,
}

impl From<AppInput> for FrontmostApp {
    fn from(app: AppInput) -> Self {
        Self { name: app.name, app_id: app.id, pid: app.pid }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Notice {
    UserPaused { is_paused: bool },
    AppActivated { pid: u32 },
    FocusedWindowChanged { window_id: u32, pid: u32 },
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FrameShape {
    pub display_id: u32,
    #[serde(flatten)]
    pub image: ImageShape,
}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ImageShape {
    pub width: u32,
    pub height: u32,
    pub stride: usize,
}

/// 收到的像素。直接用消息里的那一份：在产品里，截图也留在系统的缓冲里，不复制。
struct Received(Bytes);

impl PixelStorage for Received {
    fn bytes(&self) -> &[u8] {
        &self.0
    }
}

impl ImageShape {
    /// 从 `body` 的开头取走这张图的像素。
    pub fn take(self, body: &mut Bytes) -> Option<PixelImage> {
        let length = self.stride.checked_mul(self.height as usize).filter(|length| *length <= body.len())?;
        let pixels = Arc::new(Received(body.split_to(length)));
        PixelImage::from_platform(self.width, self.height, self.stride, pixels).ok()
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AxReading {
    Snapshot(AxInput),
    Unavailable(AxUnavailableInput),
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AxInput {
    pub nodes: Vec<AxNodeInput>,
    pub elapsed_ms: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AxNodeInput {
    pub role: String,
    pub title: Option<String>,
    pub value: Option<String>,
    pub description: Option<String>,
    pub frame: Option<Rect>,
    pub depth: u32,
    pub child_count: u32,
    pub is_focused: bool,
}

impl From<AxInput> for AxSnapshot {
    fn from(input: AxInput) -> Self {
        let visited_count = u32::try_from(input.nodes.len()).unwrap_or(u32::MAX);
        let nodes = input.nodes.into_iter().map(AxNode::from).collect();
        Self { nodes, visited_count, elapsed_ms: input.elapsed_ms, ..Self::default() }
    }
}

impl From<AxNodeInput> for AxNode {
    fn from(node: AxNodeInput) -> Self {
        Self {
            // 场景用的是 macOS 的角色名，这里做的是 macOS 适配器的那份对应。
            editable: match node.role.as_str() {
                "AXTextField" => Some(EditableRole::TextField),
                "AXTextArea" => Some(EditableRole::TextArea),
                "AXComboBox" => Some(EditableRole::ComboBox),
                "AXSearchField" => Some(EditableRole::SearchField),
                _ => None,
            },
            platform_role: node.role,
            title: node.title,
            value: node.value,
            description: node.description,
            frame: node.frame,
            depth: node.depth,
            child_count: node.child_count,
            is_focused: node.is_focused,
        }
    }
}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AxUnavailableInput {
    NotTrusted,
    WindowNotFound,
    Unresponsive,
    TimedOut,
}

impl From<AxUnavailableInput> for AxUnavailable {
    fn from(reason: AxUnavailableInput) -> Self {
        match reason {
            AxUnavailableInput::NotTrusted => Self::NotTrusted,
            AxUnavailableInput::WindowNotFound => Self::WindowNotFound,
            AxUnavailableInput::Unresponsive => Self::Unresponsive,
            AxUnavailableInput::TimedOut => Self::TimedOut,
        }
    }
}

// MARK: 按构造生成的批次

/// 不经过采集器的场景（`mode = direct`）、访问矩阵与隐私分类评测用的批次。只有它们用得到的字段：没有画面，也没有待补识别的窗口。
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BatchInput {
    pub id: Uuid,
    pub time_ms: i64,
    pub mono_time: u64,
    pub trigger: String,
    pub idle_seconds: Option<f64>,
    pub key_idle_seconds: Option<f64>,
    pub skip_reason: Option<String>,
    pub surfaces: Vec<SurfaceInput>,
    pub displays: Vec<CapturedDisplayInput>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CapturedDisplayInput {
    pub id: u32,
    pub bounds: Rect,
    pub pixel_width: u32,
    pub pixel_height: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SurfaceInput {
    pub id: Uuid,
    pub scope: SurfaceScopeInput,
    pub display_id: Option<u32>,
    pub window_id: Option<u32>,
    pub app_name: Option<String>,
    pub app_id: Option<String>,
    pub title: Option<String>,
    pub is_focused: bool,
    pub text: Extraction<Vec<LineShape>>,
    pub accessibility: Extraction<AxInput>,
    pub window: Option<SurfaceWindowInput>,
}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SurfaceScopeInput {
    Display,
    Window,
    App,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Extraction<T> {
    Fresh(T),
    Reused(T),
    Skipped(String),
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LineShape {
    pub text: String,
    pub confidence: Option<f32>,
    pub bounds: Option<UnitRect>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SurfaceWindowInput {
    pub pid: u32,
    pub frame: Rect,
    pub layer: i32,
    pub z_order: u32,
    pub visible_region: Vec<Rect>,
    pub visible_fraction: f64,
    pub is_unchanged: bool,
}

impl BatchInput {
    /// 时刻超出范围、触发原因不认识时返回 `None`。
    pub fn into_batch(self) -> Option<CaptureBatch> {
        let trigger = TriggerKind::ALL.into_iter().find(|kind| kind.as_str() == self.trigger)?;
        let time = Timestamp::from_millisecond(self.time_ms).ok()?;
        let mut batch = CaptureBatch::new(self.id, time, self.mono_time, CaptureTrigger::from(trigger));
        batch.idle_seconds = self.idle_seconds;
        batch.key_idle_seconds = self.key_idle_seconds;
        batch.skip_reason = self.skip_reason;
        batch.surfaces = self.surfaces.into_iter().map(CapturedSurface::from).collect();
        batch.displays = self
            .displays
            .into_iter()
            .map(|display| CapturedDisplay {
                display_id: display.id,
                bounds: display.bounds,
                pixel_width: display.pixel_width,
                pixel_height: display.pixel_height,
            })
            .collect();
        Some(batch)
    }
}

impl From<SurfaceInput> for CapturedSurface {
    fn from(input: SurfaceInput) -> Self {
        let scope = match input.scope {
            SurfaceScopeInput::Display => SurfaceScope::Display,
            SurfaceScopeInput::Window => SurfaceScope::Window,
            SurfaceScopeInput::App => SurfaceScope::App,
        };
        let recognized = |lines: Vec<LineShape>| OcrResult {
            lines: lines
                .into_iter()
                .map(|line| OcrLine { text: line.text, confidence: line.confidence, bounds: line.bounds })
                .collect(),
        };
        let mut surface = Self::new(input.id, scope);
        surface.display_id = input.display_id;
        surface.window_id = input.window_id;
        surface.app_name = input.app_name;
        surface.app_id = input.app_id;
        surface.window_title = input.title;
        surface.is_focused = input.is_focused;
        surface.text = match input.text {
            Extraction::Fresh(lines) => TextExtraction::Fresh(recognized(lines)),
            Extraction::Reused(lines) => TextExtraction::Reused(recognized(lines)),
            Extraction::Skipped(reason) => TextExtraction::Skipped(reason),
        };
        surface.accessibility = match input.accessibility {
            Extraction::Fresh(tree) => AccessibilityExtraction::Fresh(tree.into()),
            Extraction::Reused(tree) => AccessibilityExtraction::Reused(tree.into()),
            Extraction::Skipped(reason) => AccessibilityExtraction::Skipped(reason),
        };
        surface.window = input.window.map(|window| WindowSurface {
            pid: window.pid,
            frame: window.frame,
            layer: window.layer,
            z_order: window.z_order,
            visible_region: window.visible_region,
            visible_fraction: window.visible_fraction,
            image_state: if window.is_unchanged { ImageState::Unchanged } else { ImageState::Changed },
            image_coverage: None,
        });
        surface
    }
}

// MARK: Node → 评测

#[derive(Serialize)]
#[serde(tag = "type", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum ToBench {
    /// 进程起来之后的第一条。
    Ready {
        protocol: u32,
        version: &'static str,
        /// 没有开优化的构建：图像与正则慢几十倍，耗时与资源读数没有意义。
        is_debug: bool,
    },
    /// 命令没有做成，之后不再处理任何命令。
    Failed {
        message: String,
    },

    // 命令的结束。
    Started,
    BeatDone {
        ticks: Vec<Tick>,
    },
    Finished(Box<Finished>),
    /// protobuf 在二进制里。
    Sealed(SealedShape),
    Redacted {
        version: u32,
        texts: Vec<String>,
    },
    Recognized {
        lines: Vec<LineShape>,
        milliseconds: f64,
    },

    // 请求。
    NeedScreen {
        id: u64,
        target_height: u32,
    },
    NeedWindow {
        id: u64,
        window_id: u32,
        max_height: u32,
    },
    NeedAccessibility {
        id: u64,
        window_id: u32,
    },
    /// 一批采集的结果。protobuf 与各张图像依次在二进制里；等到 `stored` 才算交出去了。
    Batch {
        id: u64,
        record: BatchRecord,
        sealed: SealedShape,
    },
}

/// 一次采集。
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Tick {
    pub trigger: &'static str,
    /// `captured`、`skipped:<原因>`、`blocked`、`failed`。
    pub outcome: String,
    /// 从收到请求到这一批识别完、交出去为止的真实耗时。
    pub milliseconds: f64,
}

/// 感知输出的证据：评分要的文字与状态，没有画面。文字未脱敏。
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BatchRecord {
    pub id: String,
    pub time_ms: i64,
    pub trigger: &'static str,
    pub skip_reason: Option<String>,
    pub surfaces: Vec<SurfaceRecord>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SurfaceRecord {
    pub id: String,
    pub window_id: Option<u32>,
    pub scope: &'static str,
    pub app_name: Option<String>,
    pub app_id: Option<String>,
    pub title: Option<String>,
    pub is_focused: bool,
    pub display_id: Option<u32>,
    pub ocr_state: &'static str,
    pub ocr_lines: Vec<String>,
    pub ax_state: String,
    pub ax_texts: Vec<AxTextRecord>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AxTextRecord {
    pub role: String,
    pub text: String,
    pub is_focused: bool,
}

impl From<&CaptureBatch> for BatchRecord {
    fn from(batch: &CaptureBatch) -> Self {
        Self {
            id: identifier(batch.id),
            time_ms: batch.wall_time.as_millisecond(),
            trigger: batch.trigger.kind.as_str(),
            skip_reason: batch.skip_reason.clone(),
            surfaces: batch.surfaces.iter().map(SurfaceRecord::from).collect(),
        }
    }
}

impl From<&CapturedSurface> for SurfaceRecord {
    fn from(surface: &CapturedSurface) -> Self {
        let ocr_state = match &surface.text {
            TextExtraction::Fresh(_) => "fresh",
            TextExtraction::Reused(_) => "reused",
            TextExtraction::Skipped(_) => "skipped",
            TextExtraction::Failed => "failed",
            TextExtraction::Deferred(_) => "deferred",
        };
        let ax_state = match &surface.accessibility {
            AccessibilityExtraction::Fresh(_) => "fresh".to_owned(),
            AccessibilityExtraction::Reused(_) => "reused".to_owned(),
            AccessibilityExtraction::Skipped(reason) => format!("skipped:{reason}"),
            AccessibilityExtraction::Unavailable(reason) => format!("unavailable:{}", reason.as_str()),
        };
        let nodes = surface.accessibility.snapshot().map_or(&[][..], |snapshot| &snapshot.nodes);
        let ax_text = |node: &AxNode, text: &str| AxTextRecord {
            role: node.platform_role.clone(),
            text: text.to_owned(),
            is_focused: node.is_focused,
        };
        Self {
            id: identifier(surface.id),
            window_id: surface.window_id,
            scope: match surface.scope {
                SurfaceScope::Display => "display",
                SurfaceScope::Window => "window",
                SurfaceScope::App => "app",
            },
            app_name: surface.app_name.clone(),
            app_id: surface.app_id.clone(),
            title: surface.window_title.clone(),
            is_focused: surface.is_focused,
            display_id: surface.display_id,
            ocr_state,
            ocr_lines: surface
                .text
                .result()
                .map_or_else(Vec::new, |result| result.lines.iter().map(|line| line.text.clone()).collect()),
            ax_state,
            ax_texts: nodes
                .iter()
                .flat_map(|node| node.texts().into_iter().map(move |text| ax_text(node, text)))
                .collect(),
        }
    }
}

/// 契约里的标识一律是大写。评测拿它去 Hub 里找同一条感知数据。
pub fn identifier(id: Uuid) -> String {
    id.hyphenated().encode_upper(&mut Uuid::encode_buffer()).to_owned()
}

/// 封装好的一批在二进制里怎样排，以及封装的计数。
#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SealedShape {
    pub protobuf_bytes: usize,
    pub images: Vec<UploadShape>,
    pub report: SealReport,
    /// 封装（脱敏、L4 判定、涂黑、编码）的真实耗时。
    pub milliseconds: f64,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UploadShape {
    pub sha256: String,
    pub content_type: &'static str,
    pub bytes: usize,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SealReport {
    pub redactions: u32,
    pub withheld_texts: u32,
    pub truncated_ax_contents: u32,
    pub deferred_surfaces: u32,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Finished {
    pub windows: WindowStats,
    /// 触发循环得出的信号数，按种类分。
    pub signals: BTreeMap<&'static str, u64>,
    /// 每次文字识别的真实耗时。
    pub recognition_milliseconds: Vec<f64>,
    /// 接收画面用掉的时间：评测装置的开销，不是 Node 的。
    pub receiving_seconds: f64,
}

/// 采集器的计数，字段与评测里的 `WindowCaptureStats` 一一对应。
#[derive(Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowStats {
    pub batches: u64,
    pub skip_batches: u64,
    pub dropped_batches: u64,
    pub discarded_batches: u64,
    pub sink_failures: u64,
    pub window_surfaces: u64,
    pub windows_per_batch: Vec<u32>,
    pub ocr_fresh: u64,
    pub ocr_reused: u64,
    pub ocr_backlog: u64,
    pub ocr_deferred: u64,
    pub ocr_deferred_shared: u64,
    pub ocr_unrecoverable: u64,
    pub ocr_failed: u64,
    pub ax_fresh: u64,
    pub ax_reused: u64,
    pub ax_budget_skipped: u64,
    pub ax_unpaired: u64,
    pub ax_unavailable: u64,
    pub window_list_failures: u64,
    pub discarded_frames: u64,
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bytes(count: usize) -> Bytes {
        (0..count).map(|index| (index % 251) as u8).collect()
    }

    #[test]
    fn frames_survive_the_round_trip_back_to_back() {
        let mut stream = Vec::new();
        write_frame(&mut stream, b"{}", &[]).unwrap();
        write_frame(&mut stream, br#"{"a":1}"#, &[bytes(300_000), Bytes::new(), bytes(7)]).unwrap();
        let mut input = stream.as_slice();
        let first = read_frame(&mut input).unwrap().unwrap();
        assert_eq!((first.header.as_slice(), first.body.len()), (&b"{}"[..], 0));
        let second = read_frame(&mut input).unwrap().unwrap();
        assert_eq!(second.header, br#"{"a":1}"#);
        assert_eq!(second.body, [bytes(300_000), bytes(7)].concat());
        assert!(read_frame(&mut input).unwrap().is_none(), "the end between two frames is not an error");
    }

    #[test]
    fn a_stream_that_stops_inside_a_frame_or_lost_its_place_is_an_error() {
        let mut stream = Vec::new();
        write_frame(&mut stream, br#"{"a":1}"#, &[bytes(100)]).unwrap();
        for end in [1, 7, 8, 12, stream.len() - 1] {
            assert!(read_frame(&mut &stream[..end]).is_err(), "cut after {end} bytes");
        }
        let text = b"[WARN] something printed to the wrong place".as_slice();
        assert!(read_frame(&mut { text }).is_err(), "text is read as absurd lengths");
    }

    #[test]
    fn pixels_must_cover_the_announced_image() {
        let shape = ImageShape { width: 2, height: 3, stride: 12 };
        let mut body = bytes(36 + 5);
        let image = shape.take(&mut body).unwrap();
        assert_eq!((image.width(), image.height(), image.stride()), (2, 3, 12));
        assert_eq!((image.bytes(), body.len()), (&bytes(36)[..], 5), "the next image starts right after");
        assert!(shape.take(&mut body).is_none());
        assert!(ImageShape { width: 4, height: 3, stride: 12 }.take(&mut bytes(36)).is_none(), "rows overlap");
    }

    #[test]
    fn a_constructed_batch_keeps_everything_the_sealing_looks_at() {
        let input = br#"{"id":"0193F5C2-8B00-7000-8000-000000000001","timeMs":1766700000123,"monoTime":7,"trigger":"appSwitch",
            "idleSeconds":2,"keyIdleSeconds":5.5,"displays":[{"id":1,"bounds":{"x":0,"y":0,"width":1440,"height":900},
            "pixelWidth":2880,"pixelHeight":1800}],"surfaces":[{"id":"0193F5C2-8B00-7000-8000-000000000002","scope":"window",
            "displayId":1,"windowId":100,"appName":"Notes","appId":"com.apple.Notes","title":"Plan","isFocused":true,
            "text":{"reused":[{"text":"hello","confidence":0.5,"bounds":{"x":0.25,"y":0.5,"width":0.125,"height":0.0625}}]},
            "accessibility":{"fresh":{"elapsedMs":4,"nodes":[{"role":"AXTextArea","value":"draft","depth":2,"childCount":0,
            "isFocused":true,"frame":{"x":1,"y":2,"width":3,"height":4}}]}},
            "window":{"pid":501,"frame":{"x":0,"y":0,"width":800,"height":600},"layer":0,"zOrder":1,
            "visibleRegion":[{"x":0,"y":0,"width":400,"height":600}],"visibleFraction":0.5,"isUnchanged":true}}]}"#;
        let batch = serde_json::from_slice::<BatchInput>(input).unwrap().into_batch().unwrap();
        assert_eq!(batch.wall_time.as_millisecond(), 1_766_700_000_123);
        assert_eq!(
            (batch.trigger.kind, batch.idle_seconds, batch.key_idle_seconds),
            (TriggerKind::AppSwitch, Some(2.0), Some(5.5))
        );
        assert_eq!((batch.displays[0].pixel_width, batch.displays[0].bounds.width), (2880, 1440.0));
        let surface = &batch.surfaces[0];
        assert_eq!(surface.text.result().unwrap().lines[0].bounds, Some(UnitRect::new(0.25, 0.5, 0.125, 0.0625)));
        let node = &surface.accessibility.snapshot().unwrap().nodes[0];
        assert_eq!((node.editable, node.is_focused), (Some(EditableRole::TextArea), true));
        let window = surface.window.as_ref().unwrap();
        assert_eq!((window.z_order, window.visible_fraction, window.image_state), (1, 0.5, ImageState::Unchanged));

        let record = serde_json::to_value(BatchRecord::from(&batch)).unwrap();
        assert_eq!(record["id"], "0193F5C2-8B00-7000-8000-000000000001", "identifiers stay uppercase");
        assert_eq!(record["surfaces"][0]["ocrState"], "reused");
        assert_eq!(record["surfaces"][0]["axTexts"][0]["role"], "AXTextArea");
        assert_eq!(record["surfaces"][0]["axTexts"][0]["text"], "draft");
    }
}
