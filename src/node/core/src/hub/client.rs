//! Hub 的客户端：契约的单次调用与服务端流、普通 HTTP 请求、界面请求的原样转发，都经同一组连接、令牌与并发上限。
//!
//! 契约的方法用生成的客户端调用：
//!
//! ```ignore
//! let status = hub.service(StatusServiceClient::new).get_status(GetStatusRequest::default()).await
//!     .map_err(HubError::from)?.into_owned();
//! ```
//!
//! - 令牌由 [`HubAuthenticator`] 给出；Hub 说没有认证时换一个再试一次（令牌过期、Hub 重新启动过）。
//! - 时限：没有另外给出时用缺省值，同时以 `Connect-Timeout-Ms` 告诉 Hub。流只限制到收到响应头为止，之后可以一直开着。
//! - 取消：丢弃 future、流或响应体即断开连接，Hub 随之停止处理。

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use bytes::{Bytes, BytesMut};
use connectrpc::ConnectError;
use connectrpc::client::{BoxFuture, ClientBody, ClientConfig, ClientTransport};
use http::header::{
    AUTHORIZATION, CONNECTION, CONTENT_TYPE, HOST, HeaderMap, HeaderName, HeaderValue, TRANSFER_ENCODING,
};
use http::uri::PathAndQuery;
use http::{Method, Request, Response, StatusCode, Uri};
use http_body_util::{BodyExt, Full, Limited};
use tokio::sync::Notify;
use tokio::time::Instant;

use amai_contract::hub::{HelloRequest, SessionServiceClient};

use super::auth::{AccessToken, HubAuthenticator};
use super::connection::{HubBody, Pool};
use super::endpoint::{Dialer, HubEndpoint};
use super::errors::{HubError, HubTransportError};
use super::permits::{Permits, Priority};
use super::{MIN_HUB_PROTOCOL_VERSION, PROTOCOL_VERSION};
use crate::rules;

const DEFAULT_TIMEOUT: Duration = Duration::from_secs(30);

/// 契约消息的上限（单次响应、流里的一条）：超过时断开，不把无界的数据读进内存。
const MAX_MESSAGE_BYTES: usize = 64 << 20;

/// 普通 HTTP 响应的上限。
const MAX_RESPONSE_BYTES: usize = 256 << 20;

/// 拒绝的响应与流的结束帧都是一小段 JSON。
const MAX_REFUSAL_BYTES: usize = 64 << 10;

/// 响应头到了之后等第一帧的时间。Hub 在有第一条消息时才发响应头，所以平时不用等；
/// 等不到说明流已经正常打开，只是还没有消息。
const FIRST_FRAME_WAIT: Duration = Duration::from_secs(1);

/// Hub 说同时进行的请求太多时，隔多久再试。自己这边已经按上限排队，还会遇到是因为刚断开的请求 Hub 还没有收尾。
const BUSY_DELAYS: [Duration; 3] = [Duration::from_millis(100), Duration::from_millis(300), Duration::from_millis(900)];

const PROTOCOL_VERSION_HEADER: HeaderName = HeaderName::from_static("amai-protocol-version");
const TIMEOUT_HEADER: HeaderName = HeaderName::from_static("connect-timeout-ms");

/// 不带令牌的方法：握手、登录与新设备一侧的配对（session.proto、pairing.proto）。
const ANONYMOUS: [&str; 7] = [
    "/amai.v1.SessionService/Hello",
    "/amai.v1.SessionService/Pair",
    "/amai.v1.SessionService/CreateChallenge",
    "/amai.v1.SessionService/Login",
    "/amai.v1.PairingService/RequestPairing",
    "/amai.v1.PairingService/GetPairingRequest",
    "/amai.v1.PairingService/CompletePairing",
];

/// 界面的请求转发给 Hub 时保留的头。其余的（来源、Cookie、浏览器自己加的）与 Hub 无关，不带过去。
const FORWARDED: [HeaderName; 7] = [
    http::header::ACCEPT,
    http::header::CONTENT_ENCODING,
    http::header::CONTENT_TYPE,
    TIMEOUT_HEADER,
    HeaderName::from_static("connect-protocol-version"),
    HeaderName::from_static("connect-accept-encoding"),
    HeaderName::from_static("connect-content-encoding"),
];

/// 到一个 Hub 的客户端。复制它得到同一组连接的另一个把手。
#[derive(Clone)]
pub struct HubClient {
    shared: Arc<Shared>,
    priority: Priority,
    timeout: Duration,
}

struct Shared {
    pool: Arc<Pool>,
    permits: Permits,
    authenticator: Arc<dyn HubAuthenticator>,
    trouble: Arc<Notify>,
    /// 最近一次握手时，Hub 的规则比这里的旧。
    needs_update: AtomicBool,
}

/// 这个 Node 自己，握手时告诉 Hub。
#[derive(Clone, Debug)]
pub struct ClientInfo {
    pub version: String,
    /// 契约里的平台名：`macos`、`windows`。
    pub platform: &'static str,
}

/// 握手的结果。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HubHandshake {
    pub hub_version: String,
    pub protocol_version: i32,
    pub min_client_protocol_version: i32,
    /// Hub 的 L4 规则比这里的旧：它收不下这台设备封装的记录，其余的照常。
    pub needs_update: bool,
}

impl HubHandshake {
    /// 双方都接受对方的协议版本。
    pub fn is_compatible(&self) -> bool {
        self.protocol_version >= MIN_HUB_PROTOCOL_VERSION && PROTOCOL_VERSION >= self.min_client_protocol_version
    }
}

/// 一个请求用什么身份。
enum Credential {
    /// 设备的令牌，占一个并发的位置。
    Device,
    /// 给定的令牌：设备登录之前用本机的引导令牌。Hub 把它算作另一台设备，不占位置。
    Token(AccessToken),
    None,
}

struct Outgoing {
    method: Method,
    path: PathAndQuery,
    headers: HeaderMap,
    body: Bytes,
}

impl Outgoing {
    fn is_stream(&self) -> bool {
        self.headers.get(CONTENT_TYPE).is_some_and(is_stream_type)
    }

    /// 一直开着的流（设备操控）。Hub 不把它们算进每台设备的并发上限（`transport` 的 `standingProcedures`），
    /// 这里也不排队：占着流的位置的话，变更订阅与导出就没有位置了。
    fn is_standing(&self) -> bool {
        const STANDING: [&str; 2] =
            ["/amai.v1.DeviceControlService/Attach", "/amai.v1.DeviceControlService/WatchApprovals"];
        STANDING.contains(&self.path.path())
    }

    /// 调用方给出的时限。
    fn timeout(&self) -> Option<Duration> {
        self.headers.get(TIMEOUT_HEADER)?.to_str().ok()?.parse().ok().map(Duration::from_millis)
    }

    fn request(&self, token: Option<&AccessToken>) -> Request<Full<Bytes>> {
        let mut request = Request::new(Full::new(self.body.clone()));
        *request.method_mut() = self.method.clone();
        *request.uri_mut() = Uri::from(self.path.clone());
        *request.headers_mut() = self.headers.clone();
        let headers = request.headers_mut();
        headers.insert(HOST, HeaderValue::from_static("amai-hub"));
        headers.insert(PROTOCOL_VERSION_HEADER, HeaderValue::from(PROTOCOL_VERSION));
        if let Some(token) = token {
            headers.insert(AUTHORIZATION, token.header());
        }
        request
    }
}

fn is_stream_type(content_type: &HeaderValue) -> bool {
    content_type.as_bytes().starts_with(b"application/connect+")
}

fn path(text: &str) -> Result<PathAndQuery, HubTransportError> {
    text.parse().map_err(|_| HubTransportError::Malformed("request path"))
}

impl HubClient {
    pub fn new(endpoint: HubEndpoint, authenticator: Arc<dyn HubAuthenticator>) -> Self {
        let shared = Shared {
            pool: Arc::new(Pool::new(Dialer::new(endpoint))),
            permits: Permits::default(),
            authenticator,
            trouble: Arc::default(),
            needs_update: AtomicBool::default(),
        };
        Self { shared: Arc::new(shared), priority: Priority::Normal, timeout: DEFAULT_TIMEOUT }
    }

    /// 同一组连接，请求按 `priority` 排队。缺省是 [`Priority::Normal`]。
    pub fn with_priority(&self, priority: Priority) -> Self {
        Self { priority, ..self.clone() }
    }

    /// 同一组连接，没有另外给出时限的调用用 `timeout`。
    pub fn with_timeout(&self, timeout: Duration) -> Self {
        Self { timeout, ..self.clone() }
    }

    pub fn endpoint(&self) -> &HubEndpoint {
        self.shared.pool.dialer().endpoint()
    }

    /// 关掉空闲的连接。睡眠或网络变化之后它们多半已经不通，不值得先失败一次。
    pub fn close_idle(&self) {
        self.shared.pool.close_idle();
    }

    /// 有调用没有得到结论、或 Hub 不再接受这台设备时，叫醒正在等它的一方（`notify_waiters`）：
    /// 连接多半已经变了，看着它的一方不必等到下一次确认。
    pub(super) fn trouble(&self) -> Arc<Notify> {
        self.shared.trouble.clone()
    }

    /// 生成的客户端：`hub.service(StatusServiceClient::new)`。单次调用与流都可以用，时限见模块说明。
    pub fn service<C>(&self, client: impl FnOnce(Self, ClientConfig) -> C) -> C {
        // 不设缺省时限：connectrpc 的时限管整个调用，会把一直开着的流也断掉。缺省时限由 `send` 加。
        let config = ClientConfig::new(Uri::from_static("http://amai-hub"))
            .with_default_max_message_size(MAX_MESSAGE_BYTES)
            .with_default_element_memory_limit(4 * MAX_MESSAGE_BYTES);
        client(self.clone(), config)
    }

    /// 握手：Hub 的版本与协议版本。不需要令牌。
    pub async fn hello(&self, info: &ClientInfo) -> Result<HubHandshake, HubError> {
        let request = HelloRequest {
            protocol_version: PROTOCOL_VERSION,
            min_host_protocol_version: MIN_HUB_PROTOCOL_VERSION,
            client_name: "Amai".into(),
            client_version: info.version.clone(),
            platform: info.platform.into(),
            ..Default::default()
        };
        let reply = self.service(SessionServiceClient::new).hello(request).await?.into_owned();
        let needs_update = !rules::is_accepted_with(&reply.l4_rules_version);
        if needs_update && !self.shared.needs_update.load(Ordering::Relaxed) {
            tracing::warn!(
                rules = reply.l4_rules_version,
                "the hub is too old for this device's records: they stay here"
            );
        }
        self.shared.needs_update.store(needs_update, Ordering::Relaxed);
        Ok(HubHandshake {
            hub_version: reply.host_version,
            protocol_version: reply.protocol_version,
            min_client_protocol_version: reply.min_client_protocol_version,
            needs_update,
        })
    }

    /// 最近一次握手时，Hub 收不收这台设备封装的记录（见 [`HubHandshake::needs_update`]）。
    pub fn takes_records(&self) -> bool {
        !self.shared.needs_update.load(Ordering::Relaxed)
    }

    /// 契约之外的 HTTP 请求（图像的读取与上传、管理端点）。
    ///
    /// 非 2xx 的状态原样返回，由调用方判断：图像的 404 是正常的结论。要当作错误时用
    /// [`HubCallError::from_http`](super::errors::HubCallError::from_http)。
    pub async fn http(
        &self,
        method: Method,
        path_and_query: &str,
        headers: HeaderMap,
        body: Bytes,
        timeout: Option<Duration>,
    ) -> Result<Response<Bytes>, HubError> {
        let outgoing = Outgoing { method, path: path(path_and_query)?, headers, body };
        self.whole(outgoing, Credential::Device, timeout).await
    }

    /// 用给定的令牌发一个带 JSON 的 POST。
    pub(super) async fn post_with_token(
        &self,
        path_and_query: &str,
        token: AccessToken,
        body: &serde_json::Value,
    ) -> Result<Response<Bytes>, HubError> {
        let headers = [(CONTENT_TYPE, HeaderValue::from_static("application/json"))].into_iter().collect();
        let body = Bytes::from(body.to_string());
        let outgoing = Outgoing { method: Method::POST, path: path(path_and_query)?, headers, body };
        self.whole(outgoing, Credential::Token(token), None).await
    }

    async fn whole(
        &self,
        outgoing: Outgoing,
        credential: Credential,
        timeout: Option<Duration>,
    ) -> Result<Response<Bytes>, HubError> {
        let deadline = Instant::now() + timeout.unwrap_or(self.timeout);
        let (parts, body) = self.call(outgoing, credential, deadline).await?.into_parts();
        let body = collect(body, MAX_RESPONSE_BYTES).await?;
        Ok(Response::from_parts(parts, body))
    }

    /// 把界面的请求原样交给 Hub：不解码，响应体逐块交回。丢弃响应即取消。
    ///
    /// 只用请求里的路径与查询；哪些路径可以转发由调用方决定。
    pub async fn forward(&self, request: Request<Bytes>) -> Result<Response<HubBody>, HubError> {
        let (parts, body) = request.into_parts();
        let path = parts.uri.into_parts().path_and_query.ok_or(HubTransportError::Malformed("request path"))?;
        let mut headers = HeaderMap::new();
        for name in FORWARDED {
            if let Some(value) = parts.headers.get(&name) {
                headers.insert(name, value.clone());
            }
        }
        let mut response = self.rpc(Outgoing { method: parts.method, path, headers, body }).await?;
        for hop in [CONNECTION, TRANSFER_ENCODING, HeaderName::from_static("keep-alive")] {
            response.headers_mut().remove(hop);
        }
        Ok(response)
    }

    /// 一个契约方法的请求。
    async fn rpc(&self, mut outgoing: Outgoing) -> Result<Response<HubBody>, HubError> {
        let timeout = outgoing.timeout().unwrap_or(self.timeout);
        let stream = outgoing.is_stream();
        if !stream && outgoing.headers.contains_key("connect-protocol-version") {
            let milliseconds = u64::try_from(timeout.as_millis()).unwrap_or(u64::MAX);
            outgoing.headers.entry(TIMEOUT_HEADER).or_insert(milliseconds.into());
        }
        let anonymous = ANONYMOUS.contains(&outgoing.path.path());
        let credential = if anonymous { Credential::None } else { Credential::Device };
        self.call(outgoing, credential, Instant::now() + timeout).await
    }

    /// 执行一个请求，返回响应头与还没有读完的响应体。流的时限到此为止；其余的响应体也要在时限之内读完。
    async fn call(
        &self,
        outgoing: Outgoing,
        credential: Credential,
        deadline: Instant,
    ) -> Result<Response<HubBody>, HubError> {
        let answered = tokio::time::timeout_at(deadline, self.answer(&outgoing, credential)).await;
        let answered = answered.unwrap_or(Err(HubTransportError::TimedOut.into()));
        if let Err(error) = &answered
            && (matches!(error, HubError::Transport(_)) || error.needs_pairing())
        {
            self.shared.trouble.notify_waiters();
        }
        let mut response = answered?;
        if !outgoing.is_stream() {
            response.body_mut().set_deadline(deadline);
        }
        Ok(response)
    }

    /// 排队、带上令牌、发出去；Hub 因为令牌或并发上限拒绝时再试。这两种拒绝都发生在处理请求之前，重发不会做两次。
    async fn answer(&self, outgoing: &Outgoing, credential: Credential) -> Result<Response<HubBody>, HubError> {
        let shared = &*self.shared;
        let permit = match credential {
            Credential::Device if !outgoing.is_standing() => {
                Some(shared.permits.acquire(self.priority, outgoing.is_stream()).await)
            }
            _ => None,
        };
        let mut rejected = None;
        let mut busy = BUSY_DELAYS.iter();
        loop {
            let token = match &credential {
                Credential::Device => Some(shared.authenticator.token(self, rejected.as_ref()).await?),
                Credential::Token(token) => Some(token.clone()),
                Credential::None => None,
            };
            // 流不复用连接，也就不会重发：向助手提问做两次，就是调用两次模型。
            let response = shared.pool.send(!outgoing.is_stream(), || outgoing.request(token.as_ref())).await?;
            let (mut response, refusal) = refusal(response).await?;
            match refusal {
                Some(Refusal::Unauthenticated) if matches!(credential, Credential::Device) && rejected.is_none() => {
                    rejected = token;
                    continue;
                }
                Some(Refusal::Busy) => {
                    if let Some(delay) = busy.next() {
                        tokio::time::sleep(*delay).await;
                        continue;
                    }
                }
                _ => {}
            }
            if let Some(permit) = permit {
                response.body_mut().hold(permit);
            }
            return Ok(response);
        }
    }
}

impl std::fmt::Debug for HubClient {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("HubClient").field("priority", &self.priority).finish_non_exhaustive()
    }
}

/// 生成的客户端经它发请求。
impl ClientTransport for HubClient {
    type ResponseBody = HubBody;
    type Error = ConnectError;

    fn send(&self, request: Request<ClientBody>) -> BoxFuture<'static, Result<Response<HubBody>, ConnectError>> {
        let hub = self.clone();
        Box::pin(async move {
            let (parts, body) = request.into_parts();
            let path =
                parts.uri.into_parts().path_and_query.ok_or_else(|| ConnectError::internal("no request path"))?;
            // 契约里没有客户端流，请求体总是一次给全。留在内存里，重试时再发一遍。
            let body = body.collect().await?.to_bytes();
            Ok(hub.rpc(Outgoing { method: parts.method, path, headers: parts.headers, body }).await?)
        })
    }
}

async fn collect(body: HubBody, limit: usize) -> Result<Bytes, HubTransportError> {
    let collected = Limited::new(body, limit).collect().await;
    collected.map(http_body_util::Collected::to_bytes).map_err(|error| match error.downcast::<HubTransportError>() {
        Ok(error) => *error,
        Err(_) => HubTransportError::Malformed("the response is too large"),
    })
}

enum Refusal {
    Unauthenticated,
    Busy,
}

/// Hub 在处理请求之前拒绝它的两种情况。响应原样返回，不再重试时照常交给调用方。
async fn refusal(response: Response<HubBody>) -> Result<(Response<HubBody>, Option<Refusal>), HubTransportError> {
    let status = response.status();
    if matches!(status, StatusCode::UNAUTHORIZED | StatusCode::TOO_MANY_REQUESTS) {
        // 读完它，连接可以接着用。
        let (parts, body) = response.into_parts();
        let body = collect(body, MAX_REFUSAL_BYTES).await?;
        let refusal = if status == StatusCode::UNAUTHORIZED {
            Some(Refusal::Unauthenticated)
        } else {
            Failure::parse(&body).refusal()
        };
        return Ok((Response::from_parts(parts, HubBody::buffered(body)), refusal));
    }
    let stream = status == StatusCode::OK && response.headers().get(CONTENT_TYPE).is_some_and(is_stream_type);
    if !stream {
        return Ok((response, None));
    }
    let (parts, mut body) = response.into_parts();
    let refusal = stream_refusal(&mut body).await?;
    Ok((Response::from_parts(parts, body), refusal))
}

/// 流被拒绝时状态也是 200，原因在唯一的一帧（结束帧）里：先看一眼第一帧，再放回去。
async fn stream_refusal(body: &mut HubBody) -> Result<Option<Refusal>, HubTransportError> {
    const HEADER: usize = 5;
    const END_OF_STREAM: u8 = 0x02;
    let until = Instant::now() + FIRST_FRAME_WAIT;
    let mut pieces = std::collections::VecDeque::new();
    let mut seen = BytesMut::new();
    let refusal = loop {
        // 信封：1 字节标志、4 字节大端长度、内容。
        if let Some((header, payload)) = seen.split_first_chunk::<HEADER>() {
            let length = u32::from_be_bytes([header[1], header[2], header[3], header[4]]) as usize;
            if header[0] & END_OF_STREAM == 0 || length > MAX_REFUSAL_BYTES {
                break None;
            }
            if let Some(payload) = payload.get(..length) {
                #[derive(serde::Deserialize)]
                struct End {
                    error: Option<Failure>,
                }
                let end = serde_json::from_slice::<End>(payload).ok();
                break end.and_then(|end| end.error).and_then(|error| error.refusal());
            }
        }
        match tokio::time::timeout_at(until, body.frame()).await {
            Ok(Some(frame)) => {
                if let Ok(data) = frame?.into_data() {
                    seen.extend_from_slice(&data);
                    pieces.push_back(data);
                }
            }
            Ok(None) | Err(_) => break None,
        }
    };
    body.unread(pieces);
    Ok(refusal)
}

/// Connect 的错误体，或普通端点的 `{"error": "<类别>"}`。
#[derive(Default, serde::Deserialize)]
struct Failure {
    #[serde(alias = "error")]
    code: Option<String>,
    message: Option<String>,
}

impl Failure {
    fn parse(body: &[u8]) -> Self {
        serde_json::from_slice(body).unwrap_or_default()
    }

    fn refusal(&self) -> Option<Refusal> {
        match self.code.as_deref()? {
            "unauthenticated" => Some(Refusal::Unauthenticated),
            // 同一个错误码还用于"配对请求太多""对话太多"：那些是结论，重试没有用。普通端点的响应里没有说明，只有这一种。
            "resource_exhausted"
                if self.message.as_deref().is_none_or(|text| text.starts_with("too many concurrent requests")) =>
            {
                Some(Refusal::Busy)
            }
            _ => None,
        }
    }
}
