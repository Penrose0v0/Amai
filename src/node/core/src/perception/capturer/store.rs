//! 把各屏的画面写进原始缓冲：分段里的一帧，加上索引里的一行。

use std::collections::{HashMap, HashSet};

use jiff::Timestamp;
use uuid::Uuid;

use super::shot::Screen;
use crate::capture::TriggerKind;
use crate::perception::fingerprint::ScreenFingerprint;
use crate::perception::spool::{FrameEvent, FrameRef, SpoolError, SpoolEvent, SpoolEventContent, SpoolWriter};
use crate::platform::FrontmostApp;

/// 一块显示器的上一帧。
pub(super) struct LastFrame {
    event_id: Uuid,
    fingerprint: ScreenFingerprint,
}

/// 写进索引的、这次采集里各屏相同的部分。
pub(super) struct FrameContext {
    pub wall_time: Timestamp,
    pub mono_time: u64,
    pub idle_seconds: f64,
    pub trigger: TriggerKind,
    pub focus_display_id: Option<u32>,
    pub app: Option<FrontmostApp>,
}

#[derive(Default)]
pub(super) struct Stored {
    pub frames: Vec<StoredFrame>,
    pub last_frames: HashMap<u32, LastFrame>,
    pub errors: Vec<SpoolError>,
    /// 画面写进去了、索引没有写成：事后找不到它们，这一次按失败处理。
    pub is_index_broken: bool,
}

pub(super) struct StoredFrame {
    pub event_id: Uuid,
    pub display_id: u32,
    pub reference: FrameRef,
    pub is_duplicate: bool,
}

impl FrameContext {
    /// 依次写入各屏。一块屏幕写不成不影响别的；中途作废时停下，已经写下的留着。
    pub fn store(
        self,
        screens: Vec<Screen>,
        mut last_frames: HashMap<u32, LastFrame>,
        writer: &mut SpoolWriter<'_>,
        is_current: &dyn Fn() -> bool,
    ) -> Stored {
        // 断开的显示器：收尾它的分段，忘掉它的上一帧。重新接上时从新的分段开始。
        let present: HashSet<u32> = screens.iter().map(|screen| screen.display_id).collect();
        writer.finish_other_segments(&present);
        last_frames.retain(|display_id, _| present.contains(display_id));

        let mut stored = Stored::default();
        for Screen { display_id, image, fingerprint } in screens {
            if !is_current() {
                break;
            }
            let reference = match writer.append_frame(display_id, &image, self.wall_time) {
                Ok(reference) => reference,
                Err(error) => {
                    stored.errors.push(error);
                    last_frames.remove(&display_id);
                    continue;
                }
            };
            let last = last_frames.get(&display_id);
            // 版式相同、文字却成片变化的（聊天、列表翻了页）不算同一屏。
            let same = last.filter(|last| last.fingerprint.is_same_screen(&fingerprint));
            let frame = FrameEvent {
                frame: reference.clone(),
                display_id,
                focus_display_id: self.focus_display_id,
                app_name: self.app.as_ref().and_then(|app| app.name.clone()),
                app_id: self.app.as_ref().and_then(|app| app.app_id.clone()),
                trigger: self.trigger,
                layout_hash: fingerprint.layout_hash(),
                change_distance: last.map(|last| last.fingerprint.layout_distance(&fingerprint)),
                duplicate_of: same.map(|same| same.event_id),
            };
            let is_duplicate = frame.duplicate_of.is_some();
            let event = SpoolEvent {
                id: Uuid::new_v4(),
                wall_time: self.wall_time,
                mono_time: self.mono_time,
                idle_seconds: Some(self.idle_seconds),
                content: SpoolEventContent::Frame(frame),
            };
            if let Err(error) = writer.append_event(&event) {
                stored.errors.push(error);
                stored.is_index_broken = true;
                break;
            }
            stored.frames.push(StoredFrame { event_id: event.id, display_id, reference, is_duplicate });
            last_frames.insert(display_id, LastFrame { event_id: event.id, fingerprint });
        }
        Stored { last_frames, ..stored }
    }
}
