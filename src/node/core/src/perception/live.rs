//! STUB（合并触发调度任务时替换）
use bytes::Bytes;
use jiff::Timestamp;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ScreenScope { Desktop, FocusedWindow }

#[derive(Clone, Debug)]
pub struct ScreenImage { pub jpeg: Bytes, pub fingerprint: u64, pub scope: ScreenScope, pub captured_at: Timestamp, pub reused_background_frame: bool }

#[derive(Clone, PartialEq)]
pub struct FocusSnapshot {
    pub app_name: Option<String>, pub app_id: Option<String>, pub pid: Option<u32>, pub window_title: Option<String>,
    pub selected_text: Option<String>, pub selection_is_copied: bool, pub accessibility_granted: bool, pub captured_at: Timestamp,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RecentTextSource { Ocr, Accessibility }

#[derive(Clone, PartialEq)]
pub struct RecentTextState {
    pub first_seen: Timestamp, pub last_seen: Timestamp, pub app_name: Option<String>, pub window_title: Option<String>,
    pub text: String, pub source: RecentTextSource,
}

#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
pub enum LiveContextError {
    #[error("blocked: {0}")] Blocked(String),
    #[error("denied")] ScreenRecordingDenied,
    #[error("unavailable: {0}")] Unavailable(String),
}
