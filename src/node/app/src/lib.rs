//! Amai Node 的外壳（docs/node-architecture.md §5）：窗口、菜单栏或托盘、快捷键、助手面板、登录启动、升级。
//!
//! 外壳不含业务。状态、数据与助手都在核心里，经 [`node::Node`] 使用；核心需要系统界面时经 [`node::Shell`]。
//! 界面是随应用打包的网页，只能经 [`bridge`] 的两个命令与一个图像协议到达核心。

pub mod bridge;
#[cfg(any(test, feature = "demo"))]
pub mod demo;
pub mod hot_key;
#[cfg(target_os = "macos")]
mod macos;
pub mod menu;
pub mod node;
pub mod strings;
pub mod tray;
pub mod update;
#[cfg(windows)]
mod win32;

/// 配置、权限与随应用打包的页面。
pub(crate) fn context<R: tauri::Runtime>() -> tauri::Context<R> {
    tauri::generate_context!()
}
