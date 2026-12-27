//! Agent 在哪里、怎样连上它，以及会怎样失败（amai-agent 的 docs/api.md「谁能访问」）。

use std::fmt;
use std::io;
use std::path::PathBuf;
use std::time::Duration;

use tokio::net::TcpStream;

use super::types::Problem;
use crate::hub::endpoint::{HubIo, RemoteHubAddress, dial_pinned};
use crate::hub::errors::HubTransportError;

/// 另一台机器上的 Agent 的地址没有写端口时用它。
pub const DEFAULT_PORT: u16 = 7718;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);

/// 访问 Agent 的令牌。不出现在日志与调试输出里。
#[derive(Clone, PartialEq, Eq)]
pub struct Token(String);

impl Token {
    pub fn new(token: impl Into<String>) -> Self {
        Self(token.into())
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Debug for Token {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Token(…)")
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AgentEndpoint {
    /// 这台设备上的 Agent：只监听本机地址，明文 HTTP。令牌在它的数据目录里，只有当前用户能读，每次用时读取。
    Local { port: u16, token_file: PathBuf },
    /// 另一台机器上的 Agent：TLS 1.3，固定配对时确认过的证书。令牌由这台设备生成、配对时登记（[`super::pairing`]）。
    Remote { address: RemoteHubAddress, token: Token },
}

impl AgentEndpoint {
    pub(super) async fn token(&self) -> Result<Token, AgentError> {
        match self {
            Self::Remote { token, .. } => Ok(token.clone()),
            Self::Local { token_file, .. } => {
                let text = tokio::fs::read_to_string(token_file).await;
                let text = text.map_err(|_| AgentError::Unreachable("no token file"))?;
                Ok(Token::new(text.trim()))
            }
        }
    }

    /// `Host` 头与 WebSocket 地址里的主机部分。
    pub(super) fn authority(&self) -> String {
        match self {
            Self::Local { port, .. } => format!("127.0.0.1:{port}"),
            Self::Remote { address, .. } => address.address.to_string(),
        }
    }

    pub(super) async fn dial(&self) -> Result<Box<dyn HubIo>, AgentError> {
        match self {
            Self::Local { port, .. } => {
                let connected = tokio::time::timeout(CONNECT_TIMEOUT, TcpStream::connect(("127.0.0.1", *port))).await;
                let stream = connected.map_err(|_| AgentError::Unreachable("timed out"))?;
                let stream = stream.map_err(|error| HubTransportError::Unreachable(error.kind()))?;
                // 一条消息就是一次写入，不必攒着。设不了只是慢一点。
                let _ = stream.set_nodelay(true);
                Ok(Box::new(stream))
            }
            Self::Remote { address, .. } => Ok(dial_pinned(address).await?),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
pub enum AgentError {
    /// 连不上，或中途断开：Agent 没有运行、那台机器不在线、网络不通。
    #[error("cannot reach the agent: {0}")]
    Unreachable(&'static str),
    /// 对方出示的证书不是配对时的那一张。
    #[error("the agent presented another certificate")]
    IdentityMismatch,
    /// 令牌无效：这台设备已经从 Agent 上移除，要重新配对。
    #[error("the agent does not accept this device")]
    Unauthorized,
    /// 现在没有连接，请求没有发出。
    #[error("not connected to the agent")]
    NotConnected,
    /// Agent 拒绝了请求。说明里可能有路径一类的内容，显示时只有类别。
    #[error("the agent refused: {}", .0.code)]
    Refused(Problem),
    #[error("cannot read the agent's {0}")]
    Malformed(&'static str),
    /// 配对：地址的格式不对。
    #[error("not an address")]
    InvalidAddress,
    /// 配对：对方接受了验证码，却证明不了自己也知道它。
    #[error("the agent could not prove its identity")]
    NotVerified,
    /// 配对：验证码不对。
    #[error("wrong code, {attempts_left} attempts left")]
    WrongCode { attempts_left: u32 },
}

impl AgentError {
    /// 重新配对之前，等也没有用。
    pub fn needs_pairing(&self) -> bool {
        matches!(self, Self::Unauthorized | Self::IdentityMismatch)
    }

    /// Agent 拒绝时给出的类别。
    pub fn code(&self) -> Option<&str> {
        match self {
            Self::Refused(problem) => Some(&problem.code),
            _ => None,
        }
    }
}

impl From<HubTransportError> for AgentError {
    fn from(error: HubTransportError) -> Self {
        match error {
            HubTransportError::IdentityMismatch => Self::IdentityMismatch,
            HubTransportError::Malformed(what) => Self::Malformed(what),
            HubTransportError::Unreachable(io::ErrorKind::ConnectionRefused) => Self::Unreachable("connection refused"),
            HubTransportError::Unreachable(_) => Self::Unreachable("connection failed"),
            HubTransportError::Closed => Self::Unreachable("closed"),
            HubTransportError::TimedOut => Self::Unreachable("timed out"),
        }
    }
}
