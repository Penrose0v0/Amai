//! 感知逻辑：什么时候采集、采哪些窗口、怎样交给封装。系统调用都经 [`crate::platform`]。

pub mod capturer;
pub mod coordinator;
pub mod extraction;
pub mod fingerprint;
pub mod heavy_work;
pub mod interaction;
pub mod live;
pub mod power;
pub mod privacy;
mod recent;
pub mod spool;
pub mod system_state;
pub mod trigger;
pub mod windows;
