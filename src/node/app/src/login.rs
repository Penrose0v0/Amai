//! 登录时自动打开。登记由系统保存（系统设置里看得到，也能在那里关掉），这里不另存一份：每次都重新读，以系统里的为准。

#[cfg(target_os = "macos")]
#[path = "login/macos.rs"]
mod system;
#[cfg(windows)]
#[path = "login/windows.rs"]
mod system;

pub(crate) use system::{LoginItem, open_settings};
