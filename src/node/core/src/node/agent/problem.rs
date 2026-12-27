//! 没有做成的原因怎样交给界面：类别与 Agent 自己的说明，句子由界面给出。

use amai_contract::node::{AgentProblem, AgentProblemKind as Kind};

use crate::agent::types::Problem;
use crate::agent::{AgentError, LocalAgentError};
use crate::hub::errors::HubError;
use crate::hub::ready_sync::SyncError;
use crate::platform::SecretStoreError;
use crate::preferences::PreferenceError;

/// 日志里只写它的 `Display`：不含 Agent 给出的说明，那里可能有路径。
#[derive(Debug, thiserror::Error)]
pub enum Failure {
    #[error(transparent)]
    Agent(#[from] AgentError),
    #[error(transparent)]
    Local(#[from] LocalAgentError),
    #[error("the token could not be stored")]
    SecretStore(#[from] SecretStoreError),
    #[error("the hub: {0}")]
    Hub(#[from] HubError),
    #[error(transparent)]
    Saving(#[from] PreferenceError),
    #[error("local storage: {0}")]
    Storage(std::io::ErrorKind),
    /// 没有随应用附带 `amai-mcp`（从源码构建时可以没有）。
    #[error("amai-mcp is not bundled")]
    NoForwarder,
    /// 这台设备上的 Hub 没有能让 Agent 连过来的地址。
    #[error("no address for the agent to reach the hub")]
    NoNetwork,
    /// 配对的请求已经不在了：过期，或那台机器上的用户拒绝了。
    #[error("the pairing request is over")]
    Expired,
    /// 正在做同一类的另一件事。
    #[error("something else is in progress")]
    InProgress,
}

impl From<SyncError> for Failure {
    fn from(error: SyncError) -> Self {
        match error {
            SyncError::Hub(error) => Self::Hub(error),
            SyncError::Local(kind) => Self::Storage(kind),
        }
    }
}

impl Failure {
    pub fn message(&self) -> AgentProblem {
        match self {
            Self::Agent(error) => agent_error(error),
            Self::Local(LocalAgentError::NotBundled) => kind(Kind::NotBundled),
            Self::Local(LocalAgentError::Failed(reason)) => {
                AgentProblem { message: reason.clone(), ..kind(Kind::NotStarted) }
            }
            Self::SecretStore(_) => kind(Kind::SecretStore),
            Self::Hub(_) => kind(Kind::HubUnreachable),
            Self::NoForwarder => kind(Kind::NoForwarder),
            Self::NoNetwork => kind(Kind::NoNetwork),
            Self::Expired => kind(Kind::Expired),
            Self::Saving(_) | Self::Storage(_) | Self::InProgress => kind(Kind::Failed),
        }
    }
}

pub fn agent_error(error: &AgentError) -> AgentProblem {
    match error {
        AgentError::Unreachable(_) | AgentError::NotConnected => kind(Kind::Unreachable),
        AgentError::IdentityMismatch => kind(Kind::IdentityMismatch),
        AgentError::Unauthorized => kind(Kind::Unauthorized),
        AgentError::Refused(problem) => refused(problem),
        AgentError::Malformed(_) => kind(Kind::Malformed),
        AgentError::InvalidAddress => kind(Kind::InvalidAddress),
        AgentError::NotVerified => kind(Kind::NotVerified),
        AgentError::WrongCode { attempts_left: 0 } => kind(Kind::TooManyWrongCodes),
        AgentError::WrongCode { attempts_left } => AgentProblem {
            attempts_left: i32::try_from(*attempts_left).unwrap_or(i32::MAX),
            ..kind(Kind::WrongCode)
        },
    }
}

/// Agent 自己给出的错误。
pub fn refused(problem: &Problem) -> AgentProblem {
    AgentProblem { code: problem.code.clone(), message: problem.message.clone(), ..kind(Kind::Refused) }
}

fn kind(kind: Kind) -> AgentProblem {
    AgentProblem { kind: kind.into(), ..Default::default() }
}
