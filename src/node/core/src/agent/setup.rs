//! 在 Agent 那台机器上安装一个执行层并登录（docs/api.md「安装与登录」）。释放即断开，那边随之停止。

use futures::SinkExt;
use serde::Deserialize;
use serde_json::json;
use tokio_tungstenite::tungstenite::Message;

use super::client::{AgentClient, segment};
use super::endpoint::AgentError;
use super::socket::{self, Socket, closed, receive};
use super::types::Problem;

/// 请用户打开的登录页。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct LoginPage {
    /// 总是 https。
    pub url: String,
    /// 要输入到网页里的码。
    pub code: String,
    /// 网页会给出一个码，要送回来（[`BackendSetup::submit`]）。
    pub asks_for_code: bool,
    /// 网页已经在 Agent 那台机器上打开。
    pub is_open: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SetupStep {
    /// 安装程序的一行输出。
    Progress(String),
    Open(LoginPage),
    Done,
}

pub struct BackendSetup(Socket);

impl BackendSetup {
    /// 安装 `backend`（已经装好时跳过），`login` 时再登录。
    pub async fn start(client: &AgentClient, backend: &str, login: bool) -> Result<Self, AgentError> {
        let query = if login { "?login=1" } else { "" };
        let path = format!("/v1/backends/{}/setup{query}", segment(backend)?);
        Ok(Self(socket::open(client.endpoint(), &path).await?))
    }

    /// 下一步。可以中途放弃等待，之后再等。
    pub async fn next(&mut self) -> Result<SetupStep, AgentError> {
        #[derive(Deserialize)]
        struct Step {
            r#type: String,
            #[serde(default)]
            text: String,
            #[serde(default)]
            url: String,
            #[serde(default)]
            code: String,
            #[serde(default)]
            here: bool,
            #[serde(default)]
            paste: bool,
            #[serde(default)]
            error: Option<Problem>,
        }
        while let Some(step) = receive::<Step>(&mut self.0, "setup", || {}).await? {
            match step.r#type.as_str() {
                "progress" => return Ok(SetupStep::Progress(step.text)),
                "open" if is_web_page(&step.url) => {
                    let Step { url, code, paste, here, .. } = step;
                    return Ok(SetupStep::Open(LoginPage { url, code, asks_for_code: paste, is_open: here }));
                }
                "open" => return Err(AgentError::Malformed("login page")),
                "error" => {
                    return Err(AgentError::Refused(step.error.unwrap_or_else(|| Problem::new("failed", ""))));
                }
                "done" => return Ok(SetupStep::Done),
                _ => {}
            }
        }
        Err(AgentError::Unreachable("closed"))
    }

    /// 把网页给出的码送回去。
    pub async fn submit(&mut self, code: &str) -> Result<(), AgentError> {
        self.0.send(Message::text(json!({ "code": code }).to_string())).await.map_err(|error| closed(&error))
    }
}

/// 只打开网页，不打开别的（文件、应用）。
fn is_web_page(url: &str) -> bool {
    let parsed = url.parse::<http::Uri>().ok();
    parsed.is_some_and(|url| url.scheme_str() == Some("https") && url.host().is_some_and(|host| !host.is_empty()))
}

#[cfg(test)]
mod tests {
    use super::is_web_page;

    #[test]
    fn only_https_pages_are_opened() {
        assert!(is_web_page("https://claude.ai/oauth/authorize?code=true&client_id=x#frag"));
        for url in ["", "http://claude.ai", "file:///etc/passwd", "https://", "x-apple.systempreferences:", "/login"] {
            assert!(!is_web_page(url), "{url}");
        }
    }
}
