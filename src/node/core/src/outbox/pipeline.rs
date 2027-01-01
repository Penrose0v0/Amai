//! 采集入库：封装好的批次与补写 → 发件箱 → Hub。Node 的其他部分只和这里打交道。

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};

use futures::FutureExt;
use futures::future::BoxFuture;
use jiff::Timestamp;
use tokio::sync::{mpsc, oneshot};
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;
use uuid::Uuid;

use super::set_aside::{OutboxLocation, Recovered, SetAsideOutbox, SetAsideOutboxes};
use super::store::{Limits, Outbox, OutboxStatus};
use super::transport::IngestTransport;
use super::uploader::{UploadOptions, UploadStatistics, Uploader};
use super::{DeferredRecognitionTask, EraseError, OutboxError, PurgeDevice, PurgeFailed, TimeRange, run_blocking};
use crate::clock::Clock;
use crate::seal::deferred::RecognitionQueue;
use crate::sealed::{RecognitionCompletion, SealedBatch};

/// 排着等写的批次。写一条只要几毫秒，平时是空的；满了时交出的一方等着，内容不在内存里越攒越多。
const QUEUE: usize = 16;

#[derive(Clone, Copy, Debug)]
pub struct IngestOptions {
    /// 契约里的平台名：`macos`、`windows`。
    pub platform: &'static str,
    pub limits: Limits,
    pub upload: UploadOptions,
}

impl IngestOptions {
    /// 正式使用的取值。
    pub fn new(platform: &'static str) -> Self {
        Self { platform, limits: Limits::default(), upload: UploadOptions::default() }
    }
}

/// 启动以来的情况。只有数量与类别。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct IngestStatistics {
    /// 写进发件箱的批次。
    pub written: u64,
    /// 落在删除过的时间段里、没有写的批次。
    pub erased: u64,
    /// 发件箱写不进去（磁盘满、没有权限）而丢掉的批次。
    pub failed: u64,
    pub upload: UploadStatistics,
}

/// 已经停止，不再接收。
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
#[error("the ingest pipeline has stopped")]
pub struct Stopped;

/// 一台设备到一个 Hub 的采集入库。
///
/// 打开之后就能接收内容，[`start`](Self::start) 之后才上传。同一个数据目录同一时刻只能有一个。
pub struct IngestPipeline {
    outbox: Arc<Outbox>,
    set_aside: Arc<SetAsideOutboxes>,
    uploader: Arc<Uploader>,
    /// 清掉一个时间段在这台设备上的其他副本，含没有在用的发件箱。
    purge_copies: PurgeDevice,
    /// 停止之后是 `None`。
    queue: Mutex<Option<mpsc::Sender<Queued>>>,
    written: Arc<Written>,
    tasks: TaskTracker,
    stop: CancellationToken,
    is_started: AtomicBool,
}

enum Queued {
    Batch(Box<SealedBatch>),
    /// 排在前面的都写完了。
    Flush(oneshot::Sender<()>),
}

#[derive(Default)]
struct Written {
    written: AtomicU64,
    erased: AtomicU64,
    failed: AtomicU64,
}

impl IngestPipeline {
    /// 打开（没有时建立）`location` 的发件箱。
    ///
    /// `purge_device` 清掉设备上其他地方的一个时间段：用户删除时，以及 Hub 下发墓碑时。没有清干净就要报错，删除才会重来。
    pub async fn open(
        location: OutboxLocation,
        transport: Arc<dyn IngestTransport>,
        purge_device: PurgeDevice,
        options: IngestOptions,
        clock: Arc<dyn Clock>,
    ) -> Result<Self, OutboxError> {
        let IngestOptions { platform, limits, upload } = options;
        let directory = location.directory.clone();
        let outbox = run_blocking(move || Outbox::open(&directory, platform, limits, clock)).await?;
        let outbox = Arc::new(outbox);
        let set_aside = Arc::new(SetAsideOutboxes::new(location, outbox.clone()));
        let purge_copies = purging_both(purge_device, set_aside.clone());
        let stop = CancellationToken::new();
        let uploader = Arc::new(Uploader::new(outbox.clone(), transport, purge_copies.clone(), upload, stop.clone()));

        let tasks = TaskTracker::new();
        let written = Arc::<Written>::default();
        let (queue, queued) = mpsc::channel(QUEUE);
        tasks.spawn(write(queued, outbox.clone(), uploader.clone(), written.clone()));
        Ok(Self {
            outbox,
            set_aside,
            uploader,
            purge_copies,
            queue: Mutex::new(Some(queue)),
            written,
            tasks,
            stop,
            is_started: AtomicBool::new(false),
        })
    }

    /// 开始上传，直到 [`stop`](Self::stop)。只有第一次调用起作用。
    pub fn start(&self) {
        self.start_after(std::future::ready(()));
    }

    /// 与 [`start`](Self::start) 相同，但等到 `hub_ready` 才开始第一轮：在那之前 Hub 还没有启动好，试了也是失败。
    pub fn start_after(&self, hub_ready: impl Future<Output = ()> + Send + 'static) {
        if self.is_started.swap(true, Ordering::Relaxed) {
            return;
        }
        let (set_aside, uploader, stop) = (self.set_aside.clone(), self.uploader.clone(), self.stop.clone());
        self.tasks.spawn(async move {
            // 先整理：以前的身份留下的删除，要在上传任何记录之前交给现在的发件箱。去掉过期的内容不必等 Hub。
            let tidied = run_blocking(move || {
                set_aside.tidy();
                Ok(())
            });
            if tidied.await.is_ok() && stop.run_until_cancelled(hub_ready).await.is_some() {
                uploader.run().await;
            }
        });
    }

    /// 停止：排着的批次写完，进行中的上传放弃（没有收到结论的记录留在发件箱里，下次启动重发）。可以重复调用。
    pub async fn stop(&self) {
        self.queue.lock().unwrap_or_else(PoisonError::into_inner).take();
        self.stop.cancel();
        self.tasks.close();
        self.tasks.wait().await;
    }

    // MARK: 采集的内容

    /// 交出一个封装好的批次。写盘在后台按先后进行，写不进去的计入 [`IngestStatistics::failed`]。排满时在这里等。
    pub async fn submit(&self, batch: SealedBatch) -> Result<(), Stopped> {
        self.enqueue(Queued::Batch(Box::new(batch))).await
    }

    /// 等到此前交出的批次都已经落盘（或确定写不进去）。
    pub async fn flush(&self) -> Result<(), Stopped> {
        let (written, is_written) = oneshot::channel();
        self.enqueue(Queued::Flush(written)).await?;
        is_written.await.map_err(|_| Stopped)
    }

    async fn enqueue(&self, item: Queued) -> Result<(), Stopped> {
        let queue = self.queue.lock().unwrap_or_else(PoisonError::into_inner).clone().ok_or(Stopped)?;
        queue.send(item).await.map_err(|_| Stopped)
    }

    /// 连接刚刚恢复、系统刚刚唤醒：不等退避结束，马上再试。
    pub fn retry_now(&self) {
        self.uploader.retry_now();
    }

    // MARK: 状态

    /// 发件箱里还有什么。
    pub async fn status(&self) -> Result<OutboxStatus, OutboxError> {
        self.on_outbox(Outbox::status).await
    }

    pub fn statistics(&self) -> IngestStatistics {
        let count = |counter: &AtomicU64| counter.load(Ordering::Relaxed);
        let Written { written, erased, failed } = &*self.written;
        let upload = self.uploader.statistics();
        IngestStatistics { written: count(written), erased: count(erased), failed: count(failed), upload }
    }

    // MARK: 删除

    /// 删除一个时间段：设备上的其他副本 → 没有在用的发件箱 → 在用的发件箱 → 由 `on_hub` 在 Hub 上删除。
    ///
    /// 前面的没有清干净就不往后做。`on_hub` 失败时删除留着，之后自动补做，在那之前不上传任何记录。
    /// 一旦开始就做到底，即使调用方已经不再等它。
    pub async fn erase<T, E>(
        &self,
        range: TimeRange,
        on_hub: impl Future<Output = Result<T, E>> + Send + 'static,
    ) -> Result<T, EraseError<E>>
    where
        T: Send + 'static,
        E: Send + 'static,
    {
        let (uploader, purge_copies) = (self.uploader.clone(), self.purge_copies.clone());
        let erasing = self.tasks.spawn(async move {
            purge_copies(range).await?;
            uploader.erase(range, on_hub).await
        });
        match erasing.await {
            Ok(result) => result,
            Err(error) if error.is_panic() => std::panic::resume_unwind(error.into_panic()),
            // 运行时正在关闭。
            Err(_) => Err(EraseError::Stopped),
        }
    }

    // MARK: 换下来的发件箱

    /// 换过身份、换过 Hub 之后留下的、还有内容没有送到的发件箱。
    pub async fn set_aside(&self) -> Result<Vec<SetAsideOutbox>, OutboxError> {
        let set_aside = self.set_aside.clone();
        run_blocking(move || set_aside.waiting()).await
    }

    /// 用户确认之后，把其中一个并进现在的发件箱、以现在的身份上传。等到并完，或不能再继续为止。
    pub async fn recover(&self, id: String) -> Recovered {
        let uploader = self.uploader.clone();
        let recovering = self.set_aside.clone().recover(id, self.stop.clone(), move || uploader.notify());
        // 与删除一样，不因为调用方不再等就停在半路。
        self.tasks.spawn(recovering).await.unwrap_or_default()
    }

    /// 用户选择不恢复其中一个：删掉里面的记录。
    pub async fn discard(&self, id: String) -> Result<(), OutboxError> {
        let set_aside = self.set_aside.clone();
        run_blocking(move || set_aside.discard(&id)).await
    }

    #[cfg(test)]
    pub(super) fn outbox(&self) -> &Arc<Outbox> {
        &self.outbox
    }

    async fn on_outbox<T: Send + 'static>(
        &self,
        work: impl FnOnce(&Outbox) -> Result<T, OutboxError> + Send + 'static,
    ) -> Result<T, OutboxError> {
        let outbox = self.outbox.clone();
        run_blocking(move || work(&outbox)).await
    }
}

/// 没有停止就丢弃时，后台的任务也要结束。
impl Drop for IngestPipeline {
    fn drop(&mut self) {
        self.stop.cancel();
    }
}

/// 等着事后识别的面与所在的批次记在一起：批次被删除、被放弃时一起去掉，之后做完的识别不会写回来。
impl RecognitionQueue for IngestPipeline {
    fn pending(&self, limit: usize) -> BoxFuture<'_, Result<Vec<DeferredRecognitionTask>, OutboxError>> {
        self.on_outbox(move |outbox| outbox.pending_recognitions(limit)).boxed()
    }

    fn postpone(&self, surface_id: Uuid, attempts: u32, retry_at: Timestamp) -> BoxFuture<'_, Result<(), OutboxError>> {
        self.on_outbox(move |outbox| outbox.postpone_recognition(surface_id, attempts, retry_at)).boxed()
    }

    fn complete(&self, completions: Vec<RecognitionCompletion>) -> BoxFuture<'_, Result<(), OutboxError>> {
        async move {
            self.on_outbox(move |outbox| outbox.complete(&completions)).await?;
            self.uploader.notify();
            Ok(())
        }
        .boxed()
    }
}

/// 按到达的先后写进发件箱。队列关上之后，写完排着的才结束。
async fn write(mut queue: mpsc::Receiver<Queued>, outbox: Arc<Outbox>, uploader: Arc<Uploader>, counts: Arc<Written>) {
    while let Some(item) = queue.recv().await {
        let batch = match item {
            Queued::Batch(batch) => batch,
            Queued::Flush(done) => {
                // 等的一方可能已经走了。
                let _ = done.send(());
                continue;
            }
        };
        let outbox = outbox.clone();
        let count = match run_blocking(move || outbox.append(&batch)).await {
            Ok(true) => {
                uploader.notify();
                &counts.written
            }
            Ok(false) => &counts.erased,
            Err(error) => {
                tracing::error!(%error, "a sealed batch could not be written to the outbox");
                &counts.failed
            }
        };
        count.fetch_add(1, Ordering::Relaxed);
    }
}

/// 设备上的其他副本，加上没有在用的发件箱。
fn purging_both(purge_device: PurgeDevice, set_aside: Arc<SetAsideOutboxes>) -> PurgeDevice {
    Arc::new(move |range| {
        let (device, set_aside) = (purge_device(range), set_aside.clone());
        async move {
            device.await?;
            run_blocking(move || set_aside.erase(range)).await.map_err(|error| {
                tracing::error!(%error, "an outbox that is not in use could not be cleared");
                PurgeFailed
            })
        }
        .boxed()
    })
}
