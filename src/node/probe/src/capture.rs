//! 合成采集的命令：产生批次、封装、写进发件箱、上传，以及删除一段时间与查看状态。
//!
//! 封装、发件箱、上传、设备认证与 TLS 都是应用用的那份正式代码，只有采集换成合成的数据。

use std::sync::Arc;
use std::time::Duration;

use amai_node_core::clock::SystemClock;
use amai_node_core::outbox::{
    EraseError, EraseScope, HubIngestTransport, IngestOptions, IngestPipeline, OutboxLocation, TimeRange, UploadOptions,
};
use amai_node_core::platform::ImageEncoder;
use amai_node_core::rules::{L4Rules, PrivacyRules};
use amai_node_core::seal::Sealer;
use amai_node_core::sealed::{SealedBatch, SealedImage};
use serde_json::{Value, json};
use tokio::time::{Instant, sleep};
use uuid::Uuid;

use crate::node::{Node, PLATFORM};
use crate::options::Options;
use crate::{ProbeError, Result, call_timeout, emit, synthetic_capture, timestamp, upper};

/// 从上次的进度接着产生到第 `through` 批，同时上传。发件箱空了才退出；`--no-wait` 时产生完就退出，留给下次。
pub async fn run(options: &Options) -> Result<()> {
    let node = Node::open(options.path("dir")?)?;
    let capture = synthetic_capture(options)?;
    let through: u64 = options.number("through")?;
    let interval = Duration::from_millis(options.number_or("interval-ms", 20)?);
    let deadline = Instant::now() + Duration::try_from_secs_f64(options.number_or("timeout", 300.0)?)?;
    let outbox = Outbox::open(&node, call_timeout(options)?).await?;
    outbox.pipeline.start();

    let sealer = Sealer::new(PrivacyRules::new(L4Rules::default()), image_encoder(), &Uuid::new_v4().to_string());
    for n in node.progress()? + 1..=through {
        let (sealer, batch) = (sealer.clone(), capture.batch(n));
        let sealed = tokio::task::spawn_blocking(move || sealer.seal_all(&batch, true)).await?.batch;
        node.record_images(&images(&sealed))?;
        outbox.pipeline.submit(sealed).await?;
        outbox.pipeline.flush().await?;
        // 写在发件箱之后：在两者之间被杀掉时，重新启动会用同一个批次标识再写一次，由 Hub 判重。
        node.set_progress(n)?;
        if !interval.is_zero() {
            sleep(interval).await;
        }
    }
    while !options.is_on("no-wait") && outbox.pipeline.status().await?.records() > 0 {
        if Instant::now() >= deadline {
            emit(&outbox.progress().await?)?;
            return Err(ProbeError::new("the outbox did not empty in time").into());
        }
        sleep(Duration::from_millis(50)).await;
    }
    outbox.pipeline.stop().await;
    emit(&outbox.progress().await?)
}

/// 删除这台设备自己的一段时间：清发件箱、记下待执行的删除，不连接 Hub；下一次 `run` 在发送记录之前先在 Hub 上删除。
pub async fn erase(options: &Options) -> Result<()> {
    let (from, to) = (timestamp(options.number("from")?)?, timestamp(options.number("to")?)?);
    if from > to {
        return Err(ProbeError::new("--from is after --to").into());
    }
    let outbox = Outbox::open(&Node::open(options.path("dir")?)?, call_timeout(options)?).await?;
    let later = std::future::ready(Err::<(), _>(ProbeError::new("left for the next run")));
    match outbox.pipeline.erase(TimeRange::new(from, to), later).await {
        Ok(()) | Err(EraseError::Hub(_)) => emit(&outbox.status().await?),
        Err(error) => Err(error.into()),
    }
}

pub async fn status(options: &Options) -> Result<()> {
    let outbox = Outbox::open(&Node::open(options.path("dir")?)?, call_timeout(options)?).await?;
    emit(&outbox.status().await?)
}

struct Outbox {
    pipeline: IngestPipeline,
    /// 打开时原来的发件箱读不出来，换了一个新的。
    is_replaced: bool,
}

impl Outbox {
    async fn open(node: &Node, call_timeout: Duration) -> Result<Self> {
        let hub = node.connect(call_timeout)?.hub;
        let transport = HubIngestTransport::new(hub, EraseScope::ThisDevice).with_upload_timeout(call_timeout);
        // 正式的缺省是 1–300 秒；验证时缩短，不必等很久。
        let upload = UploadOptions {
            max_records: 10,
            min_backoff: Duration::from_millis(100),
            max_backoff: Duration::from_secs(1),
            ..Default::default()
        };
        let options = IngestOptions { upload, ..IngestOptions::new(PLATFORM) };
        let nothing_else = Arc::new(|_| Box::pin(std::future::ready(Ok(()))) as _);
        let before = node.unreadable_outboxes()?;
        let location = OutboxLocation::local(&node.paths());
        let clock = Arc::new(SystemClock);
        let pipeline = IngestPipeline::open(location, Arc::new(transport), nothing_else, options, clock).await?;
        Ok(Self { pipeline, is_replaced: node.unreadable_outboxes()? > before })
    }

    async fn status(&self) -> Result<Value> {
        let status = self.pipeline.status().await?;
        Ok(json!({
            "stream_id": status.stream_id,
            "last_seq": status.last_seq,
            "records": status.records(),
            "blobs": status.images,
            "dead_letters": status.dead_letters,
            "gaps": status.gaps_declared,
            "outbox_recovered": self.is_replaced,
            "pending_erases": status.pending_erases,
        }))
    }

    /// 状态，加上这次运行的上传情况。
    async fn progress(&self) -> Result<Value> {
        let mut progress = self.status().await?;
        let upload = self.pipeline.statistics().upload;
        let counts = json!({
            "requests": upload.requests,
            "stored": upload.stored,
            "duplicates": upload.duplicates,
            "rejected": upload.rejected,
            "dropped_by_tombstone": upload.dropped_by_tombstone,
            "hub_erases": upload.hub_erases,
            "retry_later": upload.retried_later,
            "failures": upload.failures,
            "last_failure": upload.last_failure.unwrap_or_default(),
            "blobs_uploaded": upload.images_uploaded,
        });
        if let (Value::Object(progress), Value::Object(counts)) = (&mut progress, counts) {
            progress.extend(counts);
        }
        Ok(progress)
    }
}

/// 封装好的图像：（所在的面，内容的哈希）。
fn images(batch: &SealedBatch) -> Vec<(String, String)> {
    let encoded = batch.surfaces.iter().filter_map(|surface| match &surface.image {
        Some(SealedImage::Encoded(image)) => Some((upper(surface.id), image.sha256().to_owned())),
        _ => None,
    });
    encoded.collect()
}

/// 与应用用的相同。
fn image_encoder() -> Arc<dyn ImageEncoder> {
    #[cfg(target_os = "macos")]
    return Arc::new(amai_node_platform::macos::HeicEncoder);
    #[cfg(windows)]
    return Arc::new(amai_node_platform::windows::images::JpegImages);
}
