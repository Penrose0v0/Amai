//! 平台适配层：`amai_node_core::platform` 里各接口在 macOS 与 Windows 上的实现。
//!
//! 只取数据，不做决定（见接口的约定）。两个平台各在自己的模块里，互不引用。

#[cfg(target_os = "macos")]
pub mod macos;
#[cfg(windows)]
pub mod windows;

use std::path::PathBuf;

#[cfg(target_os = "macos")]
pub use macos::{device, instance, own_app_id, platform, preferences, uid};
#[cfg(windows)]
pub use windows::{device, instance, own_app_id, platform, preferences, uid};

/// 与这个程序装在一起的 `amai-hub`。这个程序是经符号链接启动的时，看它真正所在的位置。
pub fn bundled_hub() -> PathBuf {
    let own = std::env::current_exe().and_then(|path| path.canonicalize()).unwrap_or_default();
    own.with_file_name(if cfg!(windows) { "amai-hub.exe" } else { "amai-hub" })
}
