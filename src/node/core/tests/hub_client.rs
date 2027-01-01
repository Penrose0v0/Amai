//! [`HubClient`] 与登录，对着一个按脚本应答的假 Hub：请求头、连接的复用与断开、重试、流的各种结束方式。
//!
//! 假 Hub 直接读写套接字，能给出真实的 Hub 不容易造出来的情况（拆开的帧、写到一半断开、不回答）。
//! 与真实 Hub 的往返在 `hub_integration.rs`。
#![cfg(unix)]

mod hub_support;

use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_contract::hub::{
    CreateChallengeRequest, CreateChallengeResponse, GetObservationRequest, GetObservationResponse, GetStatusRequest,
    LoginRequest, LoginResponse, ObservationServiceClient, PairRequest, PairResponse, StatusServiceClient,
    WatchChangesRequest, WatchChangesResponse,
};
use amai_node_core::clock::Clock;
use amai_node_core::hub::auth::{
    AccessToken, DeviceDescription, DeviceKeyAuthenticator, Enrollment, HubAuthenticator, LocalTokenAuthenticator,
    PairingCode,
};
use amai_node_core::hub::errors::{HubAuthError, HubTransportError};
use amai_node_core::hub::keys::{DeviceIdentity, DeviceKey, DeviceKeyStore};
use amai_node_core::hub::testing::MemorySecrets;
use amai_node_core::hub::{HubClient, HubEndpoint, HubError};
use base64::Engine;
use buffa::Message;
use bytes::Bytes;
use connectrpc::ErrorCode;
use connectrpc::client::CallOptions;
use futures::FutureExt;
use futures::future::BoxFuture;
use http::{HeaderMap, Method, Request, StatusCode};
use http_body_util::BodyExt;
use hub_support::Logs;
use p256::ecdsa::signature::Verifier;
use p256::ecdsa::{Signature, VerifyingKey};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::watch;
use tokio_util::task::AbortOnDropHandle;

/// 等一件应该马上发生的事。机器很忙时也够，真的卡住时测试会失败而不是挂住。
const SOON: Duration = Duration::from_secs(20);

#[derive(Clone, Debug)]
struct Received {
    /// 第几条连接，从 0 开始。
    connection: usize,
    line: String,
    headers: HashMap<String, String>,
    body: Bytes,
}

impl Received {
    fn header(&self, name: &str) -> Option<&str> {
        self.headers.get(name).map(String::as_str)
    }

    fn message<M: Message + Default>(&self) -> M {
        M::decode_from_slice(&self.body).unwrap()
    }
}

enum Step {
    Write(Vec<u8>),
    /// 不再写，等客户端断开。
    Hang,
    /// 断开。
    Close,
}

type Reply = Box<dyn FnOnce(&Received) -> Vec<Step> + Send>;

/// 依次用准备好的应答回答收到的请求，不管从哪条连接来。应答用完之后的请求只记录、不回答。
struct FakeHub {
    directory: tempfile::TempDir,
    received: watch::Receiver<Vec<Received>>,
    /// 因为客户端断开而结束的连接数。
    disconnected: watch::Receiver<usize>,
    _task: AbortOnDropHandle<()>,
}

struct Serving {
    replies: Mutex<VecDeque<Reply>>,
    received: watch::Sender<Vec<Received>>,
    disconnected: watch::Sender<usize>,
}

impl FakeHub {
    fn start(replies: impl IntoIterator<Item = Reply>) -> Self {
        let directory = tempfile::tempdir().unwrap();
        let listener = UnixListener::bind(directory.path().join("s")).unwrap();
        let (received_sender, received) = watch::channel(Vec::new());
        let (disconnected_sender, disconnected) = watch::channel(0);
        let serving = Arc::new(Serving {
            replies: Mutex::new(replies.into_iter().collect()),
            received: received_sender,
            disconnected: disconnected_sender,
        });
        let task = tokio::spawn(async move {
            // 连接的任务跟着监听一起结束。
            let mut connections = tokio::task::JoinSet::new();
            loop {
                let (stream, _) = listener.accept().await.unwrap();
                let (serving, index) = (serving.clone(), connections.len());
                connections.spawn(async move { serving.connection(index, stream).await });
            }
        });
        Self { directory, received, disconnected, _task: AbortOnDropHandle::new(task) }
    }

    fn client(&self, authenticator: impl HubAuthenticator + 'static) -> HubClient {
        HubClient::new(HubEndpoint::UnixSocket(self.directory.path().join("s")), Arc::new(authenticator))
            .with_timeout(Duration::from_secs(10))
    }

    fn received(&self) -> Vec<Received> {
        self.received.borrow().clone()
    }

    /// 等到收到了 `count` 个请求。
    async fn wait_received(&self, count: usize) {
        let mut received = self.received.clone();
        let waited = tokio::time::timeout(SOON, received.wait_for(|received| received.len() >= count)).await;
        waited.expect("the request did not arrive").unwrap();
    }

    async fn wait_disconnected(&self, count: usize) {
        let mut disconnected = self.disconnected.clone();
        let waited = tokio::time::timeout(SOON, disconnected.wait_for(|gone| *gone >= count)).await;
        waited.expect("the client did not disconnect").unwrap();
    }
}

impl Serving {
    async fn connection(&self, index: usize, mut stream: UnixStream) {
        while let Some(request) = read_request(index, &mut stream).await {
            let reply = self.replies.lock().unwrap().pop_front();
            let steps = reply.map_or_else(|| vec![Step::Hang], |reply| reply(&request));
            self.received.send_modify(|received| received.push(request));
            for step in steps {
                match step {
                    Step::Write(bytes) => {
                        if stream.write_all(&bytes).await.is_err() {
                            return self.disconnected.send_modify(|gone| *gone += 1);
                        }
                        // 让客户端分几次读到。
                        tokio::time::sleep(Duration::from_millis(5)).await;
                    }
                    Step::Hang => {
                        let _ = stream.read(&mut [0; 1]).await;
                        return self.disconnected.send_modify(|gone| *gone += 1);
                    }
                    Step::Close => return,
                }
            }
        }
        self.disconnected.send_modify(|gone| *gone += 1);
    }
}

async fn read_request(connection: usize, stream: &mut UnixStream) -> Option<Received> {
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        head.push(stream.read_u8().await.ok()?);
    }
    let head = String::from_utf8(head).unwrap();
    let mut lines = head.lines();
    let line = lines.next().unwrap().to_owned();
    let headers: HashMap<_, _> = lines
        .filter_map(|line| line.split_once(':'))
        .map(|(name, value)| (name.to_lowercase(), value.trim().to_owned()))
        .collect();
    let mut body = vec![0; headers.get("content-length").map_or(0, |length| length.parse().unwrap())];
    stream.read_exact(&mut body).await.ok()?;
    Some(Received { connection, line, headers, body: body.into() })
}

// 应答的写法。

fn reply(steps: Vec<Step>) -> Reply {
    Box::new(move |_| steps)
}

fn response(status: u16, headers: &str, body: &[u8]) -> Vec<Step> {
    let head = format!("HTTP/1.1 {status} X\r\n{headers}Content-Length: {}\r\n\r\n", body.len());
    vec![Step::Write([head.as_bytes(), body].concat())]
}

fn json(status: u16, body: &str) -> Vec<Step> {
    response(status, "Content-Type: application/json\r\n", body.as_bytes())
}

fn message(message: &impl Message) -> Vec<Step> {
    response(200, "Content-Type: application/proto\r\n", &message.encode_to_vec())
}

fn chunked(content_type: &str, pieces: &[&[u8]]) -> Vec<Step> {
    let head = format!("HTTP/1.1 200 X\r\nContent-Type: {content_type}\r\nTransfer-Encoding: chunked\r\n\r\n");
    let mut steps = vec![Step::Write(head.into())];
    for piece in pieces {
        steps.push(Step::Write([format!("{:x}\r\n", piece.len()).as_bytes(), piece, b"\r\n"].concat()));
    }
    steps
}

const LAST_CHUNK: &[u8] = b"0\r\n\r\n";

/// 一个流：给出的片段，然后正常结束。
fn stream(pieces: &[&[u8]]) -> Vec<Step> {
    let mut steps = chunked("application/connect+proto", pieces);
    steps.push(Step::Write(LAST_CHUNK.into()));
    steps
}

fn envelope(flags: u8, payload: &[u8]) -> Vec<u8> {
    [&[flags], &u32::try_from(payload.len()).unwrap().to_be_bytes()[..], payload].concat()
}

fn end_of_stream(json: &str) -> Vec<u8> {
    envelope(2, json.as_bytes())
}

fn change(cursor: &str) -> Vec<u8> {
    envelope(0, &WatchChangesResponse { next_cursor: cursor.into(), ..Default::default() }.encode_to_vec())
}

fn observation(id: &str) -> GetObservationResponse {
    let mut reply = GetObservationResponse::default();
    reply.observation.get_or_insert_default().id = id.into();
    reply
}

const UNAUTHENTICATED: &str = r#"{"code":"unauthenticated","message":"unauthenticated"}"#;
const BUSY: &str = r#"{"code":"resource_exhausted","message":"too many concurrent requests; retry later"}"#;

/// 依次给出的令牌；被拒绝时换下一个，最后一个一直用。
struct Tokens(Mutex<VecDeque<&'static str>>);

impl Tokens {
    fn new(tokens: &[&'static str]) -> Self {
        Self(Mutex::new(tokens.iter().copied().collect()))
    }
}

impl HubAuthenticator for Tokens {
    fn token<'a>(
        &'a self,
        _hub: &'a HubClient,
        rejected: Option<&'a AccessToken>,
    ) -> BoxFuture<'a, Result<AccessToken, HubError>> {
        let mut tokens = self.0.lock().unwrap();
        if rejected.is_some() && tokens.len() > 1 {
            tokens.pop_front();
        }
        let token = AccessToken::new(tokens[0]).unwrap();
        async { Ok(token) }.boxed()
    }
}

async fn get_observation(hub: &HubClient, id: &str) -> Result<String, HubError> {
    let request = GetObservationRequest { id: id.into(), ..Default::default() };
    let reply = hub.service(ObservationServiceClient::new).get_observation(request).await?.into_owned();
    Ok(reply.observation.into_option().unwrap_or_default().id)
}

async fn get_status(hub: &HubClient) -> Result<(), HubError> {
    hub.service(StatusServiceClient::new).get_status(GetStatusRequest::default()).await?;
    Ok(())
}

/// 读完一个流：读到的游标，与结束的方式。
async fn watch_changes(hub: &HubClient) -> (Vec<String>, Result<(), HubError>) {
    let mut cursors = Vec::new();
    let request = WatchChangesRequest { cursor: "c0".into(), ..Default::default() };
    let mut stream = match hub.service(StatusServiceClient::new).watch_changes(request).await {
        Ok(stream) => stream,
        Err(error) => return (cursors, Err(error.into())),
    };
    loop {
        match stream.message().await {
            Ok(Some(message)) => cursors.push(message.to_owned_message().next_cursor),
            Ok(None) => return (cursors, Ok(())),
            Err(error) => return (cursors, Err(error.into())),
        }
    }
}

// 单次调用。

#[tokio::test]
async fn a_call_sends_the_protocol_headers_and_the_connection_is_reused() {
    let second = observation("o-2").encode_to_vec();
    let mut split = chunked("application/proto", &[&second[..3], &second[3..]]);
    split.push(Step::Write(LAST_CHUNK.into()));
    let fake = FakeHub::start([reply(message(&observation("o-1"))), reply(split)]);
    let hub = fake.client(Tokens::new(&["t1"]));
    assert_eq!(get_observation(&hub, "o-1").await.unwrap(), "o-1");
    assert_eq!(get_observation(&hub, "o-2").await.unwrap(), "o-2");

    let received = fake.received();
    let first = &received[0];
    assert_eq!(first.line, "POST /amai.v1.ObservationService/GetObservation HTTP/1.1");
    for (name, value) in [
        ("authorization", "Bearer t1"),
        ("amai-protocol-version", "1"),
        ("connect-protocol-version", "1"),
        ("connect-timeout-ms", "10000"),
        ("content-type", "application/proto"),
    ] {
        assert_eq!(first.header(name), Some(value), "{name}");
    }
    assert_eq!(first.message::<GetObservationRequest>().id, "o-1");
    assert_eq!(received.iter().map(|request| request.connection).collect::<Vec<_>>(), [0, 0]);
}

#[tokio::test]
async fn errors_of_the_hub_keep_their_code_and_message() {
    let fake = FakeHub::start([
        reply(json(404, r#"{"code":"not_found","message":"observation o-9 not found"}"#)),
        reply(response(503, "Content-Type: text/plain\r\n", b"busy")),
    ]);
    let hub = fake.client(Tokens::new(&["t1"]));
    let Err(HubError::Call(missing)) = get_observation(&hub, "o-9").await else { panic!("expected a refusal") };
    assert_eq!((missing.code, missing.message.as_str()), (ErrorCode::NotFound, "observation o-9 not found"));
    // 说明里可能有标识：只在需要的地方取，不随错误一起写出来。
    assert!(!missing.to_string().contains("o-9"));
    // 不是 Connect 的错误体：按状态码。
    assert_eq!(get_observation(&hub, "o-1").await.unwrap_err().code(), Some(ErrorCode::Unavailable));
}

#[tokio::test]
async fn a_rejected_token_is_replaced_once() {
    let fake = FakeHub::start([
        reply(json(401, UNAUTHENTICATED)),
        reply(message(&observation("o-1"))),
        reply(json(401, UNAUTHENTICATED)),
        reply(json(401, UNAUTHENTICATED)),
    ]);
    let hub = fake.client(Tokens::new(&["old", "new"]));
    assert_eq!(get_observation(&hub, "o-1").await.unwrap(), "o-1");
    let used = |request: &Received| request.header("authorization").unwrap().to_owned();
    assert_eq!(fake.received().iter().map(used).collect::<Vec<_>>(), ["Bearer old", "Bearer new"]);
    // 新的也被拒绝：是结论，不再试。
    let error = get_observation(&hub, "o-1").await.unwrap_err();
    assert!(error.needs_pairing());
    assert_eq!(fake.received().len(), 4);
}

#[tokio::test]
async fn a_slow_call_times_out_disconnects_and_the_next_call_works() {
    let fake = FakeHub::start([reply(vec![Step::Hang]), reply(message(&observation("o-1")))]);
    let hub = fake.client(Tokens::new(&["t1"]));
    let error = get_observation(&hub.with_timeout(Duration::from_millis(100)), "o-1").await.unwrap_err();
    assert_eq!(error, HubTransportError::TimedOut.into());
    fake.wait_disconnected(1).await;
    assert_eq!(get_observation(&hub, "o-1").await.unwrap(), "o-1");
}

/// 响应头按时到了，响应体没有：时限照样有效。
#[tokio::test]
async fn a_reply_that_stops_halfway_times_out() {
    let head = "HTTP/1.1 200 X\r\nContent-Type: application/proto\r\nContent-Length: 100\r\n\r\nabc";
    let fake = FakeHub::start([reply(vec![Step::Write(head.into()), Step::Hang])]);
    let hub = fake.client(Tokens::new(&["t1"])).with_timeout(Duration::from_millis(200));
    assert_eq!(get_observation(&hub, "o-1").await.unwrap_err(), HubTransportError::TimedOut.into());
    fake.wait_disconnected(1).await;
}

#[tokio::test]
async fn cancelling_a_call_disconnects() {
    let fake = FakeHub::start([reply(vec![Step::Hang])]);
    let hub = fake.client(Tokens::new(&["t1"]));
    let call = tokio::spawn(async move { get_observation(&hub, "o-1").await });
    fake.wait_received(1).await;
    call.abort();
    fake.wait_disconnected(1).await;
}

/// 调用方给出的时限优先于缺省的。
#[tokio::test]
async fn a_timeout_given_for_one_call_is_used_for_it() {
    let fake = FakeHub::start([reply(message(&observation("o-1")))]);
    let hub = fake.client(Tokens::new(&["t1"]));
    let options = CallOptions::default().with_timeout(Duration::from_millis(7500));
    let service = hub.service(ObservationServiceClient::new);
    service.get_observation_with_options(GetObservationRequest::default(), options).await.unwrap();
    assert_eq!(fake.received()[0].header("connect-timeout-ms"), Some("7500"));
}

#[tokio::test]
async fn an_idle_connection_the_hub_has_closed_is_replaced_and_a_new_one_is_not_retried() {
    let mut last = message(&observation("o-1"));
    last.push(Step::Close);
    let fake = FakeHub::start([
        reply(message(&observation("o-1"))),
        // 请求到了旧连接上，Hub 没有回答就关掉了它。
        reply(vec![Step::Close]),
        reply(last),
        // 新的连接上也没有回答：失败，不再重试。
        reply(vec![Step::Close]),
    ]);
    let hub = fake.client(Tokens::new(&["t1"]));
    for _ in 0..2 {
        assert_eq!(get_observation(&hub, "o-1").await.unwrap(), "o-1");
    }
    let connections = |fake: &FakeHub| fake.received().iter().map(|request| request.connection).collect::<Vec<_>>();
    assert_eq!(connections(&fake), [0, 0, 1]);
    // Hub 已经关掉的连接不再拿来用。
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(get_observation(&hub, "o-1").await.unwrap_err(), HubTransportError::Closed.into());
    assert_eq!(connections(&fake), [0, 0, 1, 2]);
}

#[tokio::test]
async fn a_hub_that_is_not_there_is_unreachable() {
    let nowhere = tempfile::tempdir().unwrap().path().join("s");
    let hub = HubClient::new(HubEndpoint::UnixSocket(nowhere), Arc::new(Tokens::new(&["t1"])));
    let error = get_observation(&hub, "o-1").await.unwrap_err();
    assert_eq!(error, HubTransportError::Unreachable(std::io::ErrorKind::NotFound).into());
    assert!(error.is_transient() && !error.needs_pairing());
}

// 流。

#[tokio::test]
async fn a_stream_yields_each_message_and_ends_at_the_end_frame() {
    // 第一条消息拆在两块里，第二条与结束帧在同一块里。
    let (one, two) = (change("c1"), [change("c2"), end_of_stream("{}")].concat());
    let fake = FakeHub::start([reply(stream(&[&one[..4], &one[4..], &two]))]);
    let hub = fake.client(Tokens::new(&["t1"]));
    let (cursors, end) = watch_changes(&hub).await;
    assert_eq!((cursors, end), (vec!["c1".to_owned(), "c2".to_owned()], Ok(())));

    let sent = &fake.received()[0];
    assert_eq!(sent.header("content-type"), Some("application/connect+proto"));
    assert_eq!(sent.header("authorization"), Some("Bearer t1"));
    assert_eq!(sent.header("amai-protocol-version"), Some("1"));
    // 流可以一直开着：不能告诉 Hub 三十秒后断开。
    assert_eq!(sent.header("connect-timeout-ms"), None);
    assert_eq!(WatchChangesRequest::decode_from_slice(&sent.body[5..]).unwrap().cursor, "c0");
}

/// 一直没有消息的流到了时限也不断；第一条消息可以在响应头之后很久才来。
#[tokio::test]
async fn an_open_stream_outlives_the_timeout() {
    let first = change("c1");
    let mut steps = chunked("application/connect+proto", &[]);
    steps.extend((0..300).map(|_| Step::Write(Vec::new())));
    steps.extend(stream(&[&first, &end_of_stream("{}")]).into_iter().skip(1));
    let fake = FakeHub::start([reply(steps)]);
    let hub = fake.client(Tokens::new(&["t1"])).with_timeout(Duration::from_millis(1200));
    assert_eq!(watch_changes(&hub).await, (vec!["c1".to_owned()], Ok(())));
}

#[tokio::test]
async fn an_error_at_the_end_of_a_stream_comes_after_its_messages() {
    let end = end_of_stream(r#"{"error":{"code":"permission_denied","message":"only the owner"}}"#);
    let fake = FakeHub::start([reply(stream(&[&change("c1"), &end]))]);
    let (cursors, end) = watch_changes(&fake.client(Tokens::new(&["t1"]))).await;
    assert_eq!(cursors, ["c1"]);
    let Err(HubError::Call(error)) = end else { panic!("expected a refusal") };
    assert_eq!((error.code, error.message.as_str()), (ErrorCode::PermissionDenied, "only the owner"));
}

#[tokio::test]
async fn a_stream_cut_off_before_the_end_frame_is_an_error() {
    let mut cut = chunked("application/connect+proto", &[&change("c1")]);
    cut.push(Step::Close);
    let fake = FakeHub::start([reply(cut)]);
    let (cursors, end) = watch_changes(&fake.client(Tokens::new(&["t1"]))).await;
    assert_eq!((cursors.as_slice(), end), (&["c1".to_owned()][..], Err(HubTransportError::Closed.into())));
}

#[tokio::test]
async fn dropping_a_stream_disconnects() {
    let mut open = chunked("application/connect+proto", &[&change("c1")]);
    open.push(Step::Hang);
    let fake = FakeHub::start([reply(open)]);
    let hub = fake.client(Tokens::new(&["t1"]));
    let mut stream = hub.service(StatusServiceClient::new).watch_changes(WatchChangesRequest::default()).await.unwrap();
    assert!(stream.message().await.unwrap().is_some());
    drop(stream);
    fake.wait_disconnected(1).await;
}

/// 单次调用在 Hub 关掉的旧连接上会重发一次，流不会：提问做两次就是调用两次模型。
#[tokio::test]
async fn a_stream_is_never_sent_twice() {
    let fake = FakeHub::start([reply(message(&observation("o-1"))), reply(vec![Step::Close])]);
    let hub = fake.client(Tokens::new(&["t1"]));
    get_observation(&hub, "o-1").await.unwrap();
    assert_eq!(watch_changes(&hub).await, (vec![], Err(HubTransportError::Closed.into())));
    let connections: Vec<_> = fake.received().iter().map(|request| request.connection).collect();
    assert_eq!(connections, [0, 1]);
}

/// 流被拒绝时状态是 200，原因在唯一的一帧里。
#[tokio::test]
async fn a_refused_stream_signs_in_again_or_waits_its_turn() {
    let refused = |error: &str| reply(stream(&[&end_of_stream(&format!(r#"{{"error":{error}}}"#))]));
    let fake = FakeHub::start([
        refused(UNAUTHENTICATED),
        refused(BUSY),
        reply(stream(&[&change("c1"), &end_of_stream("{}")])),
        refused(UNAUTHENTICATED),
        refused(UNAUTHENTICATED),
    ]);
    let hub = fake.client(Tokens::new(&["old", "new"]));
    assert_eq!(watch_changes(&hub).await, (vec!["c1".to_owned()], Ok(())));
    let used: Vec<_> =
        fake.received().iter().map(|request| request.header("authorization").unwrap().to_owned()).collect();
    assert_eq!(used, ["Bearer old", "Bearer new", "Bearer new"]);
    let (_, end) = watch_changes(&hub).await;
    assert!(end.unwrap_err().needs_pairing());
}

// 并发。

#[tokio::test]
async fn a_busy_hub_is_asked_again_but_other_limits_are_final() {
    let final_answer = r#"{"code":"resource_exhausted","message":"too many conversations in progress"}"#;
    let fake = FakeHub::start([
        reply(json(429, BUSY)),
        // 普通端点的写法。
        reply(json(429, r#"{"error":"resource_exhausted"}"#)),
        reply(message(&observation("o-1"))),
        reply(json(429, final_answer)),
    ]);
    let hub = fake.client(Tokens::new(&["t1"]));
    assert_eq!(get_observation(&hub, "o-1").await.unwrap(), "o-1");
    let Err(HubError::Call(error)) = get_observation(&hub, "o-1").await else { panic!("expected a refusal") };
    assert_eq!(error.message, "too many conversations in progress");
    assert_eq!(fake.received().len(), 4);
}

#[tokio::test]
async fn no_more_than_four_requests_are_sent_at_once() {
    let fake = FakeHub::start([]);
    let hub = fake.client(Tokens::new(&["t1"]));
    let mut calls: VecDeque<_> = (0..6)
        .map(|_| {
            let hub = hub.clone();
            tokio::spawn(async move { get_observation(&hub, "o-1").await })
        })
        .collect();
    fake.wait_received(4).await;
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(fake.received().len(), 4);
    // 放弃一个，位置就让给下一个。
    calls.pop_front().unwrap().abort();
    fake.wait_received(5).await;
    calls.iter().for_each(|call| call.abort());
}

// 普通 HTTP 与转发。

#[tokio::test]
async fn plain_http_leaves_other_statuses_to_the_caller() {
    let fake = FakeHub::start([
        reply(response(404, "X-Amai-Image-Unavailable: expired\r\n", b"")),
        reply(response(200, "Content-Type: image/heic\r\n", b"image")),
    ]);
    let hub = fake.client(Tokens::new(&["t1"]));
    let path = "/v1/observations/o-1/image?max_height=10";
    let gone = hub.http(Method::GET, path, HeaderMap::new(), Bytes::new(), None).await.unwrap();
    assert_eq!(gone.status(), StatusCode::NOT_FOUND);
    assert_eq!(gone.headers()["x-amai-image-unavailable"], "expired");
    let image = hub.http(Method::GET, path, HeaderMap::new(), Bytes::new(), None).await.unwrap();
    assert_eq!(image.body().as_ref(), b"image");
    let received = fake.received();
    assert_eq!(received[0].line, format!("GET {path} HTTP/1.1"));
    assert_eq!(received[0].header("amai-protocol-version"), Some("1"));
    // 没有响应体的回答之后，连接照样留着用。
    assert_eq!(received[1].connection, 0);
}

#[tokio::test]
async fn forwarding_passes_bodies_through_untouched_and_drops_unrelated_headers() {
    let frames = [change("c1"), end_of_stream("{}")].concat();
    let fake = FakeHub::start([reply(stream(&[&frames])), reply(json(404, r#"{"code":"not_found"}"#))]);
    let hub = fake.client(Tokens::new(&["t1"]));
    let sent = envelope(0, b"not decoded");
    let request = |content_type: &str| {
        Request::post("https://app.localhost/amai.v1.StatusService/WatchChanges")
            .header("content-type", content_type)
            .header("connect-protocol-version", "1")
            .header("authorization", "Bearer from-the-page")
            .header("cookie", "a=b")
            .header("origin", "https://app.localhost")
            .body(Bytes::from(sent.clone()))
            .unwrap()
    };
    let reply = hub.forward(request("application/connect+proto")).await.unwrap();
    assert_eq!(
        (reply.status(), &reply.headers()["content-type"]),
        (StatusCode::OK, &"application/connect+proto".parse().unwrap())
    );
    assert!(!reply.headers().contains_key("transfer-encoding"));
    assert_eq!(reply.into_body().collect().await.unwrap().to_bytes(), frames);

    let received = &fake.received()[0];
    assert_eq!(received.line, "POST /amai.v1.StatusService/WatchChanges HTTP/1.1");
    assert_eq!(received.body, sent);
    assert_eq!(received.header("authorization"), Some("Bearer t1"));
    assert_eq!((received.header("cookie"), received.header("origin")), (None, None));

    // Hub 的拒绝也原样交回，不变成错误。
    let refused = hub.forward(request("application/proto")).await.unwrap();
    assert_eq!(refused.status(), StatusCode::NOT_FOUND);
    assert_eq!(refused.into_body().collect().await.unwrap().to_bytes(), r#"{"code":"not_found"}"#);
}

#[tokio::test]
async fn dropping_a_forwarded_reply_disconnects() {
    let mut open = chunked("application/connect+proto", &[&change("c1")]);
    open.push(Step::Hang);
    let fake = FakeHub::start([reply(open)]);
    let request = Request::post("/amai.v1.AssistantService/Ask")
        .header("content-type", "application/connect+proto")
        .body(Bytes::new())
        .unwrap();
    let mut reply = fake.client(Tokens::new(&["t1"])).forward(request).await.unwrap();
    assert!(reply.body_mut().frame().await.unwrap().is_ok());
    drop(reply);
    fake.wait_disconnected(1).await;
}

// 登录。

struct TestClock(Mutex<jiff::Timestamp>);

impl TestClock {
    fn new() -> Arc<Self> {
        Arc::new(Self(Mutex::new(jiff::Timestamp::from_second(1_800_000_000).unwrap())))
    }

    fn advance(&self, seconds: u64) {
        *self.0.lock().unwrap() += Duration::from_secs(seconds);
    }
}

impl Clock for TestClock {
    fn now(&self) -> jiff::Timestamp {
        *self.0.lock().unwrap()
    }

    fn monotonic_nanos(&self) -> u64 {
        0
    }
}

struct Device {
    secrets: MemorySecrets,
    clock: Arc<TestClock>,
    /// Hub 的数据目录：里面有引导令牌。
    hub_data: tempfile::TempDir,
}

impl Device {
    fn new() -> Self {
        let hub_data = tempfile::tempdir().unwrap();
        std::fs::write(hub_data.path().join(LocalTokenAuthenticator::FILE_NAME), "amai-local.secret\n").unwrap();
        Self { secrets: MemorySecrets::default(), clock: TestClock::new(), hub_data }
    }

    /// 已经配对过：身份保存着。
    async fn paired() -> Self {
        let device = Self::new();
        device.keys().save(&DeviceIdentity { device_id: "dev-1".into(), key: DeviceKey::generate() }).await.unwrap();
        device
    }

    fn keys(&self) -> DeviceKeyStore {
        DeviceKeyStore::new(Arc::new(self.secrets.clone()), "test", "hub")
    }

    fn local(&self) -> Enrollment {
        Enrollment::Local(LocalTokenAuthenticator::new(self.hub_data.path()))
    }

    fn authenticator(&self, enrollment: Enrollment) -> DeviceKeyAuthenticator {
        let description = DeviceDescription { name: "test".into(), platform: "macos" };
        DeviceKeyAuthenticator::new(self.keys(), enrollment, description, self.clock.clone())
    }
}

fn challenge() -> Reply {
    reply(message(&CreateChallengeResponse { nonce: vec![7; 32], ..Default::default() }))
}

fn login(token: &str, expires_in_seconds: i64) -> Reply {
    reply(message(&LoginResponse { access_token: token.into(), expires_in_seconds, ..Default::default() }))
}

fn status() -> Reply {
    reply(response(200, "Content-Type: application/proto\r\n", b""))
}

fn paths(fake: &FakeHub) -> Vec<String> {
    fake.received().iter().map(|request| request.line.split(' ').nth(1).unwrap().to_owned()).collect()
}

#[tokio::test]
async fn registers_with_the_local_token_signs_in_and_reuses_the_session() {
    let issued = json(200, r#"{"pairing_code":"AAAAA-BBBBB-CCCCC-DDDDD","expires_in_seconds":300}"#);
    let paired = PairResponse { device_id: "dev-1".into(), ..Default::default() };
    let fake = FakeHub::start([
        reply(issued),
        reply(message(&paired)),
        challenge(),
        login("access-1", 900),
        status(),
        status(),
    ]);
    let device = Device::new();
    let (logs, _guard) = Logs::capture();
    let hub = fake.client(device.authenticator(device.local()));
    get_status(&hub).await.unwrap();
    get_status(&hub).await.unwrap();

    let received = fake.received();
    assert_eq!(
        paths(&fake),
        [
            "/v1/admin/pairing-codes",
            "/amai.v1.SessionService/Pair",
            "/amai.v1.SessionService/CreateChallenge",
            "/amai.v1.SessionService/Login",
            "/amai.v1.StatusService/GetStatus",
            "/amai.v1.StatusService/GetStatus",
        ]
    );
    let authorization: Vec<_> = received.iter().map(|request| request.header("authorization")).collect();
    let (local, access) = (Some("Bearer amai-local.secret"), Some("Bearer access-1"));
    assert_eq!(authorization, [local, None, None, None, access, access]);
    assert_eq!(serde_json::from_slice::<serde_json::Value>(&received[0].body).unwrap()["roles"][0], "sensor");
    let pair: PairRequest = received[1].message();
    assert_eq!((pair.pairing_code.as_str(), pair.platform.as_str()), ("AAAAA-BBBBB-CCCCC-DDDDD", "macos"));
    assert_eq!(received[2].message::<CreateChallengeRequest>().device_id, "dev-1");
    let login: LoginRequest = received[3].message();
    let registered = VerifyingKey::from_sec1_bytes(&pair.device_public_key).unwrap();
    assert!(registered.verify(&[7; 32], &Signature::from_der(&login.signature).unwrap()).is_ok());
    let saved = device.keys().load().await.unwrap().unwrap();
    assert_eq!((saved.device_id.as_str(), saved.key.public_key()), ("dev-1", pair.device_public_key));

    // 一路下来的日志里没有任何一种秘密。
    let stored: serde_json::Value = serde_json::from_slice(&device.secrets.only().unwrap()).unwrap();
    let private_key = stored["privateKey"].as_str().unwrap();
    let raw = base64::engine::general_purpose::STANDARD.decode(private_key).unwrap();
    let logs = logs.text();
    for secret in ["amai-local.secret", "access-1", "AAAAA-BBBBB", private_key, &hex::encode(raw)] {
        assert!(!logs.contains(secret), "a secret is in the logs");
    }
}

#[tokio::test]
async fn a_saved_identity_confirms_its_roles_once_and_signs_in() {
    let confirmed = json(200, r#"{"device_id":"dev-1","roles":["sensor","owner"]}"#);
    // 第二种：没有这个端点的 Hub。不妨碍登录。
    let older = response(404, "Content-Type: text/plain\r\n", b"404 page not found");
    for grant in [confirmed, older] {
        let fake = FakeHub::start([
            reply(grant),
            challenge(),
            login("a", 100),
            status(),
            challenge(),
            login("b", 100),
            status(),
        ]);
        let device = Device::paired().await;
        let hub = fake.client(device.authenticator(device.local()));
        get_status(&hub).await.unwrap();
        device.clock.advance(85);
        get_status(&hub).await.unwrap();
        let received = fake.received();
        assert_eq!(received.len(), 7);
        assert_eq!(received[0].line, "POST /v1/admin/devices/dev-1/roles HTTP/1.1");
        assert_eq!(received[0].header("authorization"), Some("Bearer amai-local.secret"));
        assert_eq!(received[0].body, r#"{"roles":["sensor","owner"]}"#);
        assert_eq!(device.keys().load().await.unwrap().unwrap().device_id, "dev-1");
    }
}

#[tokio::test]
async fn a_token_is_renewed_before_it_expires() {
    let fake = FakeHub::start([challenge(), login("a", 100), status(), challenge(), login("b", 100), status()]);
    let device = Device::paired().await;
    let hub = fake.client(device.authenticator(Enrollment::None));
    get_status(&hub).await.unwrap();
    device.clock.advance(85);
    get_status(&hub).await.unwrap();
    let received = fake.received();
    assert_eq!(
        (received[2].header("authorization"), received[5].header("authorization")),
        (Some("Bearer a"), Some("Bearer b"))
    );
}

#[tokio::test]
async fn requests_that_start_together_share_one_sign_in() {
    let fake = FakeHub::start([challenge(), login("a", 900), status(), status(), status()]);
    let device = Device::paired().await;
    let hub = fake.client(device.authenticator(Enrollment::None));
    let (a, b, c) = tokio::join!(get_status(&hub), get_status(&hub), get_status(&hub));
    assert!(a.is_ok() && b.is_ok() && c.is_ok());
    assert_eq!(paths(&fake).iter().filter(|path| path.ends_with("/Login")).count(), 1);
}

/// 触发登录的请求被取消时，登录照常做完，别的请求不受影响。
#[tokio::test]
async fn cancelling_the_first_request_does_not_cancel_the_sign_in() {
    let fake = FakeHub::start([challenge(), login("a", 900), status()]);
    let device = Device::paired().await;
    let hub = fake.client(device.authenticator(Enrollment::None));
    let first = tokio::spawn({
        let hub = hub.clone();
        async move { get_status(&hub).await }
    });
    fake.wait_received(1).await;
    first.abort();
    get_status(&hub).await.unwrap();
    assert_eq!(paths(&fake).len(), 3);
}

#[tokio::test]
async fn an_unpaired_device_does_not_contact_the_hub() {
    let fake = FakeHub::start([]);
    let device = Device::new();
    let error = get_status(&fake.client(device.authenticator(Enrollment::None))).await.unwrap_err();
    assert_eq!(error, HubAuthError::NotPaired.into());
    assert!(fake.received().is_empty());
}

/// 重新配对之后、重新启动之前，新的身份已经存在原来的地方。
#[tokio::test]
async fn a_device_that_was_paired_again_does_not_go_on_as_the_new_one() {
    let fake = FakeHub::start([challenge(), login("a", 900), status(), challenge(), login("b", 900), status()]);
    let device = Device::paired().await;
    let signs_in_with = |keys| {
        let description = DeviceDescription { name: "test".into(), platform: "macos" };
        fake.client(DeviceKeyAuthenticator::new(keys, Enrollment::None, description, device.clock.clone()))
    };
    let running = signs_in_with(device.keys().only_for("dev-1"));
    get_status(&running).await.unwrap();
    device.keys().save(&DeviceIdentity { device_id: "dev-2".into(), key: DeviceKey::generate() }).await.unwrap();
    device.clock.advance(900);
    assert_eq!(get_status(&running).await.unwrap_err(), HubAuthError::NotPaired.into());
    assert_eq!(paths(&fake).len(), 3, "the hub is not asked");
    get_status(&signs_in_with(device.keys().only_for("dev-2"))).await.unwrap();
}

#[tokio::test]
async fn a_refused_pairing_code_is_an_authentication_failure_without_the_code_in_it() {
    let refused = r#"{"code":"permission_denied","message":"the pairing code is not valid"}"#;
    let fake = FakeHub::start([reply(json(403, refused))]);
    let device = Device::new();
    let (logs, _guard) = Logs::capture();
    let hub = fake.client(device.authenticator(Enrollment::Code(PairingCode::new("QQQQQ-WWWWW"))));
    let error = get_status(&hub).await.unwrap_err();
    assert!(matches!(&error, HubError::Auth(HubAuthError::Rejected(call)) if call.code == ErrorCode::PermissionDenied));
    let logs = logs.text();
    assert!(logs.contains("signing in to the hub failed"));
    assert!(!format!("{error} {error:?} {logs}").contains("QQQQQ"));
    assert_eq!(device.keys().load().await.unwrap(), None);
}

#[tokio::test]
async fn the_local_token_is_read_again_after_a_refusal() {
    let directory = tempfile::tempdir().unwrap();
    let file = directory.path().join(LocalTokenAuthenticator::FILE_NAME);
    std::fs::write(&file, "one").unwrap();
    let fake = FakeHub::start([
        status(),
        Box::new(move |_: &Received| {
            // Hub 重新启动，换了令牌。
            std::fs::write(&file, "two\n").unwrap();
            json(401, r#"{"code":"unauthenticated"}"#)
        }) as Reply,
        status(),
    ]);
    let hub = fake.client(LocalTokenAuthenticator::new(directory.path()));
    get_status(&hub).await.unwrap();
    get_status(&hub).await.unwrap();
    let used: Vec<_> =
        fake.received().iter().map(|request| request.header("authorization").unwrap().to_owned()).collect();
    assert_eq!(used, ["Bearer one", "Bearer one", "Bearer two"]);

    let missing = LocalTokenAuthenticator::new(&directory.path().join("nowhere"));
    let error = get_status(&fake.client(missing)).await.unwrap_err();
    assert!(matches!(error, HubError::Auth(HubAuthError::LocalTokenUnavailable("no token file"))));
}
