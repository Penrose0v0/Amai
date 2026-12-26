//! 到 Hub 的连接：端点与指纹固定、登录、配对、连接监视、本机 Hub 的监管。
//!
//! 使用的一方从这里拿到一个 [`HubClient`]，不关心 Hub 在同一台设备上还是在别处：
//!
//! - 同机：`HubEndpoint::UnixSocket` + [`auth::DeviceKeyAuthenticator`]（`Enrollment::Local`，自动登记）。
//! - 其他设备上的 Hub：先用 [`pairing::HubJoin`] 配对一次，之后是 `HubEndpoint::Remote` +
//!   [`auth::DeviceKeyAuthenticator`]（`Enrollment::None`），用 [`monitor::ConnectionMonitor`] 看连接的状态。

pub mod admin;
pub mod auth;
pub mod client;
mod connection;
pub mod endpoint;
pub mod errors;
pub mod keys;
pub mod location;
pub mod mcp_tokens;
pub mod monitor;
pub mod pairing;
mod permits;
pub mod ready_sync;
pub mod remote;
pub mod settings_mirror;
pub mod supervisor;
#[cfg(feature = "testing")]
pub mod testing;

pub use client::HubClient;
pub use connection::HubBody;
pub use endpoint::HubEndpoint;
pub use errors::HubError;
pub use permits::Priority;

/// 这个 Node 说的协议版本（`Amai-Protocol-Version`，session.proto）。
pub const PROTOCOL_VERSION: i32 = 1;

/// 能接受的最低 Hub 协议版本。
pub const MIN_HUB_PROTOCOL_VERSION: i32 = 1;
