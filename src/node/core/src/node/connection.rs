//! 到 Hub 的连接现在怎么样，以及它变化时要带动的事。
//!
//! Hub 由这台设备上的应用监管、由别人启动，还是在另一台设备上，在别处看来是同一回事：一份给界面的状态，
//! 与"现在能不能调用"。

use std::sync::{Arc, OnceLock};

use amai_contract::node as pb;
use futures::stream::{BoxStream, StreamExt};
use tokio::sync::watch;
use tokio_stream::wrappers::WatchStream;
use tokio_util::task::AbortOnDropHandle;

use crate::hub::location::HubLocation;
use crate::hub::monitor::{ConnectionMonitor, HubConnectionPhase};
use crate::hub::supervisor::{HubProcessPhase, HubSupervisor};

/// 看着 Hub 的那一方。
pub enum HubSource {
    /// 应用自己启动并监管的。
    Process(HubSupervisor),
    /// 别人启动的，或另一台设备上的。
    Connection(ConnectionMonitor),
}

/// 连接变了，要做些什么。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HubChange {
    /// 可以调用了。Hub 重新启动、重新连上之后都会再来一次：每次都要重新同步。
    Ready,
    /// 暂时不能调用。
    Gone,
}

/// 采到的内容没有去处，采集也要停：用户先用 v0.3 完成迁移，Hub 才会启动。其余的失败不影响采集，恢复之后补传。
pub fn stops_capture(hub: &pb::HubConnection) -> bool {
    hub.phase.as_known() == Some(pb::HubPhase::Failed) && hub.failure.as_known() == Some(pb::HubFailure::LegacyData)
}

pub struct HubConnection {
    /// 不随状态变化的部分：是不是另一台设备上的，以及它的名称与地址。
    place: pb::HubConnection,
    state: watch::Sender<pb::HubConnection>,
    connected: watch::Sender<bool>,
    running: OnceLock<(HubSource, AbortOnDropHandle<()>)>,
}

/// 看到的一种状态。
struct Reading {
    state: pb::HubConnection,
    /// 可以调用时，是哪一个进程；看不到进程时恒为 0。换了进程也算重新就绪。
    process: Option<u32>,
}

impl From<HubProcessPhase> for Reading {
    fn from(phase: HubProcessPhase) -> Self {
        let process = match &phase {
            HubProcessPhase::Running { process, .. } => Some(*process),
            _ => None,
        };
        Self { state: phase.contract(), process }
    }
}

impl From<HubConnectionPhase> for Reading {
    fn from(phase: HubConnectionPhase) -> Self {
        let mut state = pb::HubConnection { phase: phase.contract().into(), ..Default::default() };
        if let Some(handshake) = phase.handshake() {
            state.hub_version.clone_from(&handshake.hub_version);
            state.needs_update = handshake.needs_update;
        }
        let process = matches!(phase, HubConnectionPhase::Connected(_)).then_some(0);
        Self { state, process }
    }
}

impl HubConnection {
    pub fn new(location: &HubLocation) -> Self {
        let place = match location {
            HubLocation::Remote(remote) => pb::HubConnection {
                remote: true,
                name: remote.name.clone(),
                address: remote.address.address.short_text(),
                ..Default::default()
            },
            _ => pb::HubConnection::default(),
        };
        let connecting = pb::HubConnection { phase: pb::HubPhase::Connecting.into(), ..place.clone() };
        Self {
            place,
            state: watch::Sender::new(connecting),
            connected: watch::Sender::default(),
            running: OnceLock::new(),
        }
    }

    /// 开始跟着 `source`。`react` 要很快返回。只有第一次有效；在 tokio 运行时里调用。
    pub fn start(self: &Arc<Self>, source: HubSource, react: impl Fn(HubChange) + Send + Sync + 'static) {
        self.running.get_or_init(|| {
            let readings = match &source {
                HubSource::Process(supervisor) => WatchStream::new(supervisor.subscribe()).map(Reading::from).boxed(),
                HubSource::Connection(monitor) => WatchStream::new(monitor.subscribe()).map(Reading::from).boxed(),
            };
            let following = self.clone().follow(readings, react);
            (source, AbortOnDropHandle::new(tokio::spawn(following)))
        });
    }

    async fn follow(
        self: Arc<Self>,
        mut readings: BoxStream<'static, Reading>,
        react: impl Fn(HubChange) + Send + Sync + 'static,
    ) {
        let mut current = None;
        while let Some(reading) = readings.next().await {
            let Reading { state, process } = reading;
            let pb::HubConnection { remote, name, address, .. } = self.place.clone();
            self.state.send_replace(pb::HubConnection { remote, name, address, ..state });
            // 先发布再通知：被通知的一方看到的已经是新的状态。
            self.connected
                .send_if_modified(|connected| std::mem::replace(connected, process.is_some()) != process.is_some());
            if process != current {
                react(if process.is_some() { HubChange::Ready } else { HubChange::Gone });
            }
            current = process;
        }
    }

    pub fn state(&self) -> watch::Receiver<pb::HubConnection> {
        self.state.subscribe()
    }

    pub fn connected(&self) -> watch::Receiver<bool> {
        self.connected.subscribe()
    }

    /// 用户要求马上再试。自己监管的 Hub 由监管者按退避重新启动，催它没有用。
    pub fn retry(&self) {
        if let Some((HubSource::Connection(monitor), _)) = self.running.get() {
            monitor.check_now();
        }
    }

    /// 请自己监管的 Hub 退出，等到它退出为止。
    pub async fn stop(&self) {
        if let Some((HubSource::Process(supervisor), _)) = self.running.get() {
            supervisor.stop().await;
        }
    }

    /// 应用正在被系统终止、来不及等待时。可以在任何线程上调用。
    pub fn terminate_now(&self) {
        if let Some((HubSource::Process(supervisor), _)) = self.running.get() {
            supervisor.terminate_now();
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use futures::channel::mpsc;

    use super::*;
    use crate::hub::client::HubHandshake;
    use crate::hub::endpoint::RemoteHubAddress;
    use crate::hub::remote::RemoteHub;
    use crate::hub::supervisor::HubProcessFailure;

    fn handshake() -> HubHandshake {
        HubHandshake {
            hub_version: "0.6.0".into(),
            protocol_version: 1,
            min_client_protocol_version: 1,
            needs_update: false,
        }
    }

    fn running(process: u32) -> HubProcessPhase {
        HubProcessPhase::Running { handshake: handshake(), process }
    }

    struct Harness {
        connection: Arc<HubConnection>,
        phases: mpsc::UnboundedSender<Reading>,
        changes: Arc<Mutex<Vec<HubChange>>>,
        _task: AbortOnDropHandle<()>,
    }

    impl Harness {
        fn new(location: &HubLocation) -> Self {
            let connection = Arc::new(HubConnection::new(location));
            let (phases, readings) = mpsc::unbounded();
            let changes = Arc::<Mutex<Vec<_>>>::default();
            let seen = changes.clone();
            let task = connection.clone().follow(readings.boxed(), move |change| seen.lock().unwrap().push(change));
            Self { connection, phases, changes, _task: AbortOnDropHandle::new(tokio::spawn(task)) }
        }

        /// 送出一种状态，等它处理完，取走由它带来的变化。
        async fn see(&self, phase: impl Into<Reading>) -> Vec<HubChange> {
            let mut state = self.connection.state();
            state.mark_unchanged();
            self.phases.unbounded_send(phase.into()).unwrap();
            state.changed().await.unwrap();
            // 状态发布之后同一段代码接着通知，中间没有等待。
            tokio::task::yield_now().await;
            std::mem::take(&mut self.changes.lock().unwrap())
        }
    }

    fn external() -> HubLocation {
        HubLocation::External {
            endpoint: crate::instance::LocalEndpoint::Socket("/tmp/hub.sock".into()),
            data_directory: "/tmp".into(),
        }
    }

    #[tokio::test]
    async fn every_time_the_hub_becomes_ready_is_reported_even_when_only_its_process_changed() {
        let harness = Harness::new(&external());
        assert_eq!(harness.see(HubProcessPhase::Starting).await, []);
        assert!(!*harness.connection.connected().borrow());

        assert_eq!(harness.see(running(7)).await, [HubChange::Ready]);
        assert!(*harness.connection.connected().borrow());
        let state = harness.connection.state().borrow().clone();
        assert_eq!((state.phase.as_known(), state.hub_version.as_str()), (Some(pb::HubPhase::Connected), "0.6.0"));

        // 中间的重新启动没有看到（只留最后的状态）：进程号换了，仍然是一次新的就绪。
        assert_eq!(harness.see(running(8)).await, [HubChange::Ready]);
        assert_eq!(harness.see(HubProcessPhase::Restarting { attempt: 1 }).await, [HubChange::Gone]);
        assert_eq!(harness.see(HubProcessPhase::Restarting { attempt: 2 }).await, []);
        assert_eq!(harness.see(running(9)).await, [HubChange::Ready]);
    }

    #[tokio::test]
    async fn only_a_hub_with_nowhere_to_put_the_records_stops_the_capture() {
        for (failure, stops) in [(HubProcessFailure::LegacyData, true), (HubProcessFailure::DiskSpace, false)] {
            let harness = Harness::new(&external());
            harness.see(running(1)).await;
            assert!(!stops_capture(&harness.connection.state().borrow()));
            assert_eq!(harness.see(HubProcessPhase::Failed(failure)).await, [HubChange::Gone]);
            assert_eq!(stops_capture(&harness.connection.state().borrow()), stops);
        }
    }

    #[tokio::test]
    async fn a_remote_hub_keeps_its_name_and_address_in_every_state() {
        let fingerprint = "0a".repeat(32);
        let remote = RemoteHub {
            address: RemoteHubAddress::parse("studio.local:47800", &fingerprint).unwrap(),
            device_id: "device-1".into(),
            name: "Studio".into(),
        };
        let harness = Harness::new(&HubLocation::Remote(remote));
        let place =
            |state: pb::HubConnection| (state.remote, state.name, state.address, state.phase.as_known().unwrap());
        let expected = |phase| (true, "Studio".to_owned(), "studio.local".to_owned(), phase);
        assert_eq!(place(harness.connection.state().borrow().clone()), expected(pb::HubPhase::Connecting));

        assert_eq!(harness.see(HubConnectionPhase::Unreachable).await, []);
        assert_eq!(place(harness.connection.state().borrow().clone()), expected(pb::HubPhase::Unreachable));
        assert_eq!(harness.see(HubConnectionPhase::Connected(handshake())).await, [HubChange::Ready]);
        assert_eq!(place(harness.connection.state().borrow().clone()), expected(pb::HubPhase::Connected));
        assert_eq!(harness.see(HubConnectionPhase::NeedsPairing).await, [HubChange::Gone]);

        assert!(!harness.connection.state().borrow().needs_update);
        let older = HubHandshake { needs_update: true, ..handshake() };
        assert_eq!(harness.see(HubConnectionPhase::Connected(older)).await, [HubChange::Ready]);
        assert!(harness.connection.state().borrow().needs_update);
    }
}
