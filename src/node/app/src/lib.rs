//! Amai Node 的外壳（docs/node-architecture.md §5）：窗口、菜单栏或托盘、快捷键、助手面板、登录启动、升级。
//!
//! 外壳不含业务。状态、数据与助手都在核心里，经 [`node::Node`] 使用；核心需要系统界面时经 [`node::Shell`]。
//! 界面是随应用打包的网页，只能经 [`bridge`] 的两个命令与一个图像协议到达核心。

mod actions;
mod app;
pub mod bridge;
mod core_node;
#[cfg(any(test, feature = "demo"))]
pub mod demo;
mod dialogs;
mod external;
#[cfg(target_os = "macos")]
mod floating;
mod follow;
pub mod hot_key;
mod lifecycle;
pub mod logging;
mod login;
#[cfg(target_os = "macos")]
mod macos;
pub mod menu;
pub mod node;
mod pages;
mod panel;
mod panics;
#[cfg(windows)]
mod placement;
mod single_instance;
mod startup;
pub mod strings;
#[cfg(windows)]
mod system_window;
pub mod tray;
pub mod update;
mod verify;
#[cfg(windows)]
mod webview2;
#[cfg(windows)]
mod win32;
#[cfg(target_os = "macos")]
mod window_requests;

pub use app::{Options, RunError, run};
pub use core_node::CoreNode;
pub use panics::record_only_where;
#[cfg(windows)]
pub use single_instance::quit_running;
pub use startup::explain;
pub use verify::{Verification, without_screen};

/// 配置、权限与随应用打包的页面。
pub(crate) fn context<R: tauri::Runtime>() -> tauri::Context<R> {
    tauri::generate_context!()
}
