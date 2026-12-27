//! 替用户接好 Amai Agent 与个人记忆：授权、令牌、打开网络、换了地址之后更新、移除时收回。
//!
//! Agent 是假的，Hub 是真的：隔离启动 `AMAI_HUB_BIN` 指向的程序，没有设置时跳过。

mod agent_support;
mod hub_support;

use std::sync::Arc;
use std::time::Duration;

use agent_support::{quick, serve_tls, until};
use amai_contract::hub::{self, PrivacyLevel};
use amai_contract::node as pb;
use amai_node_core::agent::Agent;
use amai_node_core::agent::testing::{FakeAgent, PAIRING_CODE};
use amai_node_core::hub::HubClient;
use amai_node_core::hub::auth::PairingCode;
use amai_node_core::hub::mcp_tokens::McpTokens;
use amai_node_core::hub::ready_sync::ReadySync;
use amai_node_core::hub::ready_sync::network_access::NetworkAccess;
use amai_node_core::hub::testing::{HUB_BINARY, IsolatedHub, MemorySecrets, free_port};
use amai_node_core::node::agent::{ChosenAgent, ChosenAgentOptions};
use amai_node_core::node::agent_access::{AgentAccess, AgentAccessOptions, MemoryCeilings};
use amai_node_core::node::shell::NoShell;
use amai_node_core::preferences::MemoryPreferences;
use serde_json::{Value, json};

const PRINCIPAL: &str = "external:mcp:amai-agent";

async fn launch() -> Option<IsolatedHub> {
    let Some(binary) = IsolatedHub::binary() else {
        eprintln!("skipped: {HUB_BINARY} is not set");
        return None;
    };
    Some(IsolatedHub::launch(binary).await.unwrap())
}

/// 管理着 `hub` 的一台设备。
struct Device {
    client: HubClient,
    chosen: Arc<ChosenAgent>,
    access: Arc<AgentAccess>,
    port: u16,
}

impl Device {
    /// `id`：不在 Hub 那台设备上时，它在 Hub 上的标识。
    fn new(hub: &IsolatedHub, agent: Option<&FakeAgent>, id: Option<&str>) -> Self {
        let client = hub.local();
        let preferences = Arc::new(MemoryPreferences::default());
        let options = ChosenAgentOptions {
            local: agent.map(FakeAgent::local),
            preferences: preferences.clone(),
            secrets: Arc::new(MemorySecrets::default()),
            secret_service: "com.amai.node-test.agent".into(),
            device_name: "Desk".into(),
            local_addresses: Arc::new(Vec::new),
            shell: Arc::new(NoShell),
        };
        let chosen = ChosenAgent::new(Agent::new(quick(), Duration::from_secs(5)), options);
        let admin = Arc::new(client.clone());
        let port = free_port().unwrap();
        let local = Arc::new(|| vec!["127.0.0.1".to_owned()]);
        let network = Arc::new(NetworkAccess::new(admin.clone(), preferences, port, local));
        let ready = Arc::new(ReadySync::new([network.step()]));
        ready.hub_ready();
        let access = AgentAccess::new(AgentAccessOptions {
            chosen: chosen.clone(),
            hub: client.clone(),
            tokens: Arc::new(McpTokens::new(admin, &hub.data_directory(), id.map(str::to_owned))),
            remote: None,
            network: Some(network),
            ready,
            forwarder: Some(vec!["/Applications/Test.app/amai-mcp".into()]),
        });
        Self { client, chosen, access, port }
    }

    async fn install(&self) {
        self.chosen.install().await;
        until("connected", || self.chosen.agent().is_connected()).await;
    }

    async fn pair(&self, address: &str) {
        self.chosen.begin_pairing();
        self.chosen.request_pairing(address).await;
        self.chosen.submit_pairing_code(PairingCode::new(PAIRING_CODE)).await;
        until("connected", || self.chosen.agent().is_connected()).await;
    }

    async fn grant(&self, principal: &str, scope: &str, level: PrivacyLevel) {
        let request = hub::SetGrantRequest {
            principal: principal.into(),
            scope: scope.into(),
            max_level: level.into(),
            ..Default::default()
        };
        self.client.service(hub::PrivacyServiceClient::new).set_grant(request).await.unwrap();
    }

    /// 它现在的授权。
    async fn granted(&self) -> Vec<(String, PrivacyLevel)> {
        let privacy = self.client.service(hub::PrivacyServiceClient::new);
        let grants = privacy.list_grants(hub::ListGrantsRequest::default()).await.unwrap().into_owned().grants;
        let own = grants.into_iter().filter(|grant| grant.principal == PRINCIPAL);
        let mut own: Vec<_> = own.map(|grant| (grant.scope, grant.max_level.as_known().unwrap())).collect();
        own.sort_by(|a, b| a.0.cmp(&b.0));
        own
    }

    fn status(&self) -> pb::MemoryLinkStatus {
        self.access.message().status.as_known().unwrap()
    }
}

fn ceilings(ceilings: &[(&str, PrivacyLevel)]) -> MemoryCeilings {
    let messages: Vec<_> = ceilings
        .iter()
        .map(|(scope, level)| pb::MemoryCeiling {
            scope: (*scope).into(),
            level: (*level).into(),
            ..Default::default()
        })
        .collect();
    MemoryCeilings::from_messages(&messages)
}

fn last_amai(agent: &FakeAgent) -> Value {
    agent.changes().last().unwrap()["amai"].clone()
}

#[tokio::test(flavor = "multi_thread")]
async fn the_agent_on_this_device_reads_what_the_user_allows() {
    let Some(hub) = launch().await else { return };
    let agent = FakeAgent::start().await;
    let device = Device::new(&hub, Some(&agent), None);
    let token = hub.data_directory().join("mcp-tokens/amai-agent.token");
    let (none, suggestion) = device.access.ceilings().await.unwrap();
    assert!(none.messages().is_empty() && suggestion.messages().len() == 5);
    // 用户给过以前的内置助手的，作为建议。
    device.grant("assistant", "memory:social", PrivacyLevel::L1).await;
    let suggestion = device.access.ceilings().await.unwrap().1;
    assert_eq!(suggestion, ceilings(&[("memory:social", PrivacyLevel::L1)]));

    // 没有连着 Agent：授权已经存下，说明没有接好。
    let wanted = ceilings(&[("memory:work", PrivacyLevel::L2), ("activity", PrivacyLevel::L1)]);
    let problem = device.access.apply(wanted.clone()).await.unwrap_err();
    assert_eq!(problem.kind.as_known(), Some(pb::AgentProblemKind::Unreachable));
    assert_eq!(device.access.message().problem.as_option(), Some(&problem));

    tokio::spawn(device.access.clone().run());
    device.install().await;
    until("the link", || device.status() == pb::MemoryLinkStatus::Off).await;
    device.access.apply(wanted.clone()).await.unwrap();
    let message = device.access.message();
    assert_eq!((device.status(), message.tools), (pb::MemoryLinkStatus::Connected, 1));
    assert!(!message.working && message.problem.is_unset() && !message.opens_network);
    let command = json!(["/Applications/Test.app/amai-mcp", "--client", "amai-agent"]);
    assert_eq!(last_amai(&agent), json!({ "enabled": true, "command": command }));
    assert_eq!(device.chosen.connection().unwrap().hub.as_deref(), Some("amai-mcp"));
    let work = ("memory:work".to_owned(), PrivacyLevel::L2);
    assert_eq!(device.granted().await, [("activity".to_owned(), PrivacyLevel::L1), work.clone()]);
    assert!(token.exists());
    assert_eq!(device.access.ceilings().await.unwrap().0, wanted);

    // 收回一项。已经连着：不再打扰 Agent。
    let before = agent.changes().len();
    device.access.apply(ceilings(&[("memory:work", PrivacyLevel::L2)])).await.unwrap();
    assert_eq!((device.granted().await, agent.changes().len()), (vec![work], before));

    // 别的设备上的应用也在用它：权限留着。
    let elsewhere = Device::new(&hub, Some(&agent), Some("another-device"));
    elsewhere.install().await;
    elsewhere.access.forget_agent().await;
    assert!(elsewhere.chosen.connection().is_none());
    assert!(token.exists() && !device.granted().await.is_empty());

    device.access.forget_agent().await;
    assert!(device.chosen.connection().is_none());
    assert_eq!(last_amai(&agent)["enabled"], false);
    assert!(!token.exists() && device.granted().await.is_empty());
    assert_eq!(device.status(), pb::MemoryLinkStatus::Unspecified);
}

#[tokio::test(flavor = "multi_thread")]
async fn an_agent_elsewhere_reaches_the_hub_over_the_network() {
    let Some(hub) = launch().await else { return };
    let agent = FakeAgent::start().await;
    let address = serve_tls(&agent).await;
    let device = Device::new(&hub, None, None);
    device.pair(&address).await;
    assert!(device.access.message().opens_network);
    device.access.apply(ceilings(&[("activity", PrivacyLevel::L1)])).await.unwrap();
    let url = format!("https://127.0.0.1:{}/mcp", device.port);
    let amai = last_amai(&agent);
    assert_eq!((&amai["url"], amai["token"].is_string()), (&json!(url), true));
    assert_eq!(amai["fingerprint"].as_str().unwrap().len(), 64);
    let message = device.access.message();
    assert!(!message.opens_network && device.status() == pb::MemoryLinkStatus::Connected);
    assert_eq!(device.chosen.connection().unwrap().hub.as_ref(), Some(&url));
    until("connected again", || device.chosen.agent().is_connected()).await;

    // 这台设备的地址变了：它记着的是以前由这里给的，替它改过来。
    let set = |url: &str| agent.configure(|settings| settings["amai"]["url"] = json!(url));
    let old = "https://127.0.0.1:9/mcp";
    set(old);
    device.chosen.agent().refresh_settings().await.unwrap();
    device.chosen.remember_hub(old).unwrap();
    device.access.refresh().await;
    assert_eq!(last_amai(&agent)["url"], json!(url));
    assert_eq!(device.chosen.connection().unwrap().hub.as_ref(), Some(&url));
    until("connected again", || device.chosen.agent().is_connected()).await;

    // 用户自己给它配置了别的 Amai：不动。
    set("https://192.0.2.1:7716/mcp");
    device.chosen.agent().refresh_settings().await.unwrap();
    let before = agent.changes().len();
    device.access.refresh().await;
    assert_eq!(agent.changes().len(), before);

    agent.set_amai(json!({ "enabled": true, "error": "the token is not accepted", "tools": [] }));
    device.access.refresh().await;
    let message = device.access.message();
    assert_eq!((device.status(), message.error.as_str()), (pb::MemoryLinkStatus::Failed, "the token is not accepted"));
}
