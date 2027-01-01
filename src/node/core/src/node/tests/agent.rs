//! 助手与等用户批准的操作，从界面的调用开始。Agent 是假的，Hub 是真的。

use amai_contract::hub::{DeviceCapability, DeviceControlServiceClient, DeviceGrantMode};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

use super::*;
use crate::agent::testing::FakeAgent;
use crate::hub::testing::free_port;
use crate::platform::SystemEvent;
use pb::watch_conversation_response::Update;

const PRINCIPAL: &str = "external:mcp:amai-agent";

/// 界面的一条流：读到的消息。
struct Watching<R> {
    body: crate::service::Body,
    buffer: Vec<u8>,
    _message: std::marker::PhantomData<R>,
}

impl<R: Message + Default> Watching<R> {
    async fn start(node: &Node, method: &str) -> Self {
        let request = Request::post(format!("/{method}"))
            .header("content-type", "application/connect+proto")
            .header("connect-protocol-version", "1")
            .body(Bytes::from_static(&[0; 5]))
            .unwrap();
        let response = node.api().call(request).await;
        assert_eq!(response.status(), StatusCode::OK);
        Self { body: response.into_body(), buffer: Vec::new(), _message: std::marker::PhantomData }
    }

    async fn next(&mut self) -> R {
        timeout(SOON, async {
            loop {
                if let Some((head, rest)) = self.buffer.split_first_chunk::<5>() {
                    let length = u32::from_be_bytes(head[1..].try_into().unwrap()) as usize;
                    if rest.len() >= length {
                        assert_eq!(head[0], 0, "the stream ended");
                        let message = R::decode_from_slice(&rest[..length]).unwrap();
                        self.buffer.drain(..5 + length);
                        return message;
                    }
                }
                let frame = self.body.frame().await.expect("the stream ended").unwrap();
                self.buffer.extend_from_slice(&frame.into_data().unwrap());
            }
        })
        .await
        .expect("a message")
    }

    async fn until(&mut self, reached: impl Fn(&R) -> bool) -> R {
        loop {
            let message = self.next().await;
            if reached(&message) {
                return message;
            }
        }
    }
}

async fn ask(node: &Node, question: &str) -> pb::AskResponse {
    let request = pb::AskRequest { question: question.into(), ..Default::default() };
    call(node, "amai.node.v1.AssistantService/Ask", request).await.unwrap()
}

async fn connected(node: &Node) {
    let mut agent = Watching::<pb::WatchAgentResponse>::start(node, "amai.node.v1.AgentService/WatchAgent").await;
    agent.until(|update| update.state.status.as_known() == Some(pb::AgentStatus::Connected)).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_question_is_answered_and_the_answer_survives_a_restart_of_the_app() {
    let agent = FakeAgent::start().await;
    let device = Installation { agent: Some(agent.local()), ..Installation::without_hub() };
    let node = device.open().await;
    let _: pb::InstallAgentResponse =
        call(&node, "amai.node.v1.AgentService/InstallAgent", pb::InstallAgentRequest::default()).await.unwrap();
    connected(&node).await;

    let mut watching =
        Watching::<pb::WatchConversationResponse>::start(&node, "amai.node.v1.AssistantService/WatchConversation")
            .await;
    let Some(Update::Conversation(first)) = watching.next().await.update else { panic!("the whole comes first") };
    assert!(first.exchanges.is_empty());
    assert_eq!(ask(&node, "hello").await.outcome.as_known(), Some(pb::AskOutcome::Started));
    let answered = |exchange: &pb::Exchange| exchange.answer == "echo: hello";
    watching
        .until(|response| match response.update.as_ref().unwrap() {
            Update::Conversation(whole) => whole.exchanges.iter().any(answered),
            Update::Exchange(one) => answered(one),
        })
        .await;

    // 退出应用不影响 Agent 正在执行的一轮。
    assert_eq!(ask(&node, "RUN make").await.outcome.as_known(), Some(pb::AskOutcome::Started));
    until("a question", async || !node.parts.chosen.agent().questions().is_empty()).await;
    node.stop().await;
    assert!(!node.parts.chosen.agent().is_connected());
    let node = device.open().await;
    connected(&node).await;
    let mut approvals =
        Watching::<pb::WatchApprovalsResponse>::start(&node, "amai.node.v1.AssistantService/WatchApprovals").await;
    let waiting = approvals.until(|update| !update.approvals.is_empty()).await.approvals.remove(0);
    until("the panel", async || device.shell.take_calls().contains(&"show panel for approvals".to_owned())).await;
    let decision =
        pb::DecideApprovalRequest { id: waiting.id, choice: pb::ApprovalChoice::Once.into(), ..Default::default() };
    let _: pb::DecideApprovalResponse =
        call(&node, "amai.node.v1.AssistantService/DecideApproval", decision).await.unwrap();
    approvals.until(|update| update.approvals.is_empty()).await;

    // 从睡眠中醒来：不等退避。
    agent.stop();
    until("disconnected", async || !node.parts.chosen.agent().is_connected()).await;
    sleep(Duration::from_secs(4)).await;
    agent.restart().await;
    device.machine.send(SystemEvent::DidWake);
    timeout(Duration::from_secs(2), connected(&node)).await.expect("at once");
    node.stop().await;
}

/// 外部 Agent 调用一个工具：不经 `amai-mcp`，直接到 Hub 的回环端口。
async fn use_tool(port: u16, token: String, name: &str, arguments: Value) -> Value {
    let request = json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/call",
        "params": { "name": name, "arguments": arguments } })
    .to_string();
    let mut stream = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
    let head = format!(
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\n\
         Accept: application/json, text/event-stream\r\nConnection: close\r\nContent-Length: {}\r\n\r\n",
        request.len()
    );
    stream.write_all((head + &request).as_bytes()).await.unwrap();
    let mut reply = String::new();
    stream.read_to_string(&mut reply).await.unwrap();
    let start = reply.find("{\"jsonrpc\"").unwrap_or_else(|| panic!("{reply}"));
    let end = reply.rfind('}').unwrap() + 1;
    serde_json::from_str::<Value>(&reply[start..end]).unwrap()["result"].clone()
}

#[tokio::test(flavor = "multi_thread")]
async fn operations_on_this_device_wait_for_the_user() {
    let Some(device) = Installation::with_hub() else { return };
    let agent = FakeAgent::start().await;
    let port = free_port().unwrap();
    let device = Installation { agent: Some(agent.local()), mcp_listen: format!("127.0.0.1:{port}"), ..device };
    let node = device.open().await;
    until_status(&node, "the device's identity", |status| !status.device_id.is_empty()).await;
    let _: pb::InstallAgentResponse =
        call(&node, "amai.node.v1.AgentService/InstallAgent", pb::InstallAgentRequest::default()).await.unwrap();
    connected(&node).await;
    let ceiling =
        pb::MemoryCeiling { scope: "activity".into(), level: hub::PrivacyLevel::L1.into(), ..Default::default() };
    let request = pb::ApplyMemoryAccessRequest { ceilings: vec![ceiling.clone()], ..Default::default() };
    let applied: pb::ApplyMemoryAccessResponse =
        call(&node, "amai.node.v1.AgentService/ApplyMemoryAccess", request).await.unwrap();
    assert!(applied.problem.is_unset(), "{:?}", applied.problem);
    let access: pb::GetMemoryAccessResponse =
        call(&node, "amai.node.v1.AgentService/GetMemoryAccess", pb::GetMemoryAccessRequest::default()).await.unwrap();
    assert_eq!(access.ceilings, [ceiling]);

    let mut approvals =
        Watching::<pb::WatchApprovalsResponse>::start(&node, "amai.node.v1.AssistantService/WatchApprovals").await;
    // 这台设备能打开东西，每次先问。
    let own = another_client(&node, &device);
    let control = own.service(DeviceControlServiceClient::new);
    let pairing = own.service(hub::PairingServiceClient::new);
    let devices = pairing.list_devices(hub::ListDevicesRequest::default()).await.unwrap();
    let caller = devices.into_owned().devices.into_iter().find(|device| device.is_caller);
    let device_id = caller.unwrap().id;
    let attaching = hub::AttachRequest { capabilities: vec![DeviceCapability::Open.into()], ..Default::default() };
    let mut attached = control.attach(attaching).await.unwrap();
    attached.message().await.unwrap().unwrap();
    let grant = hub::DeviceGrant {
        principal: PRINCIPAL.into(),
        device_id: device_id.clone(),
        capability: DeviceCapability::Open.into(),
        mode: DeviceGrantMode::Ask.into(),
        ..Default::default()
    };
    let grant = hub::SetDeviceGrantRequest { grant: Some(grant).into(), ..Default::default() };
    control.set_device_grant(grant.clone()).await.unwrap();
    let token = crate::hub::mcp_tokens::file(&device.paths().hub_data(), "amai-agent");
    let token = std::fs::read_to_string(token).unwrap().trim().to_owned();
    let open = |application: &str| {
        let arguments = json!({ "application": application });
        tokio::spawn(use_tool(port, token.clone(), "open_on_device", arguments))
    };

    let opening = open("Finder");
    let waiting = approvals.until(|update| !update.approvals.is_empty()).await.approvals.remove(0);
    let Some(pb::pending_approval::Source::Device(shown)) = &waiting.source else { panic!("from the hub") };
    assert_eq!((shown.principal.as_str(), shown.device_id.as_str()), (PRINCIPAL, device_id.as_str()));
    assert!(!waiting.unknown_content && waiting.expire_time.is_set());
    until("the panel", async || device.shell.take_calls().contains(&"show panel for approvals".to_owned())).await;
    let decide = async |id: &str, choice: pb::ApprovalChoice| {
        let request = pb::DecideApprovalRequest { id: id.into(), choice: choice.into(), ..Default::default() };
        call::<pb::DecideApprovalResponse>(&node, "amai.node.v1.AssistantService/DecideApproval", request)
            .await
            .unwrap()
    };
    decide(&waiting.id, pb::ApprovalChoice::Deny).await;
    // 已经有了结果的再答一次不算错。
    decide(&waiting.id, pb::ApprovalChoice::Once).await;
    assert_eq!(opening.await.unwrap()["isError"], true);
    approvals.until(|update| update.approvals.is_empty()).await;

    let opening = open("Finder");
    let waiting = approvals.until(|update| !update.approvals.is_empty()).await.approvals.remove(0);
    decide(&waiting.id, pb::ApprovalChoice::Longer).await;
    let operation = timeout(SOON, async {
        loop {
            let message = attached.message().await.unwrap().unwrap().to_owned_message();
            if let Some(hub::attach_response::Event::Operation(operation)) = message.event {
                return operation;
            }
        }
    });
    let opened = hub::OpenResult { app_name: "Finder".into(), ..Default::default() };
    let result = hub::CompleteRequest {
        operation_id: operation.await.unwrap().id,
        outcome: Some(opened.into()),
        ..Default::default()
    };
    control.complete(result).await.unwrap();
    assert_ne!(opening.await.unwrap()["isError"], true);
    let lease = approvals.until(|update| !update.leases.is_empty()).await.leases.remove(0);
    let stop = pb::StopLeaseRequest {
        principal: lease.principal,
        device_id: lease.device_id,
        capability: lease.capability,
        ..Default::default()
    };
    let _: pb::StopLeaseResponse = call(&node, "amai.node.v1.AssistantService/StopLease", stop).await.unwrap();
    approvals.until(|update| update.leases.is_empty()).await;

    // 移除 Agent：两种授权与令牌都收回。
    let _: pb::ForgetAgentResponse =
        call(&node, "amai.node.v1.AgentService/ForgetAgent", pb::ForgetAgentRequest::default()).await.unwrap();
    let left = control.get_device_control(hub::GetDeviceControlRequest::default()).await.unwrap().into_owned();
    assert!(left.grants.is_empty());
    let list = hub::ListGrantsRequest::default();
    let grants: hub::ListGrantsResponse = call(&node, "amai.v1.PrivacyService/ListGrants", list).await.unwrap();
    assert!(grants.grants.iter().all(|grant| grant.principal != PRINCIPAL));
    node.stop().await;
}
