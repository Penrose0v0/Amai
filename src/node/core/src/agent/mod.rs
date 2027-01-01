//! Amai Agent 的客户端（ADR-0030）。它的接口在 amai-agent 的 docs/api.md。
//!
//! - [`Agent`]：界面看到的 Agent——连着没有、它的设置、正在执行的各轮，以及面板里的一段对话。
//! - [`AgentClient`]：普通请求；对话经常驻连接，由 [`Agent`] 维持。
//! - [`Pairing`]：与另一台机器上的配对；[`BackendSetup`]：在它那台机器上安装、登录执行层。
//! - [`LocalAgent`]：装在这台设备上的那一份：安装、更新、停止。
//!
//! 对话属于 Agent：断线、换到别的对话、退出应用都不影响正在执行的一轮。

mod client;
mod conversation;
mod endpoint;
mod link;
mod local;
mod pairing;
mod setup;
mod socket;
mod state;
#[cfg(feature = "testing")]
pub mod testing;
mod turn;
pub mod types;

pub use client::AgentClient;
pub use conversation::{Chat, Exchange, ExchangeStatus, NewFile, Outgoing, SendError};
pub use endpoint::{AgentEndpoint, AgentError, DEFAULT_PORT, Token};
pub use link::Timing;
pub use local::{LocalAgent, LocalAgentError};
pub use pairing::{Paired, Pairing};
pub use setup::{BackendSetup, LoginPage, SetupStep};
pub use state::{Agent, AgentStatus, Answering, Question};
pub use turn::{Part, Turn};
pub use types::{Attachment, Image};
