//! Agent 客户端里真的 Agent 不便演示的部分：安装并登录执行层，以及日志里没有什么。

mod agent_support;
mod hub_support;

use agent_support::{Panel, Server, serve_tls};
use amai_node_core::agent::testing::{FakeAgent, PAIRING_CODE, TOKEN};
use amai_node_core::agent::{AgentClient, AgentError, BackendSetup, LoginPage, Pairing, SetupStep};
use amai_node_core::hub::auth::PairingCode;
use hub_support::Logs;
use serde_json::json;

#[tokio::test]
async fn a_backend_is_installed_and_signed_in_step_by_step() {
    let agent = FakeAgent::start().await;
    let client = AgentClient::new(agent.endpoint());
    agent.set_setup(vec![
        json!({ "type": "progress", "text": "added 12 packages" }),
        json!({ "type": "something_new" }),
        json!({ "type": "open", "url": "https://example.com/login", "code": "AB-CD", "here": true, "paste": true }),
        json!({ "type": "done" }),
    ]);
    let mut setup = BackendSetup::start(&client, "one", true).await.unwrap();
    assert_eq!(setup.next().await, Ok(SetupStep::Progress("added 12 packages".into())));
    let url = "https://example.com/login".into();
    let page = LoginPage { url, code: "AB-CD".into(), asks_for_code: true, is_open: true };
    assert_eq!(setup.next().await, Ok(SetupStep::Open(page)));
    setup.submit("from the page").await.unwrap();
    assert_eq!(setup.next().await, Ok(SetupStep::Done));
    assert_eq!(agent.submitted(), ["?login=1", "from the page"]);

    let last = |step| {
        agent.set_setup(vec![step]);
        async { BackendSetup::start(&client, "one", false).await.unwrap().next().await.unwrap_err() }
    };
    let file = last(json!({ "type": "open", "url": "file:///etc/passwd" })).await;
    assert_eq!(file, AgentError::Malformed("login page"));
    let failed = last(json!({ "type": "error", "error": { "code": "timeout", "message": "too slow" } })).await;
    assert_eq!(failed.code(), Some("timeout"));
    assert_eq!(last(json!({ "type": "something_new" })).await, AgentError::Unreachable("closed"));
}

#[tokio::test]
async fn logs_hold_neither_tokens_nor_conversations() {
    let (logs, _guard) = Logs::capture();
    let agent = FakeAgent::start().await;
    let address = serve_tls(&agent).await;
    let pairing = Pairing::request(&address, "x").await.unwrap();
    let paired = pairing.complete(PairingCode::new(PAIRING_CODE)).await.unwrap();
    let panel = Panel::new(&Server::Fake(agent.clone()));
    panel.ask("PRIVATE question").await;
    panel.send("RUN PRIVATE command").await.unwrap();
    panel.question().await;
    agent.stop();
    agent_support::until("disconnected", || !panel.0.is_connected()).await;
    let text = logs.text();
    assert!(text.contains("the connection to the agent ended"));
    for secret in [TOKEN, paired.token.as_str(), PAIRING_CODE, "PRIVATE"] {
        let found = text.lines().find(|line| line.contains(secret));
        assert!(found.is_none(), "{found:?}");
    }
}
