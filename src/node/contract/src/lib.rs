//! 契约的 Rust 一侧：`amai.v1`（Hub 与 Node 之间）与 `amai.node.v1`（界面与 Node 之间）。
//!
//! 生成的代码，来源见 `build.rs`。
#![allow(clippy::all)]

include!(concat!(env!("OUT_DIR"), "/contract.rs"));

pub use amai::node::v1 as node;
pub use amai::v1 as hub;
