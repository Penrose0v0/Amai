//! 与 Hub 之间的连接：连上之后一直等着，收到操作就执行，把结果交回去。
//!
//! - 连接断开时中止还在执行的操作，结果不再交回（Hub 已经告诉 Agent"不知道有没有完成"）；
//! - 不重做任何操作，也不重交结果：同一个标识只执行一次。

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use amai_contract::hub;
use amai_contract::hub::attach_response::Event;
use amai_contract::hub::complete_request::Outcome;
use amai_contract::hub::device_operation::Action;
use amai_contract::node as pb;
use amai_contract::node::DeviceControlState as State;
use connectrpc::ErrorCode;
use futures::future::BoxFuture;
use futures::stream::BoxStream;
use futures::{StreamExt, TryStreamExt};
use tokio::sync::{Mutex, Notify, watch};
use tokio::task::{Id, JoinSet};
use tokio::time::{Instant, MissedTickBehavior};
use tokio_util::sync::{CancellationToken, DropGuard};
use tokio_util::task::AbortOnDropHandle;

use crate::clock::Clock;
use crate::hub::{HubClient, HubError};

/// 执行操作的一方。
pub(super) trait Operator: Clone + Send + Sync + 'static {
    /// 现在做得到的事。
    fn capabilities(&self) -> Vec<hub::DeviceCapability>;
    /// 运行命令所用的 shell。
    fn shell(&self) -> &'static str;
    /// 执行一个操作，总要给出结果。`cancel` 触发时尽快中止，真的停下了才返回；返回值随后丢弃。
    fn perform(&self, operation: hub::DeviceOperation, cancel: CancellationToken) -> BoxFuture<'static, Outcome>;
}

pub(super) type AttachStream = BoxStream<'static, Result<hub::AttachResponse, HubError>>;

/// `DeviceControlService` 的设备一侧。
pub(super) trait ControlHub: Send + Sync + 'static {
    fn attach(&self, request: hub::AttachRequest) -> BoxFuture<'static, Result<AttachStream, HubError>>;
    fn complete(&self, request: hub::CompleteRequest) -> BoxFuture<'static, Result<(), HubError>>;
}

impl ControlHub for HubClient {
    fn attach(&self, request: hub::AttachRequest) -> BoxFuture<'static, Result<AttachStream, HubError>> {
        let client = self.service(hub::DeviceControlServiceClient::new);
        Box::pin(async move {
            let stream = client.attach(request).await?;
            let messages = futures::stream::try_unfold(stream, |mut stream| async move {
                let message = stream.message().await?;
                Ok::<_, HubError>(message.map(|message| (message.to_owned_message(), stream)))
            });
            Ok(messages.boxed())
        })
    }

    fn complete(&self, request: hub::CompleteRequest) -> BoxFuture<'static, Result<(), HubError>> {
        let client = self.service(hub::DeviceControlServiceClient::new);
        Box::pin(async move { Ok(client.complete(request).await.map(drop)?) })
    }
}

#[derive(Clone)]
pub(super) struct Timing {
    /// 这么久没有收到任何消息，就当连接已经断了（契约：至少每 20 秒有一条）。
    pub silence: Duration,
    /// 多久看一次：连接还有没有消息、能力有没有变化。
    pub check: Duration,
    /// 连续失败时每次等多久再连。
    pub backoff: Vec<Duration>,
}

impl Default for Timing {
    fn default() -> Self {
        Self {
            silence: Duration::from_secs(60),
            check: Duration::from_secs(10),
            backoff: [1, 2, 5, 10, 30].map(Duration::from_secs).into(),
        }
    }
}

/// 一次连接是怎么结束的。
#[derive(Clone, Copy, PartialEq, Eq)]
enum Ending {
    /// 能力变了，要用新的重新连。
    Outdated,
    /// 这台设备的另一个连接顶替了它。
    Replaced,
    Lost,
    Stopped,
}

pub(super) struct Link<D> {
    inner: Inner<D>,
    running: Mutex<Option<(CancellationToken, AbortOnDropHandle<()>)>>,
}

#[derive(Clone)]
struct Inner<D> {
    hub: Arc<dyn ControlHub>,
    device: D,
    timing: Timing,
    clock: Arc<dyn Clock>,
    status: Arc<watch::Sender<pb::DeviceControl>>,
    nudge: Arc<Notify>,
}

impl<D: Operator> Link<D> {
    /// 连接的状态写进 `status` 的 `state`。
    pub fn new(
        hub: Arc<dyn ControlHub>,
        device: D,
        timing: Timing,
        clock: Arc<dyn Clock>,
        status: Arc<watch::Sender<pb::DeviceControl>>,
    ) -> Self {
        let inner = Inner { hub, device, timing, clock, status, nudge: Arc::default() };
        Self { inner, running: Mutex::default() }
    }

    pub async fn start(&self) {
        let mut running = self.running.lock().await;
        if running.is_none() {
            let stop = CancellationToken::new();
            let task = tokio::spawn(self.inner.clone().run(stop.clone()));
            *running = Some((stop, AbortOnDropHandle::new(task)));
        }
    }

    /// 断开，并等还在执行的操作中止（命令的进程已经结束）之后返回。
    pub async fn stop(&self) {
        let mut running = self.running.lock().await;
        if let Some((stop, task)) = running.take() {
            stop.cancel();
            let _ = task.await;
        }
    }

    /// Hub 刚就绪、刚从睡眠中醒来、换了网络：在等着重试的现在就试；连着的看一眼这条连接是不是早就断了。
    pub fn nudge(&self) {
        self.inner.nudge.notify_one();
    }
}

impl<D: Operator> Inner<D> {
    async fn run(self, stop: CancellationToken) {
        let mut failures = 0;
        while !stop.is_cancelled() {
            self.set(State::Connecting);
            let mut heard = false;
            let ending = self.attached(&stop, &mut heard).await;
            if heard {
                failures = 0;
            }
            match ending {
                Ending::Stopped => break,
                Ending::Outdated => continue,
                // 马上再连，两个连接会没完没了地互相顶替。
                Ending::Replaced => failures = self.timing.backoff.len() - 1,
                Ending::Lost => {}
            }
            self.set(State::Connecting);
            let wait = self.timing.backoff[failures.min(self.timing.backoff.len() - 1)];
            failures += 1;
            tokio::select! {
                () = stop.cancelled() => {}
                () = self.nudge.notified() => {}
                () = tokio::time::sleep(wait) => {}
            }
        }
        self.set(State::Unspecified);
    }

    fn set(&self, state: State) {
        let changed = self.status.send_if_modified(|status| {
            let changed = status.state != state;
            status.state = state.into();
            changed
        });
        if changed {
            tracing::info!(target: "device_control", ?state, "device control");
        }
    }

    /// 一次连接：从连上到断开，还在执行的操作都中止了才返回。
    async fn attached(&self, stop: &CancellationToken, heard: &mut bool) -> Ending {
        let able = self.device.capabilities();
        let can_run = able.contains(&hub::DeviceCapability::Command);
        let request = hub::AttachRequest {
            capabilities: able.iter().map(|capability| (*capability).into()).collect(),
            shell: if can_run { self.device.shell().to_owned() } else { String::new() },
            ..Default::default()
        };
        let mut running = Running::default();
        let ending = tokio::select! {
            () = stop.cancelled() => Ending::Stopped,
            ending = self.listen(request, &able, heard, &mut running) => ending,
        };
        running.abort().await;
        ending
    }

    async fn listen(
        &self,
        request: hub::AttachRequest,
        able: &[hub::DeviceCapability],
        heard: &mut bool,
        running: &mut Running,
    ) -> Ending {
        // 建立连接也算在内：一直没有回应的，同样当作断了。
        let mut messages = futures::stream::once(self.hub.attach(request)).try_flatten().boxed();
        let mut check = tokio::time::interval_at(Instant::now() + self.timing.check, self.timing.check);
        check.set_missed_tick_behavior(MissedTickBehavior::Delay);
        let mut last_heard = (Instant::now(), self.clock.now());
        loop {
            tokio::select! {
                message = messages.next() => match message {
                    Some(Ok(message)) => {
                        last_heard = (Instant::now(), self.clock.now());
                        *heard = true;
                        self.set(State::Ready);
                        self.receive(message, running);
                    }
                    Some(Err(error)) => {
                        let is_replaced = error.code() == Some(ErrorCode::Aborted);
                        tracing::info!(target: "device_control", is_replaced, "the connection ended");
                        return if is_replaced { Ending::Replaced } else { Ending::Lost };
                    }
                    None => return Ending::Lost,
                },
                Some(ended) = running.tasks.join_next_with_id() => {
                    let id = ended.map_or_else(|error| error.id(), |(id, ())| id);
                    running.operations.remove(&id);
                }
                _ = check.tick() => {
                    if last_heard.0.elapsed() > self.timing.silence {
                        return Ending::Lost;
                    }
                    // 正在执行操作时不换连接：换连接会中止它们。
                    if running.tasks.is_empty() && self.device.capabilities() != able {
                        return Ending::Outdated;
                    }
                }
                // 单调时钟在系统睡眠期间不走，醒来之后按系统时间看。
                () = self.nudge.notified() => {
                    let silence = self.clock.now().duration_since(last_heard.1);
                    if Duration::try_from(silence).is_ok_and(|silence| silence > self.timing.silence) {
                        return Ending::Lost;
                    }
                }
            }
        }
    }

    fn receive(&self, message: hub::AttachResponse, running: &mut Running) {
        match message.event {
            Some(Event::Operation(operation)) => self.begin(*operation, running),
            Some(Event::CancelOperationId(id)) => running.cancel(&id),
            Some(Event::KeepAlive(_)) | None => {}
        }
    }

    fn begin(&self, operation: hub::DeviceOperation, running: &mut Running) {
        if running.operations.values().any(|(id, _)| *id == operation.id) {
            return;
        }
        // 日志里只有种类，没有命令、路径与文字。
        tracing::info!(target: "device_control", kind = kind(&operation), "an operation started");
        let (hub, device, cancel) = (self.hub.clone(), self.device.clone(), CancellationToken::new());
        let (id, cancelled) = (operation.id.clone(), cancel.clone());
        let task = running.tasks.spawn({
            let operation_id = id.clone();
            async move {
                let outcome = device.perform(operation, cancelled.clone()).await;
                if cancelled.is_cancelled() {
                    return;
                }
                let result = hub::CompleteRequest { operation_id, outcome: Some(outcome), ..Default::default() };
                let delivered = tokio::select! {
                    delivered = hub.complete(result) => delivered,
                    () = cancelled.cancelled() => return,
                };
                if let Err(error) = delivered {
                    // Hub 已经不等它了（取消、超时），或连接断了：结果丢弃，不重做也不重交。
                    let code = error.code();
                    tracing::info!(target: "device_control", ?code, "the result was not delivered");
                }
            }
        });
        running.operations.insert(task.id(), (id, cancel.drop_guard()));
    }
}

/// 正在执行的操作。释放时全部取消。
#[derive(Default)]
struct Running {
    tasks: JoinSet<()>,
    operations: HashMap<Id, (String, DropGuard)>,
}

impl Running {
    fn cancel(&mut self, id: &str) {
        for (_, cancel) in self.operations.values().filter(|(running, _)| running == id) {
            cancel.token().cancel();
        }
    }

    async fn abort(&mut self) {
        self.operations.values().for_each(|(_, cancel)| cancel.token().cancel());
        while self.tasks.join_next().await.is_some() {}
        self.operations.clear();
    }
}

fn kind(operation: &hub::DeviceOperation) -> &'static str {
    match operation.action {
        Some(Action::ReadContext(_)) => "read_context",
        Some(Action::ReadScreen(_)) => "read_screen",
        Some(Action::Open(_)) => "open",
        Some(Action::Run(_)) => "run",
        Some(Action::Input(_)) => "input",
        None => "unknown",
    }
}

#[cfg(test)]
mod tests;
