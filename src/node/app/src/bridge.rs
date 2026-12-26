//! 页面与核心之间的桥（docs/node-architecture.md §4.1）：两个命令与一个图像协议，字节原样传递，不解码。
//!
//! - `node_call`：请求体是 Connect 的请求体；头里有路径、请求头的 JSON 与页面自己编的编号。单次调用返回一帧
//!   `[u32 小端头长][JSON {status, headers}][响应体]`。流式调用经页面给出的 Channel 交付：第一条是同样格式的头（没有响应体），
//!   之后每条是一块响应体，空的一条表示结束。
//! - `node_cancel`：按编号取消。窗口关闭、页面重新加载时，它的调用全部取消。
//! - `amai-image`：画面，按地址懒加载。
//!
//! 能到达核心的只有外壳自己的几个窗口（Tauri 的 capability 与这里各核对一遍）。

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use amai_node_core::service::images::ImageFormats;
use amai_node_core::service::{self, Api, Body};
use bytes::Bytes;
use connectrpc::ConnectError;
use http::{HeaderMap, HeaderName, HeaderValue, Method, Request, Response, StatusCode, header};
use http_body_util::BodyExt;
use tauri::ipc::{Channel, InvokeBody, InvokeResponseBody, JavaScriptChannelId};
use tauri::{Manager, Runtime, UriSchemeContext, UriSchemeResponder, Webview};
use tokio_util::sync::CancellationToken;

use crate::node::Node;

pub const IMAGE_SCHEME: &str = "amai-image";

const PATH: &str = "x-amai-path";
const HEADERS: &str = "x-amai-headers";
const ID: &str = "x-amai-id";
const CHANNEL: &str = "x-amai-channel";

/// 一个窗口同时进行的调用数。正常只有几十个；页面出错反复调用时不能无限堆积。
const MAX_CALLS_PER_WINDOW: usize = 256;

// MARK: 哪些窗口、能调用什么

/// 能够调用核心的页面。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Page {
    Main,
    Settings,
    Onboarding,
    Join,
    Pairing,
    Assistant,
}

impl Page {
    pub const ALL: [Self; 6] =
        [Self::Main, Self::Settings, Self::Onboarding, Self::Join, Self::Pairing, Self::Assistant];

    /// 窗口的标识，也是 `capabilities/pages.json` 里的名字。
    pub const fn label(self) -> &'static str {
        match self {
            Self::Main => "main",
            Self::Settings => "settings",
            Self::Onboarding => "onboarding",
            Self::Join => "join",
            Self::Pairing => "pairing",
            Self::Assistant => "assistant",
        }
    }

    pub fn from_label(label: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|page| page.label() == label)
    }

    /// 核心的白名单对所有页面相同。助手面板显示模型的回答，配对确认显示对方设备给出的名称，都是外来的内容：
    /// 这两个页面再收紧一层，只能读取与做自己的事，不能改设置、删除记录或授权。
    fn may_call(self, path: &str) -> bool {
        let Some((service, method)) = path.strip_prefix('/').and_then(|path| path.split_once('/')) else {
            return false;
        };
        let reads = ["Get", "List", "Search", "Watch", "Describe"].iter().any(|prefix| method.starts_with(prefix));
        match self {
            Self::Main | Self::Settings | Self::Onboarding | Self::Join => true,
            Self::Assistant => {
                reads
                    || matches!(service, "amai.node.v1.AssistantService" | "amai.v1.AssistantService")
                    || matches!(
                        (service, method),
                        ("amai.node.v1.NodeService", "OpenExternal" | "RequestPermission" | "OpenPermissionSettings")
                    )
            }
            Self::Pairing => {
                reads
                    || matches!(
                        (service, method),
                        ("amai.v1.PairingService", "ApprovePairingRequest" | "DenyPairingRequest")
                            | ("amai.node.v1.DeviceService", "DismissPairingRequest")
                    )
            }
        }
    }
}

// MARK: 正在进行的调用

/// 每个窗口正在进行的调用，按页面给的编号取消。
#[derive(Clone, Default)]
pub struct Calls(Arc<Mutex<HashMap<Page, HashMap<String, CancellationToken>>>>);

/// 一次调用的登记，结束（丢弃）时注销。
struct Call {
    calls: Calls,
    page: Page,
    id: String,
    cancelled: CancellationToken,
}

impl Calls {
    fn begin(&self, page: Page, id: String) -> Result<Call, Rejection> {
        let mut windows = self.0.lock().unwrap();
        let calls = windows.entry(page).or_default();
        if calls.len() >= MAX_CALLS_PER_WINDOW {
            return Err(Rejection::TooManyCalls);
        }
        let std::collections::hash_map::Entry::Vacant(entry) = calls.entry(id.clone()) else {
            return Err(Rejection::Malformed("call id in use"));
        };
        let cancelled = entry.insert(CancellationToken::new()).clone();
        Ok(Call { calls: self.clone(), page, id, cancelled })
    }

    fn cancel(&self, page: Page, id: &str) {
        let call = self.0.lock().unwrap().get_mut(&page).and_then(|calls| calls.remove(id));
        if let Some(cancelled) = call {
            cancelled.cancel();
        }
    }

    /// 窗口关闭、页面重新加载：页面不在了，它的调用没有人要。
    pub fn cancel_all(&self, page: Page) {
        let calls = self.0.lock().unwrap().remove(&page).unwrap_or_default();
        for cancelled in calls.into_values() {
            cancelled.cancel();
        }
    }

    pub fn active(&self, page: Page) -> usize {
        self.0.lock().unwrap().get(&page).map_or(0, HashMap::len)
    }
}

impl Drop for Call {
    fn drop(&mut self) {
        // 已经取消的由取消的一方移除；此时同一个编号可能属于重新加载之后的另一次调用，不能碰。
        if self.cancelled.is_cancelled() {
            return;
        }
        if let Some(calls) = self.calls.0.lock().unwrap().get_mut(&self.page) {
            calls.remove(&self.id);
        }
    }
}

// MARK: 请求与响应的格式

/// 没有到达核心的调用。页面收到的是一条字符串，按网络错误处理。
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum Rejection {
    #[error("this window may not call the node")]
    NotAllowed,
    #[error("malformed call: {0}")]
    Malformed(&'static str),
    #[error("too many calls in flight")]
    TooManyCalls,
    #[error("cancelled")]
    Cancelled,
}

impl serde::Serialize for Rejection {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_str(self)
    }
}

/// 页面的一次调用。
struct PageCall {
    id: String,
    request: Request<Bytes>,
    /// 流式调用才有。
    channel: Option<JavaScriptChannelId>,
}

impl PageCall {
    fn parse(headers: &HeaderMap, body: Bytes) -> Result<Self, Rejection> {
        let text = |name| headers.get(name).and_then(|value: &HeaderValue| value.to_str().ok());
        let path = text(PATH).ok_or(Rejection::Malformed("no path"))?;
        let id = text(ID).filter(|id| !id.is_empty()).ok_or(Rejection::Malformed("no id"))?.to_owned();

        let mut request =
            Request::builder().method(Method::POST).uri(path).body(body).map_err(|_| Rejection::Malformed("path"))?;
        *request.headers_mut() = parse_headers(text(HEADERS).unwrap_or("{}"))?;

        let channel = if service::is_streaming(request.headers()) {
            let channel = text(CHANNEL).ok_or(Rejection::Malformed("a streaming call needs a channel"))?;
            Some(channel.parse().map_err(Rejection::Malformed)?)
        } else {
            None
        };
        Ok(Self { id, request, channel })
    }
}

fn parse_headers(json: &str) -> Result<HeaderMap, Rejection> {
    let malformed = Rejection::Malformed("request headers");
    let entries: HashMap<String, String> = serde_json::from_str(json).map_err(|_| malformed)?;
    let mut headers = HeaderMap::with_capacity(entries.len());
    for (name, value) in entries {
        let name = HeaderName::try_from(name).map_err(|_| malformed)?;
        headers.insert(name, HeaderValue::try_from(value).map_err(|_| malformed)?);
    }
    Ok(headers)
}

/// `[u32 小端头长][JSON {status, headers}][响应体]`。
fn frame(status: StatusCode, headers: &HeaderMap, body: &[u8]) -> Vec<u8> {
    let mut fields = serde_json::Map::new();
    for name in headers.keys() {
        let values: Vec<_> = headers.get_all(name).iter().filter_map(|value| value.to_str().ok()).collect();
        fields.insert(name.as_str().to_owned(), values.join(", ").into());
    }
    let head = serde_json::json!({ "status": status.as_u16(), "headers": fields }).to_string();
    let mut frame = Vec::with_capacity(4 + head.len() + body.len());
    frame.extend_from_slice(&u32::try_from(head.len()).expect("a response head is far below 4 GiB").to_le_bytes());
    frame.extend_from_slice(head.as_bytes());
    frame.extend_from_slice(body);
    frame
}

/// 单次调用：等全部响应到齐，作为一帧返回。
async fn call_unary(api: &Api, request: Request<Bytes>) -> Vec<u8> {
    let request_headers = request.headers().clone();
    let (head, body) = api.call(request).await.into_parts();
    match body.collect().await {
        Ok(body) => frame(head.status, &head.headers, &body.to_bytes()),
        Err(_) => {
            // 响应读到一半断了（到 Hub 的连接断开）：按 Connect 的错误交给页面，它知道怎样提示与重试。
            let error = ConnectError::unavailable("the response was interrupted");
            let (head, body) = service::error_response(error, &request_headers).into_parts();
            let body = body.collect().await.map(|body| body.to_bytes()).unwrap_or_default();
            frame(head.status, &head.headers, &body)
        }
    }
}

/// 流式调用：逐块交给 `send`，直到结束、取消或页面收不到了。丢弃响应体即取消到核心与 Hub 的调用。
async fn call_streaming(
    api: Api,
    request: Request<Bytes>,
    cancelled: &CancellationToken,
    send: impl Fn(Vec<u8>) -> tauri::Result<()>,
) {
    let deliver = async {
        let (head, mut body) = api.call(request).await.into_parts();
        send(frame(head.status, &head.headers, &[]))?;
        // 读到一半断了时没有 Connect 的结束帧，页面的客户端据此知道流不完整。
        while let Some(Ok(part)) = body.frame().await {
            if let Ok(data) = part.into_data()
                && !data.is_empty()
            {
                send(data.into())?;
            }
        }
        send(Vec::new())
    };
    let delivered = cancelled.run_until_cancelled(deliver).await;
    if let Some(Err(error)) = delivered {
        tracing::debug!(%error, "the page stopped receiving a stream");
    }
}

// MARK: 命令

/// 桥要用到的两样东西，放在 Tauri 的状态里。
pub struct Bridge {
    node: Arc<dyn Node>,
    calls: Calls,
}

impl Bridge {
    pub fn new(node: Arc<dyn Node>, calls: Calls) -> Self {
        Self { node, calls }
    }

    fn admit(&self, label: &str, headers: &HeaderMap, body: Bytes) -> Result<(PageCall, Call), Rejection> {
        let page = Page::from_label(label).ok_or(Rejection::NotAllowed)?;
        let call = PageCall::parse(headers, body)?;
        if !page.may_call(call.request.uri().path()) {
            tracing::warn!(page = page.label(), "a page called a method it may not call");
            return Err(Rejection::NotAllowed);
        }
        let registered = self.calls.begin(page, call.id.clone())?;
        Ok((call, registered))
    }
}

/// 见模块说明。
#[tauri::command]
pub async fn node_call<R: Runtime>(
    webview: Webview<R>,
    request: tauri::ipc::Request<'_>,
) -> Result<tauri::ipc::Response, Rejection> {
    let InvokeBody::Raw(body) = request.body() else {
        return Err(Rejection::Malformed("the body has to be binary"));
    };
    let bridge = webview.state::<Bridge>();
    let (call, registered) = bridge.admit(webview.label(), request.headers(), Bytes::copy_from_slice(body))?;
    let api = bridge.node.api();

    if let Some(channel) = call.channel {
        // 先答复 invoke，再经 Channel 交付：调用可能持续到窗口关闭。
        let channel: Channel<InvokeResponseBody> = channel.channel_on(webview.clone());
        tauri::async_runtime::spawn(async move {
            let send = |bytes| channel.send(InvokeResponseBody::Raw(bytes));
            call_streaming(api, call.request, &registered.cancelled, send).await;
        });
        return Ok(tauri::ipc::Response::new(Vec::new()));
    }
    registered
        .cancelled
        .run_until_cancelled(call_unary(&api, call.request))
        .await
        .map(tauri::ipc::Response::new)
        .ok_or(Rejection::Cancelled)
}

/// 取消一次调用；已经结束的忽略。
#[tauri::command]
pub fn node_cancel<R: Runtime>(webview: Webview<R>, id: String) {
    if let Some(page) = Page::from_label(webview.label()) {
        webview.state::<Bridge>().calls.cancel(page, &id);
    }
}

// MARK: 图像

/// 页面自己的来源：图像在另一个协议上，`fetch` 要读响应头（没有画面的原因）时需要它许可。
const PAGE_ORIGIN: &str = if cfg!(windows) { "http://tauri.localhost" } else { "tauri://localhost" };

/// `amai-image` 协议的处理函数。
pub fn serve_image<R: Runtime>(context: UriSchemeContext<'_, R>, request: Request<Vec<u8>>, reply: UriSchemeResponder) {
    let allowed = request.method() == Method::GET && Page::from_label(context.webview_label()).is_some();
    let app = context.app_handle().clone();
    tauri::async_runtime::spawn(async move {
        let response = if allowed {
            let api = app.state::<Bridge>().node.api();
            let target = request.uri().path_and_query().map_or("", |target| target.as_str());
            let formats = if cfg!(windows) { ImageFormats::JpegOnly } else { ImageFormats::Any };
            buffered(api.image(target, formats).await).await
        } else {
            status(StatusCode::FORBIDDEN)
        };
        reply.respond(readable_by_page(response));
    });
}

async fn buffered(response: Response<Body>) -> Response<Vec<u8>> {
    let (head, body) = response.into_parts();
    match body.collect().await {
        Ok(body) => Response::from_parts(head, body.to_bytes().into()),
        Err(_) => status(StatusCode::BAD_GATEWAY),
    }
}

fn status(status: StatusCode) -> Response<Vec<u8>> {
    let mut response = Response::new(Vec::new());
    *response.status_mut() = status;
    response.headers_mut().insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}

fn readable_by_page(mut response: Response<Vec<u8>>) -> Response<Vec<u8>> {
    let headers = response.headers_mut();
    headers.insert(header::ACCESS_CONTROL_ALLOW_ORIGIN, HeaderValue::from_static(PAGE_ORIGIN));
    headers.insert(
        header::ACCESS_CONTROL_EXPOSE_HEADERS,
        HeaderValue::from_static("x-amai-image-unavailable"),
    );
    response
}

#[cfg(test)]
#[path = "bridge/tests.rs"]
mod tests;
