//! 发现有新设备在请求配对，好让外壳弹出确认的窗口。
//!
//! 只负责"现在该问哪一个"：确认、拒绝、显示验证码与结果由窗口里的页面直接调用 `amai.v1.PairingService`。

use std::collections::HashSet;
use std::time::Duration;

use amai_contract::hub::{ListPairingRequestsRequest, PairingRequest, PairingServiceClient, PairingState};
use tokio::sync::{mpsc, watch};
use tokio_util::task::AbortOnDropHandle;

use super::{TIMEOUT, known};
use crate::hub::client::HubClient;

/// 正在问用户、或在等新设备输入验证码。
const OPEN_INTERVAL: Duration = Duration::from_millis(1500);
/// Hub 就在这台设备上。
const LOCAL_INTERVAL: Duration = Duration::from_secs(2);
/// 经网络。
const REMOTE_INTERVAL: Duration = Duration::from_secs(8);

/// 该问用户的配对请求。名称与平台是对方自报的，不可信，只用来显示。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PairingPrompt {
    pub request_id: String,
    pub device_name: String,
    pub platform: String,
}

/// 在后台看着配对请求，释放即停止。一次只问一个。
pub struct PairingRequestWatcher {
    prompt: watch::Receiver<Option<PairingPrompt>>,
    dismissed: mpsc::Sender<String>,
    _task: AbortOnDropHandle<()>,
}

impl PairingRequestWatcher {
    /// - `local`：Hub 在这台设备上，问得勤一些。
    /// - `may_receive`：现在有没有可能出现请求（Hub 在这台设备上时是它在监听网络，否则是连接正常）。为 false 时不去问。
    pub fn start(hub: &HubClient, local: bool, may_receive: watch::Receiver<bool>) -> Self {
        let (publish, prompt) = watch::channel(None);
        let (dismissed, dismissals) = mpsc::channel(16);
        let hub = hub.with_timeout(TIMEOUT);
        let interval = if local { LOCAL_INTERVAL } else { REMOTE_INTERVAL };
        let task = tokio::spawn(watch_requests(hub, interval, may_receive, dismissals, publish));
        Self { prompt, dismissed, _task: AbortOnDropHandle::new(task) }
    }

    /// 该问的请求。变成 `None` 或另一个时，之前的已经不用再问。
    pub fn subscribe(&self) -> watch::Receiver<Option<PairingPrompt>> {
        self.prompt.clone()
    }

    /// 窗口关掉了：不再为这个请求弹出。还没有回答的不当作拒绝，让它自己过期。
    pub fn dismiss(&self, request_id: &str) {
        if self.dismissed.try_send(request_id.to_owned()).is_err() {
            tracing::warn!(target: "hub.pairing", "a dismissed pairing request was not recorded");
        }
    }
}

async fn watch_requests(
    hub: HubClient,
    interval: Duration,
    mut may_receive: watch::Receiver<bool>,
    mut dismissals: mpsc::Receiver<String>,
    publish: watch::Sender<Option<PairingPrompt>>,
) {
    let service = hub.service(PairingServiceClient::new);
    let mut prompts = Prompts::default();
    loop {
        let waiting = prompts.is_waiting();
        if waiting || *may_receive.borrow_and_update() {
            // 暂时问不到时保持原样，下一次再问。
            if let Ok(reply) = service.list_pairing_requests(ListPairingRequestsRequest::default()).await {
                prompts.update(&reply.into_owned().requests);
            }
        }
        let delay = if prompts.is_waiting() { OPEN_INTERVAL } else { interval };
        let idle = !prompts.is_waiting() && !*may_receive.borrow_and_update();
        prompts.publish(&publish);
        tokio::select! {
            () = tokio::time::sleep(delay), if !idle => {}
            changed = may_receive.changed() => if changed.is_err() { return },
            Some(id) = dismissals.recv() => {
                prompts.dismiss(id);
                prompts.publish(&publish);
            }
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Stage {
    Asking,
    /// 有人确认了，在等新设备输入验证码。
    Approved,
    /// 确认之后结束了。窗口可能还在显示结果，由它自己关闭；有新的请求时让位。
    Ended,
}

#[derive(Default)]
struct Prompts {
    open: Option<(PairingPrompt, Stage)>,
    dismissed: HashSet<String>,
}

impl Prompts {
    fn is_waiting(&self) -> bool {
        matches!(self.open, Some((_, Stage::Asking | Stage::Approved)))
    }

    fn update(&mut self, requests: &[PairingRequest]) {
        let state = |id: &str| requests.iter().find(|request| request.request_id == id).map(|request| request.state);
        // Hub 已经忘掉的请求不会再出现，不用一直记着。
        self.dismissed.retain(|id| state(id).is_some());
        if let Some((prompt, stage)) = &mut self.open {
            let state = known(state(&prompt.request_id).and_then(|state| state.as_known()));
            match (*stage, state) {
                (_, PairingState::PAIRING_STATE_PENDING) | (Stage::Ended, _) => {}
                (_, PairingState::PAIRING_STATE_APPROVED) => *stage = Stage::Approved,
                // 没有人确认就结束了：对方取消重来、过期，或在另一台设备上拒绝了。
                (Stage::Asking, _) => self.open = None,
                (Stage::Approved, _) => *stage = Stage::Ended,
            }
        }
        if !self.is_waiting() {
            let next = requests.iter().find(|request| {
                request.state == PairingState::PAIRING_STATE_PENDING && !self.dismissed.contains(&request.request_id)
            });
            if let Some(next) = next {
                let prompt = PairingPrompt {
                    request_id: next.request_id.clone(),
                    device_name: next.device_name.clone(),
                    platform: next.platform.clone(),
                };
                self.open = Some((prompt, Stage::Asking));
            }
        }
    }

    fn dismiss(&mut self, id: String) {
        if self.open.as_ref().is_some_and(|(prompt, _)| prompt.request_id == id) {
            self.open = None;
        }
        self.dismissed.insert(id);
    }

    fn publish(&self, publish: &watch::Sender<Option<PairingPrompt>>) {
        let prompt = self.open.as_ref().map(|(prompt, _)| prompt);
        publish.send_if_modified(|published| {
            let changed = published.as_ref() != prompt;
            if changed {
                *published = prompt.cloned();
            }
            changed
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn request(id: &str, state: PairingState) -> PairingRequest {
        PairingRequest {
            request_id: id.into(),
            device_name: format!("device {id}"),
            platform: "macos".into(),
            state: state.into(),
            ..Default::default()
        }
    }

    fn asking(prompts: &Prompts) -> Option<&str> {
        prompts.open.as_ref().map(|(prompt, _)| prompt.request_id.as_str())
    }

    const PENDING: PairingState = PairingState::PAIRING_STATE_PENDING;
    const APPROVED: PairingState = PairingState::PAIRING_STATE_APPROVED;

    #[test]
    fn asks_about_one_request_at_a_time_and_stops_when_it_ends_unanswered() {
        let mut prompts = Prompts::default();
        prompts.update(&[]);
        assert_eq!(asking(&prompts), None);
        prompts.update(&[request("a", PENDING), request("b", PENDING)]);
        assert_eq!(asking(&prompts), Some("a"));
        prompts.update(&[request("a", PENDING), request("b", PENDING)]);
        assert_eq!(asking(&prompts), Some("a"));
        // 在另一台设备上拒绝了：换到下一个。
        prompts.update(&[request("a", PairingState::PAIRING_STATE_DENIED), request("b", PENDING)]);
        assert_eq!(asking(&prompts), Some("b"));
        // 从列表里消失等于过期。
        prompts.update(&[]);
        assert_eq!(asking(&prompts), None);
    }

    #[test]
    fn an_approved_request_keeps_the_window_until_it_is_closed() {
        let mut prompts = Prompts::default();
        prompts.update(&[request("a", PENDING)]);
        prompts.update(&[request("a", APPROVED), request("b", PENDING)]);
        assert_eq!(asking(&prompts), Some("a"));
        assert!(prompts.is_waiting());
        prompts.update(&[request("a", PairingState::PAIRING_STATE_COMPLETED)]);
        // 窗口还在显示"已连接"，但不用再盯着它。
        assert_eq!(asking(&prompts), Some("a"));
        assert!(!prompts.is_waiting());
        prompts.update(&[request("a", PairingState::PAIRING_STATE_COMPLETED), request("b", PENDING)]);
        assert_eq!(asking(&prompts), Some("b"));
        prompts.dismiss("b".into());
        assert_eq!(asking(&prompts), None);
    }

    #[test]
    fn a_dismissed_request_is_not_asked_again() {
        let mut prompts = Prompts::default();
        prompts.update(&[request("a", PENDING)]);
        prompts.dismiss("a".into());
        prompts.update(&[request("a", PENDING)]);
        assert_eq!(asking(&prompts), None);
        prompts.update(&[request("a", PENDING), request("b", PENDING)]);
        assert_eq!(asking(&prompts), Some("b"));
        prompts.update(&[]);
        assert!(prompts.dismissed.is_empty());
    }
}
