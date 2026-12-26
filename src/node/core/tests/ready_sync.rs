//! 就绪之后的五步在真实的 Hub 上做一遍。隔离启动 `AMAI_HUB_BIN` 指向的程序，没有设置时跳过。
#![cfg(unix)]

use std::net::TcpListener;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use amai_contract::hub;
use amai_node_core::config::AssistantAccess;
use amai_node_core::hub::HubClient;
use amai_node_core::hub::endpoint::seen_address;
use amai_node_core::hub::mcp_tokens::McpTokens;
use amai_node_core::hub::ready_sync::network_access::NetworkAccess;
use amai_node_core::hub::ready_sync::secrets_import::SecretsImport;
use amai_node_core::hub::ready_sync::{ReadySync, assistant_grants};
use amai_node_core::hub::settings_mirror::SettingsMirror;
use amai_node_core::hub::testing::{HUB_BINARY, IsolatedHub, MemorySecrets};
use amai_node_core::platform::SecretStore;
use amai_node_core::preferences::{ImagePolicy, MemoryPreferences, Preference, PreferenceStore, keys};

const SOON: Duration = Duration::from_secs(30);
const AGENT: &str = "external:mcp:test-agent";

async fn launch() -> Option<IsolatedHub> {
    let Some(binary) = IsolatedHub::binary() else {
        eprintln!("skipped: {HUB_BINARY} is not set");
        return None;
    };
    Some(IsolatedHub::launch(binary).await.unwrap())
}

async fn until(what: &str, mut condition: impl AsyncFnMut() -> bool) {
    let waiting = async {
        while !condition().await {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    };
    tokio::time::timeout(SOON, waiting).await.unwrap_or_else(|_| panic!("still waiting: {what}"));
}

async fn grants(client: &HubClient) -> Vec<(String, String)> {
    let privacy = client.service(hub::PrivacyServiceClient::new);
    let reply = privacy.list_grants(hub::ListGrantsRequest::default()).await.unwrap().into_owned();
    reply.grants.into_iter().map(|grant| (grant.principal, grant.scope)).collect()
}

async fn grant(client: &HubClient, principal: &str) {
    let request = hub::SetGrantRequest {
        principal: principal.into(),
        scope: "activity".into(),
        max_level: hub::PrivacyLevel::L1.into(),
        ..Default::default()
    };
    client.service(hub::PrivacyServiceClient::new).set_grant(request).await.unwrap();
}

async fn anthropic_key(client: &HubClient) -> String {
    let settings = client.service(hub::SettingsServiceClient::new);
    let reply = settings.list_secrets(hub::ListSecretsRequest::default()).await.unwrap().into_owned();
    let key = reply.secrets.into_iter().find(|s| s.name.as_known() == Some(hub::SecretName::AnthropicApiKey));
    key.map(|key| key.masked).unwrap_or_default()
}

struct Node {
    client: HubClient,
    preferences: Arc<MemoryPreferences>,
    mirror: Arc<SettingsMirror>,
    tokens: Arc<McpTokens>,
    network: Arc<NetworkAccess>,
    sync: ReadySync,
}

impl Node {
    fn new(client: HubClient, hub_data: &Path, port: u16) -> Self {
        let preferences = Arc::new(MemoryPreferences::default());
        let secrets = Arc::new(MemorySecrets::default());
        secrets.set("com.amai.node-test.support.anthropic", "api-key", b"synthetic-key-0042").unwrap();
        let import = SecretsImport {
            hub: Arc::new(client.clone()),
            secrets,
            preferences: preferences.clone(),
            service_prefix: "com.amai.node-test.support".into(),
            hub_data_directory: hub_data.into(),
        };
        let mirror = Arc::new(SettingsMirror::new(client.clone(), preferences.clone(), ImagePolicy::new(None)));
        let tokens = Arc::new(McpTokens::new(Arc::new(client.clone()), hub_data, None));
        let local = Arc::new(|| vec!["127.0.0.1".to_owned()]);
        let network = Arc::new(NetworkAccess::new(Arc::new(client.clone()), preferences.clone(), port, local));
        let sync = ReadySync::new([
            import.step(),
            mirror.step(),
            assistant_grants::step(client.clone(), &AssistantAccess::default()),
            tokens.step(client.clone()),
            network.step(),
        ]);
        Self { client, preferences, mirror, tokens, network, sync }
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_hub_that_becomes_ready_is_brought_up_to_date() {
    let Some(mut hub) = launch().await else { return };
    let data = hub.data_directory();
    let journal = data.join("host-adoption.json");
    std::fs::write(&journal, r#"{"state":"committed","committed_at":"T"}"#).unwrap();
    let port = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let node = Node::new(hub.local(), &data, port);
    // 从旧版本接管过来的授权：没有令牌。
    grant(&node.client, AGENT).await;
    node.preferences.set(keys::NETWORK_HOST, Preference::Text("127.0.0.1".into())).unwrap();
    assert!(!node.mirror.stores_images(), "nothing is stored before the hub says so");

    node.sync.hub_ready();
    until("the settings mirror", async || node.mirror.stores_images() && node.mirror.generation().borrow().is_some())
        .await;
    until("the credentials", async || !anthropic_key(&node.client).await.is_empty()).await;
    assert!(anthropic_key(&node.client).await.ends_with("0042"));
    assert_eq!(node.preferences.text(keys::SECRETS_IMPORTED_FOR).as_deref(), Some("T"));
    let token = data.join("mcp-tokens/test-agent.token");
    until("the token", async || token.exists()).await;
    let expected = ["activity", "memory:general", "memory:goals", "memory:work", "observation"];
    until("the initial grants of the assistant", async || {
        let grants = grants(&node.client).await;
        let mut scopes: Vec<String> = grants.into_iter().filter(|(p, _)| p == "assistant").map(|(_, s)| s).collect();
        scopes.sort();
        scopes == expected
    })
    .await;
    let off = node.network.settled(SOON).await;
    assert_eq!((off.enabled, off.listening.as_str()), (false, ""));
    assert!(seen_address(hub.address().clone(), Duration::from_secs(2)).await.is_err(), "the listener is closed");

    // 用户打开"允许其他设备连接"。
    node.network.set(Some(true), None).unwrap();
    node.sync.rerun(NetworkAccess::STEP);
    let on = node.network.settled(SOON).await;
    assert_eq!(
        (on.listening.as_str(), on.reachable_addresses),
        (&*format!("127.0.0.1:{port}"), vec![on.listening.clone()])
    );
    seen_address(on.listening.parse().unwrap(), Duration::from_secs(5)).await.unwrap();

    // Hub 重新启动：它不记得监听的设置，也不会再收到已经有了的东西。
    let before = std::fs::read_to_string(&token).unwrap();
    node.sync.hub_gone();
    hub.kill();
    std::fs::remove_file(journal).unwrap(); // 合成的，Hub 启动时读到会当作一次没有完成的接管。
    hub.start().await.unwrap();
    node.sync.hub_ready();
    until("the network listener after a restart", async || {
        seen_address(on.listening.parse().unwrap(), Duration::from_secs(1)).await.is_ok()
    })
    .await;
    assert_eq!(std::fs::read_to_string(&token).unwrap(), before);

    // 撤销最后一条授权。
    let request = hub::RemoveGrantRequest { principal: AGENT.into(), scope: "activity".into(), ..Default::default() };
    node.client.service(hub::PrivacyServiceClient::new).remove_grant(request).await.unwrap();
    node.tokens.after_removal(AGENT, &[]).await.unwrap();
    assert!(!token.exists());
    assert!(!node.tokens.is_on_another_device(AGENT).await.unwrap());
}

/// 端口被别的程序占着：一直重试，放开之后就能用了。
#[tokio::test(flavor = "multi_thread")]
async fn a_busy_port_is_tried_again() {
    use amai_contract::node::NetworkAccessError;
    let Some(hub) = launch().await else { return };
    let occupied = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = occupied.local_addr().unwrap().port();
    let node = Node::new(hub.local(), &hub.data_directory(), port);
    node.network.set(Some(true), Some("127.0.0.1")).unwrap();
    node.sync.hub_ready();
    let busy = node.network.settled(SOON).await;
    assert_eq!(busy.error.as_known(), Some(NetworkAccessError::AddressUnavailable));
    drop(occupied);
    let mut listening = node.network.listening();
    tokio::time::timeout(SOON, listening.wait_for(|listening| *listening)).await.unwrap().unwrap();
    assert_eq!(node.network.current().listening, format!("127.0.0.1:{port}"));
}
