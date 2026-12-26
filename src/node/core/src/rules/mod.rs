//! 凭据脱敏与 L4 规则。规格是一致性向量（`src/proto/conformance/textrules`），与 Hub（`src/hub/internal/textrules`）
//! 逐条相同：Hub 用同一套规则复检，两边不一致时，设备上的漏判要到服务器上才会被发现。
//!
//! 两件事分开：
//!
//! - **脱敏**（[`redact`]）认的是凭据本身的形态，命中的部分永久换掉，不留在任何地方。
//! - **L4**（[`L4Rules`]）认的是"这一行明显和凭据有关"，内容照常保存，但不发给云端模型。

mod l4;
mod mask;
mod redact;

pub use l4::{L4_RULES_VERSION, L4Rules, is_credential_text};
pub use mask::lines_to_mask;
pub use redact::{PLACEHOLDER, Redaction, redact};

/// 脱敏规则的版本，随每个批次交给 Hub：低于 Hub 要求的批次会被拒绝。规则变了就加一。
pub const REDACTION_VERSION: u32 = 2;
