//! 与 Hub 通信的失败，分三类：Hub 的结论、没有得到结论、设备认证。
//!
//! 分开是因为处理方式不同：Hub 说"不行"时重试没有用；没有得到结论时过一会儿再试，记录先留在本机；
//! 认证失败要用户重新配对。错误里只有类别与 Hub 写的固定文字，没有地址、令牌、密钥或用户内容。

use std::error::Error as StdError;
use std::io;

use connectrpc::{ConnectError, ErrorCode};
use http::StatusCode;

/// Hub 拒绝了一次调用。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HubCallError {
    pub code: ErrorCode,
    /// 只有普通 HTTP 端点（图像、管理）的失败才有。
    pub http_status: Option<u16>,
    /// Hub 写的说明：字段名、标识或原因类别。日志里仍然只写错误码。
    pub message: String,
}

impl std::fmt::Display for HubCallError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "the hub rejected the call: {}", self.code.as_str())?;
        match self.http_status {
            Some(status) => write!(f, " (HTTP {status})"),
            None => Ok(()),
        }
    }
}

impl StdError for HubCallError {}

impl HubCallError {
    /// 普通 HTTP 端点的失败：响应体是 `{"error": "<类别>"}`，读不出来时按状态码。
    pub fn from_http(status: StatusCode, body: &[u8]) -> Self {
        #[derive(serde::Deserialize)]
        struct Body {
            #[serde(alias = "error")]
            code: Option<String>,
            message: Option<String>,
        }
        let (category, message) = match serde_json::from_slice::<Body>(body) {
            Ok(body) => (body.code, body.message),
            Err(_) => (None, None),
        };
        let code = category.as_deref().and_then(|name| name.parse().ok()).unwrap_or(match status.as_u16() {
            400 => ErrorCode::InvalidArgument,
            401 => ErrorCode::Unauthenticated,
            403 => ErrorCode::PermissionDenied,
            404 => ErrorCode::NotFound,
            408 => ErrorCode::DeadlineExceeded,
            409 => ErrorCode::Aborted,
            412 => ErrorCode::FailedPrecondition,
            413 | 431 => ErrorCode::ResourceExhausted,
            429 | 502 | 503 | 504 => ErrorCode::Unavailable,
            501 => ErrorCode::Unimplemented,
            _ => ErrorCode::Unknown,
        });
        Self { code, http_status: Some(status.as_u16()), message: message.or(category).unwrap_or_default() }
    }
}

/// 没有得到 Hub 的结论。
#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
pub enum HubTransportError {
    #[error("cannot reach the hub: {0}")]
    Unreachable(io::ErrorKind),
    /// 对方出示的不是固定的那张证书：不是这个 Hub，或 Hub 换了身份。请求没有发出，重试也不会好。
    #[error("the hub presented another certificate")]
    IdentityMismatch,
    #[error("the connection closed before the response was complete")]
    Closed,
    #[error("the call timed out")]
    TimedOut,
    #[error("malformed response: {0}")]
    Malformed(&'static str),
}

/// 设备身份与登录的失败。
#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
pub enum HubAuthError {
    /// 读不到本机的引导令牌：Hub 没有运行过、数据目录不对或权限不够。
    #[error("the local token is unavailable: {0}")]
    LocalTokenUnavailable(&'static str),
    /// 没有配对过，也没有可用的配对方式。
    #[error("this device is not paired")]
    NotPaired,
    /// 系统的凭据存储读写失败，或存着的内容不是设备身份。
    #[error("device key: {0}")]
    KeyStore(String),
    /// 配对或登录被 Hub 拒绝。
    #[error("device rejected: {0}")]
    Rejected(HubCallError),
}

#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
pub enum HubError {
    #[error(transparent)]
    Call(#[from] HubCallError),
    #[error(transparent)]
    Transport(#[from] HubTransportError),
    #[error(transparent)]
    Auth(#[from] HubAuthError),
}

impl HubError {
    /// Hub 给出的错误码；没有得到结论时为 `None`。
    pub fn code(&self) -> Option<ErrorCode> {
        match self {
            Self::Call(error) | Self::Auth(HubAuthError::Rejected(error)) => Some(error.code),
            Self::Transport(_) | Self::Auth(_) => None,
        }
    }

    /// Hub 不再接受这台设备（被吊销，或 Hub 的数据换过），或者这台设备没有配对过：要重新配对，重试没有用。
    pub fn needs_pairing(&self) -> bool {
        match self {
            Self::Auth(HubAuthError::NotPaired) => true,
            Self::Call(error) | Self::Auth(HubAuthError::Rejected(error)) => error.code == ErrorCode::Unauthenticated,
            Self::Transport(_) | Self::Auth(_) => false,
        }
    }

    /// 暂时的失败：过一会儿再试可能就好了。
    pub fn is_transient(&self) -> bool {
        match self {
            Self::Transport(error) => *error != HubTransportError::IdentityMismatch,
            Self::Call(error) | Self::Auth(HubAuthError::Rejected(error)) => matches!(
                error.code,
                ErrorCode::Unavailable
                    | ErrorCode::ResourceExhausted
                    | ErrorCode::DeadlineExceeded
                    | ErrorCode::Aborted
                    | ErrorCode::Internal
                    | ErrorCode::Unknown
            ),
            Self::Auth(HubAuthError::LocalTokenUnavailable(_) | HubAuthError::KeyStore(_)) => true,
            Self::Auth(HubAuthError::NotPaired) => false,
        }
    }
}

/// 契约客户端（connectrpc）给出的错误。它把传输层的失败包成 `unavailable` 或 `internal`，原来的错误在 `source` 里：
/// 取出来，不把"连不上"当成 Hub 的结论。
impl From<ConnectError> for HubError {
    fn from(error: ConnectError) -> Self {
        let mut cause = error.source();
        while let Some(source) = cause {
            if let Some(found) = source.downcast_ref::<HubError>() {
                return found.clone();
            }
            if let Some(found) = source.downcast_ref::<HubTransportError>() {
                return Self::Transport(found.clone());
            }
            cause = source.source();
        }
        // 本机的计时器先到：没有响应头。Hub 自己报的超时有响应头，是它的结论。
        if error.code == ErrorCode::DeadlineExceeded && error.response_headers().is_empty() {
            return Self::Transport(HubTransportError::TimedOut);
        }
        Self::Call(HubCallError { code: error.code, http_status: None, message: error.message.unwrap_or_default() })
    }
}

/// 交给契约客户端，或由 Node 原样答复给界面。
impl From<HubError> for ConnectError {
    fn from(error: HubError) -> Self {
        let code = match &error {
            HubError::Call(call) => call.code,
            HubError::Transport(HubTransportError::TimedOut) => ErrorCode::DeadlineExceeded,
            HubError::Transport(HubTransportError::Malformed(_)) => ErrorCode::Internal,
            HubError::Transport(_) => ErrorCode::Unavailable,
            HubError::Auth(_) => ErrorCode::Unauthenticated,
        };
        let message = match &error {
            HubError::Call(call) => call.message.clone(),
            other => other.to_string(),
        };
        Self::new(code, message).with_source(error)
    }
}

/// 沿着原因链找到 I/O 错误的类别。各层库的错误文字里有地址，只留类别。
pub(super) fn io_kind(error: &(dyn StdError + 'static)) -> io::ErrorKind {
    let mut cause = Some(error);
    while let Some(current) = cause {
        if let Some(found) = current.downcast_ref::<io::Error>() {
            return found.kind();
        }
        cause = current.source();
    }
    io::ErrorKind::Other
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plain_http_failures_use_the_category_and_fall_back_to_the_status() {
        let named = HubCallError::from_http(StatusCode::NOT_FOUND, br#"{"error":"not_found"}"#);
        assert_eq!((named.code, named.http_status), (ErrorCode::NotFound, Some(404)));
        // 类别不是 Connect 的错误码：留在说明里，错误码按状态。
        let image = HubCallError::from_http(StatusCode::BAD_REQUEST, br#"{"error":"sha256_mismatch"}"#);
        assert_eq!((image.code, image.message.as_str()), (ErrorCode::InvalidArgument, "sha256_mismatch"));
        let busy = HubCallError::from_http(StatusCode::SERVICE_UNAVAILABLE, b"busy");
        assert_eq!((busy.code, busy.message.as_str()), (ErrorCode::Unavailable, ""));
    }

    #[test]
    fn connect_errors_give_back_the_transport_failure_they_wrap() {
        let mismatch = HubError::from(HubTransportError::IdentityMismatch);
        assert_eq!(HubError::from(ConnectError::from(mismatch.clone())), mismatch);
        let wrapped = ConnectError::internal("failed to read the body").with_source(HubTransportError::Closed);
        assert_eq!(HubError::from(wrapped), HubTransportError::Closed.into());
        let local = ConnectError::deadline_exceeded("client-side deadline exceeded");
        assert_eq!(HubError::from(local), HubTransportError::TimedOut.into());
        let mut headers = http::HeaderMap::new();
        headers.insert("content-type", http::HeaderValue::from_static("application/json"));
        let remote = ConnectError::deadline_exceeded("deadline exceeded").with_headers(headers);
        assert_eq!(HubError::from(remote).code(), Some(ErrorCode::DeadlineExceeded));
    }

    #[test]
    fn a_revoked_device_needs_pairing_and_an_unreachable_hub_does_not() {
        let rejected = HubCallError { code: ErrorCode::Unauthenticated, http_status: None, message: String::new() };
        assert!(HubError::from(HubAuthError::Rejected(rejected.clone())).needs_pairing());
        assert!(HubError::from(rejected).needs_pairing());
        assert!(HubError::from(HubAuthError::NotPaired).needs_pairing());
        let unreachable = HubError::from(HubTransportError::Unreachable(io::ErrorKind::ConnectionRefused));
        assert!(!unreachable.needs_pairing() && unreachable.is_transient());
        assert!(!HubError::from(HubTransportError::IdentityMismatch).is_transient());
    }
}
