//! 界面开发与端到端测试用的回环服务：把浏览器里的界面接到同一个 [`Api`]（docs/node-architecture.md §4.1）。
//!
//! 只在这个工具里，不编译进应用：应用里的页面不经过网络。浏览器里的任何网页都能向回环地址发请求，所以每次调用
//! 都要带启动时生成的令牌，并核对 `Host` 与 `Origin`。

use std::convert::Infallible;
use std::net::SocketAddr;
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;

use amai_node_core::node::assistant::Assistant;
use amai_node_core::service::images::ImageFormats;
use amai_node_core::service::{Api, Body, full_body};
use base64::Engine;
use bytes::Bytes;
use http::{HeaderMap, HeaderValue, Method, Request, Response, StatusCode, header};
use http_body_util::{BodyExt, Limited};
use hyper::body::Incoming;
use hyper_util::rt::{TokioIo, TokioTimer};
use subtle::ConstantTimeEq;
use tokio::net::TcpListener;
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

/// 请求交给谁。
#[derive(Clone)]
pub struct Backend {
    pub api: Api,
    pub shell: Option<ShellActions>,
}

/// 浏览器里没有快捷键与托盘，用请求代替：`POST /panel/open`、`/panel/close` 相当于唤出、收起助手面板，`POST /quit` 相当于退出。
#[derive(Clone)]
pub struct ShellActions {
    pub assistant: Arc<Assistant>,
    pub quit: Arc<Notify>,
}

impl ShellActions {
    async fn act(&self, path: &str) -> StatusCode {
        match path {
            "/panel/open" => {
                self.assistant.will_open().await;
                self.assistant.did_open();
            }
            "/panel/close" => self.assistant.did_close(),
            "/quit" => self.quit.notify_one(),
            _ => return StatusCode::NOT_FOUND,
        }
        StatusCode::NO_CONTENT
    }
}

/// 界面的请求都很小；超过它的一律拒绝。
const MAX_REQUEST_BYTES: usize = 4 * 1024 * 1024;

pub struct ServeOptions {
    /// 界面的静态文件（`src/node/ui/dist`）。没有时只提供接口，页面由 Vite 的开发服务给出。
    pub assets: Option<PathBuf>,
    /// 另外允许的来源（Vite 开发服务的地址）。自己的来源总是允许。
    pub origins: Vec<String>,
    /// 按 WebView2 的条件取图像（只要 JPEG）。
    pub image_formats: ImageFormats,
}

pub struct Server {
    pub address: SocketAddr,
    pub token: String,
    listener: TcpListener,
    state: Arc<State>,
}

struct State {
    token: String,
    hosts: [String; 2],
    origins: Vec<String>,
    assets: Option<PathBuf>,
    image_formats: ImageFormats,
}

impl Server {
    /// 只在回环地址上监听；`port` 为 0 时由系统选。
    pub async fn bind(port: u16, options: ServeOptions) -> std::io::Result<Self> {
        let listener = TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, port)).await?;
        let address = listener.local_addr()?;
        let token = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(rand::random::<[u8; 24]>());
        let hosts = [format!("127.0.0.1:{}", address.port()), format!("localhost:{}", address.port())];
        let mut origins: Vec<String> = hosts.iter().map(|host| format!("http://{host}")).collect();
        origins.extend(options.origins);
        let state = State {
            token: token.clone(),
            hosts,
            origins,
            assets: options.assets,
            image_formats: options.image_formats,
        };
        Ok(Self { address, token, listener, state: Arc::new(state) })
    }

    /// 在浏览器里打开的地址。令牌放在 `#` 之后：不会进入请求、日志与 Referer。
    pub fn url(&self, page: &str) -> String {
        format!("http://{}/{page}#token={}", self.address, self.token)
    }

    /// 把请求交给 `backend`，直到取消；已经建立的连接随之断开。之后可以换一个再来：地址与令牌不变。
    pub async fn run(&self, backend: Backend, cancel: &CancellationToken) {
        loop {
            let stream = tokio::select! {
                () = cancel.cancelled() => return,
                accepted = self.listener.accept() => match accepted {
                    Ok((stream, _)) => stream,
                    Err(error) => {
                        tracing::warn!(kind = ?error.kind(), "accept failed");
                        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
                        continue;
                    }
                },
            };
            let (state, backend, cancel) = (self.state.clone(), backend.clone(), cancel.clone());
            tokio::spawn(async move {
                let service = hyper::service::service_fn(move |request| {
                    let (state, backend) = (state.clone(), backend.clone());
                    async move { Ok::<_, Infallible>(state.handle(&backend, request).await) }
                });
                let connection = hyper::server::conn::http1::Builder::new()
                    .timer(TokioTimer::new())
                    .serve_connection(TokioIo::new(stream), service);
                tokio::select! {
                    // 浏览器随时会断开；断开时丢弃响应体，流式调用随之取消。
                    _ = connection => {}
                    () = cancel.cancelled() => {}
                }
            });
        }
    }
}

impl State {
    async fn handle(&self, backend: &Backend, request: Request<Incoming>) -> Response<Body> {
        let origin = request.headers().get(header::ORIGIN).cloned();
        let mut response = self.route(backend, request).await;
        if let Some(origin) = origin.filter(|origin| self.allows_origin(origin)) {
            let headers = response.headers_mut();
            headers.insert(header::ACCESS_CONTROL_ALLOW_ORIGIN, origin);
            headers.insert(header::VARY, HeaderValue::from_static("Origin"));
            headers.insert(header::ACCESS_CONTROL_EXPOSE_HEADERS, HeaderValue::from_static("*"));
        }
        response
    }

    async fn route(&self, backend: &Backend, request: Request<Incoming>) -> Response<Body> {
        let headers = request.headers();
        // 核对 Host：别的域名解析到回环地址（DNS rebinding）时，浏览器会认为是同源的。
        let host_is_ours = headers
            .get(header::HOST)
            .and_then(|host| host.to_str().ok())
            .is_some_and(|host| self.hosts.iter().any(|ours| ours == host));
        if !host_is_ours || headers.get(header::ORIGIN).is_some_and(|origin| !self.allows_origin(origin)) {
            return status(StatusCode::FORBIDDEN);
        }
        let path = request.uri().path();
        if path.starts_with("/amai.") {
            return match *request.method() {
                Method::OPTIONS => preflight(),
                Method::POST => self.call(&backend.api, request).await,
                _ => status(StatusCode::METHOD_NOT_ALLOWED),
            };
        }
        match *request.method() {
            Method::POST if !self.is_token(bearer(headers)) => return status(StatusCode::UNAUTHORIZED),
            Method::POST => {
                return status(match &backend.shell {
                    Some(shell) => shell.act(path).await,
                    None => StatusCode::NOT_FOUND,
                });
            }
            Method::GET => {}
            _ => return status(StatusCode::METHOD_NOT_ALLOWED),
        }
        if let Some(target) = request.uri().path_and_query().and_then(|target| target.as_str().strip_prefix("/images"))
        {
            // <img> 不能带请求头，图像的令牌放在查询里。
            let token = request.uri().query().into_iter().flat_map(|query| query.split('&'));
            let token = token.filter_map(|pair| pair.strip_prefix("token=")).next();
            if !self.is_token(token) {
                return status(StatusCode::UNAUTHORIZED);
            }
            return backend.api.image(target, self.image_formats).await;
        }
        self.asset(path).await
    }

    async fn call(&self, api: &Api, request: Request<Incoming>) -> Response<Body> {
        if !self.is_token(bearer(request.headers())) {
            return status(StatusCode::UNAUTHORIZED);
        }
        let (parts, body) = request.into_parts();
        let Ok(body) = Limited::new(body, MAX_REQUEST_BYTES).collect().await else {
            return status(StatusCode::PAYLOAD_TOO_LARGE);
        };
        api.call(Request::from_parts(parts, body.to_bytes())).await
    }

    /// 静态文件。页面本身不含任何数据，不要令牌。
    async fn asset(&self, path: &str) -> Response<Body> {
        let Some(file) = self.assets.as_deref().and_then(|root| asset_path(root, path)) else {
            return status(StatusCode::NOT_FOUND);
        };
        let Ok(bytes) = tokio::fs::read(&file).await else {
            return status(StatusCode::NOT_FOUND);
        };
        let mut response = Response::new(full_body(bytes));
        let headers = response.headers_mut();
        headers.insert(header::CONTENT_TYPE, HeaderValue::from_static(content_type(&file)));
        headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
        response
    }

    fn allows_origin(&self, origin: &HeaderValue) -> bool {
        self.origins.iter().any(|allowed| allowed.as_bytes() == origin.as_bytes())
    }

    fn is_token(&self, given: Option<&str>) -> bool {
        given.is_some_and(|given| given.as_bytes().ct_eq(self.token.as_bytes()).into())
    }
}

fn bearer(headers: &HeaderMap) -> Option<&str> {
    headers.get(header::AUTHORIZATION)?.to_str().ok()?.strip_prefix("Bearer ")
}

fn status(code: StatusCode) -> Response<Body> {
    let mut response = Response::new(full_body(Bytes::new()));
    *response.status_mut() = code;
    response
}

/// 页面由 Vite 给出时是跨源的调用，浏览器先问一次。
fn preflight() -> Response<Body> {
    let mut response = status(StatusCode::NO_CONTENT);
    let headers = response.headers_mut();
    headers.insert(header::ACCESS_CONTROL_ALLOW_METHODS, HeaderValue::from_static("POST"));
    headers.insert(
        header::ACCESS_CONTROL_ALLOW_HEADERS,
        HeaderValue::from_static("authorization, content-type, connect-protocol-version, connect-timeout-ms"),
    );
    headers.insert(header::ACCESS_CONTROL_MAX_AGE, HeaderValue::from_static("600"));
    response
}

/// 只允许根目录之内的普通路径；目录对应它的 `index.html`。
fn asset_path(root: &Path, path: &str) -> Option<PathBuf> {
    let relative = Path::new(path.strip_prefix('/')?);
    if !relative.components().all(|part| matches!(part, Component::Normal(_))) || path.contains(['\\', '%', ':']) {
        return None;
    }
    let file = root.join(relative);
    Some(if path.ends_with('/') { file.join("index.html") } else { file })
}

fn content_type(file: &Path) -> &'static str {
    match file.extension().and_then(|extension| extension.to_str()).unwrap_or_default() {
        "html" => "text/html; charset=utf-8",
        "js" | "mjs" => "text/javascript; charset=utf-8",
        "css" => "text/css; charset=utf-8",
        "json" | "map" => "application/json",
        "svg" => "image/svg+xml",
        "png" => "image/png",
        "woff2" => "font/woff2",
        "wasm" => "application/wasm",
        _ => "application/octet-stream",
    }
}

#[cfg(test)]
mod tests {
    use amai_contract::node;
    use amai_node_core::hub::Priority;
    use amai_node_core::service::HubForward;
    use buffa::Message;
    use connectrpc::{ConnectError, Response as RpcResponse, Router, handler_fn};
    use futures::future::BoxFuture;
    use hyper_util::client::legacy::Client;
    use hyper_util::client::legacy::connect::HttpConnector;
    use hyper_util::rt::TokioExecutor;

    use super::*;

    struct NoHub;
    impl HubForward for NoHub {
        fn forward(
            &self,
            request: Request<Bytes>,
            _: Priority,
        ) -> BoxFuture<'static, Result<Response<Body>, ConnectError>> {
            let image = request.uri().path().ends_with("/image");
            Box::pin(async move {
                if !image {
                    return Err(ConnectError::unavailable("no hub"));
                }
                let mut response = Response::new(full_body(&b"jpeg"[..]));
                response.headers_mut().insert(header::CONTENT_TYPE, HeaderValue::from_static("image/jpeg"));
                Ok(response)
            })
        }
    }

    struct Running {
        address: SocketAddr,
        token: String,
        _assets: tempfile::TempDir,
        _stop: tokio_util::sync::DropGuard,
        client: Client<HttpConnector, http_body_util::Full<Bytes>>,
    }

    async fn start() -> Running {
        let assets = tempfile::tempdir().unwrap();
        std::fs::write(assets.path().join("index.html"), "<!doctype html>").unwrap();
        let router = Router::new().route(
            "amai.node.v1.NodeService",
            "GetStatus",
            handler_fn(|_, _: node::GetStatusRequest| async { RpcResponse::ok(node::GetStatusResponse::default()) }),
        );
        let options = ServeOptions {
            assets: Some(assets.path().to_owned()),
            origins: vec!["http://localhost:5173".into()],
            image_formats: ImageFormats::Any,
        };
        let server = Server::bind(0, options).await.unwrap();
        let (address, token) = (server.address, server.token.clone());
        let cancel = CancellationToken::new();
        let backend = Backend { api: Api::new(router, Arc::new(NoHub)), shell: None };
        let stop = cancel.clone();
        tokio::spawn(async move { server.run(backend, &stop).await });
        Running {
            address,
            token,
            _assets: assets,
            _stop: cancel.drop_guard(),
            client: Client::builder(TokioExecutor::new()).build_http(),
        }
    }

    impl Running {
        async fn send(&self, request: http::request::Builder, body: Vec<u8>) -> Response<Incoming> {
            self.client.request(request.body(http_body_util::Full::new(body.into())).unwrap()).await.unwrap()
        }

        fn call(&self) -> http::request::Builder {
            Request::post(format!("http://{}/amai.node.v1.NodeService/GetStatus", self.address))
                .header("content-type", "application/proto")
        }

        fn get(&self, target: &str) -> http::request::Builder {
            Request::get(format!("http://{}{target}", self.address))
        }
    }

    #[tokio::test]
    async fn calls_need_the_token_and_a_known_origin() {
        let server = start().await;
        let body = node::GetStatusRequest::default().encode_to_vec();
        let authorization = format!("Bearer {}", server.token);
        assert_eq!(server.send(server.call(), body.clone()).await.status(), 401);
        assert_eq!(server.send(server.call().header("authorization", "Bearer x"), body.clone()).await.status(), 401);
        let allowed = server.call().header("authorization", &authorization).header("origin", "http://localhost:5173");
        let response = server.send(allowed, body.clone()).await;
        assert_eq!(response.status(), 200);
        assert_eq!(response.headers()["access-control-allow-origin"], "http://localhost:5173");
        let foreign = server.call().header("authorization", &authorization).header("origin", "https://example.com");
        let response = server.send(foreign, body.clone()).await;
        assert_eq!(response.status(), 403);
        assert!(!response.headers().contains_key("access-control-allow-origin"));
        let rebound = server.call().header("authorization", &authorization).header("host", "evil.example");
        assert_eq!(server.send(rebound, body).await.status(), 403);

        let quit = || Request::post(format!("http://{}/quit", server.address));
        assert_eq!(server.send(quit(), Vec::new()).await.status(), 401);
        assert_eq!(server.send(quit().header("authorization", &authorization), Vec::new()).await.status(), 404);
    }

    #[tokio::test]
    async fn the_preflight_answers_only_known_origins() {
        let server = start().await;
        let url = format!("http://{}/amai.v1.StatusService/GetStatus", server.address);
        let ask =
            |origin: &str| Request::builder().method(Method::OPTIONS).uri(&url).header("origin", origin.to_owned());
        let response = server.send(ask("http://localhost:5173"), Vec::new()).await;
        assert_eq!(response.status(), 204);
        assert!(response.headers()["access-control-allow-headers"].to_str().unwrap().contains("authorization"));
        assert_eq!(server.send(ask("https://example.com"), Vec::new()).await.status(), 403);
    }

    #[tokio::test]
    async fn pages_are_public_but_images_are_not() {
        let server = start().await;
        let page = server.send(server.get("/"), Vec::new()).await;
        assert_eq!(page.status(), 200);
        assert_eq!(page.headers()["content-type"], "text/html; charset=utf-8");
        assert_eq!(server.send(server.get("/missing.js"), Vec::new()).await.status(), 404);
        assert_eq!(server.send(server.get("/images/obs-1?max_height=80"), Vec::new()).await.status(), 401);
        let target = format!("/images/obs-1?max_height=80&token={}", server.token);
        let image = server.send(server.get(&target), Vec::new()).await;
        assert_eq!(image.status(), 200);
        assert_eq!(image.headers()["content-type"], "image/jpeg");
    }

    #[test]
    fn asset_paths_stay_inside_the_root() {
        let root = Path::new("/ui");
        assert_eq!(asset_path(root, "/"), Some("/ui/index.html".into()));
        assert_eq!(asset_path(root, "/assets/main.js"), Some("/ui/assets/main.js".into()));
        for path in ["", "x", "/../etc/passwd", "/a/../../b", "/%2e%2e/b", "//etc/passwd", "/c:/x", "/a\\..\\b"] {
            assert_eq!(asset_path(root, path), None, "{path}");
        }
    }
}
