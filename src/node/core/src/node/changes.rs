//! Hub 上"哪些东西变了"的订阅，在这台设备上只保持一条流。
//!
//! 几个窗口各自订阅的话，每一条流都占 Hub 给这台设备的一个并发名额。这里订阅一次，分发给界面的各个窗口
//!（`StatusService/WatchChanges` 的本机实现）与 Node 自己（设置变了就重读镜像，不用轮询）。
//!
//! 变更只说明"变了"，不含内容。断开后从最后的游标接上；接不上时告诉订阅者整体重读。

use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_contract::hub::{Change, WatchChangesResponse};
use connectrpc::{ConnectError, ErrorCode};
use futures::future::BoxFuture;
use futures::stream::{BoxStream, Stream, StreamExt};
use tokio::sync::{broadcast, watch};
use tokio_stream::wrappers::BroadcastStream;
use tokio_stream::wrappers::errors::BroadcastStreamRecvError;
use tokio_util::sync::CancellationToken;

/// 订阅者跟不上时至多攒这么多条，再多就让它整体重读。
const BUFFER: usize = 64;
const FIRST_RETRY: Duration = Duration::from_secs(1);
const LAST_RETRY: Duration = Duration::from_secs(30);

pub type ChangeStream = BoxStream<'static, Result<WatchChangesResponse, ConnectError>>;

/// 到 Hub 的那条流（`StatusService/WatchChanges`）。
pub trait ChangeSource: Send + Sync + 'static {
    fn watch(&self, cursor: String) -> BoxFuture<'static, Result<ChangeStream, ConnectError>>;
}

/// 一次变更通知。
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ChangeUpdate {
    pub changes: Arc<[Change]>,
    pub next_cursor: String,
    /// 中间漏了一段（或刚连上 Hub）：正在显示的内容整体重读。
    pub reset_required: bool,
}

impl ChangeUpdate {
    fn reset(next_cursor: String) -> Self {
        Self { changes: Arc::default(), next_cursor, reset_required: true }
    }

    pub fn to_message(&self) -> WatchChangesResponse {
        WatchChangesResponse {
            changes: self.changes.to_vec(),
            next_cursor: self.next_cursor.clone(),
            reset_required: self.reset_required,
            ..Default::default()
        }
    }
}

#[derive(Clone)]
pub struct ChangeFeed {
    shared: Arc<Shared>,
}

struct Shared {
    /// 最后处理到的游标；还没有连上过 Hub 时为空。发布与订阅都在这把锁里做，订阅者不会漏掉中间的一条。
    cursor: Mutex<String>,
    sender: broadcast::Sender<ChangeUpdate>,
}

impl Default for ChangeFeed {
    fn default() -> Self {
        Self::new()
    }
}

impl ChangeFeed {
    pub fn new() -> Self {
        Self { shared: Arc::new(Shared { cursor: Mutex::default(), sender: broadcast::Sender::new(BUFFER) }) }
    }

    /// 先给出一条当前的位置，之后每有变更给一条。`cursor` 是订阅者上次拿到的游标，对不上现在的就要整体重读。
    pub fn subscribe(&self, cursor: &str) -> impl Stream<Item = ChangeUpdate> + Send + 'static {
        let (current, receiver) = {
            let current = self.shared.cursor.lock().unwrap();
            (current.clone(), self.shared.sender.subscribe())
        };
        let first = ChangeUpdate {
            reset_required: !cursor.is_empty() && cursor != current,
            next_cursor: current,
            changes: Arc::default(),
        };
        let shared = self.shared.clone();
        futures::stream::once(std::future::ready(first)).chain(BroadcastStream::new(receiver).map(move |item| {
            item.unwrap_or_else(|BroadcastStreamRecvError::Lagged(_)| {
                ChangeUpdate::reset(shared.cursor.lock().unwrap().clone())
            })
        }))
    }

    /// 保持到 Hub 的订阅，直到取消。`connected` 为真时才连接。
    pub async fn run(
        &self,
        source: Arc<dyn ChangeSource>,
        mut connected: watch::Receiver<bool>,
        cancel: CancellationToken,
    ) {
        let mut retry = FIRST_RETRY;
        loop {
            let ready = tokio::select! {
                () = cancel.cancelled() => return,
                ready = connected.wait_for(|connected| *connected) => ready.is_ok(),
            };
            if !ready {
                return;
            }
            let received = tokio::select! {
                () = cancel.cancelled() => return,
                received = self.follow(source.as_ref()) => received,
            };
            retry = if received { FIRST_RETRY } else { (retry * 2).min(LAST_RETRY) };
            tokio::select! {
                () = cancel.cancelled() => return,
                () = tokio::time::sleep(retry) => {}
                // 连接断了：等它恢复，恢复后不再等退避。
                _ = connected.wait_for(|connected| !*connected) => {}
            }
        }
    }

    /// 跟着一条流读到它结束。返回有没有读到过东西。
    async fn follow(&self, source: &dyn ChangeSource) -> bool {
        let cursor = self.shared.cursor.lock().unwrap().clone();
        let mut stream = match source.watch(cursor.clone()).await {
            Ok(stream) => stream,
            Err(error) => {
                self.stream_failed(&error);
                return false;
            }
        };
        let mut received = false;
        // 第一次连上（或游标作废之后重新连上）：在这之前读到的内容可能已经过时。
        let mut starting_over = cursor.is_empty();
        while let Some(item) = stream.next().await {
            match item {
                Ok(message) => {
                    received = true;
                    self.publish(ChangeUpdate {
                        changes: message.changes.into(),
                        next_cursor: message.next_cursor,
                        reset_required: message.reset_required || std::mem::take(&mut starting_over),
                    });
                }
                Err(error) => {
                    self.stream_failed(&error);
                    break;
                }
            }
        }
        received
    }

    fn stream_failed(&self, error: &ConnectError) {
        tracing::debug!(code = error.code.as_str(), "change feed interrupted");
        // 游标不被接受（换过数据库）：从当前位置重新开始。
        if error.code == ErrorCode::InvalidArgument {
            self.shared.cursor.lock().unwrap().clear();
        }
    }

    fn publish(&self, update: ChangeUpdate) {
        let mut cursor = self.shared.cursor.lock().unwrap();
        cursor.clone_from(&update.next_cursor);
        // 没有变更的那一条只用来推进游标。
        if update.reset_required || !update.changes.is_empty() {
            // 没有订阅者时返回错误，不要紧。
            let _ = self.shared.sender.send(update);
        }
    }
}

#[cfg(test)]
mod tests {
    use std::collections::VecDeque;

    use amai_contract::hub::ChangeKind;
    use futures::channel::mpsc;

    use super::*;

    type Item = Result<WatchChangesResponse, ConnectError>;

    /// 每次订阅按次序取一条准备好的流，并记下用的游标。
    #[derive(Default)]
    struct ScriptedSource {
        streams: Mutex<VecDeque<Result<mpsc::UnboundedReceiver<Item>, ConnectError>>>,
        cursors: Mutex<Vec<String>>,
    }

    impl ScriptedSource {
        fn push(&self) -> mpsc::UnboundedSender<Item> {
            let (sender, receiver) = mpsc::unbounded();
            self.streams.lock().unwrap().push_back(Ok(receiver));
            sender
        }
    }

    impl ChangeSource for ScriptedSource {
        fn watch(&self, cursor: String) -> BoxFuture<'static, Result<ChangeStream, ConnectError>> {
            self.cursors.lock().unwrap().push(cursor);
            let next = self.streams.lock().unwrap().pop_front();
            Box::pin(async move {
                match next {
                    Some(Ok(receiver)) => Ok(receiver.boxed()),
                    Some(Err(error)) => Err(error),
                    None => std::future::pending().await,
                }
            })
        }
    }

    fn message(cursor: &str, ids: &[&str]) -> WatchChangesResponse {
        let changes = ids
            .iter()
            .map(|id| Change { kind: ChangeKind::Memory.into(), id: (*id).into(), ..Default::default() })
            .collect();
        WatchChangesResponse { changes, next_cursor: cursor.into(), ..Default::default() }
    }

    struct Harness {
        feed: ChangeFeed,
        source: Arc<ScriptedSource>,
        connected: watch::Sender<bool>,
        cancel: CancellationToken,
        task: tokio::task::JoinHandle<()>,
    }

    impl Harness {
        fn start(source: ScriptedSource, connected: bool) -> Self {
            let feed = ChangeFeed::new();
            let source = Arc::new(source);
            let (sender, receiver) = watch::channel(connected);
            let cancel = CancellationToken::new();
            let task = tokio::spawn({
                let (feed, source, cancel) = (feed.clone(), source.clone(), cancel.clone());
                async move { feed.run(source, receiver, cancel).await }
            });
            Self { feed, source, connected: sender, cancel, task }
        }

        async fn stop(self) {
            self.cancel.cancel();
            self.task.await.unwrap();
        }
    }

    fn ids(update: &ChangeUpdate) -> Vec<&str> {
        update.changes.iter().map(|change| change.id.as_str()).collect()
    }

    #[tokio::test(start_paused = true)]
    async fn every_subscriber_gets_the_changes_from_a_single_stream() {
        let source = ScriptedSource::default();
        let hub = source.push();
        let harness = Harness::start(source, true);
        let mut first = Box::pin(harness.feed.subscribe(""));
        let mut second = Box::pin(harness.feed.subscribe(""));
        assert_eq!(first.next().await.unwrap(), ChangeUpdate::default());
        assert_eq!(second.next().await.unwrap(), ChangeUpdate::default());

        // 连上：之前读到的都要重读。
        hub.unbounded_send(Ok(message("c1", &[]))).unwrap();
        assert_eq!(first.next().await.unwrap(), ChangeUpdate::reset("c1".into()));
        hub.unbounded_send(Ok(message("c2", &["m1", "m2"]))).unwrap();
        for subscriber in [&mut first, &mut second] {
            let update = loop {
                let update = subscriber.next().await.unwrap();
                if !update.reset_required {
                    break update;
                }
            };
            assert_eq!(ids(&update), ["m1", "m2"]);
            assert_eq!(update.next_cursor, "c2");
        }
        assert_eq!(*harness.source.cursors.lock().unwrap(), [""]);

        // 后来的订阅者：游标对得上就接着用，对不上要重读。
        assert!(!Box::pin(harness.feed.subscribe("c2")).next().await.unwrap().reset_required);
        assert!(Box::pin(harness.feed.subscribe("c1")).next().await.unwrap().reset_required);
        harness.stop().await;
    }

    #[tokio::test(start_paused = true)]
    async fn an_interrupted_stream_resumes_from_the_last_cursor() {
        let source = ScriptedSource::default();
        let (one, two) = (source.push(), source.push());
        let harness = Harness::start(source, true);
        let mut updates = Box::pin(harness.feed.subscribe("").skip(1));
        one.unbounded_send(Ok(message("c1", &["m1"]))).unwrap();
        assert!(updates.next().await.unwrap().reset_required);
        one.unbounded_send(Err(ConnectError::unavailable("gone"))).unwrap();
        drop(one);
        two.unbounded_send(Ok(message("c3", &["m2"]))).unwrap();
        let update = updates.next().await.unwrap();
        assert_eq!((ids(&update), update.reset_required), (vec!["m2"], false));
        assert_eq!(*harness.source.cursors.lock().unwrap(), ["", "c1"]);
        harness.stop().await;
    }

    #[tokio::test(start_paused = true)]
    async fn a_rejected_cursor_starts_over() {
        let source = ScriptedSource::default();
        let one = source.push();
        source.streams.lock().unwrap().push_back(Err(ConnectError::invalid_argument("bad cursor")));
        let three = source.push();
        let harness = Harness::start(source, true);
        let mut updates = Box::pin(harness.feed.subscribe("").skip(1));
        one.unbounded_send(Ok(message("old", &[]))).unwrap();
        assert!(updates.next().await.unwrap().reset_required);
        drop(one);
        three.unbounded_send(Ok(message("new", &[]))).unwrap();
        assert_eq!(updates.next().await.unwrap(), ChangeUpdate::reset("new".into()));
        assert_eq!(*harness.source.cursors.lock().unwrap(), ["", "old", ""]);
        harness.stop().await;
    }

    #[tokio::test(start_paused = true)]
    async fn nothing_is_requested_while_the_hub_is_away_and_recovery_does_not_wait() {
        let source = ScriptedSource::default();
        for _ in 0..6 {
            source.streams.lock().unwrap().push_back(Err(ConnectError::unavailable("down")));
        }
        let hub = source.push();
        let harness = Harness::start(source, false);
        tokio::time::sleep(Duration::from_secs(600)).await;
        assert!(harness.source.cursors.lock().unwrap().is_empty());

        harness.connected.send(true).unwrap();
        tokio::time::sleep(Duration::from_secs(20)).await;
        let attempts = harness.source.cursors.lock().unwrap().len();
        assert!((3..=6).contains(&attempts), "{attempts}");
        // 连接断开再恢复：马上重试，不等剩下的退避。
        harness.connected.send(false).unwrap();
        tokio::time::sleep(Duration::from_millis(1)).await;
        for _ in 0..10 {
            harness.connected.send(true).unwrap();
            tokio::time::sleep(Duration::from_millis(1)).await;
            harness.connected.send(false).unwrap();
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
        harness.connected.send(true).unwrap();
        let mut updates = Box::pin(harness.feed.subscribe("").skip(1));
        hub.unbounded_send(Ok(message("c1", &[]))).unwrap();
        assert_eq!(updates.next().await.unwrap().next_cursor, "c1");
        harness.stop().await;
    }

    #[tokio::test(start_paused = true)]
    async fn a_slow_subscriber_is_told_to_reload() {
        let source = ScriptedSource::default();
        let hub = source.push();
        let harness = Harness::start(source, true);
        let mut slow = Box::pin(harness.feed.subscribe(""));
        for index in 0..(BUFFER * 3) {
            hub.unbounded_send(Ok(message(&format!("c{index}"), &["m"]))).unwrap();
        }
        tokio::time::sleep(Duration::from_secs(1)).await;
        assert!(!slow.next().await.unwrap().reset_required);
        let update = slow.next().await.unwrap();
        assert!(update.reset_required);
        assert_eq!(update.next_cursor, format!("c{}", BUFFER * 3 - 1));
        harness.stop().await;
    }
}
