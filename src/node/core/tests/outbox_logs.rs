//! 发件箱与上传的日志里没有屏幕上的内容，也没有这台设备上的路径，不管出了什么错；落盘的内容里没有认得出的密钥。
//!
//! 单独一个文件：数据库与文件的操作在阻塞线程上，要看到那里写的日志，得装上整个进程的订阅者。

mod outbox_support;
mod seal_fixtures;

use std::path::Path;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::{fs, io};

use amai_contract::hub::record_result::Disposition;
use amai_contract::hub::{RecordResult, SubmitRequest, SubmitResponse, Tombstone, stream_record};
use amai_node_core::capture::{CapturedSurface, DeferredRecognition, TextExtraction};
use amai_node_core::clock::SystemClock;
use amai_node_core::geometry::UnitRect;
use amai_node_core::hub::HubError;
use amai_node_core::hub::errors::HubTransportError;
use amai_node_core::instance::{NodePaths, Os};
use amai_node_core::outbox::{
    ImageUpload, IngestOptions, IngestPipeline, IngestTransport, Limits, OutboxLocation, PurgeDevice, PurgeFailed,
    TimeRange, TransportError,
};
use amai_node_core::seal::deferred::RecognitionQueue;
use amai_node_core::sealed::{EncodedImage, ImageDescription, SealedImage};
use bytes::Bytes;
use futures::FutureExt;
use futures::future::BoxFuture;
use outbox_support::*;
use rusqlite::Connection;
use seal_fixtures::{FRAME, SECRET};
use tracing_subscriber::fmt::MakeWriter;

#[derive(Clone, Default)]
struct Log(Arc<Mutex<Vec<u8>>>);

impl io::Write for Log {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl<'a> MakeWriter<'a> for Log {
    type Writer = Self;

    fn make_writer(&'a self) -> Self {
        self.clone()
    }
}

/// 各种故障各来一次，之后一切正常。
#[derive(Default)]
struct Hub {
    requests: AtomicU32,
    images: AtomicU32,
}

fn ready<T: Send>(value: T) -> BoxFuture<'static, T>
where
    T: 'static,
{
    std::future::ready(value).boxed()
}

impl IngestTransport for Hub {
    fn has_image<'a>(&'a self, _: &'a str, _: &'a str) -> BoxFuture<'a, Result<bool, TransportError>> {
        ready(Ok(false))
    }

    fn upload_image<'a>(
        &'a self,
        _: &'a str,
        _: &'a str,
        _: Bytes,
    ) -> BoxFuture<'a, Result<ImageUpload, TransportError>> {
        let is_first = self.images.fetch_add(1, Ordering::SeqCst) == 0;
        ready(Ok(if is_first { ImageUpload::Refused("http_422".into()) } else { ImageUpload::Stored }))
    }

    fn submit(&self, request: SubmitRequest) -> BoxFuture<'_, Result<SubmitResponse, TransportError>> {
        let call = self.requests.fetch_add(1, Ordering::SeqCst);
        if call == 0 {
            return ready(Err(HubError::from(HubTransportError::Closed).into()));
        }
        let is_batch = |body: &Option<stream_record::Body>| matches!(body, Some(stream_record::Body::Batch(_)));
        let rejected = request.records.iter().position(|record| call == 1 && is_batch(&record.body));
        let results = request.records.iter().enumerate().map(|(index, record)| {
            let (disposition, reason) = if Some(index) == rejected {
                (Disposition::DISPOSITION_REJECTED, "invalid")
            } else {
                (Disposition::DISPOSITION_STORED, "")
            };
            RecordResult {
                seq: record.seq,
                disposition: disposition.into(),
                reason: reason.into(),
                ..Default::default()
            }
        });
        let time = |n| Some(buffa_types::Timestamp::from_unix(time_of(n).as_second(), 0)).into();
        // 与真的 Hub 一样，确认之前每次都给。
        let mut tombstones = Vec::new();
        if request.acknowledged_tombstone_seq < 2 {
            tombstones.push(Tombstone { seq: 1, ..Default::default() });
            tombstones.push(Tombstone { seq: 2, start_time: time(50), end_time: time(51), ..Default::default() });
        }
        ready(Ok(SubmitResponse { results: results.collect(), tombstones, ..Default::default() }))
    }

    fn read_stream<'a>(&'a self, _: &'a str) -> BoxFuture<'a, Result<(), TransportError>> {
        ready(Ok(()))
    }

    fn erase(&self, _: TimeRange) -> BoxFuture<'_, Result<(), TransportError>> {
        ready(Ok(()))
    }
}

const TITLE: &str = "机密计划";
const APP: &str = "Private Diary";

/// 一个窗口，标题、文字、应用的名字都不该出现在日志里。
fn private(n: u32) -> CapturedSurface {
    let text = format!("export KEY={SECRET}\n密码：hunter{n}\nwalrus {n}");
    let surface = CapturedSurface { app_name: Some(APP.into()), ..notes(surface_id(1, n), TITLE, &text) };
    with_picture(surface, n)
}

/// 一个目录下全部文件的内容，连在一起。
fn everything_below(directory: &Path) -> Vec<u8> {
    let entries = fs::read_dir(directory).unwrap().map(|entry| entry.unwrap().path());
    entries.flat_map(|path| if path.is_dir() { everything_below(&path) } else { fs::read(path).unwrap() }).collect()
}

#[tokio::test]
async fn nothing_from_the_screen_and_no_path_reaches_the_log() {
    let log = Log::default();
    let everything = tracing_subscriber::fmt().with_max_level(tracing::Level::TRACE).with_writer(log.clone());
    tracing::subscriber::set_global_default(everything.finish()).unwrap();

    let root = tempfile::Builder::new().prefix("someones-folder-").tempdir().unwrap();
    let paths = NodePaths::new(root.path(), Os::MacOs);
    fs::create_dir_all(paths.outbox()).unwrap();
    let database = paths.outbox().join("outbox.sqlite");
    fs::write(&database, "not a database, but long enough to be looked at as one").unwrap();

    // 设备上的其他副本第一次没有清干净。
    let purges = AtomicU32::new(0);
    let purge: PurgeDevice =
        Arc::new(move |_| ready(if purges.fetch_add(1, Ordering::SeqCst) == 0 { Err(PurgeFailed) } else { Ok(()) }));
    let limits = Limits { max_records: 8, ..Limits::default() };
    let options = IngestOptions { limits, ..options(100) };
    let hub = Arc::new(Hub::default());
    let location = OutboxLocation::local(&paths);
    let pipeline = IngestPipeline::open(location, hub.clone(), purge, options, Arc::new(SystemClock)).await.unwrap();

    // 超过上限，最旧的换成缺口；一张图像与它的哈希对不上；一条记录、一条等待坏了。
    for n in 1..=11 {
        pipeline.submit(seal(batch_id(1, n), time_of(n), vec![private(n)])).await.unwrap();
    }
    let mut damaged = seal(batch_id(1, 12), time_of(12), vec![private(12)]);
    let Some(SealedImage::Encoded(image)) = &damaged.surfaces[0].image else { panic!("no image") };
    let about = ImageDescription { sha256: "0".repeat(64), ..image.describe() };
    let image = EncodedImage::already_redacted(image.data().clone(), about);
    damaged.surfaces[0].image = Some(SealedImage::Encoded(image));
    pipeline.submit(damaged).await.unwrap();
    let deferral = DeferredRecognition {
        reason: "deferred".into(),
        raw_ref: "2026-12-27/segment.mp4#4".into(),
        region: UnitRect::new(0.0, 0.0, 1.0, 1.0),
        visible_parts: Vec::new(),
        coverage: FRAME,
        same_as: None,
    };
    let waiting = CapturedSurface { text: TextExtraction::Deferred(deferral), image: None, ..private(13) };
    pipeline.submit(seal(batch_id(1, 13), time_of(13), vec![waiting])).await.unwrap();
    pipeline.flush().await.unwrap();
    let on_disk = everything_below(root.path());
    let is_on_disk = |text: &str| on_disk.windows(text.len()).any(|part| part == text.as_bytes());
    assert!(is_on_disk("walrus") && !is_on_disk(SECRET));
    {
        let other = Connection::open(&database).unwrap();
        other.execute("UPDATE record SET body = x'00ff' WHERE seq = (SELECT MAX(seq) - 4 FROM record)", []).unwrap();
        other.execute("UPDATE deferred SET visible_parts = '机密'", []).unwrap();
    }
    assert!(RecognitionQueue::pending(&pipeline, 10).await.unwrap().is_empty());

    pipeline.start();
    soon("everything is delivered", async {
        while pipeline.status().await.unwrap().records() > 0 || pipeline.statistics().upload.tombstones == 0 {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
    })
    .await;
    let nothing_to_do = async { Ok::<_, TransportError>(()) };
    pipeline.erase(TimeRange::new(time_of(1), time_of(13)), nothing_to_do).await.unwrap();
    let state = (pipeline.status().await.unwrap(), pipeline.statistics(), pipeline.set_aside().await.unwrap());
    tracing::info!(?state, "at the end");
    pipeline.stop().await;

    let log = String::from_utf8(log.0.lock().unwrap().clone()).unwrap();
    for expected in [
        "it was moved aside",
        "declared a gap",
        "a sealed image could not be kept",
        "an outbox record is damaged",
        "skipped a damaged deferred recognition",
        "uploading to the hub failed",
        "the device's copies of an erased range could not be deleted",
        "an image cannot be uploaded",
        "the hub rejected a record for good",
        "a tombstone without a time range",
        "removed outboxes that could not be read",
    ] {
        assert!(log.contains(expected), "{expected:?} is missing from:\n{log}");
    }
    let folder = root.path().file_name().unwrap().to_str().unwrap();
    for private in
        [SECRET, "AbCdEf", "hunter", "密码", "机密", "walrus", APP, "com.apple", folder, "outbox.sqlite", "blobs"]
    {
        assert!(!log.contains(private), "{private:?} is in:\n{log}");
    }
}
