//! 入库的整条路：排队、写盘、上传、删除的先后、停止。

use std::path::Path;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::time::Duration;

use amai_contract::hub::SubmitResponse;
use amai_contract::hub::stream_record::Body;
use tokio::time::timeout;

use super::super::pipeline::{IngestOptions, IngestPipeline, Stopped};
use super::super::set_aside::OutboxLocation;
use super::super::store::Limits;
use super::super::{EraseError, OutboxError, PurgeDevice, PurgeFailed};
use super::hub::{Call, FakeHub, accept};
use super::set_aside::{HUB, fill, open, paths, remote};
use super::*;
use crate::seal::deferred::RecognitionQueue;

const SECOND: Duration = Duration::from_secs(1);

struct Fixture {
    root: tempfile::TempDir,
    hub: Arc<FakeHub>,
    /// 设备上的其他副本清掉过的时间段。
    purged: Arc<Mutex<Vec<TimeRange>>>,
    is_purge_failing: Arc<AtomicBool>,
}

impl Fixture {
    fn new() -> Self {
        Self {
            root: tempfile::tempdir().unwrap(),
            hub: Arc::default(),
            purged: Arc::default(),
            is_purge_failing: Arc::default(),
        }
    }

    fn location(&self, device: &str) -> OutboxLocation {
        OutboxLocation::remote(&paths(self.root.path()), &remote(HUB, device)).unwrap()
    }

    async fn open(&self) -> IngestPipeline {
        let (purged, is_failing) = (self.purged.clone(), self.is_purge_failing.clone());
        let purge: PurgeDevice = Arc::new(move |range| {
            let (purged, is_failing) = (purged.clone(), is_failing.clone());
            Box::pin(async move {
                if is_failing.load(Ordering::SeqCst) {
                    return Err(PurgeFailed);
                }
                purged.lock().unwrap().push(range);
                Ok(())
            })
        });
        let (options, clock) = (IngestOptions::new("macos"), Arc::new(TokioClock::new()));
        IngestPipeline::open(self.location("dev-1"), self.hub.clone(), purge, options, clock).await.unwrap()
    }
}

async fn until(what: &str, is_true: impl AsyncFn() -> bool) {
    let waiting = async {
        while !is_true().await {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    };
    timeout(Duration::from_secs(600), waiting).await.unwrap_or_else(|_| panic!("never happened: {what}"));
}

async fn is_empty(pipeline: &IngestPipeline) -> bool {
    pipeline.status().await.unwrap().records() == 0
}

/// 一直占着发件箱，到放行为止。
fn hold(pipeline: &IngestPipeline) -> mpsc::Sender<()> {
    let (release, released) = mpsc::channel::<()>();
    let (held, is_held) = mpsc::channel();
    let outbox = pipeline.outbox().clone();
    std::thread::spawn(move || {
        let _store = outbox.lock();
        held.send(()).unwrap();
        let _ = released.recv();
    });
    is_held.recv().unwrap();
    release
}

#[tokio::test(start_paused = true)]
async fn batches_are_kept_in_order_and_delivered_once_uploading_starts() {
    let fixture = Fixture::new();
    let pipeline = fixture.open().await;
    for n in 1..=40 {
        pipeline.submit(batch(n, i64::from(n))).await.unwrap();
    }
    pipeline.flush().await.unwrap();
    let status = pipeline.status().await.unwrap();
    assert_eq!((status.pending(), status.last_seq, status.oldest), (40, 40, Some(at(1))));
    // 还没有开始上传。
    assert_eq!(fixture.hub.take_calls(), []);

    pipeline.start();
    pipeline.start();
    until("everything is delivered", async || is_empty(&pipeline).await).await;
    pipeline.submit(batch(41, 41)).await.unwrap();
    until("the last one is delivered", async || fixture.hub.accepted_ids().len() == 41).await;
    let order: Vec<_> =
        fixture.hub.state().requests.iter().flat_map(|request| &request.records).map(|r| r.seq).collect();
    assert_eq!(order, (1..=41).collect::<Vec<_>>());
    let statistics = pipeline.statistics();
    assert_eq!((statistics.written, statistics.upload.stored, statistics.failed), (41, 41, 0));
    assert!(pipeline.status().await.unwrap().last_accepted.is_some());
    pipeline.stop().await;
}

/// Hub 启动要一会儿：在那之前不去试，采到的照常写进发件箱。
#[tokio::test(start_paused = true)]
async fn nothing_is_tried_before_the_hub_is_ready() {
    let fixture = Fixture::new();
    let pipeline = fixture.open().await;
    let (ready, is_ready) = tokio::sync::oneshot::channel::<()>();
    pipeline.start_after(async { is_ready.await.unwrap() });
    pipeline.submit(batch(1, 1)).await.unwrap();
    pipeline.retry_now();
    tokio::time::sleep(Duration::from_secs(600)).await;
    assert_eq!(pipeline.status().await.unwrap().pending(), 1);
    assert_eq!((fixture.hub.take_calls(), pipeline.statistics().upload.failures), (vec![], 0));

    ready.send(()).unwrap();
    until("the batch is delivered", async || is_empty(&pipeline).await).await;
    pipeline.stop().await;

    // 一直没有就绪时也停得下来。
    let pipeline = fixture.open().await;
    pipeline.start_after(std::future::pending());
    timeout(SECOND, pipeline.stop()).await.unwrap();
}

/// 用真的时间：有阻塞的操作在进行时，虚拟的时间不会前进。
#[tokio::test]
async fn a_full_queue_makes_the_sender_wait_and_stopping_writes_what_is_queued() {
    let fixture = Fixture::new();
    let pipeline = Arc::new(fixture.open().await);
    let release = hold(&pipeline);
    let sender = tokio::spawn({
        let pipeline = pipeline.clone();
        async move {
            for n in 1..=20 {
                pipeline.submit(batch(n, i64::from(n))).await.unwrap();
            }
        }
    });
    tokio::time::sleep(SECOND / 5).await;
    assert!(!sender.is_finished());
    release.send(()).unwrap();
    sender.await.unwrap();
    pipeline.stop().await;
    pipeline.stop().await;
    assert_eq!(pipeline.submit(batch(21, 21)).await, Err(Stopped));
    assert_eq!(pipeline.status().await.unwrap().batches, 20);
}

#[tokio::test(start_paused = true)]
async fn batches_that_cannot_be_written_are_counted_and_do_not_stop_the_rest() {
    let fixture = Fixture::new();
    let pipeline = fixture.open().await;
    pipeline.outbox().lock().before_commit = Some(Box::new(|| Err(OutboxError::Database(13))));
    pipeline.submit(batch(1, 1)).await.unwrap();
    pipeline.flush().await.unwrap();
    pipeline.outbox().lock().before_commit = None;
    pipeline.submit(batch(2, 2)).await.unwrap();
    pipeline.flush().await.unwrap();
    let statistics = pipeline.statistics();
    assert_eq!((statistics.written, statistics.failed), (1, 1));
    assert_eq!(pipeline.status().await.unwrap().batches, 1);
}

#[tokio::test(start_paused = true)]
async fn a_deletion_starts_with_the_device_and_ends_with_the_hub() {
    let fixture = Fixture::new();
    fill(&open(&fixture.location("dev-old"), Limits::default()), 1..=3);
    let pipeline = fixture.open().await;
    pipeline.submit(batch(11, 10)).await.unwrap();
    pipeline.flush().await.unwrap();

    // 原始缓冲没有清干净：别处都没有动，Hub 也没有。
    fixture.is_purge_failing.store(true, Ordering::SeqCst);
    let failed = pipeline.erase(range(0, 60), async { Ok::<_, ()>(()) }).await;
    assert_eq!(failed, Err(EraseError::Device(PurgeFailed)));
    assert_eq!(pipeline.status().await.unwrap().batches, 1);
    assert_eq!(pipeline.set_aside().await.unwrap()[0].records, 3);
    assert_eq!(pipeline.statistics().upload.hub_erases, 0);

    fixture.is_purge_failing.store(false, Ordering::SeqCst);
    let (outbox, purged) = (pipeline.outbox().clone(), fixture.purged.clone());
    let on_hub = async move {
        // 轮到 Hub 时，这台设备上的都已经清掉了。
        let status = outbox.status().unwrap();
        Ok::<_, ()>((status.batches, status.pending_erases, purged.lock().unwrap().len()))
    };
    assert_eq!(pipeline.erase(range(0, 60), on_hub).await, Ok((0, 1, 1)));
    let status = pipeline.status().await.unwrap();
    assert_eq!((status.pending(), status.pending_erases), (0, 0));
    assert_eq!(pipeline.set_aside().await.unwrap()[0].records, 1);
    // 封装得晚、现在才交来的，落在删除过的时间段里：不写。
    pipeline.submit(batch(12, 20)).await.unwrap();
    pipeline.flush().await.unwrap();
    assert_eq!((pipeline.statistics().erased, pipeline.status().await.unwrap().batches), (1, 0));
}

#[tokio::test(start_paused = true)]
async fn a_deletion_is_finished_even_when_nobody_waits_for_it() {
    let fixture = Fixture::new();
    let pipeline = fixture.open().await;
    pipeline.submit(batch(1, 1)).await.unwrap();
    pipeline.flush().await.unwrap();
    let is_erased = Arc::new(AtomicBool::new(false));
    let on_hub = {
        let is_erased = is_erased.clone();
        async move {
            tokio::time::sleep(SECOND).await;
            is_erased.store(true, Ordering::SeqCst);
            Ok::<_, ()>(())
        }
    };
    assert!(timeout(SECOND / 2, pipeline.erase(range(0, 60), on_hub)).await.is_err());
    until("the hub deleted it", async || is_erased.load(Ordering::SeqCst)).await;
    until("it is marked as done", async || pipeline.status().await.unwrap().pending_erases == 0).await;
}

#[tokio::test(start_paused = true)]
async fn a_deletion_cut_off_by_stopping_comes_first_after_the_restart() {
    let fixture = Fixture::new();
    let pipeline = Arc::new(fixture.open().await);
    pipeline.start();
    let erasing = tokio::spawn({
        let pipeline = pipeline.clone();
        async move { pipeline.erase(range(0, 60), std::future::pending::<Result<(), ()>>()).await }
    });
    until("it waits for the hub", async || pipeline.status().await.unwrap().pending_erases == 1).await;
    pipeline.submit(batch(1, 100)).await.unwrap();
    timeout(SECOND, pipeline.stop()).await.expect("stopping does not wait for the hub");
    assert_eq!(erasing.await.unwrap(), Err(EraseError::Stopped));
    drop(pipeline);

    fixture.hub.take_calls();
    let pipeline = fixture.open().await;
    pipeline.start();
    until("everything is delivered", async || is_empty(&pipeline).await).await;
    assert_eq!(fixture.hub.take_calls()[0], Call::Erase(range(0, 60)));
    assert_eq!(fixture.hub.accepted_ids(), ids(1..=1));
    pipeline.stop().await;
}

/// 重新配对之后：以前的身份欠着的删除先做，它没送到的内容等用户确认。
#[tokio::test(start_paused = true)]
async fn an_earlier_identity_leaves_its_deletions_and_its_records_to_the_current_one() {
    let fixture = Fixture::new();
    {
        let old = open(&fixture.location("dev-old"), Limits::default());
        fill(&old, 1..=4);
        old.erase(range(0, 40)).unwrap();
    }
    let pipeline = fixture.open().await;
    pipeline.submit(batch(5, 500)).await.unwrap();
    pipeline.flush().await.unwrap();
    pipeline.start();
    until("everything is delivered", async || is_empty(&pipeline).await).await;
    let calls = fixture.hub.take_calls();
    assert_eq!(calls[0], Call::Erase(range(0, 40)));
    assert!(!calls[1..].iter().any(|call| matches!(call, Call::Erase(_))));
    assert_eq!(fixture.hub.accepted_ids(), ids(5..=5));

    let id = pipeline.set_aside().await.unwrap().remove(0).id;
    let recovered = pipeline.recover(id).await;
    assert_eq!((recovered.records, recovered.is_complete), (3, true));
    until("they are delivered", async || fixture.hub.accepted_ids().len() == 4).await;
    assert_eq!(fixture.hub.accepted_ids(), ids(2..=5));
    assert_eq!(pipeline.set_aside().await.unwrap(), []);
    pipeline.stop().await;
}

/// 别处删除的时间段（墓碑）在这台设备上同样清掉，包括没有在用的发件箱。
#[tokio::test(start_paused = true)]
async fn a_tombstone_clears_every_copy_on_the_device() {
    let fixture = Fixture::new();
    fill(&open(&fixture.location("dev-old"), Limits::default()), 1..=4);
    let pipeline = fixture.open().await;
    fixture.hub.answer(|hub, request| {
        Ok(SubmitResponse { tombstones: vec![tombstone(1, range(0, 70))], ..accept(hub, request) })
    });
    pipeline.start();
    until("the tombstone arrives", async || pipeline.statistics().upload.tombstones == 1).await;
    assert_eq!(*fixture.purged.lock().unwrap(), [range(0, 70)]);
    assert_eq!(pipeline.set_aside().await.unwrap()[0].records, 2);
    pipeline.stop().await;
}

#[tokio::test(start_paused = true)]
async fn postponed_recognitions_are_handed_out_and_their_results_delivered() {
    let fixture = Fixture::new();
    let pipeline = fixture.open().await;
    let (leader, follower) = (surface_id(1, 1), surface_id(2, 1));
    pipeline.submit(batch_of(1, 10, vec![deferred_surface(leader, None)])).await.unwrap();
    pipeline.submit(batch_of(2, 20, vec![deferred_surface(follower, Some(leader))])).await.unwrap();
    pipeline.flush().await.unwrap();
    pipeline.start();
    until("the batches are delivered", async || is_empty(&pipeline).await).await;

    let tasks = pipeline.pending(10).await.unwrap();
    assert_eq!(tasks.len(), 1);
    assert_eq!(tasks[0].targets.iter().map(|target| target.surface_id).collect::<Vec<_>>(), [leader, follower]);
    let now = pipeline.outbox().now();
    pipeline.postpone(leader, 1, now + 2 * SECOND).await.unwrap();
    assert!(pipeline.pending(10).await.unwrap().is_empty());
    tokio::time::sleep(3 * SECOND).await;
    assert_eq!(pipeline.pending(10).await.unwrap()[0].attempts, 1);

    let results = vec![completion(leader, "later"), completion(follower, "later")];
    pipeline.complete(results.clone()).await.unwrap();
    until("the results are delivered", async || fixture.hub.accepted_ids().len() == 4).await;
    let accepted = fixture.hub.state().accepted.clone();
    let texts = accepted.iter().filter_map(|body| match body {
        Body::Recognition(completion) => Some(completion.text.blocks[0].text.as_str()),
        _ => None,
    });
    assert_eq!(texts.collect::<Vec<_>>(), ["later", "later"]);
    // 做完的不再等，也不会写第二遍。
    assert!(pipeline.pending(10).await.unwrap().is_empty());
    pipeline.complete(results).await.unwrap();
    assert!(is_empty(&pipeline).await);
    pipeline.stop().await;
}

#[tokio::test(start_paused = true)]
async fn dropping_the_pipeline_ends_its_work_and_closes_the_outbox() {
    let fixture = Fixture::new();
    let pipeline = fixture.open().await;
    pipeline.start();
    pipeline.submit(batch(1, 1)).await.unwrap();
    let outbox = Arc::downgrade(pipeline.outbox());
    drop(pipeline);
    until("the outbox is closed", async || outbox.upgrade().is_none()).await;
    assert_eq!(fixture.open().await.status().await.unwrap().last_seq, 1);
}

#[tokio::test]
async fn an_outbox_that_cannot_be_opened_is_an_error() {
    let fixture = Fixture::new();
    let directory = fixture.location("dev-1").directory;
    std::fs::create_dir_all(directory.parent().unwrap()).unwrap();
    // 该是目录的地方是一个文件。
    std::fs::write(&directory, "").unwrap();
    let purge: PurgeDevice = Arc::new(|_| Box::pin(std::future::ready(Ok(()))));
    let (options, clock) = (IngestOptions::new("macos"), Arc::new(TokioClock::new()));
    let opened = IngestPipeline::open(fixture.location("dev-1"), fixture.hub, purge, options, clock).await;
    assert!(matches!(opened.err(), Some(OutboxError::File(_))));
    assert!(Path::new(&directory).is_file());
}
