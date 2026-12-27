use std::sync::Mutex as StdMutex;

use futures::StreamExt;
use tokio::sync::mpsc;
use tokio_stream::wrappers::UnboundedReceiverStream;

use super::*;
use crate::clock::ManualClock;
use crate::hub::errors::{HubCallError, HubTransportError};

type Push = mpsc::UnboundedSender<Result<hub::AttachResponse, HubError>>;

/// 假的 Hub：记下每次连接与交回的结果，由测试决定何时推送、何时断开。
#[derive(Default)]
struct FakeHub {
    attached: StdMutex<Vec<hub::AttachRequest>>,
    streams: StdMutex<Vec<Push>>,
    completed: StdMutex<Vec<hub::CompleteRequest>>,
    refuses: std::sync::atomic::AtomicBool,
}

impl ControlHub for FakeHub {
    fn attach(&self, request: hub::AttachRequest) -> BoxFuture<'static, Result<AttachStream, HubError>> {
        self.attached.lock().unwrap().push(request);
        if self.refuses.load(std::sync::atomic::Ordering::SeqCst) {
            return Box::pin(std::future::ready(Err(lost())));
        }
        let (push, stream) = mpsc::unbounded_channel();
        push.send(Ok(Event::from(hub::AttachKeepAlive::default()).into_message())).unwrap();
        self.streams.lock().unwrap().push(push);
        Box::pin(std::future::ready(Ok(UnboundedReceiverStream::new(stream).boxed())))
    }

    fn complete(&self, request: hub::CompleteRequest) -> BoxFuture<'static, Result<(), HubError>> {
        self.completed.lock().unwrap().push(request);
        Box::pin(std::future::ready(Ok(())))
    }
}

trait IntoMessage {
    fn into_message(self) -> hub::AttachResponse;
}

impl IntoMessage for Event {
    fn into_message(self) -> hub::AttachResponse {
        hub::AttachResponse { event: Some(self), ..Default::default() }
    }
}

fn lost() -> HubError {
    HubTransportError::TimedOut.into()
}

impl FakeHub {
    fn attachments(&self) -> usize {
        self.attached.lock().unwrap().len()
    }

    fn send(&self, message: Result<Event, HubError>) {
        let streams = self.streams.lock().unwrap();
        streams.last().unwrap().send(message.map(IntoMessage::into_message)).unwrap();
    }

    fn operation(&self, id: &str) {
        self.send(Ok(hub::DeviceOperation { id: id.into(), ..Default::default() }.into()));
    }

    fn close(&self) {
        // 发送的一端没有了，流就结束。
        let _ = self.streams.lock().unwrap().pop();
    }

    fn completed(&self) -> Vec<String> {
        self.completed.lock().unwrap().iter().map(|request| request.operation_id.clone()).collect()
    }

    /// 断开了的连接。
    fn closed(&self) -> usize {
        self.streams.lock().unwrap().iter().filter(|push| push.is_closed()).count()
    }
}

#[derive(Default)]
struct DeviceState {
    able: Vec<hub::DeviceCapability>,
    started: Vec<String>,
    aborted: Vec<String>,
    released: Vec<String>,
}

/// 假的设备：每个操作等到测试放行或被取消。
#[derive(Clone)]
struct FakeDevice(Arc<StdMutex<DeviceState>>);

impl FakeDevice {
    fn change<T>(&self, change: impl FnOnce(&mut DeviceState) -> T) -> T {
        change(&mut self.0.lock().unwrap())
    }

    fn release(&self, id: &str) {
        self.change(|state| state.released.push(id.into()));
    }

    fn started(&self) -> usize {
        self.change(|state| state.started.len())
    }
}

impl Operator for FakeDevice {
    fn capabilities(&self) -> Vec<hub::DeviceCapability> {
        self.change(|state| state.able.clone())
    }

    fn shell(&self) -> &'static str {
        "zsh"
    }

    fn perform(&self, operation: hub::DeviceOperation, cancel: CancellationToken) -> BoxFuture<'static, Outcome> {
        let device = self.clone();
        Box::pin(async move {
            device.change(|state| state.started.push(operation.id.clone()));
            while !device.change(|state| state.released.contains(&operation.id)) {
                if cancel.is_cancelled() {
                    // 中止也要一点时间。
                    tokio::time::sleep(Duration::from_millis(20)).await;
                    device.change(|state| state.aborted.push(operation.id.clone()));
                    break;
                }
                tokio::time::sleep(Duration::from_millis(2)).await;
            }
            hub::RunResult { exit_code: Some(0), ..Default::default() }.into()
        })
    }
}

struct Rig {
    hub: Arc<FakeHub>,
    device: FakeDevice,
    clock: Arc<ManualClock>,
    status: Arc<watch::Sender<pb::DeviceControl>>,
    link: Link<FakeDevice>,
}

const VIEW: hub::DeviceCapability = hub::DeviceCapability::View;
const OPEN: hub::DeviceCapability = hub::DeviceCapability::Open;
const COMMAND: hub::DeviceCapability = hub::DeviceCapability::Command;

fn rig(adjust: impl FnOnce(&mut Timing)) -> Rig {
    let mut timing = Timing {
        silence: Duration::from_secs(30),
        check: Duration::from_millis(20),
        backoff: [10, 20].map(Duration::from_millis).into(),
    };
    adjust(&mut timing);
    let hub = Arc::new(FakeHub::default());
    let device = FakeDevice(Arc::new(StdMutex::new(DeviceState { able: vec![OPEN, COMMAND], ..Default::default() })));
    let clock = Arc::new(ManualClock::new("2026-12-27T01:00:00Z".parse().unwrap()));
    let status = Arc::new(watch::Sender::default());
    let link = Link::new(hub.clone(), device.clone(), timing, clock.clone(), status.clone());
    Rig { hub, device, clock, status, link }
}

async fn eventually(what: &str, mut condition: impl FnMut() -> bool) {
    for _ in 0..2500 {
        if condition() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(2)).await;
    }
    panic!("never happened: {what}");
}

impl Rig {
    async fn attached(self) -> Self {
        self.link.start().await;
        self.ready().await;
        self
    }

    async fn ready(&self) {
        eventually("attached", || self.state() == State::Ready).await;
    }

    fn state(&self) -> State {
        self.status.borrow().state.as_known().unwrap()
    }
}

#[tokio::test]
async fn operations_are_done_once_side_by_side_and_their_results_handed_back() {
    let rig = rig(|_| {});
    assert_eq!(rig.state(), State::Unspecified);
    let rig = rig.attached().await;
    rig.link.start().await;
    let (hub, device) = (&rig.hub, &rig.device);
    {
        let attached = hub.attached.lock().unwrap();
        assert_eq!(attached.len(), 1);
        assert_eq!((&*attached[0].capabilities, &*attached[0].shell), (&[OPEN.into(), COMMAND.into()][..], "zsh"));
    }
    for id in ["a", "b", "a"] {
        hub.operation(id);
    }
    eventually("both started", || device.started() == 2).await;
    device.release("b");
    eventually("b handed back", || hub.completed() == ["b"]).await;
    let expected = Some(hub::RunResult { exit_code: Some(0), ..Default::default() }.into());
    assert_eq!(hub.completed.lock().unwrap()[0].outcome, expected);
    device.release("a");
    eventually("a handed back", || hub.completed() == ["b", "a"]).await;
    assert_eq!(device.started(), 2);
    rig.link.stop().await;
    assert_eq!((rig.state(), hub.closed()), (State::Unspecified, 1));
}

#[tokio::test]
async fn a_cancelled_operation_is_aborted_and_its_result_dropped() {
    let rig = rig(|_| {}).attached().await;
    let (hub, device) = (&rig.hub, &rig.device);
    hub.operation("a");
    hub.operation("b");
    eventually("started", || device.started() == 2).await;
    hub.send(Ok(Event::CancelOperationId("a".into())));
    hub.send(Ok(Event::CancelOperationId("unknown".into())));
    eventually("aborted", || device.change(|state| state.aborted == ["a"])).await;
    device.release("b");
    eventually("b handed back", || hub.completed() == ["b"]).await;
    rig.link.stop().await;
    assert_eq!(hub.completed(), ["b"]);
}

#[tokio::test]
async fn losing_the_connection_aborts_what_is_running_then_it_attaches_again() {
    let rig = rig(|_| {}).attached().await;
    let (hub, device) = (&rig.hub, &rig.device);
    hub.operation("a");
    eventually("started", || device.started() == 1).await;
    hub.send(Err(lost()));
    eventually("attached again", || hub.attachments() == 2).await;
    assert_eq!(device.change(|state| state.aborted.clone()), ["a"]);
    rig.ready().await;
    hub.operation("b");
    device.release("b");
    eventually("works again", || hub.completed() == ["b"]).await;

    // Hub 不在：一直重试，回来就连上。
    hub.refuses.store(true, std::sync::atomic::Ordering::SeqCst);
    hub.close();
    eventually("retrying", || hub.attachments() >= 5).await;
    assert_eq!(rig.state(), State::Connecting);
    hub.refuses.store(false, std::sync::atomic::Ordering::SeqCst);
    rig.ready().await;
    rig.link.stop().await;
}

#[tokio::test]
async fn silence_counts_as_a_lost_connection() {
    let rig = rig(|timing| timing.silence = Duration::from_millis(100)).attached().await;
    eventually("attached twice", || rig.hub.attachments() >= 2).await;
    assert!(rig.hub.closed() >= 1);
    rig.link.stop().await;
}

/// 单调时钟在系统睡眠期间不走，醒来时按系统时间看。
#[tokio::test]
async fn after_a_long_sleep_the_connection_is_not_trusted() {
    let rig = rig(|_| {}).attached().await;
    rig.clock.advance(Duration::from_secs(10));
    rig.link.nudge();
    tokio::time::sleep(Duration::from_millis(60)).await;
    assert_eq!(rig.hub.attachments(), 1);
    rig.clock.advance(Duration::from_secs(3600));
    rig.link.nudge();
    eventually("attached again", || rig.hub.attachments() == 2).await;
    rig.link.stop().await;
}

#[tokio::test]
async fn changed_capabilities_are_reported_by_attaching_again_but_not_in_the_middle_of_an_operation() {
    let rig = rig(|_| {}).attached().await;
    let (hub, device) = (&rig.hub, &rig.device);
    hub.operation("a");
    eventually("started", || device.started() == 1).await;
    device.change(|state| state.able = vec![VIEW, OPEN]);
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(hub.attachments(), 1);
    device.release("a");
    eventually("attached again", || hub.attachments() == 2).await;
    assert_eq!(hub.completed(), ["a"]);
    let attached = hub.attached.lock().unwrap()[1].clone();
    assert_eq!((&*attached.capabilities, &*attached.shell), (&[VIEW.into(), OPEN.into()][..], ""));
    rig.link.stop().await;
}

#[tokio::test]
async fn after_being_replaced_it_waits_as_long_as_it_ever_does_unless_told_to_retry() {
    let rig = rig(|timing| timing.backoff = vec![Duration::from_millis(1), Duration::from_secs(60)]).attached().await;
    let message = "replaced".to_owned();
    rig.hub.send(Err(HubCallError { code: ErrorCode::Aborted, http_status: None, message }.into()));
    eventually("waiting", || rig.state() == State::Connecting).await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(rig.hub.attachments(), 1);
    rig.link.nudge();
    eventually("attached again", || rig.hub.attachments() == 2).await;
    rig.link.stop().await;
}

#[tokio::test]
async fn stopping_waits_until_the_operations_have_really_ended() {
    let rig = rig(|_| {}).attached().await;
    rig.hub.operation("a");
    eventually("started", || rig.device.started() == 1).await;
    rig.link.stop().await;
    assert_eq!(rig.device.change(|state| state.aborted.clone()), ["a"]);
    assert!(rig.hub.completed().is_empty());
    // 可以再打开。
    let rig = rig.attached().await;
    rig.link.stop().await;
}

/// 没有正常停止就释放（进程正在退出）：进行中的操作得到取消。
#[tokio::test]
async fn dropping_the_link_cancels_what_is_running() {
    #[derive(Clone)]
    struct Holds(Arc<StdMutex<Option<CancellationToken>>>);
    impl Operator for Holds {
        fn capabilities(&self) -> Vec<hub::DeviceCapability> {
            Vec::new()
        }
        fn shell(&self) -> &'static str {
            ""
        }
        fn perform(&self, _: hub::DeviceOperation, cancel: CancellationToken) -> BoxFuture<'static, Outcome> {
            *self.0.lock().unwrap() = Some(cancel);
            Box::pin(std::future::pending())
        }
    }
    let (hub, device) = (Arc::new(FakeHub::default()), Holds(Arc::default()));
    let status = Arc::new(watch::Sender::default());
    let clock = Arc::new(crate::clock::SystemClock);
    let link = Link::new(hub.clone(), device.clone(), Timing::default(), clock, status);
    link.start().await;
    eventually("attached", || !hub.streams.lock().unwrap().is_empty()).await;
    hub.operation("a");
    eventually("started", || device.0.lock().unwrap().is_some()).await;
    drop(link);
    let cancel = device.0.lock().unwrap().clone().unwrap();
    tokio::time::timeout(Duration::from_secs(5), cancel.cancelled()).await.unwrap();
}
