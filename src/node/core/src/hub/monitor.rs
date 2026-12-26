//! 监视到远程 Hub 的连接：握手（版本是否兼容）加一次需要令牌的调用（这台设备是否还被接受）。

use std::sync::Arc;
use std::time::Duration;

use amai_contract::node::HubPhase;
use bytes::Bytes;
use http::{HeaderMap, Method, StatusCode};
use tokio::sync::{Notify, watch};
use tokio_util::task::AbortOnDropHandle;

use super::client::{ClientInfo, HubClient, HubHandshake};
use super::errors::{HubError, HubTransportError};
use crate::platform::{Subscription, SystemEvent, SystemEventSource};

/// 连不上时隔多久再试，从第一次失败开始。
const RETRY_DELAYS: [Duration; 6] = [
    Duration::from_secs(1),
    Duration::from_secs(2),
    Duration::from_secs(5),
    Duration::from_secs(10),
    Duration::from_secs(30),
    Duration::from_secs(60),
];

/// 连着的时候隔多久确认一次。
const CONNECTED_INTERVAL: Duration = Duration::from_secs(30);

/// 要用户处理的状态，重试多半没有意义。仍然偶尔看一次：地址可能只是换了网络之后暂时指向别的设备。
const BLOCKED_INTERVAL: Duration = Duration::from_secs(300);

const PROBE_TIMEOUT: Duration = Duration::from_secs(10);

/// 到远程 Hub 的连接现在怎么样。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum HubConnectionPhase {
    Connecting,
    Connected(HubHandshake),
    /// 暂时连不上（不在同一个网络、那台设备睡着了或 Amai 没有运行）：照常采集，自动重试。
    Unreachable,
    /// Hub 不再接受这台设备（被吊销，或 Hub 的数据换过）：要重新配对。
    NeedsPairing,
    /// 这个地址上的不是配对时的 Hub。
    IdentityChanged,
    /// 双方的版本互不兼容，要升级其中一边。
    Incompatible(HubHandshake),
}

impl HubConnectionPhase {
    /// 给界面的状态。
    pub fn contract(&self) -> HubPhase {
        match self {
            Self::Connecting => HubPhase::HUB_PHASE_CONNECTING,
            Self::Connected(_) => HubPhase::HUB_PHASE_CONNECTED,
            Self::Unreachable => HubPhase::HUB_PHASE_UNREACHABLE,
            Self::NeedsPairing => HubPhase::HUB_PHASE_NEEDS_PAIRING,
            Self::IdentityChanged => HubPhase::HUB_PHASE_IDENTITY_CHANGED,
            Self::Incompatible(_) => HubPhase::HUB_PHASE_INCOMPATIBLE,
        }
    }

    pub fn handshake(&self) -> Option<&HubHandshake> {
        match self {
            Self::Connected(handshake) | Self::Incompatible(handshake) => Some(handshake),
            _ => None,
        }
    }
}

/// 在后台看着连接，释放即停止。
///
/// 连不上时按 1、2、5、10、30、60 秒重试；唤醒、网络变化与 [`check_now`](Self::check_now) 时马上重看。
/// 连着的时候，这个客户端的任何一次调用没有得到结论、或不再被接受，也马上重看：上传先发现断了，界面不必等到下一次确认。
pub struct ConnectionMonitor {
    phase: watch::Receiver<HubConnectionPhase>,
    check: Arc<Notify>,
    _task: AbortOnDropHandle<()>,
    _system: Subscription,
}

impl ConnectionMonitor {
    pub fn start(hub: HubClient, info: ClientInfo, system: &dyn SystemEventSource) -> Self {
        let check = Arc::new(Notify::new());
        let subscription = system.subscribe({
            let (hub, check) = (hub.clone(), check.clone());
            Arc::new(move |event| {
                if matches!(event, SystemEvent::DidWake | SystemEvent::NetworkChanged) {
                    // 空闲的连接多半已经不通了，不留给下一个请求去撞。
                    hub.close_idle();
                    check.notify_one();
                }
            })
        });
        let (publish, phase) = watch::channel(HubConnectionPhase::Connecting);
        let hub = hub.with_timeout(PROBE_TIMEOUT);
        let trouble = hub.trouble();
        let look = move || probe(hub.clone(), info.clone());
        let task = tokio::spawn(watch_phase(look, publish, check.clone(), trouble));
        Self { phase, check, _task: AbortOnDropHandle::new(task), _system: subscription }
    }

    pub fn subscribe(&self) -> watch::Receiver<HubConnectionPhase> {
        self.phase.clone()
    }

    /// 不等下一次重试，马上再看一次。
    pub fn check_now(&self) {
        self.check.notify_one();
    }
}

async fn watch_phase<F: Future<Output = HubConnectionPhase>>(
    probe: impl Fn() -> F,
    publish: watch::Sender<HubConnectionPhase>,
    check: Arc<Notify>,
    trouble: Arc<Notify>,
) {
    let mut failures = 0;
    loop {
        let found = probe().await;
        let is_connected = matches!(found, HubConnectionPhase::Connected(_));
        let wait = match &found {
            HubConnectionPhase::Connected(_) => {
                failures = 0;
                CONNECTED_INTERVAL
            }
            HubConnectionPhase::Connecting | HubConnectionPhase::Unreachable => {
                failures += 1;
                RETRY_DELAYS[failures.min(RETRY_DELAYS.len()) - 1]
            }
            HubConnectionPhase::NeedsPairing
            | HubConnectionPhase::IdentityChanged
            | HubConnectionPhase::Incompatible(_) => BLOCKED_INTERVAL,
        };
        publish.send_if_modified(|phase| {
            let changed = *phase != found;
            if changed {
                tracing::info!(target: "hub.monitor", phase = ?found.contract(), "the remote hub connection changed");
                *phase = found;
            }
            changed
        });
        // 看的时候又要求再看一次的，`Notify` 记着，这里立即返回。
        tokio::select! {
            () = tokio::time::sleep(wait) => {}
            () = check.notified() => failures = 0,
            // 不记着：自己看的那一次失败时还没有等到这里，不会引出下一次。没连着时按上面的间隔来。
            () = trouble.notified(), if is_connected => {}
        }
    }
}

async fn probe(hub: HubClient, info: ClientInfo) -> HubConnectionPhase {
    let checked = async {
        let handshake = hub.hello(&info).await?;
        if !handshake.is_compatible() {
            return Ok(HubConnectionPhase::Incompatible(handshake));
        }
        // 平时用不着登录，手里的令牌要到过期才换；吊销之后已有的令牌立即失效，所以要真的调用一次需要令牌的端点。
        let reply = hub.http(Method::GET, "/v1/admin/host-settings", HeaderMap::new(), Bytes::new(), None).await?;
        if reply.status() == StatusCode::UNAUTHORIZED {
            return Ok(HubConnectionPhase::NeedsPairing);
        }
        Ok(HubConnectionPhase::Connected(handshake))
    };
    checked.await.unwrap_or_else(|error: HubError| match error {
        HubError::Transport(HubTransportError::IdentityMismatch) => HubConnectionPhase::IdentityChanged,
        error if error.needs_pairing() => HubConnectionPhase::NeedsPairing,
        _ => HubConnectionPhase::Unreachable,
    })
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use tokio::time::Instant;

    use super::*;

    fn handshake(protocol_version: i32, min_client_protocol_version: i32) -> HubHandshake {
        HubHandshake {
            hub_version: "0.5.0".into(),
            protocol_version,
            min_client_protocol_version,
            needs_update: false,
        }
    }

    /// 按顺序给出结果的假连接，记下每次去看的时刻（从开始起的秒数）。
    struct Script {
        started: Instant,
        results: Vec<HubConnectionPhase>,
        looked_at: Mutex<Vec<u64>>,
        check: Arc<Notify>,
        trouble: Arc<Notify>,
    }

    impl Script {
        fn start(
            results: Vec<HubConnectionPhase>,
        ) -> (Arc<Self>, watch::Receiver<HubConnectionPhase>, AbortOnDropHandle<()>) {
            let script = Arc::new(Self {
                started: Instant::now(),
                results,
                looked_at: Mutex::default(),
                check: Arc::default(),
                trouble: Arc::default(),
            });
            let (publish, phase) = watch::channel(HubConnectionPhase::Connecting);
            let probed = script.clone();
            let probe = move || {
                let mut looked_at = probed.looked_at.lock().unwrap();
                let result = probed.results[looked_at.len().min(probed.results.len() - 1)].clone();
                looked_at.push(probed.started.elapsed().as_secs());
                std::future::ready(result)
            };
            let task = tokio::spawn(watch_phase(probe, publish, script.check.clone(), script.trouble.clone()));
            (script, phase, AbortOnDropHandle::new(task))
        }

        fn looked_at(&self) -> Vec<u64> {
            self.looked_at.lock().unwrap().clone()
        }
    }

    #[tokio::test(start_paused = true)]
    async fn retries_back_off_and_a_connection_is_confirmed_every_half_minute() {
        let mut results = vec![HubConnectionPhase::Unreachable; 8];
        results.push(HubConnectionPhase::Connected(handshake(1, 1)));
        let (script, mut phase, _task) = Script::start(results);
        phase.wait_for(|phase| matches!(phase, HubConnectionPhase::Connected(_))).await.unwrap();
        assert_eq!(script.looked_at(), [0, 1, 3, 8, 18, 48, 108, 168, 228]);
        tokio::time::sleep(Duration::from_secs(61)).await;
        assert_eq!(script.looked_at()[9..], [258, 288]);
    }

    #[tokio::test(start_paused = true)]
    async fn a_change_of_network_is_checked_at_once_and_starts_the_delays_over() {
        let (script, _phase, _task) = Script::start(vec![HubConnectionPhase::Unreachable]);
        tokio::time::sleep(Duration::from_secs(20)).await;
        assert_eq!(script.looked_at(), [0, 1, 3, 8, 18]);
        script.check.notify_one();
        tokio::time::sleep(Duration::from_secs(4)).await;
        assert_eq!(script.looked_at()[5..], [20, 21, 23]);
    }

    #[tokio::test(start_paused = true)]
    async fn states_the_user_must_resolve_are_checked_rarely() {
        for blocked in [
            HubConnectionPhase::NeedsPairing,
            HubConnectionPhase::IdentityChanged,
            HubConnectionPhase::Incompatible(handshake(9, 9)),
        ] {
            let (script, _phase, _task) = Script::start(vec![blocked]);
            tokio::time::sleep(Duration::from_secs(601)).await;
            assert_eq!(script.looked_at(), [0, 300, 600]);
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_call_that_failed_is_looked_into_at_once_but_only_while_connected() {
        let connected = HubConnectionPhase::Connected(handshake(1, 1));
        let results = vec![connected.clone(), connected, HubConnectionPhase::NeedsPairing];
        let (script, phase, _task) = Script::start(results);
        for _ in 0..4 {
            tokio::time::sleep(Duration::from_secs(5)).await;
            script.trouble.notify_waiters();
        }
        tokio::time::sleep(Duration::from_secs(1)).await;
        assert_eq!(script.looked_at(), [0, 5, 10]);
        assert_eq!(*phase.borrow(), HubConnectionPhase::NeedsPairing);
    }

    #[test]
    fn versions_are_compatible_when_each_side_accepts_the_other() {
        assert!(handshake(1, 1).is_compatible() && handshake(3, 1).is_compatible());
        assert!(!handshake(0, 1).is_compatible() && !handshake(2, 2).is_compatible());
    }
}
