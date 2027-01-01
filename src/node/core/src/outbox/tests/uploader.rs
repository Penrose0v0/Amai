//! 上传器：每种结论与故障的处理、与删除的先后、节奏、停止。

use std::collections::HashSet;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use amai_contract::hub::record_result::Disposition;
use amai_contract::hub::{RecordResult, SubmitResponse, stream_record::Body};
use connectrpc::ErrorCode;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

use super::super::records::RecordKind;
use super::super::store::{Limits, Outbox, Settlement, Verdict};
use super::super::uploader::{Round, Uploader};
use super::super::{EraseError, OutboxError, PurgeDevice, PurgeFailed, TimeRange, TransportError, UploadOptions};
use super::hub::{Call, FakeHub, accept, all, call_error, result, unavailable};
use super::*;

const MINUTE: Duration = Duration::from_secs(60);

struct Fixture {
    outbox: Arc<Outbox>,
    hub: Arc<FakeHub>,
    uploader: Arc<Uploader>,
    stop: CancellationToken,
    /// 墓碑让这台设备清掉的时间段。
    purged: Arc<Mutex<Vec<TimeRange>>>,
    is_purge_failing: Arc<AtomicBool>,
    _directory: tempfile::TempDir,
}

fn fixture() -> Fixture {
    let directory = tempfile::tempdir().unwrap();
    let outbox = Outbox::open(directory.path(), "macos", Limits::default(), Arc::new(TokioClock::new())).unwrap();
    let outbox = Arc::new(outbox);
    let hub = Arc::new(FakeHub::default());
    let (purged, is_purge_failing) = (Arc::<Mutex<Vec<_>>>::default(), Arc::<AtomicBool>::default());
    let purge: PurgeDevice = {
        let (purged, is_failing) = (purged.clone(), is_purge_failing.clone());
        Arc::new(move |range| {
            let result = if is_failing.load(Ordering::SeqCst) { Err(PurgeFailed) } else { Ok(()) };
            if result.is_ok() {
                purged.lock().unwrap().push(range);
            }
            Box::pin(std::future::ready(result))
        })
    };
    let stop = CancellationToken::new();
    let uploader = Uploader::new(outbox.clone(), hub.clone(), purge, UploadOptions::default(), stop.clone());
    Fixture { outbox, hub, uploader: Arc::new(uploader), stop, purged, is_purge_failing, _directory: directory }
}

impl Fixture {
    fn append(&self, batches: impl IntoIterator<Item = SealedBatch>) {
        for batch in batches {
            assert!(self.outbox.append(&batch).unwrap());
        }
    }

    fn pending(&self) -> u64 {
        self.outbox.status().unwrap().pending()
    }

    /// 一轮接一轮，到没有可以马上发的为止。
    async fn drain(&self) -> Round {
        for _ in 0..100 {
            let round = self.uploader.run_once().await;
            if round != Round::Again {
                return round;
            }
        }
        panic!("the uploader never came to rest");
    }

    /// 接下来的每一次 `Submit` 都这样答复每一条记录。
    fn answer_each(&self, times: usize, answer: impl Fn(i64) -> RecordResult + Clone + Send + 'static) {
        for _ in 0..times {
            let answer = answer.clone();
            self.hub.answer(move |_, request| {
                let results = request.records.iter().map(|record| answer(record.seq)).collect();
                Ok(SubmitResponse { results, ..Default::default() })
            });
        }
    }
}

fn submits(calls: &[Call]) -> usize {
    calls.iter().filter(|call| matches!(call, Call::Submit(_))).count()
}

/// 退避的等待；不是退避时失败。
fn backoff(round: Round) -> Duration {
    match round {
        Round::BackOff(wait) => wait,
        other => panic!("expected a backoff, got {other:?}"),
    }
}

fn idle(round: Round) -> Duration {
    match round {
        Round::Idle(wait) => wait,
        other => panic!("expected to be idle, got {other:?}"),
    }
}

#[tokio::test(start_paused = true)]
async fn everything_arrives_exactly_once_when_responses_are_lost() {
    let fixture = fixture();
    fixture.append((1..=40).map(|n| batch(n, i64::from(n))));
    // 第一次 Hub 收下了，答复没有回来；第二次请求没有到。
    fixture.hub.answer(|hub, request| {
        accept(hub, request);
        Err(unavailable())
    });
    fixture.hub.answer(|_, _| Err(unavailable()));
    backoff(fixture.uploader.run_once().await);
    backoff(fixture.uploader.run_once().await);
    assert_eq!(fixture.pending(), 40);
    fixture.append((41..=50).map(|n| batch(n, i64::from(n))));

    fixture.drain().await;
    assert_eq!(fixture.pending(), 0);
    assert_eq!(fixture.hub.accepted_ids(), ids(1..=50));
    let statistics = fixture.uploader.statistics();
    assert_eq!((statistics.stored, statistics.duplicates, statistics.failures), (10, 40, 2));
}

#[tokio::test(start_paused = true)]
async fn failures_back_off_up_to_a_limit_and_a_success_starts_over() {
    let fixture = fixture();
    fixture.append([batch(1, 1)]);
    fixture.hub.state().outage = Some(unavailable());
    for _ in 0..12 {
        fixture.hub.answer(|_, _| Err(unavailable()));
    }
    let mut waits = Vec::new();
    for _ in 0..12 {
        waits.push(backoff(fixture.uploader.run_once().await));
    }
    for (n, wait) in waits.iter().enumerate() {
        let full = Duration::from_secs((1 << n).min(300));
        assert!(*wait >= full / 2 && *wait <= full, "failure {n} waits {wait:?}");
    }
    fixture.drain().await;
    fixture.append([batch(2, 2)]);
    fixture.hub.answer(|_, _| Err(unavailable()));
    assert!(backoff(fixture.uploader.run_once().await) <= Duration::from_secs(1));
}

#[tokio::test(start_paused = true)]
async fn a_deletion_the_hub_has_not_done_blocks_every_record() {
    let fixture = fixture();
    fixture.append((1..=4).map(|n| batch(n, i64::from(n))));
    let failed = fixture.uploader.erase(range(2, 3), async { Err::<(), _>("offline") }).await;
    assert_eq!(failed, Err(EraseError::Hub("offline")));
    fixture.hub.state().outage = Some(unavailable());
    backoff(fixture.uploader.run_once().await);
    backoff(fixture.uploader.run_once().await);
    // 只试了删除，一条记录也没有发。
    assert_eq!(fixture.hub.take_calls(), vec![Call::Erase(range(2, 3)); 2]);

    fixture.hub.state().outage = None;
    fixture.drain().await;
    assert_eq!(fixture.hub.take_calls(), [Call::Erase(range(2, 3)), Call::Submit(vec![1, 2, 4])]);
    assert_eq!(fixture.hub.accepted_ids(), [ids(1..=1), ids(4..=4)].concat());
    assert_eq!(fixture.uploader.statistics().hub_erases, 1);
}

#[tokio::test(start_paused = true)]
async fn a_deletion_waits_for_the_request_on_its_way_and_nothing_of_it_follows() {
    let fixture = fixture();
    fixture.append((1..=3).map(|n| batch(n, i64::from(n))));
    let (reached, release) = fixture.hub.hold_next_submit();
    // 这一批到了 Hub，但答复丢了：不删的话，它们之后会重发。
    fixture.hub.answer(|hub, request| {
        accept(hub, request);
        Err(unavailable())
    });
    let uploader = fixture.uploader.clone();
    let round = tokio::spawn(async move { uploader.run_once().await });
    reached.await.unwrap();

    let (uploader, hub) = (fixture.uploader.clone(), fixture.hub.clone());
    let erase = tokio::spawn(async move {
        let on_hub = async {
            // 到这里时那个请求已经结束：Hub 上的删除因此能删到它带去的内容。
            hub.state().accepted.clear();
            Ok::<_, ()>(())
        };
        uploader.erase(range(2, 3), on_hub).await
    });
    tokio::time::sleep(MINUTE).await;
    assert!(!erase.is_finished());
    release.send(()).unwrap();
    backoff(round.await.unwrap());
    erase.await.unwrap().unwrap();

    // 晚到的、落在这段时间里的批次也不写入。
    assert!(!fixture.outbox.append(&batch(9, 2)).unwrap());
    fixture.append([batch(5, 5)]);
    fixture.drain().await;
    assert_eq!(fixture.hub.accepted_ids(), [ids(1..=1), ids(5..=5)].concat());
    let gap = fixture.hub.state().accepted.iter().find_map(|body| match body {
        Body::Gap(gap) => Some((gap.seq_from, gap.seq_to, gap.reason.clone())),
        _ => None,
    });
    assert_eq!(gap, Some((2, 3, "erased".into())));
}

#[tokio::test(start_paused = true)]
async fn images_are_asked_for_first_and_each_is_sent_once() {
    let fixture = fixture();
    fixture.append([batch_with_image(1, 1, 1), batch_with_image(2, 2, 2), batch_with_image(3, 3, 2)]);
    fixture.hub.state().images.insert(sha256(1));
    fixture.drain().await;
    let calls = fixture.hub.take_calls();
    assert_eq!(
        calls[..4],
        [Call::HasImage(sha256(1)), Call::HasImage(sha256(2)), Call::Upload(sha256(2)), Call::HasImage(sha256(2)),]
    );
    assert_eq!(calls[4..], [Call::Submit(vec![1, 2, 3])]);
    assert_eq!(fixture.outbox.status().unwrap().images, 0);
    assert_eq!(fixture.uploader.statistics().images_uploaded, 1);
}

#[tokio::test(start_paused = true)]
async fn an_image_the_hub_lost_is_sent_again_at_once_but_not_forever() {
    let fixture = fixture();
    fixture.append([batch_with_image(1, 1, 1)]);
    let missing = |seq| RecordResult {
        reason: "missing_blobs".into(),
        missing_blobs: vec![sha256(1)],
        ..result(seq, Disposition::DISPOSITION_RETRY_LATER)
    };
    fixture.answer_each(5, missing);
    let started = Instant::now();
    let wait = idle(fixture.drain().await);
    // 前三次马上重传重发，之后按退避。
    let calls = fixture.hub.take_calls();
    assert_eq!(submits(&calls), 4);
    assert_eq!(calls.iter().filter(|call| **call == Call::HasImage(sha256(1))).count(), 4);
    assert_eq!(started.elapsed(), Duration::ZERO);
    assert!(wait >= Duration::from_secs(4) && wait <= Duration::from_secs(8), "waits {wait:?}");
    tokio::time::sleep(wait).await;
    let wait = idle(fixture.drain().await);
    tokio::time::sleep(wait).await;
    fixture.drain().await;
    assert_eq!(fixture.hub.accepted_ids(), ids(1..=1));
    assert_eq!(fixture.pending(), 0);
}

#[tokio::test(start_paused = true)]
async fn an_image_that_cannot_be_delivered_is_left_out_and_everything_else_arrives() {
    let fixture = fixture();
    let mut two_images = batch_with_image(1, 1, 1);
    two_images.surfaces.push(SealedSurface { image: Some(image(2)), ..surface(surface_id(1, 2), text(&["other"])) });
    fixture.append([two_images, batch_with_image(2, 2, 3), batch_with_image(3, 3, 4)]);
    fixture.hub.state().refused.insert(sha256(1));
    // 第二批的图像文件不见了，第三批的在磁盘上坏了：坏的那份不能发出去。
    let images = fixture.outbox.directory().join("blobs");
    std::fs::remove_file(images.join(sha256(3))).unwrap();
    std::fs::write(images.join(sha256(4)), "something else").unwrap();
    fixture.drain().await;

    assert_eq!(fixture.pending(), 0);
    let hub = fixture.hub.state();
    assert_eq!(hub.images, HashSet::from([sha256(2)]));
    assert!(!hub.calls.contains(&Call::Upload(sha256(4))));
    let mut lost = 0;
    for body in &hub.accepted {
        match body {
            Body::Batch(batch) => {
                assert!(batch.surfaces.iter().all(|surface| !surface.text.blocks.is_empty()));
                let images: Vec<_> = batch.surfaces.iter().filter_map(|surface| surface.image.as_option()).collect();
                let expected = if batch.batch_id == ids(1..=1)[0] { vec![sha256(2)] } else { Vec::new() };
                assert_eq!(images.iter().map(|image| image.sha256.clone()).collect::<Vec<_>>(), expected);
            }
            Body::Gap(gap) => {
                assert_eq!(gap.reason, "failure");
                lost += gap.dropped_images;
            }
            Body::Recognition(_) => panic!("nothing was recognized"),
        }
    }
    assert_eq!(lost, 3);
    drop(hub);
    assert_eq!(fixture.uploader.statistics().images_refused, 3);
}

#[tokio::test(start_paused = true)]
async fn records_without_a_conclusion_stay_and_are_sent_again_later() {
    let fixture = fixture();
    fixture.append((1..=3).map(|n| batch(n, i64::from(n))));
    fixture.hub.answer(|hub, request| {
        let mut response = accept(hub, request);
        // 第二条没有结论，第三条的结论这个版本不认识；另外还有一条没有发过的。
        response.results.remove(1);
        response.results[1].disposition = 99.into();
        response.results.push(result(777, Disposition::DISPOSITION_STORED));
        Ok(response)
    });
    let wait = idle(fixture.drain().await);
    assert_eq!(fixture.pending(), 2);
    assert!(wait >= Duration::from_millis(500) && wait <= Duration::from_secs(1), "waits {wait:?}");
    tokio::time::sleep(Duration::from_secs(1)).await;
    fixture.drain().await;
    assert_eq!(fixture.pending(), 0);
    assert_eq!(fixture.hub.accepted_ids(), ids(1..=3));
}

#[tokio::test(start_paused = true)]
async fn a_record_waits_as_long_as_the_hub_suggests_but_never_without_end() {
    for (suggested, expected) in [(120, 120), (i32::MAX, 3600), (-5, 0)] {
        let fixture = fixture();
        fixture.append([batch(1, 1)]);
        fixture.answer_each(1, move |seq| RecordResult {
            retry_after_seconds: suggested,
            ..result(seq, Disposition::DISPOSITION_RETRY_LATER)
        });
        fixture.drain().await;
        let retry_at = fixture.outbox.next_attempt().unwrap().unwrap();
        let wait = Duration::try_from(retry_at.duration_since(fixture.outbox.now())).unwrap();
        let expected = Duration::from_secs(expected);
        assert!(wait >= expected && wait <= expected.max(Duration::from_secs(1)), "{suggested} waits {wait:?}");
        assert_eq!(fixture.outbox.due(10, 1 << 30).unwrap().len(), 0);
    }
}

#[tokio::test(start_paused = true)]
async fn a_failed_request_waits_as_long_as_the_hub_asks_but_never_without_end() {
    for (suggested, expected) in [(120, 120), (7 * 86400, 3600)] {
        let fixture = fixture();
        fixture.append([batch(1, 1)]);
        let retry_after = Some(Duration::from_secs(suggested));
        fixture.hub.answer(move |_, _| Err(TransportError { retry_after, ..unavailable() }));
        assert_eq!(backoff(fixture.uploader.run_once().await), Duration::from_secs(expected));
    }
}

#[tokio::test(start_paused = true)]
async fn a_rejected_record_does_not_hold_up_the_others() {
    let fixture = fixture();
    fixture.append((1..=3).map(|n| batch(n, i64::from(n))));
    fixture.hub.answer(|hub, request| {
        let mut response = accept(hub, request);
        response.results[0] = RecordResult { reason: "invalid".into(), ..result(1, Disposition::DISPOSITION_REJECTED) };
        response.results[1] = result(2, Disposition::DISPOSITION_DROPPED_TOMBSTONE);
        Ok(response)
    });
    fixture.drain().await;
    let status = fixture.outbox.status().unwrap();
    assert_eq!((status.pending(), status.dead_letters), (0, 1));
    let statistics = fixture.uploader.statistics();
    assert_eq!((statistics.rejected, statistics.dropped_by_tombstone, statistics.stored), (1, 1, 1));
}

#[tokio::test(start_paused = true)]
async fn a_revoked_device_rarely_asks_and_only_a_retry_wakes_it() {
    let fixture = fixture();
    fixture.append([batch(1, 1)]);
    let denied = || call_error(ErrorCode::PermissionDenied);
    fixture.hub.state().outage = Some(denied());
    fixture.hub.answer(move |_, _| Err(denied()));
    fixture.hub.answer(move |_, _| Err(denied()));
    let running = tokio::spawn({
        let uploader = fixture.uploader.clone();
        async move { uploader.run().await }
    });
    let stream = fixture.outbox.stream_id();
    tokio::time::sleep(MINUTE).await;
    assert_eq!(submits(&fixture.hub.take_calls()), 1);
    // 新的记录不让它提前再问；连接恢复时会。
    fixture.append([batch(2, 2)]);
    fixture.uploader.notify();
    tokio::time::sleep(MINUTE).await;
    assert_eq!(submits(&fixture.hub.take_calls()), 0);
    fixture.uploader.retry_now();
    tokio::time::sleep(MINUTE).await;
    assert_eq!(submits(&fixture.hub.take_calls()), 1);
    assert_eq!((fixture.pending(), fixture.outbox.stream_id()), (2, stream));

    tokio::time::sleep(5 * MINUTE).await;
    assert_eq!(fixture.pending(), 0);
    fixture.stop.cancel();
    running.await.unwrap();
}

/// 发了也会一条条退回来：等它更新，其间照常办删除。
#[tokio::test(start_paused = true)]
async fn records_wait_for_a_hub_that_is_too_old_but_deletions_do_not() {
    let fixture = fixture();
    fixture.hub.state().is_outdated = true;
    fixture.append((1..=3).map(|n| batch(n, i64::from(n))));
    let running = tokio::spawn({
        let uploader = fixture.uploader.clone();
        async move { uploader.run().await }
    });
    tokio::time::sleep(10 * MINUTE).await;
    fixture.append([batch(4, 4)]);
    fixture.uploader.notify();
    tokio::time::sleep(MINUTE).await;
    let calls = fixture.hub.take_calls();
    // 只有每分钟一次、不带记录的询问。
    assert!(calls.iter().all(|call| *call == Call::Submit(vec![])), "{calls:?}");
    assert!((10..=13).contains(&calls.len()), "{}", calls.len());

    let failed = fixture.uploader.erase(range(2, 3), async { Err::<(), _>("offline") }).await;
    assert!(failed.is_err());
    tokio::time::sleep(MINUTE).await;
    assert!(fixture.hub.take_calls().contains(&Call::Erase(range(2, 3))));

    // 更新之后重新连上。
    fixture.hub.state().is_outdated = false;
    fixture.uploader.retry_now();
    tokio::time::sleep(MINUTE / 60).await;
    assert_eq!((fixture.pending(), fixture.hub.accepted_ids()), (0, [ids(1..=1), ids(4..=4)].concat()));
    fixture.stop.cancel();
    running.await.unwrap();
}

/// 旧的 Hub 已经退回来的，更新之后重新连上时马上再发，不等满它给的一小时；别的原因推迟的照旧等。
#[tokio::test(start_paused = true)]
async fn records_an_older_hub_refused_are_sent_as_soon_as_it_is_updated() {
    let fixture = fixture();
    fixture.append([batch(1, 1), batch(2, 2)]);
    fixture.answer_each(1, |seq| RecordResult {
        reason: if seq == 1 { "host_upgrade_required" } else { "unavailable" }.into(),
        retry_after_seconds: 3600,
        ..result(seq, Disposition::DISPOSITION_RETRY_LATER)
    });
    let running = tokio::spawn({
        let uploader = fixture.uploader.clone();
        async move { uploader.run().await }
    });
    tokio::time::sleep(MINUTE).await;
    assert_eq!(fixture.pending(), 2);
    fixture.uploader.retry_now();
    tokio::time::sleep(MINUTE / 60).await;
    assert_eq!((fixture.pending(), fixture.hub.accepted_ids()), (1, ids(1..=1)));
    tokio::time::sleep(61 * MINUTE).await;
    assert_eq!(fixture.pending(), 0);
    fixture.stop.cancel();
    running.await.unwrap();
}

#[tokio::test(start_paused = true)]
async fn a_stream_of_an_earlier_identity_continues_as_a_new_one() {
    let fixture = fixture();
    fixture.append((1..=3).map(|n| batch(n, i64::from(n))));
    // 第二条早就交出了：新的流里它的序号要有着落。
    let records = fixture.outbox.due(10, 1 << 30).unwrap();
    let settled = Settlement { seq: 2, token: records[1].token, verdict: Verdict::Concluded };
    fixture.outbox.settle(&[settled]).unwrap();
    let denied = || call_error(ErrorCode::PermissionDenied);
    let old = fixture.outbox.stream_id();
    fixture.hub.answer(move |_, _| Err(denied()));
    fixture.drain().await;

    let requests = std::mem::take(&mut fixture.hub.state().requests);
    let [first, second] = &requests[..] else { panic!("expected two requests") };
    assert_eq!(first.stream_id, old);
    assert_ne!(second.stream_id, old);
    assert_eq!(second.stream_id, fixture.outbox.stream_id());
    assert_eq!(second.records.iter().map(|record| record.seq).collect::<Vec<_>>(), [1, 2, 3]);
    assert!(matches!(&second.records[1].body, Some(Body::Gap(gap)) if gap.reason == "reinstall"));
    assert_eq!(fixture.hub.accepted_ids(), [ids(1..=1), ids(3..=3)].concat());

    // 再被拒绝就不是流的问题了：不一直换。
    fixture.append([batch(4, 4)]);
    fixture.hub.answer(move |_, _| Err(denied()));
    assert!(backoff(fixture.uploader.run_once().await) >= 5 * MINUTE);
    assert_eq!(fixture.hub.state().requests[0].stream_id, fixture.outbox.stream_id());
}

#[tokio::test(start_paused = true)]
async fn a_tombstone_is_acknowledged_only_after_the_device_deleted_its_copies() {
    let fixture = fixture();
    fixture.append((1..=4).map(|n| batch(n, i64::from(n))));
    let send = |hub: &mut super::hub::State, request: &_| {
        // Hub 只给还没有确认的；乱序也能处理。
        let mut response = accept(hub, request);
        response.tombstones = vec![tombstone(9, range(4, 4)), tombstone(8, range(2, 2))];
        Ok(response)
    };
    // 第一次一条也没有收下，墓碑先到。
    fixture.hub.answer(move |_, request| {
        let mut response = all(request, Disposition::DISPOSITION_RETRY_LATER);
        response.tombstones = vec![tombstone(9, range(4, 4)), tombstone(8, range(2, 2))];
        Ok(response)
    });
    fixture.is_purge_failing.store(true, Ordering::SeqCst);
    backoff(fixture.uploader.run_once().await);
    assert_eq!(fixture.outbox.tombstone_ack().unwrap(), 0);
    assert_eq!(fixture.pending(), 4);

    // 下一轮再向 Hub 要一次，这回清掉了。
    fixture.is_purge_failing.store(false, Ordering::SeqCst);
    fixture.hub.answer(send);
    assert_eq!(fixture.uploader.run_once().await, Round::Again);
    assert_eq!(*fixture.purged.lock().unwrap(), [range(2, 2), range(4, 4)]);
    assert_eq!(fixture.pending(), 2);
    tokio::time::sleep(MINUTE).await;
    fixture.drain().await;
    let requests = std::mem::take(&mut fixture.hub.state().requests);
    let acknowledged: Vec<_> = requests.iter().map(|request| request.acknowledged_tombstone_seq).collect();
    assert_eq!(acknowledged[..2], [0, 0]);
    assert_eq!(acknowledged.last(), Some(&9));
    assert_eq!(fixture.hub.accepted_ids(), [ids(1..=1), ids(3..=3)].concat());
    assert_eq!(fixture.uploader.statistics().tombstones, 2);

    // Hub 又给一次已经确认过的：不再做，也不因此一直问下去。
    fixture.hub.answer(send);
    tokio::time::sleep(MINUTE).await;
    idle(fixture.uploader.run_once().await);
    assert_eq!(fixture.purged.lock().unwrap().len(), 2);
}

#[tokio::test(start_paused = true)]
async fn an_idle_uploader_asks_for_tombstones_and_starts_at_once_for_new_records() {
    let fixture = fixture();
    let running = tokio::spawn({
        let uploader = fixture.uploader.clone();
        async move { uploader.run().await }
    });
    tokio::time::sleep(Duration::from_secs(150)).await;
    // 启动时一次，之后每分钟一次。
    assert_eq!(fixture.hub.take_calls(), vec![Call::Submit(Vec::new()); 3]);
    fixture.append([batch(1, 1)]);
    fixture.uploader.notify();
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(fixture.hub.take_calls(), [Call::Submit(vec![1])]);
    // 收下一个墓碑之后，马上告诉 Hub 处理到了哪里。
    fixture.hub.answer(|hub, request| {
        Ok(SubmitResponse { tombstones: vec![tombstone(3, range(50, 60))], ..accept(hub, request) })
    });
    tokio::time::sleep(MINUTE).await;
    assert_eq!(fixture.hub.take_calls(), vec![Call::Submit(Vec::new()); 2]);
    assert_eq!(fixture.hub.state().requests.last().unwrap().acknowledged_tombstone_seq, 3);
    fixture.stop.cancel();
    running.await.unwrap();
}

#[tokio::test(start_paused = true)]
async fn stopping_abandons_the_request_and_keeps_what_was_not_concluded() {
    let fixture = fixture();
    fixture.append([batch(1, 1), batch_with_image(2, 2, 1)]);
    let (reached, _release) = fixture.hub.hold_next_submit();
    let running = tokio::spawn({
        let uploader = fixture.uploader.clone();
        async move { uploader.run().await }
    });
    reached.await.unwrap();
    fixture.stop.cancel();
    tokio::time::timeout(Duration::from_secs(1), running).await.expect("the uploader stops at once").unwrap();
    assert_eq!(fixture.pending(), 2);
    assert_eq!(fixture.uploader.statistics().failures, 0);
    assert_eq!(fixture.uploader.run_once().await, Round::Stopped);
}

#[tokio::test(start_paused = true)]
async fn a_deletion_that_cannot_be_recorded_on_the_device_is_not_sent_to_the_hub() {
    let fixture = fixture();
    fixture.append([batch(1, 1)]);
    fixture.outbox.lock().before_commit = Some(Box::new(|| Err(OutboxError::Damaged)));
    let mut is_asked = false;
    let on_hub = async {
        is_asked = true;
        Ok::<_, ()>(())
    };
    let failed = fixture.uploader.erase(range(1, 1), on_hub).await;
    assert_eq!(failed, Err(EraseError::Outbox(OutboxError::Damaged)));
    assert!(!is_asked);
    fixture.outbox.lock().before_commit = None;
    assert_eq!(fixture.outbox.due(10, 1 << 30).unwrap()[0].kind, RecordKind::Batch);
}
