//! 凭据脱敏与 L4 规则。规格是一致性向量（`src/proto/conformance/textrules`），与 Hub（`src/hub/internal/textrules`）
//! 逐条相同：Hub 用同一套规则复检，两边不一致时，设备上的漏判要到服务器上才会被发现。
//!
//! 两件事分开：
//!
//! - **脱敏**（[`redact`]）认的是凭据本身的形态，命中的部分永久换掉，不留在任何地方。文字识别会把凭据读错，
//!   那些文字用 [`redact_recognized`]：在同一套规则之外多认一些。它只在设备上做，不属于一致性向量的规格；换掉之后
//!   的文字在 Hub 复检时没有别的发现。
//! - **L4**（[`L4Rules`]）认的是"这一行明显和凭据有关"，内容照常保存，但不发给云端模型。
//!
//! 封装与外发检查都经 [`PrivacyRules`] 使用它们：规则自己出错时，它给出最保守的结论。

mod exact;
mod l4;
mod mask;
mod misread;
mod redact;

use std::collections::BTreeSet;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;

pub use exact::ExactSecrets;
pub use l4::{L4_RULES_VERSION, L4Rules, is_accepted_with, is_credential_text};
pub use mask::{lines_to_mask, recognized_lines_to_mask};
use redact::redact_recognized_with;
pub use redact::{PLACEHOLDER, Redaction, redact, redact_recognized};

/// 脱敏规则的版本，随每个批次交给 Hub：低于 Hub 要求的批次会被拒绝。规则变了就加一。
pub const REDACTION_VERSION: u32 = 2;

/// 封装、事后识别与外发检查共用的一套规则：同一段内容在哪里检查，结论都相同。
///
/// 规则是代码，也可能有缺陷。某段内容让它出错（panic）时按最保守的结果处理：脱敏没有结果，L4 判定算作命中。
/// 损失只限于那一段内容——采集不会停下，也不会退回原文。
#[derive(Clone)]
pub struct PrivacyRules {
    l4: Arc<L4Rules>,
    redact: fn(&str) -> Redaction<'_>,
}

impl PrivacyRules {
    pub fn new(l4: L4Rules) -> Self {
        Self { l4: Arc::new(l4), redact }
    }

    pub fn l4_version(&self) -> &'static str {
        self.l4.version()
    }

    /// 凭据脱敏，用于准确的文字：标题、控件树、选中的文字。`None`：没有做成，这段文字不能保存，也不能外发。
    pub fn redact<'t>(&self, text: &'t str) -> Option<Redaction<'t>> {
        guarded(|| (self.redact)(text))
    }

    /// 同 [`Self::redact`]，用于识别出的文字，见 [`redact_recognized`]。
    pub fn redact_recognized<'t>(&self, text: &'t str, exact: &ExactSecrets) -> Option<Redaction<'t>> {
        guarded(|| redact_recognized_with(self.redact, text, exact))
    }

    /// L4 判定，见 [`L4Rules::is_prohibited`]。`text` 应当是脱敏之后的：判定看到的就是将要保存的内容。
    pub fn is_prohibited(&self, text: &str, app_id: Option<&str>) -> bool {
        guarded(|| self.l4.is_prohibited(text, app_id)).unwrap_or(true)
    }

    /// 从图像识别出的行里要整行涂黑的，见 [`recognized_lines_to_mask`]。`None`：没有判断出来，这张图像不能保存，也不能
    /// 外发。
    pub fn lines_to_mask<S: AsRef<str>>(&self, lines: &[S], exact: &ExactSecrets) -> Option<BTreeSet<usize>> {
        guarded(|| recognized_lines_to_mask(lines, exact))
    }

    /// 让脱敏在指定的内容上出错，用来检验"出错就不保存"。
    #[cfg(test)]
    pub(crate) fn with_redactor(redact: fn(&str) -> Redaction<'_>) -> Self {
        Self { redact, ..Self::default() }
    }
}

impl Default for PrivacyRules {
    fn default() -> Self {
        Self::new(L4Rules::default())
    }
}

/// 出错（panic）时没有结果。`work` 只读输入，中途退出不留下写了一半的状态。
pub(crate) fn guarded<T>(work: impl FnOnce() -> T) -> Option<T> {
    let result = catch_unwind(AssertUnwindSafe(work)).ok();
    if result.is_none() {
        // 不带 panic 的消息：它可能引用了正在处理的文字。
        tracing::error!("a privacy check failed; the content was withheld");
    }
    result
}
