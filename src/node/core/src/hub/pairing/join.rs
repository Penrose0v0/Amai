//! 加入另一台设备上的 Hub 的流程。状态经 [`watch`] 发布，只有步骤与错误的类别，文字由界面给出。

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_contract::hub::PairingState;
use amai_contract::node::{JoinError, JoinState, JoinStep};
use connectrpc::ErrorCode;
use tokio::sync::{mpsc, watch};
use tokio_util::task::AbortOnDropHandle;

use super::{PairingAttempt, PairingError, TIMEOUT};
use crate::hub::auth::{DeviceDescription, PairingCode};
use crate::hub::endpoint::{HostPort, seen_address};
use crate::hub::errors::{HubAuthError, HubError, HubTransportError};
use crate::hub::keys::DeviceKeyStore;
use crate::hub::remote::{RemoteHub, RemoteHubSettings};
use crate::platform::SecretStore;

/// 隔多久问一次对方确认了没有。
const POLL_INTERVAL: Duration = Duration::from_millis(1500);

pub struct JoinContext {
    pub device: DeviceDescription,
    pub secrets: Arc<dyn SecretStore>,
    /// 设备密钥在凭据存储里的服务名；账户是 Hub 的证书指纹。
    pub key_service: String,
    pub settings: RemoteHubSettings,
}

/// 同一时刻至多进行一次。
pub struct HubJoin {
    context: Arc<JoinContext>,
    state: Arc<watch::Sender<JoinState>>,
    running: Mutex<Option<Running>>,
}

struct Running {
    codes: mpsc::Sender<PairingCode>,
    /// 放弃之后，还没有停下来的任务不能再发布状态。
    active: Arc<AtomicBool>,
    _task: AbortOnDropHandle<()>,
}

impl HubJoin {
    pub fn new(context: JoinContext) -> Self {
        let state = Arc::new(watch::Sender::new(initial(&context.settings)));
        Self { context: Arc::new(context), state, running: Mutex::default() }
    }

    pub fn subscribe(&self) -> watch::Receiver<JoinState> {
        self.state.subscribe()
    }

    /// 向 `address`（用户输入的）上的 Hub 请求加入。已经在进行时不做任何事，返回 false。
    pub fn start(&self, address: &str) -> bool {
        let mut running = self.running.lock().unwrap();
        let started = self.state.send_if_modified(|state| {
            let idle = state.step == JoinStep::JOIN_STEP_UNSPECIFIED;
            if idle {
                *state = JoinState {
                    step: JoinStep::JOIN_STEP_REQUESTING.into(),
                    address: address.trim().to_owned(),
                    known_hub_name: std::mem::take(&mut state.known_hub_name),
                    ..Default::default()
                };
            }
            idle
        });
        if started {
            let (codes, submitted) = mpsc::channel(1);
            let active = Arc::new(AtomicBool::new(true));
            let progress = Progress { state: self.state.clone(), active: active.clone() };
            let task = tokio::spawn(run(self.context.clone(), address.to_owned(), submitted, progress));
            *running = Some(Running { codes, active, _task: AbortOnDropHandle::new(task) });
        }
        started
    }

    /// 用户输入了验证码。现在不需要验证码时不做任何事，返回 false。
    pub fn submit_code(&self, code: PairingCode) -> bool {
        let running = self.running.lock().unwrap();
        let Some(running) = &*running else { return false };
        let expected = self.state.send_if_modified(|state| {
            let expected = state.step == JoinStep::JOIN_STEP_CODE;
            if expected {
                state.step = JoinStep::JOIN_STEP_CHECKING.into();
                state.error = JoinError::JOIN_ERROR_UNSPECIFIED.into();
                state.attempts_left = 0;
            }
            expected
        });
        // 每输入一次才回到要验证码的步骤，通道里不会有上一个。
        expected && running.codes.try_send(code).is_ok()
    }

    /// 放弃，回到输入地址。
    ///
    /// 正在核对验证码时不能放弃：Hub 可能已经登记了这台设备，半途停下会留下一台没有人用的。核对至多十秒就有结果。
    pub fn cancel(&self) {
        let mut running = self.running.lock().unwrap();
        self.state.send_if_modified(|state| {
            if state.step == JoinStep::JOIN_STEP_CHECKING {
                return false;
            }
            if let Some(running) = running.take() {
                running.active.store(false, Ordering::SeqCst);
            }
            *state = initial(&self.context.settings);
            true
        });
    }
}

fn initial(settings: &RemoteHubSettings) -> JoinState {
    let known = settings.known();
    let idle = if settings.in_use().is_none() { known.as_ref() } else { None };
    JoinState {
        address: known.as_ref().map(|hub| hub.address.address.short_text()).unwrap_or_default(),
        known_hub_name: idle.map(|hub| hub.name.clone()).unwrap_or_default(),
        ..Default::default()
    }
}

struct Progress {
    state: Arc<watch::Sender<JoinState>>,
    active: Arc<AtomicBool>,
}

impl Progress {
    fn update(&self, change: impl FnOnce(&mut JoinState)) {
        self.state.send_if_modified(|state| {
            let active = self.active.load(Ordering::SeqCst);
            if active {
                change(state);
            }
            active
        });
    }

    fn step(&self, step: JoinStep) {
        self.update(|state| state.step = step.into());
    }

    /// 回到输入验证码。
    fn code_again(&self, error: JoinError, attempts_left: u32) {
        self.update(|state| {
            state.step = JoinStep::JOIN_STEP_CODE.into();
            state.error = error.into();
            state.attempts_left = i32::try_from(attempts_left).unwrap_or(i32::MAX);
        });
    }

    /// 这一次作废，回到输入地址。
    fn restart(&self, error: JoinError) {
        tracing::info!(target: "hub.pairing", ?error, "joining the hub did not finish");
        self.update(|state| {
            state.step = JoinStep::JOIN_STEP_UNSPECIFIED.into();
            state.hub_name.clear();
            state.error = error.into();
            state.attempts_left = 0;
        });
    }
}

async fn run(context: Arc<JoinContext>, typed: String, mut codes: mpsc::Receiver<PairingCode>, progress: Progress) {
    if let Err(error) = join(&context, &typed, &mut codes, &progress).await {
        progress.restart(error);
    }
}

async fn join(
    context: &JoinContext,
    typed: &str,
    codes: &mut mpsc::Receiver<PairingCode>,
    progress: &Progress,
) -> Result<(), JoinError> {
    let address = HostPort::from_typed(typed).map_err(|_| JoinError::JOIN_ERROR_INVALID_ADDRESS)?;
    let seen = seen_address(address, TIMEOUT).await.map_err(|error| category(&HubError::from(error).into()))?;
    let attempt = PairingAttempt::request(seen, &context.device).await.map_err(|error| category(&error.into()))?;
    progress.update(|state| {
        state.step = JoinStep::JOIN_STEP_WAITING.into();
        state.hub_name = attempt.hub_name().to_owned();
    });
    loop {
        match next_state(&attempt).await {
            PairingState::PAIRING_STATE_APPROVED => break,
            state => check_open(state)?,
        }
    }
    progress.step(JoinStep::JOIN_STEP_CODE);
    loop {
        let code = tokio::select! {
            code = codes.recv() => code.ok_or(JoinError::JOIN_ERROR_FAILED)?,
            // 等用户输入时也看着：请求可能在这时过期。
            state = next_state(&attempt) => {
                check_open(state)?;
                continue;
            }
        };
        match attempt.complete(code).await {
            Ok(identity) => {
                let name = attempt.hub_name().to_owned();
                let hub = RemoteHub { address: attempt.address().clone(), device_id: identity.device_id.clone(), name };
                let account = hub.address.fingerprint.to_string();
                let keys = DeviceKeyStore::new(context.secrets.clone(), &context.key_service, account);
                keys.save(&identity).await.map_err(|error| category(&HubError::from(error).into()))?;
                let saved = context.settings.save(&hub).and_then(|()| context.settings.set_in_use(true));
                saved.map_err(|error| {
                    tracing::error!(target: "hub.pairing", %error, "the paired hub could not be remembered");
                    JoinError::JOIN_ERROR_FAILED
                })?;
                tracing::info!(target: "hub.pairing", "joined a remote hub");
                progress.step(JoinStep::JOIN_STEP_DONE);
                return Ok(());
            }
            Err(PairingError::WrongCode { attempts_left: 0 }) => {
                return Err(JoinError::JOIN_ERROR_TOO_MANY_WRONG_CODES);
            }
            Err(PairingError::WrongCode { attempts_left }) => {
                progress.code_again(JoinError::JOIN_ERROR_WRONG_CODE, attempts_left);
            }
            // 网络断了一下：验证码还有效，可以再试。
            Err(error) if category(&error) == JoinError::JOIN_ERROR_UNREACHABLE => {
                progress.code_again(JoinError::JOIN_ERROR_UNREACHABLE, 0);
            }
            Err(error) => return Err(category(&error)),
        }
    }
}

/// 隔一会儿问一次请求的状态，问到为止。暂时连不上不算失败。
async fn next_state(attempt: &PairingAttempt) -> PairingState {
    loop {
        tokio::time::sleep(POLL_INTERVAL).await;
        if let Ok(state) = attempt.state().await {
            return state;
        }
    }
}

/// 请求已经结束时是哪种错误。
fn check_open(state: PairingState) -> Result<(), JoinError> {
    match state {
        PairingState::PAIRING_STATE_PENDING | PairingState::PAIRING_STATE_APPROVED => Ok(()),
        PairingState::PAIRING_STATE_DENIED => Err(JoinError::JOIN_ERROR_DENIED),
        PairingState::PAIRING_STATE_FAILED => Err(JoinError::JOIN_ERROR_TOO_MANY_WRONG_CODES),
        // 验证码核对过了，而这里没有收到结果（网络正好断了）：Hub 给的标识丢了，只能重新开始。
        PairingState::PAIRING_STATE_COMPLETED => Err(JoinError::JOIN_ERROR_FAILED),
        PairingState::PAIRING_STATE_EXPIRED | PairingState::PAIRING_STATE_UNSPECIFIED => {
            Err(JoinError::JOIN_ERROR_EXPIRED)
        }
    }
}

fn category(error: &PairingError) -> JoinError {
    match error {
        PairingError::HubNotVerified | PairingError::Hub(HubError::Transport(HubTransportError::IdentityMismatch)) => {
            JoinError::JOIN_ERROR_NOT_VERIFIED
        }
        PairingError::Hub(HubError::Transport(_)) => JoinError::JOIN_ERROR_UNREACHABLE,
        PairingError::Hub(HubError::Auth(HubAuthError::KeyStore(_))) => JoinError::JOIN_ERROR_SECRET_STORE,
        PairingError::Hub(HubError::Call(error)) => match error.code {
            ErrorCode::ResourceExhausted => JoinError::JOIN_ERROR_TOO_MANY_REQUESTS,
            // 没有这个方法：还不支持从新设备发起配对的版本。
            ErrorCode::Unimplemented => JoinError::JOIN_ERROR_HUB_TOO_OLD,
            _ => JoinError::JOIN_ERROR_FAILED,
        },
        PairingError::WrongCode { .. } | PairingError::Hub(HubError::Auth(_)) => JoinError::JOIN_ERROR_FAILED,
    }
}
