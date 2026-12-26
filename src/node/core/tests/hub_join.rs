//! 加入流程里真实的 Hub 不容易造出来的情况：不知道验证码的 Hub、丢失的回答、各种拒绝。
//!
//! 对方是一个只有配对的假 Hub，证明按 pairing.proto 的说明单独算一遍。与真实 Hub 走完整个流程在 `hub_integration.rs`。

mod hub_support;

use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_contract::hub::{
    CompletePairingRequest, CompletePairingResponse, GetPairingRequestRequest, GetPairingRequestResponse, PairingState,
    RequestPairingRequest, RequestPairingResponse,
};
use amai_contract::node::{JoinError, JoinState, JoinStep};
use amai_node_core::hub::auth::{DeviceDescription, PairingCode};
use amai_node_core::hub::endpoint::{Fingerprint, RemoteHubAddress};
use amai_node_core::hub::pairing::{HubJoin, JoinContext};
use amai_node_core::hub::remote::{RemoteHub, RemoteHubSettings};
use amai_node_core::hub::testing::MemorySecrets;
use amai_node_core::platform::{SecretStore, SecretStoreError};
use amai_node_core::preferences::MemoryPreferences;
use connectrpc::{ConnectError, ConnectRpcService, ErrorCode, RequestContext, Response, Router, handler_fn};
use futures::future::BoxFuture;
use hmac::{Hmac, Mac};
use hub_support::tls::{Identity, TlsListener};
use hyper_util::rt::TokioIo;
use sha2::{Digest, Sha256};
use tokio::sync::watch;
use tokio::task::JoinSet;
use tokio_util::task::AbortOnDropHandle;
use tower::ServiceExt;

const CODE: &str = "K7QM3XPD";
const SOON: Duration = Duration::from_secs(30);

/// 假 Hub 收到验证码的证明之后怎样回答。
#[derive(Clone, Copy, PartialEq)]
enum Answer {
    Honest,
    /// 说接受了，但证明不了自己也知道验证码。
    WithoutProof,
    /// 证明是对的，设备标识不是标识。
    OddDeviceId,
    /// 登记完成，回答丢在了路上。`reused`：这时用的是之前的连接，客户端会以为 Hub 关掉了它而重发一次。
    Lost {
        reused: bool,
    },
    /// 过一会儿才回答。
    Slow,
}

struct FakeHub {
    fingerprint: Fingerprint,
    answer: Answer,
    state: Mutex<PairingState>,
    request: Mutex<RequestPairingRequest>,
    connections: Mutex<JoinSet<()>>,
}

const HUB_NONCE: [u8; 32] = [9; 32];
const REQUEST_ID: &str = "request-1";

impl FakeHub {
    fn complete(&self, proof: &[u8]) -> Result<CompletePairingResponse, ConnectError> {
        if *self.state.lock().unwrap() != PairingState::PAIRING_STATE_APPROVED {
            return Err(ConnectError::failed_precondition("the pairing request is closed"));
        }
        let request = self.request.lock().unwrap().clone();
        let mut hash = Sha256::new();
        for part in [
            b"amai-pair-v1".as_slice(),
            self.fingerprint.as_bytes(),
            &request.device_public_key,
            REQUEST_ID.as_bytes(),
            &request.device_nonce,
            &HUB_NONCE,
        ] {
            hash.update(u32::try_from(part.len()).unwrap().to_be_bytes());
            hash.update(part);
        }
        let mut key = [0; 32];
        pbkdf2::pbkdf2_hmac::<Sha256>(CODE.as_bytes(), &hash.finalize(), 200_000, &mut key);
        let prove = |message: &[u8]| {
            Hmac::<Sha256>::new_from_slice(&key).unwrap().chain_update(message).finalize().into_bytes().to_vec()
        };
        if proof != prove(b"amai-pair-v1 device") {
            return Ok(CompletePairingResponse { attempts_left: 2, ..Default::default() });
        }
        *self.state.lock().unwrap() = PairingState::PAIRING_STATE_COMPLETED;
        let device_id = if self.answer == Answer::OddDeviceId { "../admin" } else { "dev-1" };
        let mut hub_proof = prove(format!("amai-pair-v1 hub\0{device_id}").as_bytes());
        if self.answer == Answer::WithoutProof {
            hub_proof[0] ^= 1;
        }
        Ok(CompletePairingResponse { accepted: true, device_id: device_id.into(), hub_proof, ..Default::default() })
    }

    fn router(self: Arc<Self>) -> Router {
        const SERVICE: &str = "amai.v1.PairingService";
        let (requested, asked, completed) = (self.clone(), self.clone(), self);
        Router::new()
            .route(
                SERVICE,
                "RequestPairing",
                handler_fn(move |_: RequestContext, request: RequestPairingRequest| {
                    *requested.request.lock().unwrap() = request;
                    let offer = RequestPairingResponse {
                        request_id: REQUEST_ID.into(),
                        hub_nonce: HUB_NONCE.into(),
                        hub_name: " Studio ".into(),
                        ..Default::default()
                    };
                    async { Response::ok(offer) }
                }),
            )
            .route(
                SERVICE,
                "GetPairingRequest",
                handler_fn(move |_: RequestContext, _: GetPairingRequestRequest| {
                    let state = *asked.state.lock().unwrap();
                    async move { Response::ok(GetPairingRequestResponse { state: state.into(), ..Default::default() }) }
                }),
            )
            .route(
                SERVICE,
                "CompletePairing",
                handler_fn(move |_: RequestContext, request: CompletePairingRequest| {
                    let hub = completed.clone();
                    async move {
                        let reply = hub.complete(&request.device_proof)?;
                        match hub.answer {
                            Answer::Lost { .. } => {
                                hub.connections.lock().unwrap().abort_all();
                                std::future::pending::<()>().await;
                            }
                            Answer::Slow => tokio::time::sleep(Duration::from_millis(500)).await,
                            _ => {}
                        }
                        Response::ok(reply)
                    }
                }),
            )
    }
}

/// 在回环地址上提供 `router`。返回给用户输入的地址；释放任务即停止。
async fn serve(
    listener: TlsListener,
    router: Router,
    keep_alive: bool,
    connections: impl Fn(BoxFuture<'static, ()>) + Send + 'static,
) -> (String, AbortOnDropHandle<()>) {
    let address = listener.address().to_string();
    let service = ConnectRpcService::new(router);
    let task = tokio::spawn(async move {
        loop {
            // 只看一眼证书的连接、放弃了的握手，都不影响后面的。
            let Ok(stream) = listener.accept().await else { continue };
            let service = service.clone();
            let handler = hyper::service::service_fn(move |request| service.clone().oneshot(request));
            let connection = hyper::server::conn::http1::Builder::new()
                .keep_alive(keep_alive)
                .serve_connection(TokioIo::new(stream), handler);
            connections(Box::pin(async move { drop(connection.await) }));
        }
    });
    (address, AbortOnDropHandle::new(task))
}

struct Started {
    hub: Arc<FakeHub>,
    address: String,
    _serving: AbortOnDropHandle<()>,
}

impl Started {
    async fn new(answer: Answer) -> Self {
        let identity = Identity::generate();
        let hub = Arc::new(FakeHub {
            fingerprint: identity.fingerprint(),
            answer,
            state: Mutex::new(PairingState::PAIRING_STATE_PENDING),
            request: Mutex::default(),
            connections: Mutex::default(),
        });
        let connections = hub.clone();
        let spawn = move |connection| drop(connections.connections.lock().unwrap().spawn(connection));
        let keep_alive = !matches!(answer, Answer::Lost { reused: false });
        let listener = TlsListener::bind(identity).await;
        let (address, serving) = serve(listener, hub.clone().router(), keep_alive, spawn).await;
        Self { hub, address, _serving: serving }
    }

    fn set_state(&self, state: PairingState) {
        *self.hub.state.lock().unwrap() = state;
    }
}

struct Joining {
    join: HubJoin,
    state: watch::Receiver<JoinState>,
    settings: RemoteHubSettings,
}

impl Joining {
    fn new(secrets: impl SecretStore + 'static) -> Self {
        Self::with_settings(secrets, RemoteHubSettings::new(Arc::new(MemoryPreferences::default())))
    }

    fn with_settings(secrets: impl SecretStore + 'static, settings: RemoteHubSettings) -> Self {
        let join = HubJoin::new(JoinContext {
            device: DeviceDescription { name: "Air".into(), platform: "macos" },
            secrets: Arc::new(secrets),
            key_service: "com.amai.node-test.hub".into(),
            settings: settings.clone(),
        });
        let state = join.subscribe();
        Self { join, state, settings }
    }

    async fn reach(&mut self, step: JoinStep) -> JoinState {
        let reached = tokio::time::timeout(SOON, self.state.wait_for(|state| state.step == step)).await;
        reached.expect("the step was not reached").unwrap().clone()
    }

    /// 停下来时的错误。
    async fn stopped(&mut self) -> Option<JoinError> {
        self.reach(JoinStep::JOIN_STEP_UNSPECIFIED).await.error.as_known()
    }

    /// 走到已经输入了正确的验证码。
    async fn submit(&mut self, started: &Started) {
        self.join.start(&started.address);
        self.reach(JoinStep::JOIN_STEP_WAITING).await;
        started.set_state(PairingState::PAIRING_STATE_APPROVED);
        self.reach(JoinStep::JOIN_STEP_CODE).await;
        assert!(self.join.submit_code(PairingCode::new("k7qm-3xpd")));
    }
}

#[tokio::test]
async fn a_hub_that_cannot_prove_it_knows_the_code_is_not_trusted() {
    for answer in [Answer::WithoutProof, Answer::OddDeviceId] {
        let started = Started::new(answer).await;
        let secrets = MemorySecrets::default();
        let mut joining = Joining::new(secrets.clone());
        joining.submit(&started).await;
        assert_eq!(joining.stopped().await, Some(JoinError::JOIN_ERROR_NOT_VERIFIED));
        // 什么都没有留下。
        assert_eq!((secrets.only(), joining.settings.known()), (None, None));
    }
}

/// 不能放弃正在核对的验证码：Hub 可能已经登记了这台设备。
#[tokio::test]
async fn a_code_being_checked_is_carried_through() {
    let started = Started::new(Answer::Slow).await;
    let secrets = MemorySecrets::default();
    let mut joining = Joining::new(secrets.clone());
    joining.submit(&started).await;
    assert!(!joining.join.submit_code(PairingCode::new(CODE)));
    joining.join.cancel();
    let done = joining.reach(JoinStep::JOIN_STEP_DONE).await;
    assert_eq!(done.hub_name, "Studio");
    let joined = joining.settings.in_use().unwrap();
    assert_eq!((joined.device_id.as_str(), joined.name.as_str()), ("dev-1", "Studio"));
    assert_eq!(joined.address.fingerprint, started.hub.fingerprint);
    assert!(secrets.only().is_some());
}

/// Hub 已经登记了这台设备，而它给的标识丢了：只能重新开始，不能一直要求再输入一次验证码。
#[tokio::test]
async fn a_lost_answer_starts_over() {
    for reused in [true, false] {
        let started = Started::new(Answer::Lost { reused }).await;
        let mut joining = Joining::new(MemorySecrets::default());
        joining.submit(&started).await;
        assert_eq!(joining.stopped().await, Some(JoinError::JOIN_ERROR_FAILED), "reused: {reused}");
    }
}

#[tokio::test]
async fn a_request_can_expire_while_waiting_and_while_the_code_is_typed() {
    for approved_first in [false, true] {
        let started = Started::new(Answer::Honest).await;
        let mut joining = Joining::new(MemorySecrets::default());
        joining.join.start(&started.address);
        assert_eq!(joining.reach(JoinStep::JOIN_STEP_WAITING).await.hub_name, "Studio");
        if approved_first {
            started.set_state(PairingState::PAIRING_STATE_APPROVED);
            joining.reach(JoinStep::JOIN_STEP_CODE).await;
        }
        started.set_state(PairingState::PAIRING_STATE_EXPIRED);
        assert_eq!(joining.stopped().await, Some(JoinError::JOIN_ERROR_EXPIRED));
    }
}

#[tokio::test]
async fn refusals_and_wrong_addresses_are_told_apart() {
    let refusing = |code: ErrorCode| {
        Router::new().route(
            "amai.v1.PairingService",
            "RequestPairing",
            handler_fn(move |_: RequestContext, _: RequestPairingRequest| async move {
                Err::<Response<RequestPairingResponse>, _>(ConnectError::new(code, "no"))
            }),
        )
    };
    for (router, expected) in [
        (refusing(ErrorCode::ResourceExhausted), JoinError::JOIN_ERROR_TOO_MANY_REQUESTS),
        (refusing(ErrorCode::FailedPrecondition), JoinError::JOIN_ERROR_FAILED),
        // 没有配对服务的 Hub。
        (Router::new(), JoinError::JOIN_ERROR_HUB_TOO_OLD),
    ] {
        let listener = TlsListener::bind(Identity::generate()).await;
        let (address, _serving) = serve(listener, router, true, |connection| drop(tokio::spawn(connection))).await;
        let mut joining = Joining::new(MemorySecrets::default());
        joining.join.start(&address);
        joining.state.changed().await.unwrap();
        assert_eq!(joining.stopped().await, Some(expected));
    }
    for (typed, expected) in [
        ("https://mac.local", JoinError::JOIN_ERROR_INVALID_ADDRESS),
        ("127.0.0.1:1", JoinError::JOIN_ERROR_UNREACHABLE),
    ] {
        let mut joining = Joining::new(MemorySecrets::default());
        joining.join.start(typed);
        joining.state.changed().await.unwrap();
        assert_eq!(joining.stopped().await, Some(expected));
        // 输入的留着，改一下就能再试。
        assert_eq!(joining.state.borrow().address, typed);
    }
}

/// 凭据存储写不进去：没有私钥就没有这台设备，不能当作加入成功。
#[tokio::test]
async fn a_key_that_cannot_be_saved_is_reported() {
    struct Locked;
    impl SecretStore for Locked {
        fn get(&self, _: &str, _: &str) -> Result<Option<Vec<u8>>, SecretStoreError> {
            Ok(None)
        }
        fn set(&self, _: &str, _: &str, _: &[u8]) -> Result<(), SecretStoreError> {
            Err(SecretStoreError("locked".into()))
        }
        fn delete(&self, _: &str, _: &str) -> Result<(), SecretStoreError> {
            Ok(())
        }
    }
    let started = Started::new(Answer::Honest).await;
    let mut joining = Joining::new(Locked);
    joining.submit(&started).await;
    assert_eq!(joining.stopped().await, Some(JoinError::JOIN_ERROR_SECRET_STORE));
    assert_eq!(joining.settings.known(), None);
}

#[tokio::test]
async fn a_hub_joined_before_is_offered_again() {
    let settings = RemoteHubSettings::new(Arc::new(MemoryPreferences::default()));
    let address = RemoteHubAddress::parse("mac.local:47800", &"0a".repeat(32)).unwrap();
    settings.save(&RemoteHub { address, device_id: "dev-1".into(), name: "Studio".into() }).unwrap();
    let joining = Joining::with_settings(MemorySecrets::default(), settings.clone());
    let offered = joining.state.borrow().clone();
    assert_eq!((offered.address.as_str(), offered.known_hub_name.as_str()), ("mac.local", "Studio"));
    // 正在用它时不用再提。
    settings.set_in_use(true).unwrap();
    joining.join.cancel();
    let in_use = joining.state.borrow().clone();
    assert_eq!((in_use.address.as_str(), in_use.known_hub_name.as_str()), ("mac.local", ""));
}
