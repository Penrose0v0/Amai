//! 平台适配层：`amai_node_core::platform` 里各接口在 macOS 与 Windows 上的实现。
//!
//! 只取数据，不做决定（见接口的约定）。两个平台各在自己的模块里，互不引用。

#[cfg(target_os = "macos")]
pub mod macos;
#[cfg(windows)]
pub mod windows;

#[cfg(target_os = "macos")]
pub use macos::{device, instance, own_app_id, platform, preferences};
