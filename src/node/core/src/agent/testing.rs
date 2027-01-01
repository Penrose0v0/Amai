//! 假的 Amai Agent：同样的接口（amai-agent 的 docs/api.md），回答是确定的，与它自己测试用的 `mock-acp` 相同：
//!
//! ```text
//! SEEN <词>    这个会话收到过这个词没有：yes 或 no
//! RUN <命令>   先请求批准，再报告决定
//! LOOK         收到的图像
//! SLEEP        一直等到中断
//! TAKE         等到用户再说一句，重复它
//! 其他         echo: <原文>
//! ```

use std::collections::{BTreeMap, HashMap, HashSet};
use std::convert::Infallible;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64;
use bytes::Bytes;
use futures::{SinkExt, StreamExt};
use http::{Method, Request, Response, StatusCode, header};
use http_body_util::{BodyExt, Full};
use hyper::body::Incoming;
use hyper::service::service_fn;
use hyper_util::rt::TokioIo;
use percent_encoding::percent_decode_str;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::TcpListener;
use tokio::sync::{Notify, broadcast, oneshot, watch};
use tokio_tungstenite::WebSocketStream;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::handshake::derive_accept_key;
use tokio_tungstenite::tungstenite::protocol::Role;
use tokio_util::sync::CancellationToken;

use super::endpoint::AgentEndpoint;
use super::local::LocalAgent;
use crate::hub::auth::PairingCode;
use crate::hub::endpoint::Fingerprint;
use crate::hub::keys::random;
use crate::hub::pairing::{PairingProof, Transcript};

/// 本机的令牌。
pub const TOKEN: &str = "local-token-of-the-fake-agent";
/// 每次配对显示的验证码。
pub const PAIRING_CODE: &str = "K7QM-3XPD";

#[derive(Clone)]
pub struct FakeAgent(Arc<Inner>);

struct Inner {
    directory: tempfile::TempDir,
    port: u16,
    state: Mutex<State>,
    events: broadcast::Sender<String>,
    is_frozen: watch::Sender<bool>,
}

struct State {
    running: CancellationToken,
    settings: Value,
    amai: Value,
    sessions: Vec<Value>,
    messages: HashMap<String, Vec<Value>>,
    /// 各会话里发送过的文件：给出的说明与内容。
    files: HashMap<String, Vec<(Value, Bytes)>>,
    /// 每个会话交给过模型的全部文字。
    received: HashMap<String, String>,
    allowed: HashSet<String>,
    turns: BTreeMap<String, Turn>,
    pairing: Option<PairingRequest>,
    /// 配对过的设备：编号与令牌的散列。
    clients: HashMap<String, String>,
    /// 收到的设置修改，按先后。
    changes: Vec<Value>,
    /// 安装执行层时依次发出的。遇到 `open` 且 `paste` 时等一个码。
    setup: Vec<Value>,
    submitted: Vec<String>,
    /// 要求提前启动的会话，按先后。
    warmed: Vec<String>,
    count: u64,
}

impl State {
    fn create_session(&mut self, choice: &Value) -> Value {
        self.count += 1;
        let mut session = json!({
            "id": format!("20261227-{:08x}", self.count), "backend": self.settings["default_backend"],
            "model": "", "permissions": self.settings["permissions"],
            "title": "", "origin": "api", "updated_at": jiff::Timestamp::now().to_string(), "unknown": [1],
        });
        session.as_object_mut().unwrap().extend(choice.as_object().cloned().unwrap_or_default());
        self.messages.insert(session["id"].as_str().unwrap().into(), Vec::new());
        self.sessions.push(session.clone());
        session
    }
}

struct Turn {
    events: Vec<Value>,
    cancel: CancellationToken,
    approval: Option<(String, oneshot::Sender<String>)>,
    /// 用户中途说的，还没有看。
    waiting: Vec<Prompt>,
    said_more: Arc<Notify>,
}

/// 用户说的一句，与随它来的。
struct Prompt {
    text: String,
    files: Vec<Value>,
    context: String,
    images: Vec<Value>,
}

impl Prompt {
    /// `known` 是这个会话的文件；用了别的文件时没有。
    fn read(request: &Value, known: &[(Value, Bytes)]) -> Option<Self> {
        let text = |name: &str| request[name].as_str().unwrap_or_default().to_owned();
        let ids = request["files"].as_array().cloned().unwrap_or_default();
        let files = ids.iter().map(|id| known.iter().find(|(file, _)| file["id"] == *id));
        let files = files.collect::<Option<Vec<_>>>()?;
        let pictures = files.iter().filter(|(file, _)| file["type"].as_str().unwrap().starts_with("image/"));
        let mut images: Vec<_> =
            pictures.map(|(file, data)| json!({ "mime": file["type"], "data": BASE64.encode(data) })).collect();
        images.extend(request["images"].as_array().cloned().unwrap_or_default());
        let files = files.into_iter().map(|(file, _)| file.clone()).collect();
        Some(Self { text: text("prompt"), files, context: text("context"), images })
    }

    fn event(&self, kind: &str, session: &str) -> Value {
        json!({ "type": kind, "session": session, "text": self.text, "files": self.files })
    }

    fn message(&self) -> Value {
        let mut message = message("user", &self.text, "pending");
        message["files"] = json!(self.files);
        message
    }

    /// 交给模型的上下文。
    fn sent(&self) -> String {
        let names: Vec<_> = self.files.iter().map(|file| file["name"].as_str().unwrap()).collect();
        format!("{}\n{}\n", self.context, names.join("\n"))
    }
}

struct PairingRequest {
    id: String,
    name: String,
    token_sha256: String,
    device_nonce: Vec<u8>,
    own_nonce: [u8; 32],
    attempts_left: u32,
}

impl FakeAgent {
    /// 监听本机的一个空闲端口。
    pub async fn start() -> Self {
        let directory = tempfile::tempdir().unwrap();
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let config = format!("listen = \"{}\"\n", listener.local_addr().unwrap());
        std::fs::write(directory.path().join("config.toml"), config).unwrap();
        std::fs::create_dir(directory.path().join("credentials")).unwrap();
        std::fs::write(directory.path().join("credentials/api-token"), format!("{TOKEN}\n")).unwrap();
        let state = State {
            running: CancellationToken::new(),
            settings: json!({
                "version": "v0.2.0", "machine": "Studio", "platform": "darwin/arm64", "default_backend": "one",
                "permissions": "approve-reads", "remote": "", "fingerprint": "", "amai": { "enabled": false },
                "backends": [
                    { "name": "one", "installed": true, "login": "own", "auto": true },
                    { "name": "two", "installed": true, "login": "shared", "model": "small", "auto": false },
                    { "name": "three", "installed": false, "login": "none", "auto": false },
                ],
            }),
            amai: json!({ "enabled": false, "tools": [] }),
            sessions: Vec::new(),
            messages: HashMap::new(),
            files: HashMap::new(),
            received: HashMap::new(),
            allowed: HashSet::new(),
            turns: BTreeMap::new(),
            pairing: None,
            clients: HashMap::new(),
            changes: Vec::new(),
            setup: vec![json!({ "type": "done" })],
            submitted: Vec::new(),
            warmed: Vec::new(),
            count: 0,
        };
        let port = listener.local_addr().unwrap().port();
        let (events, is_frozen) = (broadcast::Sender::new(1024), watch::Sender::new(false));
        let agent = Self(Arc::new(Inner { directory, port, state: Mutex::new(state), events, is_frozen }));
        agent.listen(listener);
        agent
    }

    fn listen(&self, listener: TcpListener) {
        let (agent, running) = (self.clone(), self.state(|state| state.running.clone()));
        tokio::spawn(async move {
            while let Some(Ok((stream, _))) = running.run_until_cancelled(listener.accept()).await {
                tokio::spawn(agent.clone().serve(stream, None));
            }
        });
    }

    /// 停下：全部连接断开，执行中的作废，连不上。
    pub fn stop(&self) {
        self.state(|state| {
            state.running.cancel();
            for (session, _) in std::mem::take(&mut state.turns) {
                state.messages.get_mut(&session).unwrap().last_mut().unwrap()["status"] = json!("interrupted");
            }
        });
        self.0.is_frozen.send_replace(false);
    }

    /// 停下之后在同一个端口上重新开始，会话还在。
    pub async fn restart(&self) {
        self.state(|state| state.running = CancellationToken::new());
        let listener = loop {
            match TcpListener::bind(("127.0.0.1", self.0.port)).await {
                Ok(listener) => break listener,
                Err(_) => tokio::time::sleep(Duration::from_millis(10)).await,
            }
        };
        self.listen(listener);
    }

    /// 停住：发给它的东西收下但不处理。
    pub fn freeze(&self) {
        self.0.is_frozen.send_replace(true);
    }

    pub fn unfreeze(&self) {
        self.0.is_frozen.send_replace(false);
    }

    pub fn endpoint(&self) -> AgentEndpoint {
        AgentEndpoint::Local { port: self.0.port, token_file: self.token_file() }
    }

    pub fn token_file(&self) -> PathBuf {
        self.0.directory.path().join("credentials/api-token")
    }

    /// 它是用户自己在这台设备上安装的那一个：不是由应用安装的，也没有附带程序。
    pub fn local(&self) -> LocalAgent {
        let home = self.0.directory.path().to_owned();
        LocalAgent { home: home.clone(), bundled: None, port: 1, shell: "/bin/sh".into(), user_home: home }
    }

    /// 改它的设置，不重新开始。
    pub fn configure(&self, change: impl FnOnce(&mut Value)) {
        self.state(|state| change(&mut state.settings));
    }

    /// `GET /v1/amai` 的回答。
    pub fn set_amai(&self, status: Value) {
        self.state(|state| state.amai = status);
    }

    pub fn set_setup(&self, steps: Vec<Value>) {
        self.state(|state| state.setup = steps);
    }

    /// 安装执行层时收到的码。
    pub fn submitted(&self) -> Vec<String> {
        self.state(|state| state.submitted.clone())
    }

    /// 要求提前启动过的会话，按先后。
    pub fn warmed(&self) -> Vec<String> {
        self.state(|state| state.warmed.clone())
    }

    /// 收到过的设置修改。
    pub fn changes(&self) -> Vec<Value> {
        self.state(|state| state.changes.clone())
    }

    /// 配对过的设备数。
    pub fn paired_clients(&self) -> usize {
        self.state(|state| state.clients.len())
    }

    /// 会话收到过的全部文字，含上下文。
    pub fn received(&self, session: &str) -> String {
        self.state(|state| state.received.get(session).cloned().unwrap_or_default())
    }

    /// 放进一个会话，像是以前留下的。
    pub fn add_session(&self, id: &str, title: &str, origin: &str, updated_at: &str) {
        let session = json!({
            "id": id, "title": title, "backend": "one", "origin": origin, "updated_at": updated_at,
        });
        self.state(|state| {
            state.sessions.push(session);
            state.messages.insert(id.into(), Vec::new());
        });
    }

    fn state<T>(&self, change: impl FnOnce(&mut State) -> T) -> T {
        change(&mut self.0.state.lock().unwrap())
    }

    /// 应答一条连接，到它结束或 Agent 停下。`remote`：经 TLS 来的，出示的是这张证书。
    pub async fn serve(
        self,
        stream: impl AsyncRead + AsyncWrite + Send + Unpin + 'static,
        remote: Option<Fingerprint>,
    ) {
        let running = self.state(|state| state.running.clone());
        let service = service_fn(move |request| {
            let agent = self.clone();
            async move { Ok::<_, Infallible>(agent.answer(request, remote).await) }
        });
        let connection = hyper::server::conn::http1::Builder::new().serve_connection(TokioIo::new(stream), service);
        running.run_until_cancelled(connection.with_upgrades()).await;
    }

    async fn thawed(&self) {
        self.0.is_frozen.subscribe().wait_for(|frozen| !frozen).await.unwrap();
    }

    async fn answer(&self, request: Request<Incoming>, remote: Option<Fingerprint>) -> Response<Full<Bytes>> {
        self.thawed().await;
        let path = request.uri().path().to_owned();
        let segments: Vec<&str> = path.trim_start_matches("/v1/").split('/').collect();
        let token = request.headers().get(header::AUTHORIZATION).and_then(|value| value.to_str().ok());
        let token = token.and_then(|value| value.strip_prefix("Bearer ")).unwrap_or_default().to_owned();
        let is_known = match remote {
            None => token == TOKEN,
            Some(_) => self.state(|state| state.clients.values().any(|hash| *hash == digest(&token))),
        };
        if !is_known && segments[0] != "pair" {
            return refuse(StatusCode::UNAUTHORIZED, "unauthorized", "invalid token");
        }
        let query = request.uri().query().unwrap_or_default().to_owned();
        match (request.method().clone(), &segments[..]) {
            (Method::GET, ["stream"]) => self.upgrade(request, |agent, socket| agent.stream(socket)),
            (Method::GET, ["backends", _, "setup"]) => {
                self.upgrade(request, |agent, socket| agent.set_up(socket, query))
            }
            (method, segments) => {
                let body = request.into_body().collect().await.map(|body| body.to_bytes()).unwrap_or_default();
                if let Some(answer) = self.answer_files(&method, segments, &query, &body) {
                    return answer;
                }
                let body: Value = serde_json::from_slice(&body).unwrap_or(Value::Null);
                self.call(&method, segments, &query, &body, remote)
            }
        }
    }

    fn call(
        &self,
        method: &Method,
        segments: &[&str],
        query: &str,
        body: &Value,
        remote: Option<Fingerprint>,
    ) -> Response<Full<Bytes>> {
        let not_found = || refuse(StatusCode::NOT_FOUND, "not_found", "not found");
        match (method.as_str(), segments) {
            ("GET", ["settings"]) => reply(&self.state(|state| state.settings.clone())),
            ("PATCH", ["settings"]) => self.change_settings(body),
            ("GET", ["amai"]) => reply(&self.state(|state| state.amai.clone())),
            ("GET", ["sessions"]) => {
                // 只提前准备过、没有问过的不列出。
                let mut sessions = self.state(|state| {
                    let is_unused =
                        |id: &str| state.warmed.iter().any(|warmed| warmed == id) && state.messages[id].is_empty();
                    let mut sessions = state.found(&parameter(query, "q"));
                    sessions.retain(|session| !is_unused(session["id"].as_str().unwrap()));
                    sessions
                });
                sessions.sort_by_key(|session| std::cmp::Reverse(session["updated_at"].as_str().unwrap().to_owned()));
                reply(&json!(sessions))
            }
            ("GET", ["backends", name, "models"]) => match *name {
                "one" => reply(&json!({ "default": "large", "models": [
                    { "id": "large", "name": "Large", "description": "thinks longer", "default_effort": "medium", "efforts": [
                        { "id": "low", "name": "Low" },
                        { "id": "medium", "name": "Medium" },
                        { "id": "high", "name": "High", "description": "slower" },
                    ] },
                    { "id": "small", "name": "Small" },
                ] })),
                "two" => refuse(StatusCode::CONFLICT, "login_required", "not signed in"),
                _ => not_found(),
            },
            ("POST", ["sessions"]) => reply(&self.state(|state| state.create_session(body))),
            ("POST", ["warm"]) => self.state(|state| {
                let session = match body["session"].as_str() {
                    Some(id) => state.sessions.iter().find(|session| session["id"] == id).cloned(),
                    None => Some(state.create_session(body)),
                };
                session.map_or_else(not_found, |session| {
                    state.warmed.push(session["id"].as_str().unwrap().into());
                    reply(&session)
                })
            }),
            ("PATCH", ["sessions", id]) => self.state(|state| {
                let names = state.settings["backends"].as_array().unwrap().iter().map(|backend| &backend["name"]);
                if body.get("backend").is_some_and(|name| !names.into_iter().any(|known| known == name)) {
                    return refuse(StatusCode::BAD_REQUEST, "invalid", "no such backend");
                }
                let session = state.sessions.iter_mut().find(|session| session["id"] == *id);
                session.map_or_else(not_found, |session| {
                    if body.get("backend").is_some_and(|name| *name != session["backend"]) {
                        session["effort"] = json!("");
                    }
                    session.as_object_mut().unwrap().extend(body.as_object().cloned().unwrap_or_default());
                    reply(session)
                })
            }),
            ("GET", ["sessions", id, "messages"]) => self
                .state(|state| state.messages.get(*id).map(|messages| json!(messages)))
                .as_ref()
                .map_or_else(not_found, reply),
            ("DELETE", ["sessions", id]) => self.state(|state| {
                if state.turns.contains_key(*id) {
                    return refuse(StatusCode::CONFLICT, "busy", "the session is busy");
                }
                state.sessions.retain(|session| session["id"] != *id);
                state.messages.remove(*id).map_or_else(not_found, |_| reply(&Value::Null))
            }),
            ("DELETE", ["clients", id]) => {
                self.state(|state| state.clients.remove(*id)).map_or_else(not_found, |_| reply(&Value::Null))
            }
            ("GET", ["pairing"]) => {
                let shown = self.state(|state| state.pairing.as_ref().map(|request| request.name.clone()));
                let shown: Vec<_> = shown.iter().map(|name| json!({ "name": name, "code": PAIRING_CODE })).collect();
                reply(&json!(shown))
            }
            ("POST", ["pair"]) => self.begin_pairing(body),
            ("POST", ["pair", id]) => self.finish_pairing(id, body, remote),
            _ => not_found(),
        }
    }

    /// 会话里的文件与图片；不是问它们的时没有。
    fn answer_files(
        &self,
        method: &Method,
        segments: &[&str],
        query: &str,
        body: &Bytes,
    ) -> Option<Response<Full<Bytes>>> {
        let given = |kind: &str, data: Bytes| {
            Response::builder().header(header::CONTENT_TYPE, kind).body(Full::new(data)).unwrap()
        };
        let kind = |name: &str| if name.ends_with(".png") { "image/png" } else { "text/plain" };
        let none = || refuse(StatusCode::NOT_FOUND, "no_file", "no such file");
        Some(match (method.as_str(), segments) {
            ("POST", ["sessions", id, "files"]) => self.state(|state| {
                state.count += 1;
                let name = parameter(query, "name");
                let id = (*id).to_owned();
                let file = json!({
                    "id": format!("FILE{}", state.count), "name": name, "type": kind(&name), "size": body.len(),
                });
                state.files.entry(id).or_default().push((file.clone(), body.clone()));
                respond(StatusCode::CREATED, &file)
            }),
            ("GET", ["sessions", id, "files", file]) => self.state(|state| {
                let files = state.files.get(*id).into_iter().flatten();
                let found = files.into_iter().find(|(known, _)| known["id"] == *file);
                found.map_or_else(none, |(file, data)| given(file["type"].as_str().unwrap(), data.clone()))
            }),
            ("GET", ["sessions", _, "picture"]) => {
                let path = parameter(query, "path");
                std::fs::read(&path).map_or_else(|_| none(), |data| given(kind(&path), data.into()))
            }
            _ => return None,
        })
    }

    /// 以新的设置重新开始：全部连接断开，马上又能连上。
    fn change_settings(&self, change: &Value) -> Response<Full<Bytes>> {
        self.state(|state| {
            if !state.turns.is_empty() {
                return refuse(StatusCode::CONFLICT, "busy", "a task is running");
            }
            let names = state.settings["backends"].as_array().unwrap().iter().map(|backend| backend["name"].clone());
            if change.get("default_backend").is_some_and(|name| !names.clone().any(|known| known == *name)) {
                return refuse(StatusCode::BAD_REQUEST, "invalid", "no such backend");
            }
            state.changes.push(change.clone());
            for (name, value) in change.as_object().unwrap() {
                match name.as_str() {
                    "models" => {
                        for backend in state.settings["backends"].as_array_mut().unwrap() {
                            if let Some(model) = value.get(backend["name"].as_str().unwrap()) {
                                backend["model"] = model.clone();
                            }
                        }
                    }
                    "amai" => {
                        let enabled = value["enabled"] == true;
                        state.settings["amai"] = json!({
                            "enabled": enabled, "url": value.get("url"), "command": value.get("command"),
                        });
                        state.amai = json!({ "enabled": enabled, "tools": if enabled { vec!["search_memory"] } else { vec![] } });
                    }
                    _ => state.settings[name] = value.clone(),
                }
            }
            let agent = self.clone();
            tokio::spawn(async move {
                // 先把回答写完。
                tokio::time::sleep(Duration::from_millis(50)).await;
                agent.stop();
                agent.restart().await;
            });
            reply(&Value::Null)
        })
    }

    // MARK: 配对

    fn begin_pairing(&self, body: &Value) -> Response<Full<Bytes>> {
        let text = |name: &str| body[name].as_str().unwrap_or_default().to_owned();
        let own_nonce = random::<32>();
        self.state(|state| {
            state.count += 1;
            let id = format!("PAIRING{}", state.count);
            state.pairing = Some(PairingRequest {
                id: id.clone(),
                name: text("name"),
                token_sha256: text("token_sha256"),
                device_nonce: BASE64.decode(text("nonce")).unwrap_or_default(),
                own_nonce,
                attempts_left: 3,
            });
            reply(&json!({ "id": id, "nonce": BASE64.encode(own_nonce), "expires_in": 300 }))
        })
    }

    fn finish_pairing(&self, id: &str, body: &Value, remote: Option<Fingerprint>) -> Response<Full<Bytes>> {
        self.state(|state| {
            let Some(request) = state.pairing.as_mut().filter(|request| request.id == id) else {
                return refuse(StatusCode::GONE, "closed", "this pairing request has ended");
            };
            let transcript = Transcript {
                hub: remote.expect("pairing needs TLS"),
                device_public_key: hex::decode(&request.token_sha256).unwrap(),
                request_id: request.id.clone(),
                device_nonce: request.device_nonce.clone(),
                hub_nonce: request.own_nonce.to_vec(),
            };
            let proof = PairingProof::derive(&PairingCode::new(PAIRING_CODE), &transcript);
            if body["proof"] != BASE64.encode(proof.device()) {
                request.attempts_left -= 1;
                let left = request.attempts_left;
                if left == 0 {
                    state.pairing = None;
                }
                let body = json!({ "error": { "code": "wrong_code", "message": "wrong code" }, "attempts_left": left });
                return respond(StatusCode::FORBIDDEN, &body);
            }
            let request = state.pairing.take().unwrap();
            state.count += 1;
            let client = format!("20261227-c{}", state.count);
            state.clients.insert(client.clone(), request.token_sha256);
            reply(&json!({ "client": client, "proof": BASE64.encode(proof.hub(&client)) }))
        })
    }

    // MARK: WebSocket

    fn upgrade<F: Future<Output = ()> + Send + 'static>(
        &self,
        mut request: Request<Incoming>,
        run: impl FnOnce(Self, WebSocketStream<TokioIo<hyper::upgrade::Upgraded>>) -> F + Send + 'static,
    ) -> Response<Full<Bytes>> {
        let accept = derive_accept_key(request.headers()[header::SEC_WEBSOCKET_KEY].as_bytes());
        let agent = self.clone();
        tokio::spawn(async move {
            let Ok(upgraded) = hyper::upgrade::on(&mut request).await else { return };
            let socket = WebSocketStream::from_raw_socket(TokioIo::new(upgraded), Role::Server, None).await;
            let running = agent.state(|state| state.running.clone());
            running.run_until_cancelled(run(agent, socket)).await;
        });
        Response::builder()
            .status(StatusCode::SWITCHING_PROTOCOLS)
            .header(header::CONNECTION, "Upgrade")
            .header(header::UPGRADE, "websocket")
            .header(header::SEC_WEBSOCKET_ACCEPT, accept)
            .body(Full::default())
            .unwrap()
    }

    async fn stream(self, mut socket: WebSocketStream<TokioIo<hyper::upgrade::Upgraded>>) {
        let (hello, mut events, run) = self.state(|state| {
            let running: BTreeMap<_, _> = state.turns.iter().map(|(id, turn)| (id, &turn.events)).collect();
            let hello = json!({ "type": "hello", "version": "v0.2.0", "machine": "Studio", "running": running });
            (hello, self.0.events.subscribe(), state.running.clone())
        });
        if socket.send(Message::text(hello.to_string())).await.is_err() {
            return;
        }
        loop {
            tokio::select! {
                event = events.recv() => {
                    let Ok(event) = event else { return };
                    if socket.send(Message::text(event)).await.is_err() { return }
                }
                message = socket.next() => {
                    let Some(Ok(message)) = message else { return };
                    self.thawed().await;
                    // 停住的时候被停下：收下的没有处理。
                    if run.is_cancelled() { return }
                    let Message::Text(text) = message else { continue };
                    if let Some(refused) = self.request(&serde_json::from_str(&text).unwrap())
                        && socket.send(Message::text(refused.to_string())).await.is_err()
                    {
                        return;
                    }
                }
            }
        }
    }

    async fn set_up(self, mut socket: WebSocketStream<TokioIo<hyper::upgrade::Upgraded>>, query: String) {
        let steps = self.state(|state| {
            state.submitted.push(format!("?{query}"));
            state.setup.clone()
        });
        for step in steps {
            if socket.send(Message::text(step.to_string())).await.is_err() {
                return;
            }
            if step["paste"] == true {
                let Some(Ok(Message::Text(text))) = socket.next().await else { return };
                let sent: Value = serde_json::from_str(&text).unwrap();
                self.state(|state| state.submitted.push(sent["code"].as_str().unwrap().into()));
            }
        }
        let _ = socket.close(None).await;
    }

    /// 经常驻连接来的请求。返回只给这个客户端的回答。
    fn request(&self, request: &Value) -> Option<Value> {
        let text = |name: &str| request[name].as_str().unwrap_or_default().to_owned();
        if let Some(answer) = request["answer"].as_str() {
            self.state(|state| {
                let id = text("approval");
                let asking =
                    state.turns.values_mut().find(|turn| turn.approval.as_ref().is_some_and(|(a, _)| *a == id));
                if let Some((_, answered)) = asking.and_then(|turn| turn.approval.take()) {
                    let _ = answered.send(answer.into());
                }
            });
            return None;
        }
        let session = text("session");
        if request["cancel"] == true {
            self.state(|state| state.turns.get(&session).inspect(|turn| turn.cancel.cancel()).is_some());
            return None;
        }
        let refuse = |code: &str, message: &str| {
            Some(json!({ "type": "rejected", "session": session, "error": { "code": code, "message": message } }))
        };
        let prompt = self.state(|state| {
            let known = state.messages.contains_key(&session);
            known.then(|| Prompt::read(request, state.files.get(&session).map_or(&[], Vec::as_slice)))
        });
        let prompt = match prompt {
            None => return refuse("not_found", "not found"),
            Some(None) => return refuse("no_file", "no such file"),
            Some(Some(prompt)) => prompt,
        };
        if self.state(|state| state.turns.contains_key(&session)) {
            if request["add"] != true || request["retry"] == true {
                return refuse("busy", "the session is busy");
            }
            self.add(&session, prompt);
            return None;
        }
        if request["retry"] == true {
            self.state(|state| {
                let messages = state.messages.get_mut(&session).unwrap();
                let keep = messages.iter().rposition(|message| message["role"] == "user").unwrap_or_default();
                messages.truncate(keep);
            });
        }
        self.begin(&session, prompt);
        None
    }

    /// 执行到一半时又说的。
    fn add(&self, session: &str, prompt: Prompt) {
        let waiting = prompt.event("waiting", session);
        self.state(|state| state.turns.get_mut(session).unwrap().waiting.push(prompt));
        self.emit(session, waiting);
        self.state(|state| state.turns[session].said_more.notify_one());
    }

    fn begin(&self, session: &str, prompt: Prompt) {
        let cancel = CancellationToken::new();
        self.state(|state| {
            state.messages.get_mut(session).unwrap().push(prompt.message());
            let found = state.sessions.iter_mut().find(|known| known["id"] == session).unwrap();
            if found["title"] == "" {
                let name = prompt.files.first().map(|file| file["name"].clone());
                found["title"] = name.filter(|_| prompt.text.is_empty()).unwrap_or_else(|| json!(prompt.text));
            }
            found["updated_at"] = json!(jiff::Timestamp::now().to_string());
            *state.received.entry(session.into()).or_default() += &prompt.sent();
            let (waiting, said_more) = (Vec::new(), Arc::default());
            let turn = Turn { events: Vec::new(), cancel: cancel.clone(), approval: None, waiting, said_more };
            state.turns.insert(session.into(), turn);
        });
        self.emit(session, prompt.event("started", session));
        let (agent, session) = (self.clone(), session.to_owned());
        let running = self.state(|state| state.running.clone());
        tokio::spawn(async move { running.run_until_cancelled(agent.run(&session, &prompt, cancel)).await });
    }

    fn emit(&self, session: &str, event: Value) {
        self.state(|state| {
            if let Some(turn) = state.turns.get_mut(session) {
                turn.events.push(event.clone());
            }
            // 没有人连着时照常执行。
            let _ = self.0.events.send(event.to_string());
        });
    }

    async fn run(&self, session: &str, prompt: &Prompt, cancel: CancellationToken) {
        let answer = cancel.run_until_cancelled(self.think(session, &prompt.text, &prompt.images)).await;
        let status = if answer.is_some() { "complete" } else { "interrupted" };
        let mut done = json!({ "type": "done", "session": session });
        if let Some(answer) = &answer {
            let middle = answer.char_indices().nth(answer.chars().count() / 2).map_or(0, |(index, _)| index);
            for piece in [&answer[..middle], &answer[middle..]] {
                self.emit(session, json!({ "type": "text", "session": session, "text": piece }));
            }
            done["message"] = message("assistant", answer, "complete");
        } else {
            done["error"] = json!({ "code": "canceled", "message": "canceled" });
        }
        let waiting = self.state(|state| {
            let messages = state.messages.get_mut(session).unwrap();
            messages.last_mut().unwrap()["status"] = json!(status);
            messages.extend(done.get("message").cloned());
            *state.received.entry(session.into()).or_default() += &format!("{}\n", prompt.text);
            let turn = state.turns.remove(session).unwrap();
            let _ = self.0.events.send(done.to_string());
            turn.waiting
        });
        // 没有来得及看的成为下一轮。
        let mut waiting = waiting.into_iter();
        if let Some(next) = waiting.next() {
            self.begin(session, next);
            waiting.for_each(|prompt| self.add(session, prompt));
        }
    }

    /// 等用户再说一句，从那里分成两段。
    async fn take(&self, session: &str, said: &str) -> Prompt {
        self.emit(session, json!({ "type": "text", "session": session, "text": said }));
        let said_more = self.state(|state| state.turns[session].said_more.clone());
        said_more.notified().await;
        let prompt = self.state(|state| {
            let prompt = state.turns.get_mut(session).unwrap().waiting.remove(0);
            let messages = state.messages.get_mut(session).unwrap();
            messages.last_mut().unwrap()["status"] = json!("complete");
            messages.extend([message("assistant", said, "complete"), prompt.message()]);
            *state.received.entry(session.into()).or_default() += &format!("{}{}\n", prompt.sent(), prompt.text);
            prompt
        });
        self.emit(session, prompt.event("added", session));
        prompt
    }

    async fn think(&self, session: &str, prompt: &str, images: &[Value]) -> String {
        if prompt == "SLEEP" {
            return std::future::pending().await;
        }
        if prompt == "TAKE" {
            return format!("took: {}", self.take(session, "waiting").await.text);
        }
        if prompt == "LOOK" {
            let one = |image: &Value| {
                let bytes = BASE64.decode(image["data"].as_str().unwrap()).unwrap().len();
                format!("{} of {bytes} bytes", image["mime"].as_str().unwrap())
            };
            return format!("sees {}", images.iter().map(one).collect::<Vec<_>>().join(", "));
        }
        if let Some(word) = prompt.strip_prefix("SEEN ") {
            return if self.received(session).contains(word) { "yes" } else { "no" }.into();
        }
        let Some(command) = prompt.strip_prefix("RUN ") else { return format!("echo: {prompt}") };
        let tool = |kind: &str, fields: Value| {
            let mut tool = json!({ "id": "tool-1" });
            tool.as_object_mut().unwrap().extend(fields.as_object().unwrap().clone());
            json!({ "type": kind, "session": session, "tool": tool })
        };
        self.emit(
            session,
            tool("tool", json!({ "name": "Bash", "title": command, "detail": command, "status": "pending" })),
        );
        let key = format!("{session}\n{command}");
        let answer = if self.state(|state| state.allowed.contains(&key)) {
            "session".into()
        } else {
            self.ask(session, command).await
        };
        if answer == "session" {
            self.state(|state| state.allowed.insert(key));
        }
        let is_allowed = answer != "deny";
        let status = if is_allowed { "completed" } else { "failed" };
        self.emit(session, tool("tool_update", json!({ "status": status, "result": format!("ran: {is_allowed}") })));
        if is_allowed { "run allowed" } else { "run refused" }.into()
    }

    async fn ask(&self, session: &str, command: &str) -> String {
        let (answered, answer) = oneshot::channel();
        let id = self.state(|state| {
            state.count += 1;
            let id = format!("APPROVAL{}", state.count);
            state.turns.get_mut(session).unwrap().approval = Some((id.clone(), answered));
            id
        });
        let expires = jiff::Timestamp::now() + Duration::from_secs(120);
        let mut approval = json!({
            "id": id, "title": command, "detail": format!("command: {command}"), "kind": "execute",
            "grant": format!("running exactly: {command}"), "expires": expires.to_string(),
        });
        self.emit(session, json!({ "type": "approval", "session": session, "approval": approval }));
        // 停下的时候没有人回答过。
        let Ok(answer) = answer.await else { return std::future::pending().await };
        approval["answer"] = json!(answer);
        self.emit(session, json!({ "type": "approval", "session": session, "approval": approval }));
        answer
    }
}

impl State {
    /// 标题或消息里有 `query` 的每个词的会话，带上符合的那条消息。
    fn found(&self, query: &str) -> Vec<Value> {
        let words: Vec<_> = query.split_whitespace().collect();
        let has = |text: &Value| words.iter().all(|word| text.as_str().unwrap_or_default().contains(word));
        let found = self.sessions.iter().filter_map(|session| {
            let messages = self.messages.get(session["id"].as_str().unwrap()).into_iter().flatten();
            let mut texts = messages.map(|message| &message["text"]);
            let matching = texts.find(|text| !words.is_empty() && has(text));
            let mut session = session.clone();
            if let Some(text) = matching {
                session["match"] = text.clone();
            }
            (matching.is_some() || has(&session["title"])).then_some(session)
        });
        found.collect()
    }
}

/// 查询里的一个参数；没有时为空。
fn parameter(query: &str, name: &str) -> String {
    let mut pairs = query.split('&').filter_map(|pair| pair.split_once('='));
    let value = pairs.find(|(known, _)| *known == name).map(|(_, value)| value).unwrap_or_default();
    percent_decode_str(value).decode_utf8().unwrap().into_owned()
}

fn message(role: &str, text: &str, status: &str) -> Value {
    json!({ "role": role, "text": text, "status": status, "created_at": jiff::Timestamp::now().to_string() })
}

fn digest(token: &str) -> String {
    hex::encode(Sha256::digest(token))
}

fn reply(body: &Value) -> Response<Full<Bytes>> {
    respond(StatusCode::OK, body)
}

fn refuse(status: StatusCode, code: &str, message: &str) -> Response<Full<Bytes>> {
    respond(status, &json!({ "error": { "code": code, "message": message } }))
}

fn respond(status: StatusCode, body: &Value) -> Response<Full<Bytes>> {
    let body = if body.is_null() { Bytes::new() } else { body.to_string().into() };
    Response::builder().status(status).body(Full::new(body)).unwrap()
}
