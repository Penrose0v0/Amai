//! 原始缓冲的索引：每天一个 `events.jsonl`，一行记录一块显示器上的一次采集。
//!
//! 只用来在删除时间段时找出要删的分段，以及排查问题；识别与上传走 [`crate::capture::CaptureBatch`]，不读它。
//! 字段名与整秒的时刻是已有的磁盘格式：同一个缓冲目录，升级或退回之后两边都读得懂。

use std::fs::{File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::Path;

use jiff::Timestamp;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use super::FrameRef;
use crate::capture::TriggerKind;
use crate::perception::privacy::SkipReason;

#[derive(Clone, Debug)]
pub struct SpoolEvent {
    pub id: Uuid,
    pub wall_time: Timestamp,
    pub mono_time: u64,
    /// 距上次输入的秒数。
    pub idle_seconds: Option<f64>,
    pub content: SpoolEventContent,
}

#[derive(Clone, Debug)]
pub enum SpoolEventContent {
    Frame(FrameEvent),
    /// 只留占位与原因：不含应用与窗口信息，看不出被排除的应用在什么时段出现过。
    Skipped(SkipReason),
}

/// 写进分段的一帧。
#[derive(Clone)]
pub struct FrameEvent {
    pub frame: FrameRef,
    pub display_id: u32,
    /// 有多块显示器时，用户正在操作的那一块。
    pub focus_display_id: Option<u32>,
    pub app_name: Option<String>,
    pub app_id: Option<String>,
    pub trigger: TriggerKind,
    pub layout_hash: u64,
    /// 与这块显示器上一帧的版式距离，0–64。第一帧没有。
    pub change_distance: Option<u32>,
    /// 与此前哪一帧是同一屏。
    pub duplicate_of: Option<Uuid>,
}

/// 不带应用名。
impl std::fmt::Debug for FrameEvent {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "FrameEvent({} of display {})", self.frame, self.display_id)
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Line<'a> {
    id: Uuid,
    kind: &'static str,
    metadata: Metadata<'a>,
    mono_time: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    payload_ref: Option<&'a str>,
    sensitivity: &'static str,
    source: &'static str,
    /// 整秒：另一端的解码器不接受小数。
    wall_time: Timestamp,
}

#[derive(Default, Serialize)]
#[serde(rename_all = "camelCase")]
struct Metadata<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    app: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    bundle_id: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    change_distance: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    display_id: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    duplicate_of: Option<Uuid>,
    #[serde(skip_serializing_if = "Option::is_none")]
    focus_display_id: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    frame_index: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    idle_seconds: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    image_hash: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    skip_reason: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    trigger: Option<&'static str>,
}

impl SpoolEvent {
    /// 带换行的一行。
    pub(super) fn to_line(&self) -> Vec<u8> {
        let (payload_ref, sensitivity, metadata) = match &self.content {
            SpoolEventContent::Skipped(reason) => {
                let metadata = Metadata {
                    idle_seconds: self.idle_seconds,
                    skip_reason: Some(reason.as_str()),
                    ..Default::default()
                };
                (None, "skipped", metadata)
            }
            SpoolEventContent::Frame(frame) => {
                let metadata = Metadata {
                    app: frame.app_name.as_deref(),
                    bundle_id: frame.app_id.as_deref(),
                    change_distance: frame.change_distance,
                    display_id: Some(frame.display_id),
                    duplicate_of: frame.duplicate_of,
                    focus_display_id: frame.focus_display_id,
                    frame_index: Some(frame.frame.index),
                    idle_seconds: self.idle_seconds,
                    image_hash: Some(format!("{:x}", frame.layout_hash)),
                    skip_reason: None,
                    trigger: Some(frame.trigger.as_str()),
                };
                (Some(frame.frame.segment.as_str()), "normal", metadata)
            }
        };
        let line = Line {
            id: self.id,
            kind: "screenFrame",
            metadata,
            mono_time: self.mono_time,
            payload_ref,
            sensitivity,
            source: "screen",
            wall_time: Timestamp::from_second(self.wall_time.as_second()).unwrap_or(self.wall_time),
        };
        let mut bytes = serde_json::to_vec(&line).expect("the line has only plain fields");
        bytes.push(b'\n');
        bytes
    }
}

/// 删除时间段时从一行里要知道的。其余字段不看，别的版本写下的行也读得懂。
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct IndexEntry {
    pub(super) wall_time: Timestamp,
    pub(super) payload_ref: Option<String>,
}

/// 追加一行。上次写到一半就退出会留下没有换行的半行，直接接着写，新的一行就和它粘在一起、两行都读不出来：
/// 先补上换行，让损坏只限于那半行。
pub(super) fn append_line(path: &Path, line: &[u8]) -> io::Result<()> {
    let mut file = OpenOptions::new().create(true).read(true).append(true).open(path)?;
    if !ends_with_newline(&mut file)? {
        file.write_all(b"\n")?;
    }
    file.write_all(line)
}

fn ends_with_newline(file: &mut File) -> io::Result<bool> {
    if file.seek(SeekFrom::End(0))? == 0 {
        return Ok(true);
    }
    file.seek(SeekFrom::End(-1))?;
    let mut last = [0];
    file.read_exact(&mut last)?;
    Ok(last == *b"\n")
}
