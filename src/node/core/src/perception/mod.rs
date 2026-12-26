//! 感知逻辑：什么时候采集、采哪些窗口、怎样交给封装。系统调用都经 [`crate::platform`]。

pub mod fingerprint;
pub mod privacy;
pub mod spool;
pub mod windows;
