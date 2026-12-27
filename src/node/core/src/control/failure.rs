//! 操作没有做成的原因。

use std::borrow::Cow;

use amai_contract::hub;

pub(super) use hub::DeviceFailureReason as Reason;

/// `message` 是给 Agent 看的一句英文，不含屏幕上的内容、命令与路径。
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Failure {
    pub reason: Reason,
    pub message: Cow<'static, str>,
}

impl Failure {
    pub fn new(reason: Reason, message: impl Into<Cow<'static, str>>) -> Self {
        Self { reason, message: message.into() }
    }

    /// 参数不对、系统没有做成等，没有更具体的类别。
    pub fn other(message: impl Into<Cow<'static, str>>) -> Self {
        Self::new(Reason::Unspecified, message)
    }

    pub fn blocked(message: impl Into<Cow<'static, str>>) -> Self {
        Self::new(Reason::Blocked, message)
    }

    pub fn not_found(message: impl Into<Cow<'static, str>>) -> Self {
        Self::new(Reason::NotFound, message)
    }

    pub fn stale(message: &'static str) -> Self {
        Self::new(Reason::StaleScreenshot, message)
    }
}

impl From<Failure> for hub::DeviceFailure {
    fn from(failure: Failure) -> Self {
        Self { reason: failure.reason.into(), message: failure.message.into_owned(), ..Default::default() }
    }
}
