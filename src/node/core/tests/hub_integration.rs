//! 与真实 Hub 的往返：隔离启动 `AMAI_HUB_BIN` 指向的程序，经 Unix socket 与 TLS 连接。没有设置时跳过。
#![cfg(unix)]

mod hub_support;

use std::sync::Arc;
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::Duration;

use amai_contract::hub::record_result::Disposition;
use amai_contract::hub::{
    AppIdentity, ApprovePairingRequestRequest, DenyPairingRequestRequest, Device, DeviceTime, GetStatusRequest,
    IngestServiceClient, ListDevicesRequest, ListPairingRequestsRequest, ObservationServiceClient, PairingRequest,
    PairingServiceClient, PairingState, PreviewEraseRequest, RevokeDeviceRequest, SealedBatch, StatusServiceClient,
    StreamRecord, SubmitRequest, Surface, TextBlock, TextContent, Trigger, WatchChangesRequest,
    WatchChangesResponseView, sealed_batch, stream_record, surface, text_content,
};
use amai_contract::node::{JoinError, JoinState, JoinStep};
use amai_node_core::clock::SystemClock;
use amai_node_core::hub::auth::{
    DeviceDescription, DeviceKeyAuthenticator, Enrollment, LocalTokenAuthenticator, PairingCode,
};
use amai_node_core::hub::client::ClientInfo;
use amai_node_core::hub::endpoint::{Fingerprint, RemoteHubAddress, seen_address};
use amai_node_core::hub::errors::{HubAuthError, HubTransportError};
use amai_node_core::hub::keys::{DeviceIdentity, DeviceKeyStore};
use amai_node_core::hub::monitor::{ConnectionMonitor, HubConnectionPhase};
use amai_node_core::hub::pairing::{HubJoin, JoinContext, PairingAttempt, PairingError, PairingRequestWatcher};
use amai_node_core::hub::remote::RemoteHubSettings;
use amai_node_core::hub::testing::{HUB_BINARY, IsolatedHub};
use amai_node_core::hub::{HubBody, HubClient, HubEndpoint, HubError};
use amai_node_core::platform::SystemEvent;
use bytes::Bytes;
use connectrpc::ErrorCode;
use http::{HeaderMap, Method, StatusCode};
use hub_support::{Logs, MemoryPreferences, MemorySecrets, SystemEvents};
use tokio::sync::watch;

/// 等一件应该很快发生的事（含最慢的一次轮询）。真的卡住时测试会失败而不是挂住。
const SOON: Duration = Duration::from_secs(30);

const KEY_SERVICE: &str = "com.amai.node-test.hub";

async fn launch() -> Option<IsolatedHub> {
    let Some(binary) = IsolatedHub::binary() else {
        eprintln!("skipped: {HUB_BINARY} is not set");
        return None;
    };
    Some(IsolatedHub::launch(binary).await.unwrap())
}

fn device(name: &str) -> DeviceDescription {
    DeviceDescription { name: name.into(), platform: "macos" }
}

fn info() -> ClientInfo {
    ClientInfo { version: "test".into(), platform: "macos" }
}

/// 一台设备：自己的凭据存储与到 Hub 的连接。
struct Node {
    keys: DeviceKeyStore,
    hub: HubClient,
    /// 发件流的编号：一个流只属于一台设备。
    stream: u32,
}

impl Node {
    fn new(endpoint: HubEndpoint, enrollment: Enrollment, name: &str) -> Self {
        Self::with_keys(
            DeviceKeyStore::new(Arc::new(MemorySecrets::default()), KEY_SERVICE, name),
            endpoint,
            enrollment,
            name,
        )
    }

    fn with_keys(keys: DeviceKeyStore, endpoint: HubEndpoint, enrollment: Enrollment, name: &str) -> Self {
        let authenticator = DeviceKeyAuthenticator::new(keys.clone(), enrollment, device(name), Arc::new(SystemClock));
        static STREAMS: AtomicU32 = AtomicU32::new(1);
        let stream = STREAMS.fetch_add(1, Ordering::Relaxed);
        Self { keys, hub: HubClient::new(endpoint, Arc::new(authenticator)), stream }
    }

    /// 用一次性配对码登记（第一次用到时才登记）。
    async fn invited(hub: &IsolatedHub, name: &str, roles: &[&str]) -> Self {
        let invitation = hub.invite(roles).await.unwrap();
        Self::new(HubEndpoint::Remote(invitation.address), Enrollment::Code(invitation.code), name)
    }

    /// 已经有身份。
    async fn paired(address: &RemoteHubAddress, identity: &DeviceIdentity) -> Self {
        let node = Self::new(HubEndpoint::Remote(address.clone()), Enrollment::None, "paired");
        node.keys.save(identity).await.unwrap();
        node
    }

    async fn id(&self) -> String {
        self.keys.load().await.unwrap().expect("an identity").device_id
    }

    /// 只要 `sensor` 的一个请求。
    async fn blob(&self) -> Result<StatusCode, HubError> {
        let path = format!("/v1/blobs/{}", "0".repeat(64));
        Ok(self.hub.http(Method::HEAD, &path, HeaderMap::new(), Bytes::new(), None).await?.status())
    }
}

async fn devices(hub: &HubClient) -> Vec<Device> {
    let reply = hub.service(PairingServiceClient::new).list_devices(ListDevicesRequest::default()).await.unwrap();
    reply.into_owned().devices.into_iter().filter(|device| !device.is_hub).collect()
}

async fn revoke(hub: &HubClient, device_id: &str) {
    let request = RevokeDeviceRequest { device_id: device_id.into(), ..Default::default() };
    hub.service(PairingServiceClient::new).revoke_device(request).await.unwrap();
}

async fn pairing_requests(hub: &HubClient) -> Vec<PairingRequest> {
    let service = hub.service(PairingServiceClient::new);
    service.list_pairing_requests(ListPairingRequestsRequest::default()).await.unwrap().into_owned().requests
}

/// 确认现在等着的那个请求，返回验证码。
async fn approve(hub: &HubClient) -> String {
    let requests = pairing_requests(hub).await;
    let pending = requests.iter().find(|request| request.state == PairingState::PAIRING_STATE_PENDING);
    let request =
        ApprovePairingRequestRequest { request_id: pending.unwrap().request_id.clone(), ..Default::default() };
    hub.service(PairingServiceClient::new).approve_pairing_request(request).await.unwrap().into_owned().code
}

/// 从新设备发起的配对，走到底。
async fn pair(hub: &IsolatedHub, name: &str) -> (RemoteHubAddress, DeviceIdentity) {
    let seen = seen_address(hub.address().clone(), SOON).await.unwrap();
    let attempt = PairingAttempt::request(seen.clone(), &device(name)).await.unwrap();
    let code = approve(&hub.local()).await;
    (seen, attempt.complete(PairingCode::new(code)).await.unwrap())
}

async fn set_listening(hub: &HubClient, listen: &str) -> StatusCode {
    let body = Bytes::from(serde_json::json!({ "listen": listen }).to_string());
    let headers = [(http::header::CONTENT_TYPE, "application/json".parse().unwrap())].into_iter().collect();
    hub.http(Method::PUT, "/v1/admin/network", headers, body, None).await.unwrap().status()
}

fn batch(stream: u32, seq: i64) -> SealedBatch {
    let time = buffa_types::Timestamp::from_unix(1_800_000_000 + seq, 0);
    let text = TextBlock { text: format!("合成的第 {seq} 行"), ..Default::default() };
    let surface = Surface {
        surface_id: format!("{stream:08x}-0000-7000-9000-{seq:012x}"),
        scope: surface::Scope::SCOPE_WINDOW.into(),
        app: Some(AppIdentity {
            platform: "macos".into(),
            app_id: "com.example.notes".into(),
            name: "Example Notes".into(),
            ..Default::default()
        })
        .into(),
        window_title: Some("合成窗口".into()),
        is_focused: true,
        secure_fields_checked: true,
        text: Some(TextContent {
            state: text_content::State::STATE_FRESH.into(),
            blocks: vec![text],
            ..Default::default()
        })
        .into(),
        ..Default::default()
    };
    SealedBatch {
        batch_id: format!("{stream:08x}-0000-7000-8000-{seq:012x}"),
        time: Some(DeviceTime { wall_time: Some(time).into(), ..Default::default() }).into(),
        trigger: Some(Trigger { kind: "appSwitch".into(), ..Default::default() }).into(),
        redaction_version: 2,
        l4_rules_version: "rules-2".into(),
        modality: sealed_batch::Modality::MODALITY_SCREEN.into(),
        surfaces: vec![surface],
        ..Default::default()
    }
}

async fn submit(node: &Node, seqs: std::ops::RangeInclusive<i64>) -> Result<(Vec<Disposition>, i64), HubError> {
    let records = seqs.map(|seq| StreamRecord {
        seq,
        body: Some(stream_record::Body::Batch(Box::new(batch(node.stream, seq)))),
        ..Default::default()
    });
    let stream_id = format!("stream-{}", node.stream);
    let request = SubmitRequest { stream_id, records: records.collect(), ..Default::default() };
    let reply = node.hub.service(IngestServiceClient::new).submit(request).await?.into_owned();
    let results = reply.results.iter().map(|result| result.disposition.as_known().unwrap()).collect();
    Ok((results, reply.contiguous_ack))
}

async fn wait_for<T: Clone>(state: &mut watch::Receiver<T>, what: impl FnMut(&T) -> bool) -> T {
    let waited = tokio::time::timeout(SOON, state.wait_for(what)).await;
    waited.expect("the state did not change in time").unwrap().clone()
}

// 其他设备上的 Hub：配对。

#[tokio::test]
async fn a_device_asks_is_approved_enters_the_code_and_works_until_it_is_revoked() {
    let Some(hub) = launch().await else { return };
    let owner = hub.local();
    let seen = seen_address(hub.address().clone(), SOON).await.unwrap();
    let attempt = PairingAttempt::request(seen.clone(), &device("Air")).await.unwrap();
    assert_eq!(attempt.state().await.unwrap(), PairingState::PAIRING_STATE_PENDING);
    assert!(!attempt.hub_name().is_empty());
    let requests = pairing_requests(&owner).await;
    assert_eq!((requests.len(), requests[0].device_name.as_str(), requests[0].platform.as_str()), (1, "Air", "macos"));

    let code = approve(&owner).await;
    assert_eq!(attempt.state().await.unwrap(), PairingState::PAIRING_STATE_APPROVED);
    let wrong = attempt.complete(PairingCode::new("0000-0000")).await;
    assert_eq!(wrong, Err(PairingError::WrongCode { attempts_left: 2 }));
    // 输入时不分大小写，也可以不写中间的横线。
    let typed = PairingCode::new(code.to_lowercase().replace('-', " "));
    let identity = attempt.complete(typed).await.unwrap();
    assert_eq!(pairing_requests(&owner).await[0].state, PairingState::PAIRING_STATE_COMPLETED);

    // 新设备同时是 owner：能看设备列表，并认得出自己。
    let node = Node::paired(&seen, &identity).await;
    let listed = devices(&node.hub).await;
    assert_eq!(
        listed.iter().filter(|device| device.is_caller).map(|device| &device.id).collect::<Vec<_>>(),
        [&identity.device_id]
    );
    assert_eq!(submit(&node, 1..=1).await.unwrap(), (vec![Disposition::DISPOSITION_STORED], 1));
    // 网络监听只能在 Hub 所在的机器上改。
    assert!(set_listening(&node.hub, "").await.is_client_error());

    revoke(&owner, &identity.device_id).await;
    assert!(submit(&node, 2..=2).await.unwrap_err().needs_pairing());
    // 身份没有被悄悄换掉：重新配对要用户来做。
    assert_eq!(node.id().await, identity.device_id);
    assert!(devices(&owner).await[0].revoked_at.is_set());
}

#[tokio::test]
async fn the_monitor_tells_revoked_unreachable_and_replaced_hubs_apart() {
    let Some(hub) = launch().await else { return };
    let owner = hub.local();
    let (address, identity) = pair(&hub, "Air").await;
    let events = SystemEvents::default();
    let node = Node::paired(&address, &identity).await;
    let monitor = ConnectionMonitor::start(node.hub.clone(), info(), &events);
    let mut phase = monitor.subscribe();
    let connected = |phase: &HubConnectionPhase| matches!(phase, HubConnectionPhase::Connected(_));
    let found = wait_for(&mut phase, connected).await;
    assert!(found.handshake().unwrap().is_compatible() && !found.handshake().unwrap().hub_version.is_empty());

    // 停止监听之后连不上，网络恢复时马上重看；本机一直可用。
    assert_eq!(set_listening(&owner, "").await, StatusCode::OK);
    monitor.check_now();
    wait_for(&mut phase, |phase| *phase == HubConnectionPhase::Unreachable).await;
    assert_eq!(set_listening(&owner, &address.address.to_string()).await, StatusCode::OK);
    events.send(SystemEvent::NetworkChanged);
    wait_for(&mut phase, connected).await;

    revoke(&owner, &identity.device_id).await;
    monitor.check_now();
    wait_for(&mut phase, |phase| *phase == HubConnectionPhase::NeedsPairing).await;

    let elsewhere = RemoteHubAddress { fingerprint: Fingerprint::of(b"another certificate"), ..address.clone() };
    let node = Node::paired(&elsewhere, &identity).await;
    let monitor = ConnectionMonitor::start(node.hub, info(), &SystemEvents::default());
    wait_for(&mut monitor.subscribe(), |phase| *phase == HubConnectionPhase::IdentityChanged).await;
}

/// 界面用的流程，另一侧是发现请求的一方：从输入地址到保存好身份。
#[tokio::test]
async fn joining_goes_from_the_address_to_a_saved_identity() {
    let Some(hub) = launch().await else { return };
    let owner = hub.local();
    let (_listening, may_receive) = watch::channel(true);
    let watcher = PairingRequestWatcher::start(&owner, true, may_receive);
    let mut prompt = watcher.subscribe();

    let (logs, _guard) = Logs::capture();
    let (secrets, preferences) = (Arc::new(MemorySecrets::default()), Arc::new(MemoryPreferences::default()));
    let settings = RemoteHubSettings::new(preferences);
    let context = JoinContext {
        device: device("Air"),
        secrets: secrets.clone(),
        key_service: KEY_SERVICE.into(),
        settings: settings.clone(),
    };
    let join = HubJoin::new(context);
    let mut state = join.subscribe();
    assert_eq!(*state.borrow(), JoinState::default());
    assert!(!join.submit_code(PairingCode::new("K7QM-3XPD")));
    assert!(join.start(&format!(" {} ", hub.address())) && !join.start("another.local"));
    let waiting = wait_for(&mut state, |state| state.step == JoinStep::JOIN_STEP_WAITING).await;
    assert!(!waiting.hub_name.is_empty());
    assert_eq!(waiting.address, hub.address().to_string());

    let asked = wait_for(&mut prompt, Option::is_some).await.unwrap();
    assert_eq!((asked.device_name.as_str(), asked.platform.as_str()), ("Air", "macos"));
    let code = approve(&owner).await;
    wait_for(&mut state, |state| state.step == JoinStep::JOIN_STEP_CODE).await;
    assert!(join.submit_code(PairingCode::new("0000-0000")));
    let again = wait_for(&mut state, |state| state.step == JoinStep::JOIN_STEP_CODE).await;
    assert_eq!((again.error.as_known(), again.attempts_left), (Some(JoinError::JOIN_ERROR_WRONG_CODE), 2));
    assert!(join.submit_code(PairingCode::new(&code)));
    wait_for(&mut state, |state| state.step == JoinStep::JOIN_STEP_DONE).await;

    let joined = settings.in_use().unwrap();
    assert_eq!(joined.address.address, *hub.address());
    let keys = DeviceKeyStore::new(secrets.clone(), KEY_SERVICE, joined.address.fingerprint.to_string());
    let node = Node::with_keys(keys, joined.endpoint(), Enrollment::None, "Air");
    assert_eq!(node.id().await, joined.device_id);
    assert_eq!(submit(&node, 1..=1).await.unwrap().1, 1);

    // 窗口关掉之前一直是它，关掉之后不再问。
    assert_eq!(prompt.borrow().as_ref(), Some(&asked));
    watcher.dismiss(&asked.request_id);
    wait_for(&mut prompt, Option::is_none).await;

    let stored: serde_json::Value = serde_json::from_slice(&secrets.only().unwrap()).unwrap();
    let logs = logs.text();
    assert!(logs.contains("joined a remote hub"));
    for secret in [&code, &code.replace('-', ""), stored["privateKey"].as_str().unwrap()] {
        assert!(!logs.contains(secret), "a secret is in the logs");
    }
}

#[tokio::test]
async fn joining_starts_over_when_it_is_denied_or_the_codes_run_out() {
    let Some(hub) = launch().await else { return };
    let owner = hub.local();
    let context = || JoinContext {
        device: device("Air"),
        secrets: Arc::new(MemorySecrets::default()),
        key_service: KEY_SERVICE.into(),
        settings: RemoteHubSettings::new(Arc::new(MemoryPreferences::default())),
    };
    let stopped = |error: JoinError| {
        move |state: &JoinState| state.step == JoinStep::JOIN_STEP_UNSPECIFIED && state.error == error
    };

    let join = HubJoin::new(context());
    let mut state = join.subscribe();
    join.start(&hub.address().to_string());
    wait_for(&mut state, |state| state.step == JoinStep::JOIN_STEP_WAITING).await;
    approve(&owner).await;
    wait_for(&mut state, |state| state.step == JoinStep::JOIN_STEP_CODE).await;
    for _ in 0..3 {
        assert!(join.submit_code(PairingCode::new("0000-0000")));
        wait_for(&mut state, |state| state.step != JoinStep::JOIN_STEP_CHECKING).await;
    }
    let state = wait_for(&mut state, stopped(JoinError::JOIN_ERROR_TOO_MANY_WRONG_CODES)).await;
    // 地址留着，可以直接再试。
    assert_eq!((state.address, state.hub_name), (hub.address().to_string(), String::new()));

    let join = HubJoin::new(context());
    let mut state = join.subscribe();
    join.start(&hub.address().to_string());
    wait_for(&mut state, |state| state.step == JoinStep::JOIN_STEP_WAITING).await;
    let requests = pairing_requests(&owner).await;
    let pending = requests.iter().find(|request| request.state == PairingState::PAIRING_STATE_PENDING).unwrap();
    let deny = DenyPairingRequestRequest { request_id: pending.request_id.clone(), ..Default::default() };
    owner.service(PairingServiceClient::new).deny_pairing_request(deny).await.unwrap();
    wait_for(&mut state, stopped(JoinError::JOIN_ERROR_DENIED)).await;

    // 正在等的时候放弃：回到开头，请求留给它自己过期。
    let join = HubJoin::new(context());
    let mut state = join.subscribe();
    join.start(&hub.address().to_string());
    wait_for(&mut state, |state| state.step == JoinStep::JOIN_STEP_WAITING).await;
    join.cancel();
    assert_eq!(*state.borrow_and_update(), JoinState::default());
}

// 其他设备上的 Hub：身份与连接。

#[tokio::test]
async fn a_node_signs_in_with_its_key_after_the_hub_restarts_and_its_code_works_once() {
    let Some(mut hub) = launch().await else { return };
    let invitation = hub.invite(&["sensor"]).await.unwrap();
    let endpoint = HubEndpoint::Remote(invitation.address);
    let node = Node::new(endpoint.clone(), Enrollment::Code(invitation.code.clone()), "laptop");
    assert_eq!(submit(&node, 1..=4).await.unwrap(), (vec![Disposition::DISPOSITION_STORED; 4], 4));
    let id = node.id().await;

    // 令牌全部失效，池里的连接也断了。
    hub.kill();
    let error = submit(&node, 5..=6).await.unwrap_err();
    assert!(error.is_transient() && !error.needs_pairing());
    hub.start().await.unwrap();
    // 重发已经保存过的：判为重复，不会存两份。
    let (results, ack) = submit(&node, 3..=6).await.unwrap();
    let (duplicate, stored) = (Disposition::DISPOSITION_DUPLICATE, Disposition::DISPOSITION_STORED);
    assert_eq!((results, ack), (vec![duplicate, duplicate, stored, stored], 6));
    assert_eq!(node.id().await, id);
    let listed = devices(&hub.local()).await;
    assert_eq!(
        (listed.len(), listed[0].id.as_str(), listed[0].roles.as_slice()),
        (1, id.as_str(), &["sensor".to_owned()][..])
    );

    let copycat = Node::new(endpoint, Enrollment::Code(invitation.code), "copycat");
    let error = copycat.blob().await.unwrap_err();
    assert!(matches!(&error, HubError::Auth(HubAuthError::Rejected(call)) if call.code == ErrorCode::PermissionDenied));
    assert_eq!(devices(&hub.local()).await.len(), 1);
}

#[tokio::test]
async fn another_certificate_is_refused_before_anything_is_sent_also_after_a_good_connection() {
    let Some(hub) = launch().await else { return };
    let invitation = hub.invite(&["sensor"]).await.unwrap();
    let elsewhere = |address: &RemoteHubAddress| {
        HubEndpoint::Remote(RemoteHubAddress {
            fingerprint: Fingerprint::of(b"another certificate"),
            ..address.clone()
        })
    };
    let before = Node::new(elsewhere(&invitation.address), Enrollment::Code(invitation.code.clone()), "wrong-pin");
    assert_eq!(before.blob().await.unwrap_err(), HubTransportError::IdentityMismatch.into());
    // 配对码没有发出去：正确的指纹还能用它。
    let good = Node::new(HubEndpoint::Remote(invitation.address), Enrollment::Code(invitation.code), "right-pin");
    assert_eq!(good.blob().await.unwrap(), StatusCode::NOT_FOUND);
    // 刚有过一次成功的连接，也不能靠会话恢复绕过核对。
    let invitation = hub.invite(&["sensor"]).await.unwrap();
    let after = Node::new(elsewhere(&invitation.address), Enrollment::Code(invitation.code), "wrong-pin");
    assert_eq!(after.blob().await.unwrap_err(), HubTransportError::IdentityMismatch.into());
    let names: Vec<_> = devices(&hub.local()).await.into_iter().map(|device| device.name).collect();
    assert_eq!(names, ["right-pin"]);
}

#[tokio::test]
async fn a_revoked_node_stops_at_once_and_the_other_goes_on() {
    let Some(hub) = launch().await else { return };
    let (lost, kept) = (Node::invited(&hub, "lost", &["sensor"]).await, Node::invited(&hub, "kept", &["sensor"]).await);
    for node in [&lost, &kept] {
        assert_eq!(submit(node, 1..=2).await.unwrap().1, 2);
    }
    let id = lost.id().await;
    assert_ne!(id, kept.id().await);
    revoke(&hub.local(), &id).await;
    let error = submit(&lost, 3..=4).await.unwrap_err();
    assert!(error.needs_pairing() && !error.is_transient());
    assert_eq!(lost.id().await, id);
    assert_eq!(submit(&kept, 3..=4).await.unwrap().1, 4);
}

#[tokio::test]
async fn a_sensor_cannot_use_what_belongs_to_the_owner() {
    let Some(hub) = launch().await else { return };
    let node = Node::invited(&hub, "sensor", &["sensor"]).await;
    assert_eq!(submit(&node, 1..=1).await.unwrap().1, 1);
    // 只有 sensor 角色的设备没有访问主体：查询服务一律以"没有认证"拒绝它。
    let service = node.hub.service(ObservationServiceClient::new);
    let error = HubError::from(service.preview_erase(PreviewEraseRequest::default()).await.map(drop).unwrap_err());
    assert_eq!(error.code(), Some(ErrorCode::Unauthenticated));
}

// 同机的 Hub。

#[tokio::test]
async fn the_local_device_registers_itself_and_gets_a_missing_role_without_a_new_identity() {
    let Some(mut hub) = launch().await else { return };
    let local = |hub: &IsolatedHub| Enrollment::Local(LocalTokenAuthenticator::new(&hub.data_directory()));
    let endpoint = HubEndpoint::UnixSocket(hub.socket());
    let node = Node::new(endpoint.clone(), local(&hub), "This Mac");
    assert_eq!(submit(&node, 1..=1).await.unwrap().1, 1);
    let roles = |device: &Device| {
        let mut roles = device.roles.clone();
        roles.sort();
        roles
    };
    let listed = devices(&hub.local()).await;
    assert_eq!((listed.len(), roles(&listed[0])), (1, vec!["owner".to_owned(), "sensor".to_owned()]));

    // 只有 owner 的身份：不能上报。补上角色，设备还是同一台。
    let invitation = hub.invite(&["owner"]).await.unwrap();
    let legacy = Node::new(endpoint.clone(), Enrollment::Code(invitation.code), "legacy");
    assert_eq!(submit(&legacy, 1..=1).await.unwrap_err().code(), Some(ErrorCode::PermissionDenied));
    let id = legacy.id().await;
    let upgraded = Node::with_keys(legacy.keys.clone(), endpoint.clone(), local(&hub), "legacy");
    assert_eq!(submit(&upgraded, 1..=1).await.unwrap().1, 1);
    assert_eq!(upgraded.id().await, id);
    assert_eq!(devices(&hub.local()).await.len(), 2);

    // Hub 的数据换过：不认识这台设备了。同机时自动重新登记，不用用户做什么。
    hub.kill();
    std::fs::remove_dir_all(hub.data_directory()).unwrap();
    hub.start().await.unwrap();
    assert_eq!(submit(&upgraded, 1..=1).await.unwrap().1, 1);
    assert_ne!(upgraded.id().await, id);
}

// 流与并发。

type Changes = connectrpc::client::ServerStream<HubBody, WatchChangesResponseView<'static>>;

/// 打开变更流，读到它的第一条（Hub 一打开就发）。
async fn watch_changes(hub: &HubClient) -> Result<Changes, HubError> {
    let mut stream = hub.service(StatusServiceClient::new).watch_changes(WatchChangesRequest::default()).await?;
    stream.message().await?.expect("the first message");
    Ok(stream)
}

async fn get_status(hub: &HubClient) -> Result<(), HubError> {
    Ok(hub.service(StatusServiceClient::new).get_status(GetStatusRequest::default()).await.map(drop)?)
}

#[tokio::test]
async fn a_stream_ends_when_the_device_is_revoked_and_opens_again_after_a_restart() {
    let Some(mut hub) = launch().await else { return };
    let (address, identity) = pair(&hub, "Air").await;
    let node = Node::paired(&address, &identity).await;
    let mut changes = watch_changes(&node.hub).await.unwrap();
    submit(&node, 1..=1).await.unwrap();
    let next = tokio::time::timeout(SOON, changes.message()).await.unwrap().unwrap().unwrap().to_owned_message();
    assert!(!next.changes.is_empty());

    hub.kill();
    let cut = tokio::time::timeout(SOON, changes.message()).await.unwrap().map(drop).unwrap_err();
    assert_eq!(HubError::from(cut), HubTransportError::Closed.into());
    hub.start().await.unwrap();
    // 手里的令牌已经失效：流被拒绝时重新登录，调用方不必知道。
    let mut changes = watch_changes(&node.hub).await.unwrap();
    revoke(&hub.local(), &identity.device_id).await;
    let revoked = tokio::time::timeout(SOON, changes.message()).await.unwrap().map(drop).unwrap_err();
    assert!(HubError::from(revoked).needs_pairing());
}

/// Hub 按设备限制同时进行的请求：同一个身份的另一个客户端占满时，等一会儿再试，位置让出来就成功。
#[tokio::test]
async fn a_request_over_the_hubs_limit_waits_for_a_place() {
    let Some(hub) = launch().await else { return };
    let (address, identity) = pair(&hub, "Air").await;
    let (one, two) = (Node::paired(&address, &identity).await, Node::paired(&address, &identity).await);
    let mut open = Vec::new();
    for client in [&one, &one, &one, &two] {
        open.push(watch_changes(&client.hub).await.unwrap());
    }
    let Err(HubError::Call(busy)) = get_status(&two.hub).await else { panic!("expected a refusal") };
    assert_eq!(busy.code, ErrorCode::ResourceExhausted);
    // 客户端按这句话判断是并发上限，而不是别的上限。
    assert!(busy.message.starts_with("too many concurrent requests"), "{}", busy.message);

    let waiting = tokio::spawn({
        let hub = two.hub.clone();
        async move { get_status(&hub).await }
    });
    tokio::time::sleep(Duration::from_millis(50)).await;
    // 丢弃流即断开，Hub 随之让出位置。
    open.pop();
    waiting.await.unwrap().unwrap();
}
