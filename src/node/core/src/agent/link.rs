//! 与 Agent 的常驻连接：一个客户端一条，所有会话共用（docs/api.md「对话」）。断了就重连，发生的事按先后交出去。
//!
//! 一轮属于 Agent，不属于连接：断线期间它继续执行，重新连上时 `hello` 带着到目前为止发生的事。

use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures::stream::{SplitSink, SplitStream};
use futures::{SinkExt, StreamExt};
use tokio::sync::{Notify, mpsc, oneshot};
use tokio::time::{Instant, sleep_until, timeout};
use tokio_tungstenite::tungstenite::Message;
use tokio_util::task::AbortOnDropHandle;

use super::client::AgentClient;
use super::endpoint::AgentError;
use super::socket::{self, Socket, closed, receive};
use super::types::{Event, Hello, Request, Settings, StreamMessage};

/// 等着写进连接的请求。都是用户的操作，正常时至多一两个。
const MAX_REQUESTS: usize = 16;

/// 写出一条消息的上限。带着截图的问题有几百 KB；对方不再读取时不能一直等。
const WRITE_LIMIT: Duration = Duration::from_secs(30);

#[derive(Clone, Debug)]
pub struct Timing {
    /// 依次等待多久再重连；最后一个一直用下去。
    pub backoff: Vec<Duration>,
    /// 连着的时候隔多久确认一次对方还在，以及等多久没有回应算断开。
    pub check: Duration,
    pub patience: Duration,
}

impl Default for Timing {
    fn default() -> Self {
        Self {
            backoff: [300, 1_000, 2_000, 5_000, 10_000, 30_000].map(Duration::from_millis).into(),
            check: Duration::from_secs(20),
            patience: Duration::from_secs(8),
        }
    }
}

pub(super) enum LinkEvent {
    /// 刚连上。之后的事件都接在它后面。
    Connected(Settings, Hello),
    Event(Event),
    /// 没有连上，或断开了；会自己重试。
    Lost(AgentError),
}

struct Outgoing {
    message: Message,
    written: oneshot::Sender<Result<(), AgentError>>,
}

#[derive(Default)]
struct Shared {
    /// 连着的时候才有。
    requests: Mutex<Option<mpsc::Sender<Outgoing>>>,
    hurry: Notify,
}

/// 释放即断开，不再重连。
pub(super) struct Link {
    shared: Arc<Shared>,
    _task: AbortOnDropHandle<()>,
}

/// 经连接发请求的一头。
#[derive(Clone)]
pub(super) struct Requests(Arc<Shared>);

impl Link {
    /// `sink` 在连接的任务里依次调用，不能阻塞。
    pub(super) fn start(client: AgentClient, timing: Timing, sink: impl Fn(LinkEvent) + Send + Sync + 'static) -> Self {
        let shared = Arc::new(Shared::default());
        let task = tokio::spawn(run(client, timing, shared.clone(), sink));
        Self { shared, _task: AbortOnDropHandle::new(task) }
    }

    /// 不等了：没有连上就现在重试，连着就现在确认对方还在（面板打开、从睡眠中醒来时）。
    pub(super) fn hurry(&self) {
        self.shared.hurry.notify_waiters();
    }

    pub(super) fn requests(&self) -> Requests {
        Requests(self.shared.clone())
    }
}

impl Requests {
    /// 发出一个请求。`NotConnected` 时一定没有发出；别的错误时不知道有没有到达，要等重新连上再看。
    pub(super) async fn send(&self, request: &Request) -> Result<(), AgentError> {
        let sender = self.0.requests.lock().unwrap().clone().ok_or(AgentError::NotConnected)?;
        let text = serde_json::to_string(request).expect("a request as JSON");
        let (written, result) = oneshot::channel();
        let outgoing = Outgoing { message: Message::text(text), written };
        sender.send(outgoing).await.map_err(|_| AgentError::NotConnected)?;
        result.await.unwrap_or(Err(AgentError::Unreachable("closed")))
    }
}

async fn run(client: AgentClient, timing: Timing, shared: Arc<Shared>, sink: impl Fn(LinkEvent)) {
    let mut failures = 0;
    loop {
        let failure = connect(&client, &timing, &shared, &sink, || failures = 0).await;
        *shared.requests.lock().unwrap() = None;
        tracing::info!(target: "agent", %failure, "the connection to the agent ended");
        // 重新配对之前重试多半没有用，但移除可能只是换了数据目录：放慢，不放弃。
        let step = if failure.needs_pairing() { usize::MAX } else { failures };
        let pause = timing.backoff[step.min(timing.backoff.len() - 1)];
        // 先开始等，再说断开了：听到消息马上来催的不会落空。
        let hurry = shared.hurry.notified();
        tokio::pin!(hurry);
        hurry.as_mut().enable();
        sink(LinkEvent::Lost(failure));
        let _ = timeout(pause, hurry).await;
        failures = failures.saturating_add(1);
    }
}

/// 连上并一直收到断开为止。返回断开的原因。
async fn connect(
    client: &AgentClient,
    timing: &Timing,
    shared: &Shared,
    sink: &impl Fn(LinkEvent),
    connected: impl FnOnce(),
) -> AgentError {
    let opening = async {
        // 先问设置：界面要用，而且普通请求能说清连不上的原因。
        let settings = client.settings().await?;
        let mut socket = socket::open(client.endpoint(), "/v1/stream").await?;
        let greeting = timeout(timing.patience, receive(&mut socket, "greeting", || {})).await;
        match greeting.map_err(|_| AgentError::Unreachable("no greeting"))?? {
            Some(StreamMessage::Hello(hello)) => Ok((settings, hello, socket)),
            Some(_) => Err(AgentError::Malformed("greeting")),
            None => Err(AgentError::Unreachable("closed")),
        }
    };
    let (settings, hello, socket) = match opening.await {
        Ok(opened) => opened,
        Err(error) => return error,
    };
    let (requests, outgoing) = mpsc::channel(MAX_REQUESTS);
    *shared.requests.lock().unwrap() = Some(requests);
    connected();
    tracing::info!(target: "agent", "connected to the agent");
    sink(LinkEvent::Connected(settings, hello));
    let (write, read) = socket.split();
    let pong = Notify::new();
    let ended = tokio::select! {
        ended = read_events(read, &pong, sink) => ended,
        ended = write_requests(write, outgoing, &pong, &shared.hurry, timing) => ended,
    };
    ended.err().unwrap_or(AgentError::Unreachable("closed"))
}

async fn read_events(
    mut socket: SplitStream<Socket>,
    pong: &Notify,
    sink: &impl Fn(LinkEvent),
) -> Result<(), AgentError> {
    while let Some(message) = receive(&mut socket, "message", || pong.notify_one()).await? {
        if let StreamMessage::Event(event) = message {
            sink(LinkEvent::Event(event));
        }
    }
    Ok(())
}

/// 写出请求；隔一会儿确认对方还在，它不声不响地消失（拔网线、睡眠）时尽快发现。
async fn write_requests(
    mut socket: SplitSink<Socket, Message>,
    mut requests: mpsc::Receiver<Outgoing>,
    pong: &Notify,
    hurry: &Notify,
    timing: &Timing,
) -> Result<(), AgentError> {
    async fn write(socket: &mut SplitSink<Socket, Message>, message: Message) -> Result<(), AgentError> {
        let written = timeout(WRITE_LIMIT, socket.send(message)).await;
        written.map_err(|_| AgentError::Unreachable("timed out"))?.map_err(|error| closed(&error))
    }
    // 等着回应时是最后期限，否则是下一次确认的时间。
    let mut next = Instant::now() + timing.check;
    let mut is_asking = false;
    loop {
        tokio::select! {
            request = requests.recv() => {
                let Some(Outgoing { message, written }) = request else { return Ok(()) };
                let result = write(&mut socket, message).await;
                // 问的人可能已经不等了。
                let _ = written.send(result.clone());
                result?;
                continue;
            }
            () = pong.notified() => {
                is_asking = false;
                next = Instant::now() + timing.check;
                continue;
            }
            () = hurry.notified(), if !is_asking => {}
            () = sleep_until(next) => {
                if is_asking {
                    return Err(AgentError::Unreachable("no answer"));
                }
            }
        }
        write(&mut socket, Message::Ping(Default::default())).await?;
        is_asking = true;
        next = Instant::now() + timing.patience;
    }
}
