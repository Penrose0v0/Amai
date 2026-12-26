//! Amai Node 的外壳（docs/node-architecture.md §5）：窗口、菜单栏或托盘、快捷键、助手面板、登录启动、升级。
//!
//! 外壳不含业务。状态、数据与助手都在核心里，经 [`node::Node`] 使用；核心需要系统界面时经 [`node::ShellActions`]。
//! 界面是随应用打包的网页，只能经 [`bridge`] 的两个命令与一个图像协议到达核心。

pub mod bridge;
pub mod hot_key;
pub mod node;
pub mod strings;
