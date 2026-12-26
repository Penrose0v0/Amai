//! 在原来的位置接管 Swift 版留下的发件箱。
//!
//! 夹具（`fixtures/outbox-swift`，内容全部虚构）由 Swift 版自己的代码写成，`expected.json` 是它自己读到的样子。里面经历过每一种变化：
//! 过期与超过上限换成的缺口、等着重试的、两批共用一张图、图像已经送到而记录还没有、三个等着事后识别的面（一个跟着另一个、一个失败过
//! 两次）、永久拒绝、用户删除而 Hub 还不知道的一段、Hub 的墓碑、做完的识别（文字与画面各一条）、去掉了丢失图像的批次。

mod outbox_support;
mod seal_fixtures;

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use std::{fs, iter};

use amai_contract::hub::record_result::Disposition;
use amai_contract::hub::{RecordResult, SubmitRequest, SubmitResponse, stream_record::Body};
use amai_node_core::clock::{ManualClock, SystemClock};
use amai_node_core::geometry::{Rect, UnitRect};
use amai_node_core::instance::{NodePaths, Os};
use amai_node_core::outbox::{
    DeferredRecognitionTask, ImageUpload, IngestPipeline, IngestTransport, OutboxLocation, TimeRange, TransportError,
};
use amai_node_core::seal::deferred::RecognitionQueue;
use buffa::Message;
use bytes::Bytes;
use futures::FutureExt;
use futures::future::BoxFuture;
use jiff::Timestamp;
use outbox_support::*;
use rusqlite::Connection;
use seal_fixtures::recognized;
use serde::Deserialize;
use serde_json::{Value, json};

/// 夹具里的批次从这一刻起，每分钟一批；写完是一小时之后。
const RECORDED: i64 = 1_796_119_200;

fn recorded(minute: i64) -> Timestamp {
    Timestamp::from_second(RECORDED + minute * 60).unwrap()
}

fn fixture() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/outbox-swift")
}

#[derive(Deserialize)]
struct Expected {
    stream_id: String,
    tombstone_ack: i64,
    /// 还没有在 Hub 上执行的删除。
    erases: Vec<(i64, i64)>,
    counts: BTreeMap<String, u64>,
    tasks: Value,
    records: Vec<ExpectedRecord>,
}

#[derive(Deserialize)]
struct ExpectedRecord {
    seq: i64,
    last_seq: i64,
    kind: String,
    item_id: String,
    images: Vec<ExpectedImage>,
}

#[derive(Deserialize)]
struct ExpectedImage {
    sha256: String,
    uploaded: bool,
}

/// 收下一切，按先后记着。
#[derive(Default)]
struct Hub(Mutex<Received>);

#[derive(Default)]
struct Received {
    erased: Vec<TimeRange>,
    images: BTreeMap<String, Bytes>,
    requests: Vec<SubmitRequest>,
}

impl IngestTransport for Hub {
    fn has_image<'a>(&'a self, _: &'a str, _: &'a str) -> BoxFuture<'a, Result<bool, TransportError>> {
        async { Ok(false) }.boxed()
    }

    fn upload_image<'a>(
        &'a self,
        sha256: &'a str,
        content_type: &'a str,
        data: Bytes,
    ) -> BoxFuture<'a, Result<ImageUpload, TransportError>> {
        assert_eq!(content_type, "image/heic");
        self.0.lock().unwrap().images.insert(sha256.to_owned(), data);
        async { Ok(ImageUpload::Stored) }.boxed()
    }

    fn submit(&self, request: SubmitRequest) -> BoxFuture<'_, Result<SubmitResponse, TransportError>> {
        let disposition = Disposition::DISPOSITION_STORED.into();
        let results =
            request.records.iter().map(|record| RecordResult { seq: record.seq, disposition, ..Default::default() });
        let response = SubmitResponse { results: results.collect(), ..Default::default() };
        self.0.lock().unwrap().requests.push(request);
        async { Ok(response) }.boxed()
    }

    fn read_stream<'a>(&'a self, _: &'a str) -> BoxFuture<'a, Result<(), TransportError>> {
        async { Ok(()) }.boxed()
    }

    fn erase(&self, range: TimeRange) -> BoxFuture<'_, Result<(), TransportError>> {
        let mut received = self.0.lock().unwrap();
        assert!(received.requests.is_empty(), "nothing is sent before a deletion is done");
        received.erased.push(range);
        async { Ok(()) }.boxed()
    }
}

/// 在 `root` 里打开这台设备自己的发件箱，时钟停在 `now`。
async fn open(root: &Path, now: Timestamp) -> (IngestPipeline, Arc<Hub>) {
    let hub = Arc::<Hub>::default();
    let location = OutboxLocation::local(&NodePaths::new(root, Os::MacOs));
    let purge = Arc::new(|_| async { Ok(()) }.boxed());
    let clock = Arc::new(ManualClock::new(now));
    (IngestPipeline::open(location, hub.clone(), purge, options(100), clock).await.unwrap(), hub)
}

/// 把夹具放到应用原来的位置。
fn left_by_swift(root: &Path) -> Expected {
    let outbox = NodePaths::new(root, Os::MacOs).outbox();
    fs::create_dir_all(outbox.join("blobs")).unwrap();
    fs::copy(fixture().join("outbox.sqlite3"), outbox.join("outbox.sqlite")).unwrap();
    for image in fs::read_dir(fixture().join("blobs")).unwrap() {
        let image = image.unwrap();
        fs::copy(image.path(), outbox.join("blobs").join(image.file_name())).unwrap();
    }
    serde_json::from_slice(&fs::read(fixture().join("expected.json")).unwrap()).unwrap()
}

/// 写成 `expected.json` 里的样子。
fn described(tasks: &[DeferredRecognitionTask]) -> Value {
    let part = |rect: &UnitRect| json!([rect.x, rect.y, rect.width, rect.height]);
    let place = |rect: &Rect| json!([rect.x, rect.y, rect.width, rect.height]);
    let tasks = tasks.iter().map(|task| {
        let targets = task.targets.iter().map(|target| {
            json!({
                "id": id_text(target.surface_id),
                "wall_time": target.wall_time.as_second(),
                "is_window": target.is_window,
                "app": target.app_name,
                "app_id": target.app_id,
                "title": target.window_title,
            })
        });
        json!({
            "id": id_text(task.surface_id),
            "wall_time": task.wall_time.as_second(),
            "reason": task.reason,
            "raw_ref": task.raw_ref,
            "region": part(&task.region),
            "visible_parts": task.visible_parts.iter().map(part).collect::<Vec<_>>(),
            "coverage": place(&task.coverage),
            "frame": place(&task.frame),
            "attempts": task.attempts,
            "targets": targets.collect::<Vec<_>>(),
        })
    });
    tasks.collect()
}

/// 整数与小数写法不同的同一个数算相同。
fn with_plain_numbers(value: &Value) -> Value {
    match value {
        Value::Number(number) => json!(number.as_f64()),
        Value::Array(items) => items.iter().map(with_plain_numbers).collect(),
        Value::Object(fields) => fields.iter().map(|(name, value)| (name.clone(), with_plain_numbers(value))).collect(),
        other => other.clone(),
    }
}

/// 数据库文件的结构：表、索引与迁移记录。
fn structure(database: &Path) -> (Vec<[Option<String>; 4]>, Vec<String>, i64) {
    let database = Connection::open(database).unwrap();
    let mut objects = database.prepare("SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY name").unwrap();
    let objects = objects.query_map([], |row| Ok([row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?])).unwrap();
    let mut migrations = database.prepare("SELECT identifier FROM grdb_migrations ORDER BY identifier").unwrap();
    let migrations = migrations.query_map([], |row| row.get(0)).unwrap();
    (
        objects.collect::<Result<_, _>>().unwrap(),
        migrations.collect::<Result<_, _>>().unwrap(),
        database.pragma_query_value(None, "user_version", |row| row.get(0)).unwrap(),
    )
}

#[tokio::test]
async fn a_new_outbox_is_structured_like_the_swift_one() {
    let (old, new) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    left_by_swift(old.path());
    let location = OutboxLocation::local(&NodePaths::new(new.path(), Os::MacOs));
    let purge = Arc::new(|_| async { Ok(()) }.boxed());
    let pipeline =
        IngestPipeline::open(location, Arc::<Hub>::default(), purge, options(100), Arc::new(SystemClock)).await;
    pipeline.unwrap().stop().await;
    let [old, new] = [old, new].map(|root| structure(&root.path().join("outbox/outbox.sqlite")));
    assert_eq!(new, old);
}

#[tokio::test]
async fn what_the_swift_node_left_is_read_as_it_was_meant() {
    let root = tempfile::tempdir().unwrap();
    let expected = left_by_swift(root.path());
    let (pipeline, _) = open(root.path(), recorded(60)).await;

    let status = pipeline.status().await.unwrap();
    assert_eq!(status.stream_id, expected.stream_id);
    let counts = [
        ("records", status.records()),
        ("batches", status.batches),
        ("recognitions", status.recognitions),
        ("gaps", status.gaps),
        ("bytes", status.bytes),
        ("blobs", status.images),
        ("dead_letters", status.dead_letters),
        ("deferred", status.awaiting_recognition),
        ("pending_erases", status.pending_erases),
        ("gaps_declared", status.gaps_declared),
    ];
    for (name, count) in counts {
        assert_eq!(count, expected.counts[name], "{name}");
    }
    assert_eq!(status.last_seq, expected.records.last().unwrap().last_seq);
    assert!(pipeline.set_aside().await.unwrap().is_empty());

    let tasks = RecognitionQueue::pending(&pipeline, 100).await.unwrap();
    assert_eq!(with_plain_numbers(&described(&tasks)), with_plain_numbers(&expected.tasks));
    pipeline.stop().await;
}

#[tokio::test]
async fn an_outbox_taken_over_is_continued_and_delivered_completely() {
    let root = tempfile::tempdir().unwrap();
    let expected = left_by_swift(root.path());
    let bodies: BTreeMap<i64, Vec<u8>> = {
        let database = Connection::open(root.path().join("outbox/outbox.sqlite")).unwrap();
        let mut records = database.prepare("SELECT seq, body FROM record").unwrap();
        records.query_map([], |row| Ok((row.get(0)?, row.get(1)?))).unwrap().collect::<Result<_, _>>().unwrap()
    };
    // 两分钟之后：推迟了的都到了时刻。
    let (pipeline, hub) = open(root.path(), recorded(62)).await;

    // 接着写：采集、做完等着的识别。删除过的时间段里的不收。
    let captured = |n: u32| seal(batch_id(1, n), recorded(n.into()), vec![notes(surface_id(1, n), "Notes", "new")]);
    for n in [18, 20, 61] {
        pipeline.submit(captured(n)).await.unwrap();
    }
    pipeline.flush().await.unwrap();
    assert_eq!((pipeline.statistics().written, pipeline.statistics().erased), (1, 2));
    let tasks = RecognitionQueue::pending(&pipeline, 100).await.unwrap();
    assert_eq!(tasks.iter().map(|task| (task.attempts, task.targets.len())).collect::<Vec<_>>(), [(0, 2), (2, 1)]);
    let targets = tasks.iter().flat_map(|task| &task.targets);
    let done: Vec<_> = targets
        .map(|target| sealer().seal_recognition(target.surface_id, target.app_id.as_deref(), &recognized("a page")))
        .collect();
    RecognitionQueue::complete(&pipeline, done).await.unwrap();

    pipeline.start();
    soon("delivering everything", async {
        while pipeline.status().await.unwrap().records() > 0 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await;
    let status = pipeline.status().await.unwrap();
    assert_eq!((status.images, status.awaiting_recognition, status.pending_erases), (0, 0, 0));
    pipeline.stop().await;

    let received = hub.0.lock().unwrap();
    let time = |seconds| Timestamp::from_second(seconds).unwrap();
    let erases: Vec<_> = expected.erases.iter().map(|&(start, end)| TimeRange::new(time(start), time(end))).collect();
    assert_eq!(received.erased, erases);
    assert!(received.requests.iter().all(|request| request.stream_id == expected.stream_id));
    assert!(received.requests.iter().all(|request| request.acknowledged_tombstone_seq == expected.tombstone_ack));

    // 原有的每一条照原样送到，新的接在后面；序号只缺已经有过结论的（第 8、15 号）。
    let sent: BTreeMap<_, _> =
        received.requests.iter().flat_map(|request| &request.records).map(|record| (record.seq, record)).collect();
    let body = |seq: i64| sent[&seq].body.as_ref().unwrap();
    let mut used = BTreeSet::new();
    for record in &expected.records {
        used.extend(record.seq..=record.last_seq);
        let (kind, id, encoded) = match body(record.seq) {
            Body::Batch(batch) => ("batch", batch.batch_id.as_str(), batch.encode_to_vec()),
            Body::Recognition(completion) => {
                ("recognition", completion.surface_id.as_str(), completion.encode_to_vec())
            }
            Body::Gap(gap) => ("gap", "", gap.encode_to_vec()),
        };
        assert_eq!((kind, id), (record.kind.as_str(), record.item_id.as_str()));
        assert_eq!(encoded, bodies[&record.seq], "record {}", record.seq);
    }
    let missing = (1..=status.last_seq).filter(|seq| !used.contains(seq) && !sent.contains_key(seq));
    assert_eq!(missing.collect::<Vec<_>>(), [8, 15]);
    let first_new = expected.records.last().unwrap().last_seq + 1;
    assert_eq!((status.last_seq, sent.len()), (first_new + 3, expected.records.len() + 4));
    let ids = |body: &Body| match body {
        Body::Batch(batch) => batch.batch_id.clone(),
        Body::Recognition(completion) => completion.surface_id.clone(),
        Body::Gap(gap) => gap.reason.clone(),
    };
    let recognized = ["1401", "1501", "1601"].map(|id| format!("00000000-0000-7000-8000-00000000{id}"));
    let new: Vec<_> = iter::once(id_text(batch_id(1, 61))).chain(recognized).collect();
    assert_eq!((first_new..=status.last_seq).map(|seq| ids(body(seq))).collect::<Vec<_>>(), new);

    // 还没有送到的图像各送一次，内容就是夹具里的那份。
    let images = expected.records.iter().flat_map(|record| &record.images).filter(|image| !image.uploaded);
    let images: BTreeSet<_> = images.map(|image| image.sha256.clone()).collect();
    assert_eq!(received.images.keys().cloned().collect::<BTreeSet<_>>(), images);
    for (name, data) in &received.images {
        assert_eq!(*data, fs::read(fixture().join("blobs").join(name)).unwrap());
    }
}
