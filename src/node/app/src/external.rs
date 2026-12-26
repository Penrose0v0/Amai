//! 打开应用之外的东西：文件夹、文件所在的位置、网页。

#[cfg(target_os = "macos")]
#[path = "external/macos.rs"]
mod system;
#[cfg(windows)]
#[path = "external/windows.rs"]
mod system;

pub(crate) use system::{open_url, reveal};
