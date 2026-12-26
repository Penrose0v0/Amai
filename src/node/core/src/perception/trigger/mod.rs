//! 什么时候采集：把用户的操作、窗口的切换与定时变成一次次"采集一次"。
//!
//! 规则分在两处纯逻辑里：[`detector`] 判断发生了什么，[`scheduler`] 决定什么时候采。[`TriggerLoop`] 只负责按时推动它们，
//! 再把请求交给采集侧。

mod detector;
#[cfg(test)]
mod fixtures;
mod look;
mod run;
mod scheduler;

pub use detector::DetectorConfig;
pub use run::{
    CaptureHandler, LookHandler, TriggerConfig, TriggerConfigError, TriggerInputs, TriggerLoop, TriggerMode,
    TriggerStats,
};
pub use scheduler::{CaptureFeedback, CaptureRequest, SchedulerConfig, SchedulerStats};
