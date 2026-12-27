//! 与另一台机器上的 Agent 配对的几步。状态在 [`AgentState.pairing`](amai_contract::node::AgentPairing)。

use std::sync::Arc;

use amai_contract::node as pb;
use pb::AgentPairingStep as Step;
use tokio::sync::mpsc;
use tokio::time::sleep_until;
use tokio_util::task::AbortOnDropHandle;

use super::ChosenAgent;
use super::connection::{Connection, Remote};
use super::problem::Failure;
use crate::agent::{AgentClient, AgentEndpoint, AgentError, Paired, Pairing as Offer};
use crate::hub::auth::PairingCode;

/// 用户打开了配对，直到完成或放弃。
#[derive(Default)]
pub(super) struct Pairing {
    step: Step,
    /// 输入框的初始值；请求之后是用户输入的。
    address: String,
    problem: Option<pb::AgentProblem>,
    running: Option<Running>,
}

struct Running {
    codes: mpsc::Sender<PairingCode>,
    /// 释放即放弃。
    _task: AbortOnDropHandle<()>,
}

impl Pairing {
    pub(super) fn message(&self) -> pb::AgentPairing {
        pb::AgentPairing {
            step: self.step.into(),
            address: self.address.clone(),
            problem: self.problem.clone().into(),
            ..Default::default()
        }
    }
}

impl ChosenAgent {
    /// 从输入地址开始。已经在进行时不重新开始。
    pub fn begin_pairing(&self) {
        self.update(|state| {
            let address = state.connection.as_ref().and_then(|connection| connection.remote.as_ref());
            let address = address.map(|remote| remote.address.clone()).unwrap_or_default();
            if state.pairing.as_ref().is_none_or(|pairing| pairing.step == Step::Address) {
                state.pairing = Some(Pairing { step: Step::Address, address, ..Pairing::default() });
            }
        });
    }

    /// 放弃。正在核对验证码时不能：Agent 可能已经登记了这台设备，半途停下会留下一个没有人用的。核对很快就有结果。
    pub fn cancel_pairing(&self) {
        self.update(|state| {
            if state.pairing.as_ref().is_some_and(|pairing| pairing.step != Step::Checking) {
                state.pairing = None;
            }
        });
    }

    /// 向用户输入的地址请求配对，等到对方显示了验证码，或者没有成功。
    pub async fn request_pairing(self: &Arc<Self>, address: &str) {
        self.update(|state| {
            let Some(pairing) = state.pairing.as_mut().filter(|pairing| pairing.step == Step::Address) else { return };
            let (codes, typed) = mpsc::channel(1);
            let task = tokio::spawn(run(self.clone(), address.to_owned(), typed));
            *pairing = Pairing {
                step: Step::Requesting,
                address: address.trim().to_owned(),
                problem: None,
                running: Some(Running { codes, _task: AbortOnDropHandle::new(task) }),
            };
        });
        self.pairing_settled().await;
    }

    /// 用户输入了验证码。等到核对有了结果。
    pub async fn submit_pairing_code(&self, code: PairingCode) {
        self.update(|state| {
            let Some(pairing) = state.pairing.as_mut().filter(|pairing| pairing.step == Step::Code) else { return };
            // 每输入一次才回到要验证码的一步，通道里不会有上一个。
            if pairing.running.as_ref().is_some_and(|running| running.codes.try_send(code).is_ok()) {
                (pairing.step, pairing.problem) = (Step::Checking, None);
            }
        });
        self.pairing_settled().await;
    }

    /// 等到轮到用户，或者结束了。
    async fn pairing_settled(&self) {
        let is_waiting = || {
            let state = self.state.lock().unwrap();
            state.pairing.as_ref().is_some_and(|pairing| matches!(pairing.step, Step::Requesting | Step::Checking))
        };
        let mut versions = self.subscribe();
        while is_waiting() && versions.changed().await.is_ok() {}
    }

    /// 只由正在进行的那一次调用：放弃之后它已经停下，不会改到下一次的。
    fn pairing_step(&self, step: Step, problem: Option<pb::AgentProblem>) {
        self.update(|state| {
            if let Some(pairing) = &mut state.pairing {
                (pairing.step, pairing.problem) = (step, problem);
            }
        });
    }
}

async fn run(chosen: Arc<ChosenAgent>, address: String, codes: mpsc::Receiver<PairingCode>) {
    match pair(&chosen, &address, codes).await {
        Ok(()) => chosen.update(|state| state.pairing = None),
        Err(error) => {
            tracing::info!(target: "agent", %error, "pairing with the agent did not finish");
            // 作废了，回到输入地址。
            chosen.pairing_step(Step::Address, Some(error.message()));
        }
    }
}

async fn pair(
    chosen: &Arc<ChosenAgent>,
    address: &str,
    mut codes: mpsc::Receiver<PairingCode>,
) -> Result<(), Failure> {
    let offer = Offer::request(address, &chosen.options.device_name).await?;
    chosen.pairing_step(Step::Code, None);
    let paired = loop {
        let code = tokio::select! {
            code = codes.recv() => code.ok_or(Failure::Expired)?,
            () = sleep_until(offer.expires_at().into()) => return Err(Failure::Expired),
        };
        match offer.complete(code).await {
            Ok(paired) => break paired,
            // 验证码还有效，可以再试：输错了，或网络断了一下。
            Err(error @ (AgentError::WrongCode { attempts_left: 1.. } | AgentError::Unreachable(_))) => {
                chosen.pairing_step(Step::Code, Some(Failure::from(error).message()));
            }
            Err(AgentError::Refused(problem)) if is_over(&problem.code) => return Err(Failure::Expired),
            Err(error) => return Err(error.into()),
        }
    };
    chosen.use_paired(paired).await
}

/// 请求在那台机器上已经不在了。
fn is_over(code: &str) -> bool {
    matches!(code, "not_found" | "timeout" | "closed")
}

impl ChosenAgent {
    async fn use_paired(&self, paired: Paired) -> Result<(), Failure> {
        let Paired { address, token, client } = paired;
        let endpoint = AgentEndpoint::Remote { address: address.clone(), token: token.clone() };
        // 那台机器的名称。这时读不到也不耽误：令牌已经登记好了，连上之后就知道。
        let api = AgentClient::new(endpoint.clone());
        let machine = api.settings().await.map(|settings| settings.machine).unwrap_or_default();
        let fingerprint = address.fingerprint.to_string();
        let account = fingerprint.clone();
        let saved = self.secret(move |secrets, service| secrets.set(service, &account, token.as_str().as_bytes())).await;
        // 重新配对的是同一个 Agent：它连着的 Amai 不变。
        let old = self.connection().filter(|old| old.remote.as_ref().is_some_and(|old| old.fingerprint == fingerprint));
        let remote = Remote { address: address.address.to_string(), fingerprint, client };
        let connection = Connection {
            machine,
            is_enabled: true,
            hub: old.and_then(|old| old.hub),
            remote: Some(remote.clone()),
        };
        if let Err(error) = saved.and_then(|()| self.set_connection(Some(connection))) {
            // 用不上的登记不留在那台机器上。
            let _ = api.remove_client(&remote.client).await;
            return Err(error);
        }
        self.agent.use_endpoint(Some(endpoint));
        Ok(())
    }
}
