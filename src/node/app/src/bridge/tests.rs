use std::collections::BTreeSet;
use std::path::Path;
use std::time::Duration;

use amai_contract::node as pb;
use buffa::Message;
use tauri::WebviewWindowBuilder;
use tauri::test::{INVOKE_KEY, MockRuntime, get_ipc_response};
use tauri::webview::InvokeRequest;

use super::*;
use crate::demo::fake::{Behavior, FakeNode, no_handles};

fn node(behavior: Behavior) -> FakeNode {
    FakeNode::new(no_handles(), behavior)
}

fn page_headers(path: &str, content_type: &str) -> HeaderMap {
    let mut headers = HeaderMap::new();
    headers.insert(PATH, path.parse().unwrap());
    headers.insert(ID, "1".parse().unwrap());
    let request = serde_json::json!({ "content-type": content_type, "connect-protocol-version": "1" });
    headers.insert(HEADERS, request.to_string().parse().unwrap());
    headers
}

fn request(path: &str, content_type: &str, body: impl Into<Bytes>) -> Request<Bytes> {
    PageCall::parse(&with_channel(page_headers(path, content_type)), body.into()).map(|call| call.request).unwrap()
}

fn with_channel(mut headers: HeaderMap) -> HeaderMap {
    headers.insert(CHANNEL, "__CHANNEL__:7".parse().unwrap());
    headers
}

/// 提一个问题，返回看着这段对话的请求。
async fn ask(node: &FakeNode) -> Request<Bytes> {
    let question = pb::AskRequest { question: "abc".into(), ..Default::default() }.encode_to_vec();
    let path = "/amai.node.v1.AssistantService/Ask";
    let asked = call_unary(&node.api(), request(path, "application/proto", question)).await;
    assert_eq!(parse_frame(&asked).0["status"], 200);
    // Connect 的流式请求里，消息前面有一字节标志与四字节长度。这一条是空的。
    request("/amai.node.v1.AssistantService/WatchConversation", "application/connect+proto", vec![0; 5])
}

fn parse_frame(frame: &[u8]) -> (serde_json::Value, &[u8]) {
    let length = u32::from_le_bytes(frame[..4].try_into().unwrap()) as usize;
    let (head, body) = frame[4..].split_at(length);
    (serde_json::from_slice(head).unwrap(), body)
}

#[test]
fn a_frame_is_the_length_the_head_and_the_untouched_body() {
    let mut headers = HeaderMap::new();
    headers.insert("content-type", "application/proto".parse().unwrap());
    headers.append("trailer-x", "1".parse().unwrap());
    headers.append("trailer-x", "2".parse().unwrap());
    let framed = frame(StatusCode::OK, &headers, &[0, 255, 10]);
    let (head, body) = parse_frame(&framed);
    let expected =
        serde_json::json!({ "status": 200, "headers": { "content-type": "application/proto", "trailer-x": "1, 2" } });
    assert_eq!(head, expected);
    assert_eq!(body, [0, 255, 10]);
}

#[test]
fn malformed_calls_are_refused() {
    let unary = page_headers("/a/B", "application/proto");
    let parse = |headers: &HeaderMap| PageCall::parse(headers, Bytes::new()).map(|call| call.channel.is_some());
    assert_eq!(parse(&unary), Ok(false));
    // 单次调用不看 Channel。
    assert_eq!(parse(&with_channel(unary.clone())), Ok(false));

    for missing in [PATH, ID] {
        let mut headers = unary.clone();
        headers.remove(missing);
        assert!(matches!(parse(&headers), Err(Rejection::Malformed(_))), "{missing}");
    }
    for (name, value) in [(PATH, "not a path"), (ID, ""), (HEADERS, "[]"), (HEADERS, r#"{"bad name": "x"}"#)] {
        let mut headers = unary.clone();
        headers.insert(name, value.parse().unwrap());
        assert!(matches!(parse(&headers), Err(Rejection::Malformed(_))), "{name}: {value}");
    }

    let streaming = page_headers("/a/B", "application/connect+proto");
    assert!(matches!(parse(&streaming), Err(Rejection::Malformed(_))));
    let mut wrong_channel = streaming.clone();
    wrong_channel.insert(CHANNEL, "7".parse().unwrap());
    assert!(matches!(parse(&wrong_channel), Err(Rejection::Malformed(_))));
    assert_eq!(parse(&with_channel(streaming)), Ok(true));
}

#[tokio::test]
async fn a_unary_call_comes_back_in_one_frame() {
    let api = node(Behavior::default()).api();
    let response = call_unary(&api, request("/amai.node.v1.NodeService/GetStatus", "application/proto", "")).await;
    let (head, body) = parse_frame(&response);
    assert_eq!(head["status"], 200);
    let response = pb::GetStatusResponse::decode_from_slice(body).unwrap();
    assert_eq!(response.status.app_version, env!("CARGO_PKG_VERSION"));

    let denied = call_unary(&api, request("/amai.v1.IngestService/Submit", "application/proto", "")).await;
    let (head, body) = parse_frame(&denied);
    assert_eq!(head["status"], 403);
    assert!(String::from_utf8_lossy(body).contains("permission_denied"));
}

/// 到 Hub 的连接在响应中途断开：页面得到 Connect 的错误，不是读不懂的半截消息。
#[tokio::test]
async fn an_interrupted_response_becomes_a_connect_error() {
    use amai_node_core::hub::Priority;
    use amai_node_core::service::HubForward;
    use futures::future::BoxFuture;
    use http_body_util::StreamBody;

    struct Breaking;
    impl HubForward for Breaking {
        fn forward(&self, _: Request<Bytes>, _: Priority) -> BoxFuture<'static, Result<Response<Body>, ConnectError>> {
            let parts = [Ok(http_body::Frame::data(Bytes::from_static(b"half"))), Err("connection reset".into())];
            let body = StreamBody::new(futures::stream::iter(parts)).boxed_unsync();
            Box::pin(std::future::ready(Ok(Response::new(body))))
        }
    }
    let api = Api::new(connectrpc::Router::new(), Arc::new(Breaking));
    let response = call_unary(&api, request("/amai.v1.StatusService/ListChanges", "application/proto", "")).await;
    let (head, body) = parse_frame(&response);
    assert_eq!(head["status"], 503);
    assert!(String::from_utf8_lossy(body).contains("unavailable"));
}

/// 收集一次流式调用交付的每一条；第 `cancel_after` 条之后取消。
async fn stream(node: &FakeNode, cancel_after: Option<usize>) -> Vec<Vec<u8>> {
    let request = ask(node).await;
    let cancelled = CancellationToken::new();
    let received = Mutex::new(Vec::new());
    call_streaming(node.api(), request, &cancelled, |bytes| {
        let mut received = received.lock().unwrap();
        received.push(bytes);
        if cancel_after == Some(received.len()) {
            cancelled.cancel();
        }
        Ok(())
    })
    .await;
    received.into_inner().unwrap()
}

/// 流式响应体里最后一条消息带来的回答。前面的每一条都是它的开头。
fn answer_text(mut body: &[u8]) -> String {
    let mut text = String::new();
    while let Some((prefix, rest)) = body.split_at_checked(5) {
        let length = u32::from_be_bytes(prefix[1..].try_into().unwrap()) as usize;
        let (message, rest) = rest.split_at(length);
        body = rest;
        // 最后一条是结束帧（标志 2），不是消息。
        if prefix[0] == 0 {
            let update = pb::WatchConversationResponse::decode_from_slice(message).unwrap().update;
            let Some(pb::watch_conversation_response::Update::Exchange(exchange)) = update else { panic!() };
            assert!(exchange.answer.starts_with(&text));
            text = exchange.answer;
        }
    }
    text
}

#[tokio::test(start_paused = true)]
async fn a_stream_is_a_head_then_chunks_then_an_empty_message() {
    let node = node(Behavior::default());
    let received = stream(&node, None).await;
    let (head, body) = parse_frame(&received[0]);
    assert_eq!((&head["status"], body.len()), (&serde_json::json!(200), 0));
    assert!(received[1..received.len() - 1].iter().all(|chunk| !chunk.is_empty()));
    assert!(received.last().unwrap().is_empty());
    assert_eq!(answer_text(&received[1..].concat()), "abc".chars().cycle().take(40).collect::<String>());
    assert!(!node.is_answering());
}

#[tokio::test(start_paused = true)]
async fn cancelling_a_stream_drops_the_call_in_the_core() {
    let node = node(Behavior::default());
    let received = stream(&node, Some(3)).await;
    assert_eq!(received.len(), 3);
    assert!(!received.last().unwrap().is_empty(), "a cancelled stream has no end marker");
    assert_eq!(node.events(), ["asked: abc", "conversation left"]);
    assert!(node.is_answering(), "nobody asked the node to stop");
}

#[tokio::test(start_paused = true)]
async fn a_page_that_is_gone_stops_the_stream() {
    let node = node(Behavior::default());
    let request = ask(&node).await;
    let sent = Mutex::new(0);
    call_streaming(node.api(), request, &CancellationToken::new(), |_| {
        let mut sent = sent.lock().unwrap();
        *sent += 1;
        if *sent > 2 { Err(tauri::Error::WebviewNotFound) } else { Ok(()) }
    })
    .await;
    assert_eq!(*sent.lock().unwrap(), 3);
    assert_eq!(node.events(), ["asked: abc", "conversation left"]);
}

fn begin(calls: &Calls, page: Page, id: &str) -> Result<Call, Rejection> {
    calls.begin(page, id.into(), false)
}

#[test]
fn calls_are_tracked_per_window() {
    let calls = Calls::default();
    let main = begin(&calls, Page::Main, "1").unwrap();
    let settings = begin(&calls, Page::Settings, "1").unwrap();
    assert_eq!(begin(&calls, Page::Main, "1").err(), Some(Rejection::Malformed("call id in use")));

    calls.cancel(Page::Main, "no such call");
    calls.cancel(Page::Main, "1");
    assert!(main.cancelled.is_cancelled());
    assert!(!settings.cancelled.is_cancelled());
    drop(settings);
    assert_eq!((calls.active(Page::Main), calls.active(Page::Settings)), (0, 0));
}

/// 流只对看着它的页面有意义；单次调用可能是要很久的操作，页面不在了也要做完。
#[test]
fn a_page_takes_only_its_streams_with_it() {
    let calls = Calls::default();
    let stream = calls.begin(Page::Main, "1".into(), true).unwrap();
    let single = begin(&calls, Page::Main, "2").unwrap();
    let elsewhere = calls.begin(Page::Settings, "1".into(), true).unwrap();
    calls.page_gone(Page::Main);
    assert!(stream.cancelled.is_cancelled());
    assert!(!single.cancelled.is_cancelled() && single.page_gone.is_cancelled());
    assert!(!elsewhere.cancelled.is_cancelled());
    assert_eq!((calls.active(Page::Main), calls.active(Page::Settings)), (0, 1));
}

/// 页面重新加载之后编号从头开始：上一页还没有退出的调用不能注销掉新的同号调用。
#[test]
fn a_reloaded_page_can_use_the_same_ids_again() {
    for is_stream in [false, true] {
        let calls = Calls::default();
        let before = calls.begin(Page::Main, "1".into(), is_stream).unwrap();
        calls.page_gone(Page::Main);
        let after = calls.begin(Page::Main, "1".into(), is_stream).unwrap();
        drop(before);
        assert_eq!(calls.active(Page::Main), 1);
        assert!(!after.cancelled.is_cancelled() && !after.page_gone.is_cancelled());
        calls.cancel(Page::Main, "1");
        assert!(after.cancelled.is_cancelled());
    }
}

#[test]
fn calls_do_not_pile_up_without_limit() {
    let calls = Calls::default();
    let held: Vec<_> =
        (0..MAX_CALLS_PER_WINDOW).map(|id| begin(&calls, Page::Main, &id.to_string()).unwrap()).collect();
    assert_eq!(begin(&calls, Page::Main, "one more").err(), Some(Rejection::TooManyCalls));
    assert!(begin(&calls, Page::Assistant, "1").is_ok());
    drop(held);
    assert!(begin(&calls, Page::Main, "one more").is_ok());
}

/// 关掉的窗口等到它的单次调用都有了结果才销毁，流不算。
#[tokio::test]
async fn a_page_has_its_answers_once_no_single_call_is_left() {
    let calls = Calls::default();
    let _stream = calls.begin(Page::Main, "1".into(), true).unwrap();
    assert!(!calls.is_waiting(Page::Main));
    calls.answered(Page::Main).await;

    let (first, second) = (begin(&calls, Page::Main, "2").unwrap(), begin(&calls, Page::Main, "3").unwrap());
    let other = begin(&calls, Page::Settings, "1").unwrap();
    let waiting = tokio::spawn({
        let calls = calls.clone();
        async move { calls.answered(Page::Main).await }
    });
    tokio::task::yield_now().await;
    drop((first, other));
    tokio::task::yield_now().await;
    assert!(!waiting.is_finished());
    drop(second);
    waiting.await.unwrap();
}

/// 显示外来内容的两个页面只能读，以及做自己的事。
#[test]
fn pages_showing_foreign_content_are_narrowed() {
    let settings_only = [
        "/amai.v1.ObservationService/EraseRange",
        "/amai.v1.PrivacyService/SetGrant",
        "/amai.v1.SettingsService/UpdateSettings",
        "/amai.node.v1.NodeService/UpdatePreferences",
        "/amai.node.v1.NodeService/InstallUpdate",
        "/amai.v1.PairingService/RevokeDevice",
        "/amai.v1.DeviceControlService/SetDeviceGrant",
        "/amai.node.v1.NodeService/SetDeviceControl",
        "/amai.node.v1.AgentService/ApplyMemoryAccess",
        "/amai.node.v1.AgentService/ChangeAgentSettings",
        "/amai.node.v1.AgentService/InstallAgent",
    ];
    for path in settings_only {
        assert!(Page::Settings.may_call(path));
        assert!(!Page::Assistant.may_call(path), "{path}");
        assert!(!Page::Pairing.may_call(path), "{path}");
    }
    for path in [
        "/amai.node.v1.NodeService/WatchStatus",
        "/amai.node.v1.NodeService/GetPreferences",
        "/amai.node.v1.AssistantService/Ask",
        "/amai.node.v1.AssistantService/ClosePanel",
        "/amai.v1.AssistantService/DeleteSession",
        "/amai.node.v1.NodeService/OpenExternal",
        "/amai.node.v1.NodeService/OpenSettings",
        "/amai.node.v1.AssistantService/DecideApproval",
        "/amai.node.v1.AgentService/WatchAgent",
        "/amai.node.v1.AgentService/RetryAgent",
        "/amai.node.v1.AgentService/SetAgentEnabled",
    ] {
        assert!(Page::Assistant.may_call(path), "{path}");
    }
    for path in ["/amai.v1.PairingService/ApprovePairingRequest", "/amai.v1.PairingService/ListPairingRequests"] {
        assert!(Page::Pairing.may_call(path), "{path}");
        assert_eq!(Page::Assistant.may_call(path), path.contains("List"));
    }
    assert!(!Page::Main.may_call("no slash"));
    for page in Page::ALL {
        assert_eq!(Page::from_label(page.label()), Some(page));
    }
}

/// 这两个页面的代码里直接调用的方法都在名单里。漏掉的只有在打包的应用里才会被拒绝，界面自己的测试不经过这一层。
#[test]
fn what_the_narrowed_pages_call_is_allowed() {
    for (page, known) in
        [(Page::Assistant, "NodeService/RetryHubConnection"), (Page::Pairing, "PairingService/ApprovePairingRequest")]
    {
        let calls = calls_in_page(page);
        assert!(calls.contains(known), "{calls:?}");
        for call in calls {
            let mut paths = ["amai.v1", "amai.node.v1"].iter().map(|package| format!("/{package}.{call}"));
            assert!(paths.any(|path| page.may_call(&path)), "{call}");
        }
    }
}

/// 页面的源码里写成 `NodeService.method.retryHubConnection` 的调用，换成 `NodeService/RetryHubConnection`。
fn calls_in_page(page: Page) -> BTreeSet<String> {
    let folder = Path::new(env!("CARGO_MANIFEST_DIR")).join("../ui/src/windows").join(page.label());
    let mut calls = BTreeSet::new();
    for file in std::fs::read_dir(folder).unwrap() {
        let file = file.unwrap().path();
        if file.to_str().unwrap().contains(".test.") {
            continue;
        }
        let source = std::fs::read_to_string(file).unwrap();
        let mut service = "";
        for (index, part) in source.split(".method.").enumerate() {
            let method = part.split(|c: char| !c.is_alphanumeric()).next().unwrap();
            if index > 0 {
                // 同名的两个服务，界面引入时把 Node 的那个改叫这个名字。
                let service = service.replace("NodeAssistantService", "AssistantService");
                calls.insert(format!("{service}/{}{}", method[..1].to_uppercase(), &method[1..]));
            }
            service = part.rsplit(|c: char| !c.is_alphanumeric()).next().unwrap();
        }
    }
    calls
}

// MARK: 经过 Tauri

fn app(node: &FakeNode) -> tauri::App<MockRuntime> {
    tauri::test::mock_builder()
        .manage(Bridge::new(Arc::new(node.clone()), Calls::default()))
        .invoke_handler(tauri::generate_handler![node_call, node_cancel])
        .build(crate::context())
        .unwrap()
}

fn invoke(
    app: &tauri::App<MockRuntime>,
    label: &str,
    command: &str,
    headers: HeaderMap,
    body: InvokeBody,
) -> Result<InvokeResponseBody, serde_json::Value> {
    let webview = WebviewWindowBuilder::new(app, label, Default::default()).build().unwrap();
    let request = InvokeRequest {
        cmd: command.into(),
        callback: tauri::ipc::CallbackFn(0),
        error: tauri::ipc::CallbackFn(1),
        url: if cfg!(windows) { "http://tauri.localhost" } else { "tauri://localhost" }.parse().unwrap(),
        body,
        headers,
        invoke_key: INVOKE_KEY.to_string(),
    };
    get_ipc_response(&webview, request)
}

#[test]
fn only_the_windows_of_the_shell_reach_the_core() {
    let node = node(Behavior::default());
    let app = app(&node);
    let call = |label, body| {
        let headers = page_headers("/amai.node.v1.NodeService/GetStatus", "application/proto");
        invoke(&app, label, "node_call", headers, body)
    };
    let Ok(InvokeResponseBody::Raw(frame)) = call("main", InvokeBody::Raw(Vec::new())) else { panic!() };
    assert_eq!(parse_frame(&frame).0["status"], 200);

    assert!(call("settings", InvokeBody::Json(serde_json::json!({}))).unwrap_err().to_string().contains("binary"));
    // 不在 capability 里的窗口在到达命令之前就被拒绝。
    let refused = call("somewhere-else", InvokeBody::Raw(Vec::new())).unwrap_err().to_string();
    assert!(refused.contains("not allowed"), "{refused}");
}

/// 除了自己的两个命令，页面调不到 Tauri 的任何命令。
#[test]
fn commands_of_tauri_itself_are_not_available() {
    let app = app(&node(Behavior::default()));
    for (index, command) in
        ["plugin:window|close", "plugin:event|listen", "plugin:webview|create_webview_window", "plugin:path|resolve"]
            .into_iter()
            .enumerate()
    {
        let label = Page::ALL[index].label();
        let refused = invoke(&app, label, command, HeaderMap::new(), InvokeBody::Json(serde_json::json!({})));
        assert!(refused.unwrap_err().to_string().contains("not allowed"), "{command}");
    }
}

/// 从页面开始识别人物，已经到了核心时做 `then`。返回页面得到的答复。
fn identify(
    node: &FakeNode,
    then: impl FnOnce(&Calls) + Send + 'static,
) -> Result<InvokeResponseBody, serde_json::Value> {
    let app = app(node);
    let calls = app.state::<Bridge>().calls.clone();
    let started = node.clone();
    let meanwhile = std::thread::spawn(move || {
        wait_until(|| started.events() == ["identifying people"]);
        then(&calls);
    });
    let headers = page_headers("/amai.v1.PeopleService/IdentifyPeople", "application/proto");
    let answer = invoke(&app, "main", "node_call", headers, InvokeBody::Raw(Vec::new()));
    meanwhile.join().unwrap();
    answer
}

fn wait_until(holds: impl Fn() -> bool) {
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while !holds() {
        assert!(std::time::Instant::now() < deadline, "it never happened");
        std::thread::sleep(Duration::from_millis(5));
    }
}

/// 关掉窗口不能中断识别人物、登录这些要很久的操作；页面自己取消的才停下来。
#[test]
fn a_single_call_goes_on_without_its_page_unless_it_is_cancelled() {
    let slow = || node(Behavior { identify_takes: Duration::from_millis(300), ..Default::default() });
    let done = ["identifying people", "people identified"];

    let abandoned = slow();
    let answer = identify(&abandoned, |calls| calls.page_gone(Page::Main));
    assert_eq!(answer.unwrap_err(), "cancelled");
    assert_eq!(abandoned.events(), ["identifying people"]);
    wait_until(|| abandoned.events() == done);

    let cancelled = slow();
    let answer = identify(&cancelled, |calls| calls.cancel(Page::Main, "1"));
    assert_eq!(answer.unwrap_err(), "cancelled");
    std::thread::sleep(Duration::from_millis(600));
    assert_eq!(cancelled.events(), ["identifying people"]);
}

/// 图像的响应能被页面的 `fetch` 读到原因，而别的来源读不到。
#[tokio::test]
async fn image_failures_keep_their_reason_and_stay_with_the_page() {
    let mut response = Response::new(Vec::new());
    response.headers_mut().insert("x-amai-image-unavailable", "expired".parse().unwrap());
    let response = readable_by_page(response);
    assert_eq!(response.headers()["access-control-allow-origin"], PAGE_ORIGIN);
    assert_eq!(response.headers()["access-control-expose-headers"], "x-amai-image-unavailable");
    assert_eq!(status(StatusCode::FORBIDDEN).headers()["cache-control"], "no-store");
}

/// 一次流式调用从页面到核心再回来：先答复 invoke，再逐条交付。
#[test]
fn streams_are_delivered_through_the_channel_of_the_page() {
    let node = node(Behavior { answer_pace: Duration::from_millis(5), ..Default::default() });
    let app = app(&node);
    tauri::async_runtime::block_on(ask(&node));
    let headers =
        with_channel(page_headers("/amai.node.v1.AssistantService/WatchConversation", "application/connect+proto"));
    let body = InvokeBody::Raw(vec![0; 5]);
    let Ok(InvokeResponseBody::Raw(answer)) = invoke(&app, "assistant", "node_call", headers, body) else { panic!() };
    assert!(answer.is_empty());

    wait_until(|| node.events().last().is_some_and(|event| event == "conversation left"));
    let bridge = app.state::<Bridge>();
    assert_eq!(bridge.calls.active(Page::Assistant), 0);
}
