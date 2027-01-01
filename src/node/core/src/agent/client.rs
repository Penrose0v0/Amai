//! Agent 的普通请求（amai-agent 的 docs/api.md「其他接口」）。对话经常驻连接（[`super::link`]）；
//! 这些请求不多，每次新开一条连接。

use std::time::Duration;

use bytes::Bytes;
use http::{Method, Request, Response, StatusCode, header};
use http_body_util::{BodyExt, Full, Limited};
use hyper::client::conn::http1;
use hyper_util::rt::TokioIo;
use percent_encoding::{NON_ALPHANUMERIC, PercentEncode, utf8_percent_encode};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio_util::task::AbortOnDropHandle;

use super::endpoint::{AgentEndpoint, AgentError};
use super::types::{
    AmaiStatus, Choice, Found, Message, Models, Problem, SentFile, Session, Settings, SettingsChange, decode,
};

const TIMEOUT: Duration = Duration::from_secs(20);
/// 上传一个文件、取一张图片：大的经慢的网络要很久，用户随时可以停止。
const FILE_TIMEOUT: Duration = Duration::from_secs(600);

/// 回答的大小上限。会话的全部消息在一个回答里。
pub(super) const MAX_REPLY: usize = 64 << 20;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AgentClient {
    endpoint: AgentEndpoint,
}

impl AgentClient {
    pub fn new(endpoint: AgentEndpoint) -> Self {
        Self { endpoint }
    }

    pub fn endpoint(&self) -> &AgentEndpoint {
        &self.endpoint
    }

    /// 会话，最近用过的在前。
    pub async fn sessions(&self, limit: u32) -> Result<Vec<Session>, AgentError> {
        let reply = self.call(Method::GET, &format!("/v1/sessions?limit={limit}"), None).await?;
        decode("sessions", &reply)
    }

    /// 标题或消息里同时有这些词的会话，最近用过的在前。
    pub async fn search(&self, query: &str, limit: u32) -> Result<Vec<Found>, AgentError> {
        let path = format!("/v1/sessions?limit={limit}&q={}", escaped(query));
        decode("sessions", &self.call(Method::GET, &path, None).await?)
    }

    /// 开始一个会话，没有选过的用 Agent 的缺省设置。
    pub async fn create_session(&self, choice: &Choice) -> Result<Session, AgentError> {
        decode("session", &self.call(Method::POST, "/v1/sessions", Some(&json!(choice))).await?)
    }

    /// 马上可能要提问：让它先启动执行层，不调用模型。没有给出会话时建一个新的。不等启动完就返回；
    /// 没有问过的会话不在 [`sessions`](Self::sessions) 里。v0.3.0 和更早的没有这个接口，那时什么都不发生。
    pub async fn warm(&self, session: Option<&str>, choice: &Choice) -> Result<Session, AgentError> {
        let body = session.map_or_else(|| json!(choice), |id| json!({ "session": id }));
        decode("session", &self.call(Method::POST, "/v1/warm", Some(&body)).await?)
    }

    /// 从下一轮起生效。
    pub async fn change_session(&self, id: &str, choice: &Choice) -> Result<Session, AgentError> {
        let path = format!("/v1/sessions/{}", segment(id)?);
        decode("session", &self.call(Method::PATCH, &path, Some(&json!(choice))).await?)
    }

    pub async fn rename_session(&self, id: &str, title: &str) -> Result<Session, AgentError> {
        let path = format!("/v1/sessions/{}", segment(id)?);
        decode("session", &self.call(Method::PATCH, &path, Some(&json!({ "title": title }))).await?)
    }

    /// 把一个文件交给会话，之后的问题可以带上它。
    pub async fn add_file(&self, session: &str, name: &str, data: Bytes) -> Result<SentFile, AgentError> {
        let path = format!("/v1/sessions/{}/files?name={}", segment(session)?, escaped(name));
        let body = Body { kind: "application/octet-stream", data };
        let reply = self.call_within(FILE_TIMEOUT, Method::POST, &path, body).await?;
        decode("file", reply.body())
    }

    /// 用户在会话里发送过的一个文件。
    pub async fn file(&self, session: &str, id: &str) -> Result<Response<Bytes>, AgentError> {
        let path = format!("/v1/sessions/{}/files/{}", segment(session)?, segment(id)?);
        self.call_within(FILE_TIMEOUT, Method::GET, &path, Body::default()).await
    }

    /// 回答里用路径写的一张图片。能取哪些由 Agent 决定。
    pub async fn picture(&self, session: &str, path: &str) -> Result<Response<Bytes>, AgentError> {
        let path = format!("/v1/sessions/{}/picture?path={}", segment(session)?, escaped(path));
        self.call_within(FILE_TIMEOUT, Method::GET, &path, Body::default()).await
    }

    /// 一个执行层可以选的模型。第一次要启动它，一两秒。
    pub async fn models(&self, backend: &str) -> Result<Models, AgentError> {
        let path = format!("/v1/backends/{}/models", segment(backend)?);
        decode("models", &self.call(Method::GET, &path, None).await?)
    }

    pub async fn delete_session(&self, id: &str) -> Result<(), AgentError> {
        self.call(Method::DELETE, &format!("/v1/sessions/{}", segment(id)?), None).await.map(drop)
    }

    pub async fn messages(&self, session: &str) -> Result<Vec<Message>, AgentError> {
        let reply = self.call(Method::GET, &format!("/v1/sessions/{}/messages", segment(session)?), None).await?;
        decode("messages", &reply)
    }

    pub async fn settings(&self) -> Result<Settings, AgentError> {
        decode("settings", &self.call(Method::GET, "/v1/settings", None).await?)
    }

    /// 改设置。Agent 随后以新设置重新开始，连接断开片刻；有任务在执行时拒绝（`busy`）。
    pub async fn change(&self, change: &SettingsChange) -> Result<(), AgentError> {
        let change = serde_json::to_value(change).expect("settings as JSON");
        self.call(Method::PATCH, "/v1/settings", Some(&change)).await.map(drop)
    }

    /// Agent 现在能不能连上 Amai。它要真的去连一次。
    pub async fn amai(&self) -> Result<AmaiStatus, AgentError> {
        decode("state of Amai", &self.call(Method::GET, "/v1/amai", None).await?)
    }

    /// 让 Agent 不再接受一台配对过的设备。
    pub async fn remove_client(&self, id: &str) -> Result<(), AgentError> {
        self.call(Method::DELETE, &format!("/v1/clients/{}", segment(id)?), None).await.map(drop)
    }

    /// 一次请求与响应；不是 2xx 时是 Agent 给出的错误。
    pub(super) async fn call(&self, method: Method, path: &str, body: Option<&Value>) -> Result<Bytes, AgentError> {
        let body = body.map(|value| Body { kind: "application/json", data: value.to_string().into() });
        let reply = self.call_within(TIMEOUT, method, path, body.unwrap_or_default()).await?;
        Ok(reply.into_body())
    }

    async fn call_within(
        &self,
        limit: Duration,
        method: Method,
        path: &str,
        body: Body,
    ) -> Result<Response<Bytes>, AgentError> {
        let exchange = tokio::time::timeout(limit, self.exchange(method, path, body)).await;
        let reply = exchange.map_err(|_| AgentError::Unreachable("timed out"))??;
        if reply.status().is_success() { Ok(reply) } else { Err(refusal(reply.status(), reply.body())) }
    }

    async fn exchange(&self, method: Method, path: &str, body: Body) -> Result<Response<Bytes>, AgentError> {
        let token = self.endpoint.token().await?;
        let mut request = Request::builder()
            .method(method)
            .uri(path)
            .header(header::HOST, self.endpoint.authority())
            .header(header::CONTENT_TYPE, body.kind)
            .header(header::CONNECTION, "close");
        // 配对之前还没有令牌。
        if !token.as_str().is_empty() {
            request = request.header(header::AUTHORIZATION, format!("Bearer {}", token.as_str()));
        }
        let request = request.body(Full::new(body.data)).map_err(|_| AgentError::Malformed("token"))?;

        let stream = TokioIo::new(self.endpoint.dial().await?);
        let (mut sender, driver) = http1::handshake(stream).await.map_err(|_| CLOSED)?;
        // 连接怎样结束的由请求一侧看到。
        let _driver = AbortOnDropHandle::new(tokio::spawn(async move { drop(driver.await) }));
        let response = sender
            .send_request(request)
            .await
            .map_err(|error| if error.is_parse() { AgentError::Malformed("HTTP response") } else { CLOSED })?;
        let (head, body) = response.into_parts();
        let body = Limited::new(body, MAX_REPLY).collect().await.map_err(|_| CLOSED)?;
        Ok(Response::from_parts(head, body.to_bytes()))
    }
}

/// 请求体。
struct Body {
    kind: &'static str,
    data: Bytes,
}

impl Default for Body {
    fn default() -> Self {
        Self { kind: "application/json", data: Bytes::new() }
    }
}

const CLOSED: AgentError = AgentError::Unreachable("closed");

/// 不是 2xx 的回答是什么意思。
pub(super) fn refusal(status: StatusCode, body: &[u8]) -> AgentError {
    #[derive(Deserialize)]
    struct Failure {
        error: Problem,
        #[serde(default)]
        attempts_left: Option<u32>,
    }
    if status == StatusCode::UNAUTHORIZED {
        return AgentError::Unauthorized;
    }
    match serde_json::from_slice::<Failure>(body) {
        Ok(Failure { attempts_left: Some(attempts_left), .. }) => AgentError::WrongCode { attempts_left },
        Ok(failure) => AgentError::Refused(failure.error),
        Err(_) => {
            // 它自己的 404 都有说明：没有说明的是还没有这个接口。
            let code = if status == StatusCode::NOT_FOUND { "outdated" } else { "failed" };
            AgentError::Refused(Problem::new(code, format!("HTTP {}", status.as_u16())))
        }
    }
}

/// 路径里的一段。标识来自 Agent，也会经界面转一圈回来：不能让它指到别的接口上。
pub(super) fn segment(id: &str) -> Result<&str, AgentError> {
    let plain = !id.is_empty() && id.bytes().all(|c| c.is_ascii_alphanumeric() || b"-_".contains(&c));
    if plain { Ok(id) } else { Err(AgentError::Refused(Problem::new("not_found", "not an identifier"))) }
}

/// 查询里的一个值。
fn escaped(text: &str) -> PercentEncode<'_> {
    utf8_percent_encode(text, NON_ALPHANUMERIC)
}
