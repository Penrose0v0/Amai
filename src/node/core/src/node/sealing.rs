//! 采集到的批次在这里封装好，再交给发件箱：未脱敏的内容到此为止（ADR-0020）。

use std::sync::Arc;

use futures::future::BoxFuture;

use crate::capture::CaptureBatch;
use crate::hub::settings_mirror::SettingsMirror;
use crate::outbox::IngestPipeline;
use crate::perception::extraction::{BatchRejected, BatchSink};
use crate::seal::Sealer;

pub struct SealingSink {
    pub sealer: Sealer,
    pub ingest: Arc<IngestPipeline>,
    pub settings: Arc<SettingsMirror>,
}

impl BatchSink for SealingSink {
    /// 编码图像要十几毫秒，连同文字一起在阻塞线程上做。采集一侧的队列是有界的：这里慢下来，那边就少采，不会越积越多。
    fn receive(&self, batch: CaptureBatch) -> BoxFuture<'_, Result<(), BatchRejected>> {
        Box::pin(async move {
            let (sealer, stores_images) = (self.sealer.clone(), self.settings.stores_images());
            let sealing = tokio::task::spawn_blocking(move || sealer.seal_all(&batch, stores_images));
            // 出错的说明里可能带着内容，不往外传。
            let sealed = sealing.await.map_err(|_| BatchRejected("sealing did not finish".into()))?;
            self.ingest.submit(sealed.batch).await.map_err(|stopped| BatchRejected(stopped.to_string()))
        })
    }
}
