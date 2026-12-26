//! 界面的入口：一个进程内的服务，界面的每次调用都经过这里（docs/node-architecture.md §4）。
//!
//! 按路径分三类：`amai.node.v1` 由本机实现；`amai.v1` 里归类为转发的方法加上令牌原样交给 Hub；
//! 少数几个由本机先做一部分（[`routes::Intercept`]）。其余一律拒绝。
//!
//! 外壳把网页的调用接到 [`Api::call`]，开发用的回环服务也是同一个入口。

use std::convert::Infallible;
use std::sync::Arc;
use std::task::{Context, Poll};

use amai_contract::node::{AssistantServiceExt, DeviceServiceExt, ExportServiceExt, NodeServiceExt};
use bytes::Bytes;
use connectrpc::{ConnectError, ConnectRpcService, Router};
use futures::future::BoxFuture;
use http::{HeaderMap, HeaderName, Request, Response, header};
use http_body_util::BodyExt;
use http_body_util::combinators::UnsyncBoxBody;
use tower::ServiceExt;

pub mod assistant;
pub mod devices;
pub mod export;
pub mod images;
pub mod intercept;
pub mod node;
pub mod routes;

use routes::Route;

use crate::hub::{HubError, Priority};

pub type BoxError = Box<dyn std::error::Error + Send + Sync>;
/// 响应体：单次调用是一整块，流式调用逐块到达。丢弃它即取消调用。
pub type Body = UnsyncBoxBody<Bytes, BoxError>;

/// 到 Hub 的原样转发：加上令牌与协议版本、排队、令牌过期时重新登录。请求与响应都不解码。
///
/// 连不上 Hub、登录被拒绝等返回 `Err`，按 Connect 的错误交给界面。
pub trait HubForward: Send + Sync + 'static {
    fn forward(
        &self,
        request: Request<Bytes>,
        priority: Priority,
    ) -> BoxFuture<'static, Result<Response<Body>, ConnectError>>;
}

/// 本机实现的全部服务。
pub struct Services {
    pub node: node::NodeApi,
    pub assistant: assistant::AssistantApi,
    pub devices: devices::DevicesApi,
    pub export: export::ExportApi,
    /// 属于 Hub、由本机先做一部分的方法。
    pub intercepted: intercept::Intercepted,
}

impl Services {
    pub fn router(self) -> Router {
        let router = NodeServiceExt::register(Arc::new(self.node), Router::new());
        let router = AssistantServiceExt::register(Arc::new(self.assistant), router);
        let router = DeviceServiceExt::register(Arc::new(self.devices), router);
        let router = ExportServiceExt::register(Arc::new(self.export), router);
        Arc::new(self.intercepted).register(router)
    }
}

/// 界面调用的入口。复制它只是多一个引用。
#[derive(Clone)]
pub struct Api {
    local: ConnectRpcService<Router>,
    hub: Arc<dyn HubForward>,
}

/// 转发时保留的请求头。其余的（来源、Cookie、界面自己加的认证头……）一概不带。
const FORWARDED_REQUEST_HEADERS: [&str; 6] = [
    "content-type",
    "content-encoding",
    "connect-protocol-version",
    "connect-timeout-ms",
    "connect-content-encoding",
    "connect-accept-encoding",
];

/// 交还给界面的响应头。`trailer-` 开头的是单次调用的尾部元数据。
fn is_forwarded_response_header(name: &HeaderName) -> bool {
    matches!(name.as_str(), "content-type" | "content-encoding" | "connect-content-encoding" | "retry-after")
        || name.as_str().starts_with("trailer-")
}

impl Api {
    /// `router` 里登记本机实现的服务，以及归类为 [`Route::Intercept`] 的方法（[`Services::router`]）。
    pub fn new(router: Router, hub: Arc<dyn HubForward>) -> Self {
        Self { local: ConnectRpcService::new(router), hub }
    }

    /// 处理界面的一次调用。总能给出响应：失败写成 Connect 的错误。
    pub async fn call(&self, request: Request<Bytes>) -> Response<Body> {
        let headers = request.headers().clone();
        let path = request.uri().path();
        match routes::route(path) {
            Route::Local | Route::Intercept(_) => self.call_local(request).await,
            Route::Forward => match self.hub.forward(clean_request(request), Priority::Interactive).await {
                Ok(response) => clean_response(response),
                Err(error) => error_response(error, &headers),
            },
            Route::Denied => {
                // 路径来自界面自己的代码，不含用户内容；仍只记方法名的长度范围内的部分。
                tracing::warn!(method = %path.chars().take(96).collect::<String>(), "interface called a method it may not call");
                error_response(ConnectError::permission_denied("not available to the interface"), &headers)
            }
        }
    }

    async fn call_local(&self, request: Request<Bytes>) -> Response<Body> {
        let request = request.map(http_body_util::Full::new);
        let response = match self.local.clone().oneshot(request).await {
            Ok(response) => response,
            Err(never) => match never {},
        };
        response.map(|body| body.map_err(Into::into).boxed_unsync())
    }
}

impl tower::Service<Request<Bytes>> for Api {
    type Response = Response<Body>;
    type Error = Infallible;
    type Future = BoxFuture<'static, Result<Self::Response, Self::Error>>;

    fn poll_ready(&mut self, _: &mut Context<'_>) -> Poll<Result<(), Self::Error>> {
        Poll::Ready(Ok(()))
    }

    fn call(&mut self, request: Request<Bytes>) -> Self::Future {
        let api = self.clone();
        Box::pin(async move { Ok(Api::call(&api, request).await) })
    }
}

/// 没有得到 Hub 的结论时给界面的说明：界面按它显示"连不上 Hub"。各种底层的原因只进日志。
pub const HUB_UNREACHABLE: &str = "hub unreachable";

/// Hub 的失败怎样交给界面：Hub 的结论原样给出；不再接受这台设备是 `unauthenticated`；其余都是没有得到结论。
pub fn interface_error(error: HubError) -> ConnectError {
    if error.needs_pairing() {
        return ConnectError::unauthenticated("this device is not paired with the hub").with_source(error);
    }
    match error {
        HubError::Call(_) => error.into(),
        HubError::Transport(_) | HubError::Auth(_) => ConnectError::unavailable(HUB_UNREACHABLE).with_source(error),
    }
}

/// 一个 Connect 错误的响应，形状与请求的种类一致（单次调用是 JSON，流式调用是结束帧）。
pub fn error_response(error: ConnectError, request_headers: &HeaderMap) -> Response<Body> {
    error.into_http_response(request_headers).map(|body| body.map_err(Into::into).boxed_unsync())
}

/// 只留下方法、路径与 Connect 需要的头。
fn clean_request(request: Request<Bytes>) -> Request<Bytes> {
    let (parts, body) = request.into_parts();
    let mut headers = HeaderMap::with_capacity(FORWARDED_REQUEST_HEADERS.len());
    for name in FORWARDED_REQUEST_HEADERS {
        if let Some(value) = parts.headers.get(name) {
            headers.insert(HeaderName::from_static(name), value.clone());
        }
    }
    let mut cleaned = Request::new(body);
    *cleaned.method_mut() = http::Method::POST;
    *cleaned.uri_mut() = http::Uri::builder().path_and_query(parts.uri.path()).build().unwrap_or_default();
    *cleaned.headers_mut() = headers;
    cleaned
}

fn clean_response(response: Response<Body>) -> Response<Body> {
    let (mut parts, body) = response.into_parts();
    let headers = std::mem::take(&mut parts.headers);
    let mut last = None;
    for (name, value) in headers {
        // 同名的后续值没有名字（HeaderMap 的迭代约定）。
        if name.is_some() {
            last = name;
        }
        if let Some(name) = last.as_ref().filter(|name| is_forwarded_response_header(name)) {
            parts.headers.append(name.clone(), value);
        }
    }
    Response::from_parts(parts, body)
}

/// 一整块的响应体。
pub fn full_body(bytes: impl Into<Bytes>) -> Body {
    http_body_util::Full::new(bytes.into()).map_err(|never| match never {}).boxed_unsync()
}

/// 请求是不是流式调用（决定错误的形状与外壳怎样交付响应）。
pub fn is_streaming(headers: &HeaderMap) -> bool {
    headers
        .get(header::CONTENT_TYPE)
        .and_then(|value| value.to_str().ok())
        .is_some_and(|value| value.starts_with("application/connect+"))
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use amai_contract::{hub, node};
    use buffa::Message;
    use connectrpc::{Response as RpcResponse, handler_fn};

    use super::*;

    /// 记下转发来的请求，按给定的结果回答。
    #[derive(Default)]
    struct FakeHub {
        seen: Mutex<Vec<(Request<Bytes>, Priority)>>,
        unreachable: bool,
    }

    impl HubForward for FakeHub {
        fn forward(
            &self,
            request: Request<Bytes>,
            priority: Priority,
        ) -> BoxFuture<'static, Result<Response<Body>, ConnectError>> {
            self.seen.lock().unwrap().push((request, priority));
            let result = if self.unreachable {
                Err(ConnectError::unavailable("hub unreachable"))
            } else {
                Ok(Response::builder()
                    .header("content-type", "application/proto")
                    .header("trailer-x", "1")
                    .header("set-cookie", "secret=1")
                    .header("amai-internal", "1")
                    .body(full_body(hub::ListChangesResponse::default().encode_to_vec()))
                    .unwrap())
            };
            Box::pin(std::future::ready(result))
        }
    }

    fn api(hub: Arc<FakeHub>) -> Api {
        let router = Router::new().route(
            "amai.v1.ObservationService",
            "EraseRange",
            handler_fn(|_, _: hub::EraseRangeRequest| async { RpcResponse::ok(hub::EraseRangeResponse::default()) }),
        );
        let router = router.route(
            "amai.node.v1.NodeService",
            "GetStatus",
            handler_fn(|_, _: node::GetStatusRequest| async {
                RpcResponse::ok(node::GetStatusResponse {
                    status: Some(node::NodeStatus { app_version: "1.2.3".into(), ..Default::default() }).into(),
                    ..Default::default()
                })
            }),
        );
        Api::new(router, hub)
    }

    fn unary(path: &str, message: &impl Message) -> Request<Bytes> {
        Request::post(path)
            .header("content-type", "application/proto")
            .header("connect-protocol-version", "1")
            .header("authorization", "Bearer from-the-page")
            .header("cookie", "a=b")
            .header("origin", "https://example.com")
            .body(message.encode_to_vec().into())
            .unwrap()
    }

    async fn bytes(response: Response<Body>) -> Bytes {
        response.into_body().collect().await.unwrap().to_bytes()
    }

    #[tokio::test]
    async fn local_methods_are_answered_without_the_hub() {
        let hub = Arc::new(FakeHub { unreachable: true, ..Default::default() });
        let response = api(hub.clone())
            .call(unary("/amai.node.v1.NodeService/GetStatus", &node::GetStatusRequest::default()))
            .await;
        assert_eq!(response.status(), 200);
        let status = node::GetStatusResponse::decode_from_slice(&bytes(response).await).unwrap();
        assert_eq!(status.status.as_option().unwrap().app_version, "1.2.3");
        assert!(hub.seen.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn forwarded_calls_keep_only_the_headers_connect_needs() {
        let hub = Arc::new(FakeHub::default());
        let request = hub::ListChangesRequest { cursor: "cursor-1".into(), ..Default::default() };
        let response = api(hub.clone()).call(unary("/amai.v1.StatusService/ListChanges", &request)).await;
        assert_eq!(response.status(), 200);
        let names: Vec<_> = response.headers().keys().map(|name| name.as_str().to_owned()).collect();
        assert_eq!(names, ["content-type", "trailer-x"]);

        let seen = hub.seen.lock().unwrap();
        let (forwarded, priority) = &seen[0];
        assert_eq!(*priority, Priority::Interactive);
        assert_eq!(forwarded.uri().path(), "/amai.v1.StatusService/ListChanges");
        let mut names: Vec<_> = forwarded.headers().keys().map(|name| name.as_str().to_owned()).collect();
        names.sort();
        assert_eq!(names, ["connect-protocol-version", "content-type"]);
        assert_eq!(hub::ListChangesRequest::decode_from_slice(forwarded.body()).unwrap().cursor, "cursor-1");
    }

    #[tokio::test]
    async fn intercepted_calls_do_not_reach_the_hub_directly() {
        let hub = Arc::new(FakeHub::default());
        let path = "/amai.v1.ObservationService/EraseRange";
        let response = api(hub.clone()).call(unary(path, &hub::EraseRangeRequest::default())).await;
        assert_eq!(response.status(), 200);
        assert!(hub.seen.lock().unwrap().is_empty());
    }

    /// 归类为"本机先做一部分"的方法漏了实现时，不能变成直接转发。
    #[tokio::test]
    async fn an_intercept_without_an_implementation_fails() {
        let hub = Arc::new(FakeHub::default());
        let response =
            api(hub.clone()).call(unary("/amai.v1.PrivacyService/SetGrant", &hub::SetGrantRequest::default())).await;
        assert!(!response.status().is_success());
        let error: serde_json::Value = serde_json::from_slice(&bytes(response).await).unwrap();
        assert_eq!(error["code"], "unimplemented");
        assert!(hub.seen.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn images_are_fetched_with_a_low_priority_and_are_not_cached() {
        use super::images::ImageFormats;

        let hub = Arc::new(FakeHub::default());
        let api = api(hub.clone());
        let response = api.image("/obs-1?max_height=360", ImageFormats::JpegOnly).await;
        assert_eq!(response.status(), 200);
        // 假的 Hub 给的不是图像：不按它说的类型交给网页。
        assert_eq!(response.headers()["content-type"], "application/octet-stream");
        assert_eq!(response.headers()["cache-control"], "no-store");
        assert_eq!(api.image("/../admin", ImageFormats::Any).await.status(), 404);

        let seen = hub.seen.lock().unwrap();
        assert_eq!(seen.len(), 1);
        assert_eq!(seen[0].1, Priority::Image);
        assert_eq!(seen[0].0.uri(), "/v1/observations/obs-1/image?max_height=360");
        assert_eq!(seen[0].0.headers()["accept"], "image/jpeg");
    }

    #[tokio::test]
    async fn denied_calls_and_an_unreachable_hub_become_connect_errors() {
        let hub = Arc::new(FakeHub { unreachable: true, ..Default::default() });
        let api = api(hub.clone());
        let denied = api.call(unary("/amai.v1.IngestService/Submit", &hub::SubmitRequest::default())).await;
        assert_eq!(denied.status(), 403);
        let error: serde_json::Value = serde_json::from_slice(&bytes(denied).await).unwrap();
        assert_eq!(error["code"], "permission_denied");
        assert!(hub.seen.lock().unwrap().is_empty());

        let failed = api.call(unary("/amai.v1.StatusService/ListChanges", &hub::ListChangesRequest::default())).await;
        assert_eq!(failed.status(), 503);
        let error: serde_json::Value = serde_json::from_slice(&bytes(failed).await).unwrap();
        assert_eq!(error["code"], "unavailable");
    }

    /// 流式调用的错误在结束帧里，HTTP 状态是 200。
    #[tokio::test]
    async fn streaming_errors_arrive_in_the_end_of_stream_frame() {
        let api = api(Arc::new(FakeHub::default()));
        let request = Request::post("/amai.v1.AssistantService/Ask")
            .header("content-type", "application/connect+proto")
            .body(Bytes::new())
            .unwrap();
        assert!(is_streaming(request.headers()));
        let response = api.call(request).await;
        assert_eq!(response.status(), 200);
        let body = bytes(response).await;
        assert_eq!(body[0], 2);
        let end: serde_json::Value = serde_json::from_slice(&body[5..]).unwrap();
        assert_eq!(end["error"]["code"], "permission_denied");
    }
}
