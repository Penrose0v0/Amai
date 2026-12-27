//! 设备操控的整条路径：外部 Agent 经 Hub 的 MCP 调用工具，用户批准，这个 Node 执行并交回结果。Hub 是真的，屏幕与系统是假的。

use http_body_util::Full;
use hyper::client::conn::http1;
use hyper_util::rt::TokioIo;
use serde_json::{Value, json};
use tokio::net::TcpStream;

use super::*;
use crate::control::testing::{FakeScreen, FakeSystem};
use crate::hub::admin::HubAdmin;
use crate::hub::testing::free_port;
use crate::preferences::keys::DEVICE_CONTROL;
use pb::DeviceControlState as Link;

/// 这台设备上可以操作的系统。
struct Controllable {
    device: Installation,
    screen: Arc<FakeScreen>,
    system: Arc<FakeSystem>,
}

impl Controllable {
    fn new(mut device: Installation) -> Self {
        let (screen, system) = (FakeScreen::new(), Arc::new(FakeSystem::default()));
        device.control = ControlSources {
            session: screen.clone(),
            input: screen.clone(),
            workspace: system.clone(),
            commands: system.clone(),
        };
        Self { device, screen, system }
    }

    /// 启动过的命令，与还在运行的个数。
    fn commands(&self) -> (Vec<String>, usize) {
        self.system.commands.lock().unwrap().clone()
    }
}

async fn allow(node: &Node, allowed: bool) -> Result<pb::DeviceControl, String> {
    let request = pb::SetDeviceControlRequest { allowed, ..Default::default() };
    let answer: pb::SetDeviceControlResponse = call(node, "amai.node.v1.NodeService/SetDeviceControl", request).await?;
    Ok(answer.device_control.clone().unwrap())
}

fn link(status: &pb::NodeStatus) -> (bool, Link) {
    (status.device_control.allowed, status.device_control.state.as_known().unwrap())
}

/// 用户的开关：缺省是关的；关着时不连接，开着时记得住；存不下来时说没有做成，关则一定关上。
#[tokio::test(flavor = "multi_thread")]
async fn the_switch_is_off_until_the_user_turns_it_on() {
    let device = Installation::without_hub();
    let node = device.open().await;
    assert_eq!(link(&node.status().borrow().node), (false, Link::Unspecified));
    assert!(allow(&node, true).await.unwrap().allowed);
    until_status(&node, "the switch", |status| link(status) == (true, Link::Connecting)).await;
    node.stop().await;
    assert_eq!(device.preferences.flag(DEVICE_CONTROL), Some(true));

    let node = device.open().await;
    until_status(&node, "the choice", |status| link(status) == (true, Link::Connecting)).await;
    device.preferences.refuse_changes();
    assert_eq!(allow(&node, false).await, Err("internal".into()));
    until_status(&node, "off", |status| link(status) == (false, Link::Unspecified)).await;
    assert_eq!(allow(&node, true).await, Err("internal".into()));
    assert_eq!(link(&node.status().borrow().node), (false, Link::Unspecified));
    node.stop().await;
}

/// 外部 Agent：拿着自己的令牌调用 Hub 的 MCP。
#[derive(Clone)]
struct Agent {
    port: u16,
    token: String,
}

impl Agent {
    async fn call(&self, tool: &str, arguments: Value) -> Value {
        let body = json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": { "name": tool, "arguments": arguments } });
        let stream = TcpStream::connect(("127.0.0.1", self.port)).await.unwrap();
        let (mut sender, connection) = http1::handshake(TokioIo::new(stream)).await.unwrap();
        tokio::spawn(connection);
        let request = Request::post("/mcp")
            .header("host", format!("127.0.0.1:{}", self.port))
            .header("authorization", format!("Bearer {}", self.token))
            .header("content-type", "application/json")
            .header("accept", "application/json, text/event-stream")
            .header("mcp-protocol-version", "2025-11-25")
            .body(Full::new(Bytes::from(body.to_string())))
            .unwrap();
        let answer = sender.send_request(request).await.unwrap().into_body().collect().await.unwrap().to_bytes();
        let answer = String::from_utf8(answer.into()).unwrap();
        // 答复是一段事件流，或者就是 JSON。
        let message = answer.lines().filter_map(|line| line.strip_prefix("data: ")).next_back().unwrap_or(&answer);
        let message: Value = serde_json::from_str(message).unwrap_or_else(|_| panic!("{answer}"));
        message["result"].clone()
    }

    /// 答复里的文字。
    async fn text(&self, tool: &str, arguments: Value) -> String {
        text(&self.call(tool, arguments).await)
    }
}

fn text(result: &Value) -> String {
    let content = result["content"].as_array().unwrap_or_else(|| panic!("{result}"));
    content.iter().filter_map(|part| part["text"].as_str()).collect::<Vec<_>>().join("\n")
}

/// 等到要批准的操作，批准一次。
async fn approve(approvals: &hub::DeviceControlServiceClient<HubClient>, command: &str) {
    let mut watch = approvals.watch_approvals(hub::WatchApprovalsRequest::default()).await.unwrap();
    let id = loop {
        let message = watch.message().await.unwrap().expect("the approvals").to_owned_message();
        if let Some(approval) = message.approvals.first() {
            let Some(hub::device_operation::Action::Run(run)) = &approval.operation.action else {
                panic!("not a command")
            };
            assert_eq!(run.command, command);
            break approval.id.clone();
        }
    };
    let decision = hub::ApprovalDecision::AllowOnce.into();
    approvals
        .decide_approval(hub::DecideApprovalRequest { approval_id: id, decision, ..Default::default() })
        .await
        .unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn an_agent_uses_the_device_until_the_user_turns_it_off() {
    let Some(mut device) = Installation::with_hub() else { return };
    let port = free_port().unwrap();
    device.mcp_listen = format!("127.0.0.1:{port}");
    let rig = Controllable::new(device);
    let node = rig.device.open().await;
    let status = until_status(&node, "the device's identity", |status| !status.device_id.is_empty()).await;
    let hub = &node.parts.hub;
    let enabled = json!({ "mcp_enabled": true });
    hub.admin(http::Method::PATCH, "/v1/admin/host-settings".into(), Some(enabled)).await.unwrap();
    let client = json!({ "client": "tester" });
    let issued = hub.admin(http::Method::POST, "/v1/admin/mcp-tokens".into(), Some(client)).await.unwrap();
    let issued: Value = serde_json::from_slice(&issued).unwrap();
    let agent = Agent { port, token: issued["token"].as_str().unwrap().into() };
    let approvals = hub.service(hub::DeviceControlServiceClient::new);
    use hub::{DeviceCapability as Can, DeviceGrantMode as Mode};
    for (capability, mode) in
        [(Can::View, Mode::Allow), (Can::Open, Mode::Allow), (Can::Command, Mode::Ask), (Can::Input, Mode::Allow)]
    {
        let grant = hub::DeviceGrant {
            principal: "external:mcp:tester".into(),
            device_id: status.device_id.clone(),
            capability: capability.into(),
            mode: mode.into(),
            ..Default::default()
        };
        let request = hub::SetDeviceGrantRequest { grant: Some(grant).into(), ..Default::default() };
        approvals.set_device_grant(request).await.unwrap();
    }

    // 有授权也不够：用户还没有在这台设备上打开。
    assert!(agent.text("get_current_context", json!({})).await.contains("not connected"));
    allow(&node, true).await.unwrap();
    let ready = async |what| until_status(&node, what, |status| link(status) == (true, Link::Ready)).await;
    ready("the hub to know about the device").await;
    let devices = agent.text("list_devices", json!({})).await;
    let devices: Value = serde_json::from_str(&devices).unwrap();
    let shell = &devices["devices"][0];
    assert_eq!(
        (&shell["online"], &shell["shell"], &shell["can"]["input"]),
        (&json!(true), &json!("zsh"), &json!("allow"))
    );

    let context = agent.text("get_current_context", json!({})).await;
    assert!(context.contains("Editor"), "{context}");
    let opened = agent.text("open_on_device", json!({ "application": "notes" })).await;
    assert!(opened.contains("Notes"), "{opened}");

    // 看了屏幕才能点；点完得到新的一张。
    let screen = agent.call("get_current_screen", json!({})).await;
    assert!(screen["content"].as_array().unwrap().iter().any(|part| part["type"] == "image"), "{screen}");
    let shot = |result: &Value| {
        let found: Value = serde_json::from_str(&text(result)).unwrap();
        found["screenshot"].as_str().unwrap_or_else(|| panic!("{found}")).to_owned()
    };
    let first = shot(&screen);
    let clicked =
        agent.call("control_screen", json!({ "screenshot": first, "action": "click", "x": 100, "y": 100 })).await;
    assert_ne!(clicked["isError"], true, "{}", text(&clicked));
    assert_ne!(shot(&clicked), first);
    assert_eq!(rig.screen.posted().len(), 1, "{:?}", rig.screen.posted());
    assert_eq!(rig.device.shell.take_calls(), ["mouse transparent true", "mouse transparent false"]);
    let forged = json!({ "screenshot": "another", "action": "click", "x": 100, "y": 100 });
    assert_eq!(agent.call("control_screen", forged).await["isError"], true);

    // 命令逐次批准。
    let run = |command: &'static str| {
        let agent = agent.clone();
        tokio::spawn(async move { agent.text("run_command", json!({ "command": command })).await })
    };
    let running = run("echo hello");
    approve(&approvals, "echo hello").await;
    let printed = running.await.unwrap();
    assert!(printed.contains("echo hello") && printed.contains("exit_code"), "{printed}");
    assert_eq!(rig.commands(), (vec!["echo hello".into()], 0));

    // 用户关上：正在运行的命令结束，Agent 知道没有结论，之后连不上。
    let running = run("sleep");
    approve(&approvals, "sleep").await;
    until("the command to start", async || rig.commands().1 == 1).await;
    assert!(!allow(&node, false).await.unwrap().allowed);
    assert_eq!(rig.commands().1, 0);
    let answer = running.await.unwrap();
    assert!(answer.contains("unknown whether it finished"), "{answer}");
    assert!(agent.text("get_current_context", json!({})).await.contains("not connected"));

    // Hub 停了一下：命令一样结束，不会再做一遍；Hub 回来后自己连上。
    allow(&node, true).await.unwrap();
    ready("the second connection").await;
    let running = run("sleep");
    approve(&approvals, "sleep").await;
    until("the command to start again", async || rig.commands().1 == 1).await;
    hub.admin(http::Method::POST, "/v1/admin/shutdown".into(), None).await.unwrap();
    until("the command to end", async || rig.commands().1 == 0).await;
    // Hub 正在退出，Agent 的这次调用怎样结束不重要。
    let _ = running.await;
    until("the hub to come back", async || {
        TcpStream::connect(("127.0.0.1", port)).await.is_ok()
            && agent.text("get_current_context", json!({})).await.contains("Editor")
    })
    .await;
    assert_eq!(rig.commands().0.len(), 3);
    node.stop().await;
}
