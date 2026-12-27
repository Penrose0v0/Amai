//! 提取队列：给截到的窗口识别文字，组装成完整的批次，按采集的顺序交给下游。
//!
//! 识别一个窗口要几百毫秒，不在采集的路径上做：采集把一批的窗口画面放进来就返回，这里逐个处理。
//!
//! - 交给下游时，批次里的每个窗口都已经有了结果，或者明确标着待事后识别、跳过、失败。
//! - 现在识别不了的（不允许做重活、积压时没有保留画面）不丢：记为待事后识别，指向原始缓冲里同一时刻的那一帧。
//! - 识别器没有回应时，等到时限的窗口与之后的都留待事后识别，直到它回应为止：后面的批次不跟着等。
//! - 要不要重新识别，轮到这个批次时才判断：那时前一个批次的结果已经有了，不会对同一张画面识别两次。
//! - 暂停、停止、改规则、删除数据之后，之前的批次整批丢弃（正在识别的不再等它），沿用的文字也丢掉。
//! - 排队的批次数，以及其中拿着画面的批次数，都有上限。

use std::collections::HashSet;
use std::panic::AssertUnwindSafe;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bytes::Bytes;
use futures::FutureExt;
use futures::future::BoxFuture;
use tokio::sync::{OwnedSemaphorePermit, Semaphore, mpsc, oneshot, watch};
use tokio::task::spawn_blocking;
use tokio::time::{Instant, timeout, timeout_at};
use tokio_util::task::AbortOnDropHandle;
use uuid::Uuid;

use super::fingerprint::ScreenFingerprint;
use super::windows::{ChangeLimits, PixelView, RedoReason, ResultPlan, WindowInfo, WindowResults};
use crate::capture::{
    AccessibilityExtraction, CaptureBatch, CapturedDisplay, CapturedImage, CapturedSurface, DeferredRecognition,
    ImageState, OcrLine, OcrResult, SurfaceScope, TextExtraction, WindowSurface,
};
use crate::geometry::Rect;
use crate::image::PixelImage;
use crate::platform::{RecognizeError, TextRecognizer};
use crate::rules::ExactSecrets;

/// 批次的下游：封装成可以离开这台设备的形式，放进发件箱。
pub trait BatchSink: Send + Sync {
    /// 按采集的顺序逐个交来，返回之后才交下一个。出错的批次不会再交一次：它的画面已经不在了。
    fn receive(&self, batch: CaptureBatch) -> BoxFuture<'_, Result<(), BatchRejected>>;
}

/// 错误的类别，不含批次的内容。
#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
#[error("batch rejected: {0}")]
pub struct BatchRejected(pub String);

/// 现在能不能识别文字。不能时（用电池且电量不多、过热、用户正在用助手）窗口照常交给下游，文字留待事后识别；
/// 控件树不受它影响：那一刻没有读，之后就补不回来了。
pub type RecognitionGate = Arc<dyn Fn() -> bool + Send + Sync>;

/// 只有数量与耗时。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ExtractionStats {
    /// 交给下游的批次，含只有跳过原因的。
    pub batches: u64,
    pub skip_batches: u64,
    /// 队列满了，没有进队的。
    pub dropped_batches: u64,
    /// 暂停、停止、改规则之后丢弃的。
    pub discarded_batches: u64,
    pub sink_failures: u64,
    pub window_surfaces: u64,

    pub ocr_fresh: u64,
    pub ocr_reused: u64,
    pub ocr_failed: u64,
    /// 过了时限还没有结束的识别。
    pub ocr_overdue: u64,
    /// 因为积压（含识别器没有回应）推迟到事后识别的窗口。
    pub ocr_backlog: u64,
    /// 因为不允许做重活推迟到事后识别的窗口。
    pub ocr_deferred: u64,
    /// 上面两项里，画面与同一个窗口更早那个待识别的面相同、直接指向它的。
    pub ocr_deferred_shared: u64,
    /// 应当推迟，却没有原始缓冲里的那一帧可以指：这个窗口没有文字了。
    pub ocr_unrecoverable: u64,
    /// `ocr_fresh` 次识别一共用的时间，含编码。
    pub recognition_time: Duration,
}

/// 控制操作（暂停、停止、改规则、删除数据）的计数。等待期间它变了，手里的结果就不能再用。
#[derive(Default)]
pub(super) struct Generation(watch::Sender<u64>);

impl Generation {
    pub fn current(&self) -> u64 {
        *self.0.borrow()
    }

    pub fn advance(&self) {
        self.0.send_modify(|generation| *generation += 1);
    }

    pub fn watch(&self) -> watch::Receiver<u64> {
        self.0.subscribe()
    }
}

/// 期间发生了控制操作：做到一半的不能再用。
#[derive(Debug)]
pub(super) struct Superseded;

/// 等 `work` 做完。代次不再是 `started` 时当即放弃它，不等它自己发现。
pub(super) async fn unless_superseded<T>(
    mut generation: watch::Receiver<u64>,
    started: u64,
    work: impl Future<Output = T>,
) -> Result<T, Superseded> {
    let changed = async { drop(generation.wait_for(|current| *current != started).await) };
    tokio::select! {
        biased;
        () = changed => Err(Superseded),
        result = work => Ok(result),
    }
}

/// 等待提取的批次。
pub(super) struct PendingBatch {
    /// 显示器级的面已经齐了，窗口级的面在提取之后补上。
    pub batch: CaptureBatch,
    /// 从前到后。
    pub windows: Vec<PendingWindow>,
    pub generation: u64,
}

pub(super) struct PendingWindow {
    pub info: WindowInfo,
    pub surface_id: Uuid,
    pub fingerprint: ScreenFingerprint,
    /// 未脱敏，只在内存里。积压时不保留。
    pub image: Option<PixelView>,
    /// 画面覆盖的范围（全局坐标）。
    pub coverage: Rect,
    pub accessibility: AccessibilityExtraction,
    /// 见 [`CapturedSurface::known_secrets`]。
    pub known_secrets: ExactSecrets,
}

enum Message {
    /// 拿着画面的批次带着名额，处理完才让出。
    Batch(Box<PendingBatch>, Option<OwnedSemaphorePermit>),
    WarmUp,
    Flush(oneshot::Sender<()>),
}

/// 释放后不再处理剩下的批次。
pub(super) struct ExtractionQueue {
    messages: mpsc::Sender<Message>,
    image_slots: Arc<Semaphore>,
    stats: Arc<Mutex<ExtractionStats>>,
}

impl ExtractionQueue {
    /// 拿着画面、等着识别的批次数（含正在识别的）。一个批次按显示器各持有一张截图，每张二三十 MB，
    /// 所以这也是内存的上限。
    const IMAGE_BATCHES: usize = 3;
    /// 排队的批次数，含不带画面的。识别彻底卡住时到这里为止。
    const CAPACITY: usize = 16;

    pub fn spawn(
        recognizer: Arc<dyn TextRecognizer>,
        sink: Arc<dyn BatchSink>,
        may_recognize: RecognitionGate,
        generation: &Generation,
    ) -> Self {
        let (messages, queue) = mpsc::channel(Self::CAPACITY);
        let stats = Arc::new(Mutex::new(ExtractionStats::default()));
        let worker = Worker {
            recognizer,
            sink,
            may_recognize,
            generation: generation.watch(),
            results: WindowResults::new(ChangeLimits::default()),
            awaiting: WindowResults::new(ChangeLimits::default()),
            unfinished: None,
            stats: stats.clone(),
        };
        tokio::spawn(worker.run(queue));
        Self { messages, image_slots: Arc::new(Semaphore::new(Self::IMAGE_BATCHES)), stats }
    }

    /// 不等待。识别跟不上时先不保留画面，再跟不上就丢弃整批。
    pub fn submit(&self, mut pending: PendingBatch) {
        let mut slot = None;
        if pending.windows.iter().any(|window| window.image.is_some()) {
            slot = self.image_slots.clone().try_acquire_owned().ok();
            if slot.is_none() {
                // 轮到它时，画面没变的窗口照常沿用，要重新识别的记为积压。
                pending.windows.iter_mut().for_each(|window| window.image = None);
            }
        }
        if self.messages.try_send(Message::Batch(Box::new(pending), slot)).is_err() {
            let dropped = {
                let mut stats = self.stats.lock().unwrap();
                stats.dropped_batches += 1;
                stats.dropped_batches
            };
            // 反复发生的错误只在次数到 1、2、4、8……时写日志。
            if dropped.is_power_of_two() {
                tracing::error!(dropped, "the extraction queue is full; a batch was dropped");
            }
        }
    }

    /// 在后台让系统加载识别文字的模型，不等第一个窗口来触发。
    pub fn warm_up(&self) {
        // 队列满着说明早就在识别了，不需要预热。
        let _ = self.messages.try_send(Message::WarmUp);
    }

    /// 等到此刻之前提交的批次都处理完。
    pub async fn flush(&self) {
        let (done, finished) = oneshot::channel();
        if self.messages.send(Message::Flush(done)).await.is_ok() {
            let _ = finished.await;
        }
    }

    pub fn stats(&self) -> ExtractionStats {
        self.stats.lock().unwrap().clone()
    }
}

/// 现在不识别的原因。
#[derive(Clone, Copy)]
enum Postponed {
    /// 积压：画面没有保留，或识别器没有回应。
    Backlog,
    /// 不允许做重活。
    HeavyWork,
}

impl Postponed {
    /// 契约里的写法。
    const fn as_str(self) -> &'static str {
        match self {
            Self::Backlog => "backlog",
            Self::HeavyWork => "deferred",
        }
    }
}

type Recognition = AbortOnDropHandle<Result<OcrResult, RecognizeError>>;

/// 不要它的结果、却还没有结束的一次识别：预热，或者过了时限的。
struct Unfinished {
    recognition: Recognition,
    since: Instant,
}

/// 没有识别出文字。
enum Unrecognized {
    Failed,
    /// 识别器没有回应。
    Overdue,
}

struct Worker {
    recognizer: Arc<dyn TextRecognizer>,
    sink: Arc<dyn BatchSink>,
    may_recognize: RecognitionGate,
    generation: watch::Receiver<u64>,
    /// 每个窗口上一次识别出的文字。
    results: WindowResults<OcrResult>,
    /// 每个窗口最近一个待事后识别的面：画面没变的后续批次指向它，事后只识别一次。
    awaiting: WindowResults<Uuid>,
    /// 它结束之前再叫识别器，也只是排在后面。
    unfinished: Option<Unfinished>,
    stats: Arc<Mutex<ExtractionStats>>,
}

impl Worker {
    /// 一次识别最多等这么久。平时几百毫秒；系统加载模型时十几秒，机器忙的时候一分多钟。
    const RECOGNITION_LIMIT: Duration = Duration::from_secs(30);

    async fn run(mut self, mut queue: mpsc::Receiver<Message>) {
        loop {
            tokio::select! {
                biased;
                // 暂停之后可能很久没有下一个批次：手里的文字现在就丢掉，不等它。
                changed = self.generation.changed() => match changed {
                    Ok(()) => self.forget(),
                    Err(_) => return,
                },
                message = queue.recv() => match message {
                    Some(Message::Batch(pending, slot)) => {
                        // 一个批次的意外不能让之后的都没有人处理。
                        if AssertUnwindSafe(self.process(*pending)).catch_unwind().await.is_err() {
                            tracing::error!("processing a batch ended abnormally; the batch is lost");
                            self.forget();
                        }
                        drop(slot);
                    }
                    Some(Message::WarmUp) => self.warm_up(),
                    Some(Message::Flush(done)) => { let _ = done.send(()); }
                    None => return,
                },
            }
        }
    }

    fn forget(&mut self) {
        self.results.reset();
        self.awaiting.reset();
    }

    fn update<T>(&self, change: impl FnOnce(&mut ExtractionStats) -> T) -> T {
        change(&mut self.stats.lock().unwrap())
    }

    fn check(&self, generation: u64) -> Result<(), Superseded> {
        if *self.generation.borrow() == generation { Ok(()) } else { Err(Superseded) }
    }

    async fn process(&mut self, pending: PendingBatch) {
        // 控制操作与它之后的第一个批次可能一起到：先丢掉旧的文字。
        if self.generation.has_changed().unwrap_or(true) {
            self.generation.mark_unchanged();
            self.forget();
        }
        if let Err(Superseded) = self.complete(pending).await {
            self.update(|stats| stats.discarded_batches += 1);
        }
    }

    async fn complete(&mut self, pending: PendingBatch) -> Result<(), Superseded> {
        let PendingBatch { mut batch, windows, generation } = pending;
        self.check(generation)?;
        let present: HashSet<u32> = windows.iter().map(|window| window.info.window_id).collect();
        let window_count = windows.len() as u64;
        for window in windows {
            let surface = self.extract(&batch, window, generation).await?;
            batch.surfaces.push(surface);
        }
        let is_skip = batch.skip_reason.is_some();
        if !is_skip {
            // 不在这一批里的窗口已经不在屏幕上：连同它们的文字一起清掉。
            self.results.prune(&present);
            self.awaiting.prune(&present);
        }
        self.check(generation)?;
        match self.sink.receive(batch).await {
            Ok(()) => self.update(|stats| {
                stats.batches += 1;
                stats.skip_batches += u64::from(is_skip);
                stats.window_surfaces += window_count;
            }),
            Err(error) => {
                // 这一批的面没有存下来，之后的批次不能指向它们。连更早的一起忘掉：代价只是事后多识别一次。
                self.awaiting.reset();
                let failures = self.update(|stats| {
                    stats.sink_failures += 1;
                    stats.sink_failures
                });
                if failures.is_power_of_two() {
                    tracing::error!(%error, failures, "a batch was not accepted and is lost");
                }
            }
        }
        Ok(())
    }

    async fn extract(
        &mut self,
        batch: &CaptureBatch,
        mut window: PendingWindow,
        generation: u64,
    ) -> Result<CapturedSurface, Superseded> {
        let window_id = window.info.window_id;
        let image = window.image.take();
        let mut image_state = ImageState::Changed;
        let mut attached = None;
        let text = match self.results.plan(window_id, &window.fingerprint, batch.mono_time) {
            ResultPlan::Reuse(previous) => {
                self.update(|stats| stats.ocr_reused += 1);
                image_state = ImageState::Unchanged;
                TextExtraction::Reused(previous)
            }
            ResultPlan::Redo(reason) => {
                if reason == RedoReason::ForcedRefresh {
                    image_state = ImageState::Unchanged;
                }
                match image {
                    None => self.postpone(Postponed::Backlog, batch, &window),
                    Some(_) if !(self.may_recognize)() => self.postpone(Postponed::HeavyWork, batch, &window),
                    Some(image) => {
                        let height = image.height();
                        let superseded = self.generation.clone();
                        match unless_superseded(superseded, generation, self.recognize(image)).await? {
                            Ok((result, jpeg)) => {
                                let result = in_window(result, &window.coverage, &window.info.frame);
                                self.results.record(
                                    window_id,
                                    result.clone(),
                                    window.fingerprint.clone(),
                                    batch.mono_time,
                                );
                                // 之后的批次沿用现在的结果，不再指向更早那个待识别的面（它仍会被事后识别）。
                                self.awaiting.forget(window_id);
                                let display = display_of(batch, &window.info);
                                attached = Some(CapturedImage {
                                    jpeg,
                                    display_pixel_height: display.map_or(height, |display| display.pixel_height),
                                });
                                TextExtraction::Fresh(result)
                            }
                            // 没有记下结果：下一批仍会要求重新识别。
                            Err(Unrecognized::Failed) => TextExtraction::Failed,
                            Err(Unrecognized::Overdue) => self.postpone(Postponed::Backlog, batch, &window),
                        }
                    }
                }
            }
        };
        let PendingWindow { info, surface_id, coverage, accessibility, known_secrets, .. } = window;
        Ok(CapturedSurface {
            display_id: info.display_id,
            window_id: Some(window_id),
            app_name: info.app_name,
            app_id: info.app_id,
            window_title: info.title,
            is_focused: info.is_focused,
            text,
            window: Some(WindowSurface {
                pid: info.pid,
                frame: info.frame,
                layer: info.layer,
                z_order: info.z_order,
                visible_region: info.visible_region,
                visible_fraction: info.visible_fraction,
                image_state,
                image_coverage: Some(coverage),
            }),
            accessibility,
            known_secrets,
            image: attached,
            ..CapturedSurface::new(surface_id, SurfaceScope::Window)
        })
    }

    /// 识别出的文字，以及送去识别的那份 JPEG：保存的图像与文字必须出自同一张图。
    async fn recognize(&mut self, image: PixelView) -> Result<(OcrResult, Bytes), Unrecognized> {
        if let Some(Unfinished { recognition, since }) = &mut self.unfinished {
            if timeout_at(*since + Self::RECOGNITION_LIMIT, recognition).await.is_err() {
                return Err(Unrecognized::Overdue);
            }
            self.unfinished = None;
        }
        let started = Instant::now();
        let jpeg = match spawn_blocking(move || image.to_recognition_jpeg()).await {
            Ok(Ok(jpeg)) => jpeg,
            Ok(Err(error)) => return Err(self.recognition_failed(&error.to_string())),
            Err(_) => return Err(self.recognition_failed("the image encoder crashed")),
        };
        let mut recognition = self.start_recognizing(jpeg.clone());
        match timeout(Self::RECOGNITION_LIMIT, &mut recognition).await {
            Ok(Ok(Ok(result))) => {
                self.update(|stats| {
                    stats.ocr_fresh += 1;
                    stats.recognition_time += started.elapsed();
                });
                Ok((result, jpeg))
            }
            Ok(Ok(Err(error))) => Err(self.recognition_failed(&error.to_string())),
            // 崩溃的消息可能引用了正在处理的内容，不能带出来。
            Ok(Err(_)) => Err(self.recognition_failed("the recognizer crashed")),
            Err(_) => {
                self.unfinished = Some(Unfinished { recognition, since: started });
                let overdue = self.update(|stats| {
                    stats.ocr_overdue += 1;
                    stats.ocr_overdue
                });
                if overdue.is_power_of_two() {
                    tracing::warn!(overdue, "the text recognizer does not respond; windows are recognized later");
                }
                Err(Unrecognized::Overdue)
            }
        }
    }

    /// 放在自己的任务里：不等它了，它也照样做完，才知道识别器什么时候空出来。
    fn start_recognizing(&self, jpeg: Bytes) -> Recognition {
        let recognizer = self.recognizer.clone();
        AbortOnDropHandle::new(tokio::spawn(async move { recognizer.recognize(jpeg).await }))
    }

    fn recognition_failed(&self, error: &str) -> Unrecognized {
        let failures = self.update(|stats| {
            stats.ocr_failed += 1;
            stats.ocr_failed
        });
        if failures.is_power_of_two() {
            tracing::warn!(error, failures, "text recognition failed");
        }
        Unrecognized::Failed
    }

    /// 识别一张空白图。没有做成也没有关系：第一个窗口会再试一次。
    fn warm_up(&mut self) {
        if let Ok(blank) = PixelView::whole(PixelImage::filled(64, 64, [0; 3])).to_recognition_jpeg() {
            self.unfinished = Some(Unfinished { recognition: self.start_recognizing(blank), since: Instant::now() });
        }
    }

    /// 记为待事后识别，指向同一批里这块显示器写进原始缓冲的那一帧。那一帧没有写成时无从补做，如实记为跳过。
    fn postpone(&mut self, why: Postponed, batch: &CaptureBatch, window: &PendingWindow) -> TextExtraction {
        self.update(|stats| match why {
            Postponed::Backlog => stats.ocr_backlog += 1,
            Postponed::HeavyWork => stats.ocr_deferred += 1,
        });
        let PendingWindow { info, surface_id, fingerprint, coverage, .. } = window;
        let located = display_of(batch, info).and_then(|display| {
            let is_frame = |surface: &&CapturedSurface| {
                surface.scope == SurfaceScope::Display && surface.display_id == Some(display.display_id)
            };
            let raw_ref = batch.surfaces.iter().find(is_frame)?.raw_ref.as_deref()?;
            let visible = &info.visible_region;
            DeferredRecognition::locate(why.as_str(), raw_ref, *coverage, visible, &display.bounds, None)
        });
        let Some(mut deferred) = located else {
            self.update(|stats| stats.ocr_unrecoverable += 1);
            return TextExtraction::Skipped(why.as_str().to_owned());
        };
        match self.awaiting.plan(info.window_id, fingerprint, batch.mono_time) {
            ResultPlan::Reuse(earlier) => {
                self.update(|stats| stats.ocr_deferred_shared += 1);
                deferred.same_as = Some(earlier);
            }
            ResultPlan::Redo(_) => {
                self.awaiting.record(info.window_id, *surface_id, fingerprint.clone(), batch.mono_time);
            }
        }
        TextExtraction::Deferred(deferred)
    }
}

/// 窗口的画面是从哪块显示器的截图里裁出的。
fn display_of<'a>(batch: &'a CaptureBatch, window: &WindowInfo) -> Option<&'a CapturedDisplay> {
    batch.displays.iter().find(|display| Some(display.display_id) == window.display_id)
}

/// 识别出的坐标相对于裁出的那张图，换成相对窗口完整范围的：窗口移动、露出的部分变化之后仍然成立。
fn in_window(result: OcrResult, coverage: &Rect, window: &Rect) -> OcrResult {
    let place = |line: OcrLine| OcrLine {
        bounds: line.bounds.and_then(|bounds| bounds.converted(coverage, window)).map(|bounds| bounds.clamped()),
        ..line
    };
    OcrResult { lines: result.lines.into_iter().map(place).collect() }
}

#[cfg(test)]
pub(crate) mod fixtures;
#[cfg(test)]
mod tests;
