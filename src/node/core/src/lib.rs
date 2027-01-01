//! Amai Node 的共享核心（ADR-0029，docs/node-architecture.md）。
//!
//! 这里是一台设备上的 Node 除系统调用与界面以外的全部逻辑：什么时候采集、哪些窗口不采集、怎样脱敏封装、
//! 怎样可靠地交给 Hub。系统能力经 [`platform`] 里的接口注入，核心不认识具体平台。
//!
//! 数据按"离用户的屏幕有多近"分成三段，类型不能混用：
//!
//! 1. [`capture`]：刚采到的，**未脱敏**。只存在于内存（与短期的原始缓冲），不写日志、不离开进程。
//! 2. [`sealed`]：脱敏、做过 L4 判定、图像已永久遮挡。可以落盘、可以发给 Hub。
//! 3. 契约消息（`amai_contract::hub`）：上传用的线格式。

pub mod agent;
pub mod ax;
pub mod blocking;
pub mod capture;
pub mod clock;
pub mod config;
pub mod control;
pub mod export;
mod files;
pub mod geometry;
pub mod hub;
pub mod image;
pub mod instance;
pub mod leftovers;
pub mod node;
pub mod outbox;
pub mod perception;
pub mod platform;
pub mod preferences;
pub mod rules;
pub mod seal;
pub mod sealed;
pub mod service;
pub mod update;
pub mod wire;
