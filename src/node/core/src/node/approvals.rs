//! 等用户批准的操作：Amai Agent 在它那台机器上要做的（工具审批），与经 Hub 对某台设备的（设备操控，ADR-0031）。
//!
//! 每一项都要如实显示它的全部内容，用户照着它决定；没有回答一律按拒绝处理。

use std::collections::BTreeSet;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_contract::hub;
use amai_contract::node as pb;
use connectrpc::client::CallOptions;
use connectrpc::{ConnectError, ErrorCode};
use tokio::sync::{Notify, watch};
use tokio::time::timeout;

use super::agent::ChosenAgent;
use super::assistant::Assistant;
use super::shell::Shell;
use super::updates::changed;
use crate::agent::types::Answer;
use crate::agent::{AgentStatus, Question};
use crate::hub::{HubClient, Priority};
use crate::service::interface_error;
use crate::wire::timestamp;

/// Hub 至少每 20 秒说一次；这么久没有消息，连接已经不在了。
const SILENCE: Duration = Duration::from_secs(60);
const BACKOFF: [u64; 5] = [1, 2, 5, 10, 30];
/// Hub 的版本还没有设备操控：它升级时会重新就绪，这里只是以防万一。
const UNSUPPORTED_RETRY: Duration = Duration::from_secs(600);
/// 决定要在操作到期之前送到。
const DECISION_LIMIT: Duration = Duration::from_secs(10);

pub struct Approvals {
    chosen: Arc<ChosenAgent>,
    assistant: Arc<Assistant>,
    hub: HubClient,
    shell: Arc<dyn Shell>,
    devices: Mutex<hub::WatchApprovalsResponse>,
    /// 到 Hub 的流连着，`devices` 就是它那里的全部。
    is_hub_watched: AtomicBool,
    version: watch::Sender<u64>,
    hurry: Notify,
}

/// 决定没有送到，或不能这样决定。
fn undelivered(error: impl std::error::Error + Send + Sync + 'static) -> ConnectError {
    ConnectError::unavailable("the decision was not delivered").with_source(error)
}

impl Approvals {
    pub fn new(
        chosen: Arc<ChosenAgent>,
        assistant: Arc<Assistant>,
        hub: HubClient,
        shell: Arc<dyn Shell>,
    ) -> Arc<Self> {
        Arc::new(Self {
            chosen,
            assistant,
            hub,
            shell,
            devices: Mutex::default(),
            is_hub_watched: AtomicBool::new(false),
            version: watch::Sender::new(0),
            hurry: Notify::new(),
        })
    }

    /// [`current`](Self::current) 可能变了。
    pub fn versions(&self) -> [watch::Receiver<u64>; 3] {
        [self.chosen.agent().subscribe(), self.assistant.subscribe(), self.version.subscribe()]
    }

    /// 不等下一次退避。
    pub fn retry_now(&self) {
        self.hurry.notify_one();
    }

    // MARK: 等着决定的

    pub fn current(&self) -> pb::WatchApprovalsResponse {
        let shown = self.assistant.shown_session();
        let machine = self.chosen.machine();
        let questions = self.chosen.agent().questions();
        let questions = questions.into_iter().map(|question| agent_approval(question, &machine, shown.as_deref()));
        let devices = self.devices.lock().unwrap();
        pb::WatchApprovalsResponse {
            approvals: questions.chain(devices.approvals.iter().map(device_approval)).collect(),
            // 不认识的能力没法说明它是什么。
            leases: devices.leases.iter().filter(|lease| is_known(lease.capability)).cloned().collect(),
            ..Default::default()
        }
    }

    fn ids(&self) -> BTreeSet<String> {
        let questions = self.chosen.agent().questions().into_iter().map(|question| question.approval.id);
        let devices = self.devices.lock().unwrap();
        questions.chain(devices.approvals.iter().map(|approval| approval.id.clone())).collect()
    }

    /// 出现新的一项时请外壳把面板显示出来，全部有了结果时收起。同一项只请一次：用户自己关掉之后不再弹出来。
    pub async fn show_panel(self: Arc<Self>) {
        let mut versions = self.versions();
        let mut asked = BTreeSet::new();
        loop {
            versions.iter_mut().for_each(|version| _ = version.borrow_and_update());
            let ids = self.ids();
            if !ids.is_subset(&asked) {
                self.shell.show_panel_for_approvals();
            }
            if ids.is_empty() && !asked.is_empty() {
                self.shell.approvals_settled();
            }
            asked = ids;
            if changed(&mut versions).await.is_err() {
                return;
            }
        }
    }

    // MARK: 决定

    /// 没有送到时是 `unavailable`：等不到决定的操作不会执行。
    pub async fn decide(&self, id: &str, choice: pb::ApprovalChoice) -> Result<(), ConnectError> {
        let current = self.current().approvals;
        let approval = current.iter().find(|approval| approval.id == id);
        let is_allowed = matches!(choice, pb::ApprovalChoice::Once | pb::ApprovalChoice::Longer);
        if is_allowed && approval.is_some_and(|approval| approval.unknown_content) {
            return Err(ConnectError::failed_precondition("this version cannot show all of it"));
        }
        match approval.and_then(|approval| approval.source.as_ref()) {
            Some(pb::pending_approval::Source::Agent(agent)) => {
                let answer = match choice {
                    pb::ApprovalChoice::Once => Answer::Once,
                    pb::ApprovalChoice::Longer if agent.grant.is_empty() => {
                        return Err(ConnectError::invalid_argument("this can only be allowed once"));
                    }
                    pb::ApprovalChoice::Longer => Answer::Session,
                    _ => Answer::Deny,
                };
                self.chosen.agent().answer(id, answer).await.map_err(undelivered)
            }
            Some(_) => self.decide_on_hub(id, choice).await,
            // 刚刚有了结果，或者连接刚断开、这里都清空了：后一种情况下决定没有送到。
            None if self.is_watching() => Ok(()),
            None => Err(ConnectError::unavailable("the decision was not delivered")),
        }
    }

    async fn decide_on_hub(&self, id: &str, choice: pb::ApprovalChoice) -> Result<(), ConnectError> {
        let decision = match choice {
            pb::ApprovalChoice::Once => hub::ApprovalDecision::AllowOnce,
            pb::ApprovalChoice::Longer => hub::ApprovalDecision::AllowForAWhile,
            _ => hub::ApprovalDecision::Deny,
        };
        let request =
            hub::DecideApprovalRequest { approval_id: id.to_owned(), decision: decision.into(), ..Default::default() };
        let options = CallOptions::default().with_timeout(DECISION_LIMIT);
        match self.control().decide_approval_with_options(request, options).await {
            // 已经有了结果（别的设备先答了、超时、Agent 不再等）也算办完。
            Err(error) if error.code != ErrorCode::NotFound => Err(undelivered(error)),
            _ => {
                self.update(|devices| devices.approvals.retain(|approval| approval.id != id));
                Ok(())
            }
        }
    }

    /// 两边都连着：没有列出的一项就是已经有了结果。
    fn is_watching(&self) -> bool {
        let is_agent_lost = matches!(self.chosen.agent().status(), AgentStatus::Connecting { failure: Some(_) });
        !is_agent_lost && self.is_hub_watched.load(Ordering::Relaxed)
    }

    /// 收回"一段时间内允许"：之后又要逐次批准，正在执行的一并中止。
    pub async fn stop_lease(
        &self,
        principal: &str,
        device_id: &str,
        capability: hub::DeviceCapability,
    ) -> Result<(), ConnectError> {
        let grant = hub::DeviceGrant {
            principal: principal.to_owned(),
            device_id: device_id.to_owned(),
            capability: capability.into(),
            mode: hub::DeviceGrantMode::Ask.into(),
            ..Default::default()
        };
        let request = hub::SetDeviceGrantRequest { grant: Some(grant).into(), ..Default::default() };
        self.control().set_device_grant(request).await.map(drop).map_err(|error| interface_error(error.into()))
    }

    fn control(&self) -> hub::DeviceControlServiceClient<HubClient> {
        self.hub.with_priority(Priority::Interactive).service(hub::DeviceControlServiceClient::new)
    }

    // MARK: 经 Hub 的

    /// 一直看着等待批准的操作，直到取消：看着的时候 Hub 才会来问，断开了它按拒绝处理。
    pub async fn watch_hub(self: Arc<Self>, mut connected: watch::Receiver<bool>) {
        let mut failures = 0;
        while connected.wait_for(|connected| *connected).await.is_ok() {
            let error = self.follow(&mut failures).await;
            tracing::info!(target: "device-control", code = ?error.code, "watching approvals ended");
            let pause = match error.code {
                ErrorCode::Unimplemented => UNSUPPORTED_RETRY,
                _ => Duration::from_secs(BACKOFF[failures.min(BACKOFF.len() - 1)]),
            };
            failures += 1;
            tokio::select! {
                () = tokio::time::sleep(pause) => {}
                () = self.hurry.notified() => {}
                // Hub 不可用了：等它恢复，恢复之后不再等退避。
                _ = connected.wait_for(|connected| !*connected) => {}
            }
        }
    }

    /// 跟着一条流读到它结束，返回结束的原因。
    async fn follow(&self, failures: &mut usize) -> ConnectError {
        let silent = |_| ConnectError::deadline_exceeded("no message from the hub");
        let read = async {
            let control = self.hub.service(hub::DeviceControlServiceClient::new);
            let opening = control.watch_approvals(hub::WatchApprovalsRequest::default());
            let mut stream = timeout(SILENCE, opening).await.map_err(silent)??;
            while let Some(update) = timeout(SILENCE, stream.message()).await.map_err(silent)?? {
                *failures = 0;
                let update = update.to_owned_message();
                self.is_hub_watched.store(true, Ordering::Relaxed);
                self.update(|devices| *devices = update);
            }
            Err(ConnectError::unavailable("the stream ended"))
        };
        let result: Result<std::convert::Infallible, ConnectError> = read.await;
        self.is_hub_watched.store(false, Ordering::Relaxed);
        self.update(|devices| *devices = hub::WatchApprovalsResponse::default());
        match result {
            Ok(never) => match never {},
            Err(error) => error,
        }
    }

    fn update(&self, change: impl FnOnce(&mut hub::WatchApprovalsResponse)) {
        change(&mut self.devices.lock().unwrap());
        self.version.send_modify(|version| *version += 1);
    }
}

fn agent_approval(question: Question, machine: &str, shown: Option<&str>) -> pb::PendingApproval {
    let Question { session, prompt, approval } = question;
    let agent = pb::AgentApproval {
        kind: approval.kind,
        title: approval.title,
        detail: approval.detail,
        grant: approval.grant,
        machine: if approval.machine.is_empty() { machine.to_owned() } else { approval.machine },
        other_question: if shown == Some(&session) { String::new() } else { prompt },
        ..Default::default()
    };
    pb::PendingApproval {
        id: approval.id,
        expire_time: Some(timestamp(approval.expires)).into(),
        source: Some(agent.into()),
        ..Default::default()
    }
}

fn device_approval(approval: &hub::DeviceApproval) -> pb::PendingApproval {
    pb::PendingApproval {
        id: approval.id.clone(),
        expire_time: approval.expire_time.clone(),
        unknown_content: !is_fully_known(approval),
        source: Some(approval.clone().into()),
        ..Default::default()
    }
}

// MARK: 能不能如实显示

fn is_known(capability: buffa::EnumValue<hub::DeviceCapability>) -> bool {
    capability.as_known().is_some_and(|capability| capability != hub::DeviceCapability::default())
}

/// 这一版本认识它的每一部分。
///
/// 契约以后加的字段会留在各层消息的未知字段里：有它们就说明显示不全，不能让用户批准看不到的内容。
fn is_fully_known(approval: &hub::DeviceApproval) -> bool {
    use hub::device_operation::Action;
    use hub::input_action::Input;

    /// 每一层消息都没有不认识的字段。
    macro_rules! known {
        ($($message:expr),+) => { $($message.__buffa_unknown_fields.is_empty())&&+ };
    }
    let Some(operation) = approval.operation.as_option() else { return false };
    known!(approval, operation)
        && match &operation.action {
            Some(Action::ReadContext(action)) => known!(action),
            Some(Action::ReadScreen(action)) => known!(action),
            Some(Action::Open(action)) => known!(action),
            Some(Action::Run(action)) => known!(action),
            Some(Action::Input(action)) => {
                known!(action)
                    && match &action.input {
                        Some(Input::Click(click)) => known!(click) && click.button.as_known().is_some(),
                        Some(Input::Type(text)) => known!(text),
                        Some(Input::Key(key)) => known!(key),
                        Some(Input::Scroll(scroll)) => known!(scroll),
                        None => false,
                    }
            }
            None => false,
        }
}

#[cfg(test)]
mod tests;
