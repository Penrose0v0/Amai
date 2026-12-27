//! 事后识别：省电或识别积压时没有做的文字识别，等允许做重活时补上。
//!
//! 画面取自原始缓冲里采集那一刻的整屏帧，裁出窗口露出来的部分去识别。结果与正常批次走同一条封装，写回等着它的每一个面。
//!
//! 缓冲里的帧比实时识别用的画面小，小字更容易读错、读漏；帧过了保留期就没有了，那段时间的屏幕文字也随之没有
//! （控件文字不受影响）。做不成的如实记下原因，不补造。

use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

use bytes::Bytes;
use futures::future::BoxFuture;
use jiff::Timestamp;
use tokio::task::spawn_blocking;
use tokio::time::{Instant, sleep, timeout};
use tokio_util::task::AbortOnDropHandle;
use uuid::Uuid;

use super::Sealer;
use super::image::Picture;
use super::pixels::{self, PixelRect};
use crate::capture::OcrResult;
use crate::clock::Clock;
use crate::geometry::{Rect, UnitRect};
use crate::image::PixelImage;
use crate::outbox::{DeferredRecognitionTask, OutboxError, RecognitionTarget};
use crate::perception::spool::{FrameAvailability, FrameRef, RawSpool};
use crate::perception::windows::PixelView;
use crate::platform::{RecognizeError, TextRecognizer};
use crate::rules::ExactSecrets;
use crate::sealed::{RecognitionCompletion, SealedText, SealedTextState};

/// 一轮最多取这么多次识别来做。
const BATCH: usize = 20;
/// 做完一轮之后隔多久再看。上一轮取满了说明还有，很快接着做。
const INTERVAL: Duration = Duration::from_secs(30);
const NEXT_BATCH_DELAY: Duration = Duration::from_secs(1);
/// 一次识别的时限。
const RECOGNITION_TIMEOUT: Duration = Duration::from_secs(30);
/// 识别失败（出错、超时）之后隔多久再试，几次之后放弃。
const RETRY_DELAY: Duration = Duration::from_secs(60);
const MAX_ATTEMPTS: u32 = 3;
/// 那一帧所在的分段还在写时隔多久再看，不算失败。
const PENDING_FRAME_DELAY: Duration = Duration::from_secs(20);
/// 做完一次最多歇这么久。
const MAX_REST: Duration = Duration::from_secs(30);
/// 裁出来的边长不到这么多像素时，没有可识别的内容。
const MIN_CROP_SIDE: f64 = 4.0;

/// 放弃的原因，随结果交给 Hub，界面据此说明。取值是持久化的。
const FRAME_EXPIRED: &str = "frame-expired";
const UNREADABLE_FRAME: &str = "unreadable-frame";
const REGION_TOO_SMALL: &str = "region-too-small";
const RECOGNITION_FAILED: &str = "recognition";
const EXCLUDED: &str = "excluded";

/// 等着事后识别的面：从这里取，结果写回这里。实现是发件箱。
pub trait RecognitionQueue: Send + Sync {
    /// 现在可以做的，从早到晚，最多 `limit` 项；推迟过的到了时刻再给。
    fn pending(&self, limit: usize) -> BoxFuture<'_, Result<Vec<DeferredRecognitionTask>, OutboxError>>;

    /// 这次没有做成：`retry_at` 之后再给。`attempts` 是累计失败的次数。
    fn postpone(&self, surface_id: Uuid, attempts: u32, retry_at: Timestamp) -> BoxFuture<'_, Result<(), OutboxError>>;

    /// 补上结果，这些面不再等待。已经不在等待中的（用户删除了那段时间）跳过，不会写回来。
    fn complete(&self, completions: Vec<RecognitionCompletion>) -> BoxFuture<'_, Result<(), OutboxError>>;
}

/// 采集时留下的整屏画面。实现是原始缓冲。
pub trait RawFrames: Send + Sync {
    /// 取回一帧。阻塞调用。
    fn frame(&self, frame: &FrameRef) -> FrameAvailability;
}

impl RawFrames for RawSpool {
    fn frame(&self, frame: &FrameRef) -> FrameAvailability {
        RawSpool::frame(self, frame)
    }
}

type Condition = Box<dyn Fn() -> bool + Send + Sync>;

/// 事后识别所需的一切。
pub struct DeferredDependencies {
    pub queue: Arc<dyn RecognitionQueue>,
    pub frames: Arc<dyn RawFrames>,
    pub recognizer: Arc<dyn TextRecognizer>,
    /// 与封装正常批次的是同一个：补上的内容与入库时的内容规则相同。
    pub sealer: Sealer,
    pub clock: Arc<dyn Clock>,
    /// 现在能不能做重活，见 [`HeavyWorkPolicy`](crate::perception::heavy_work::HeavyWorkPolicy)。每做一次之前都问。
    pub is_allowed: Condition,
    /// 按**现在**的规则，这个面所在的窗口是不是已被排除。等待期间规则可能改过：被排除的不会因为补做而多出文字。
    pub is_excluded: Arc<dyn Fn(&RecognitionTarget) -> bool + Send + Sync>,
    /// 识别之后要不要把画面也一并保存。
    pub stores_images: Condition,
    /// 忙的时间占的比例，0–1。
    pub duty_cycle: f64,
}

/// 见模块说明。
pub struct DeferredRecognizer {
    deps: DeferredDependencies,
    /// 每忙一秒歇几秒。
    rest_ratio: f64,
    /// 过了时限还没结束的那次识别。识别器未必停得下来：等它真的结束再开始新的，同一时刻最多一次在跑。
    overdue: Option<Recognition>,
}

type Recognition = AbortOnDropHandle<Result<OcrResult, RecognizeError>>;

/// 一次识别的结论。
enum Outcome {
    /// 每个面一条：补上的文字，或放弃的原因。
    Settled(Vec<RecognitionCompletion>),
    Later {
        attempts: u32,
        delay: Duration,
    },
}

/// 一轮里各种结论的个数，供日志使用。
type Tally = BTreeMap<&'static str, u32>;

impl DeferredRecognizer {
    pub fn new(deps: DeferredDependencies) -> Self {
        let duty_cycle = deps.duty_cycle;
        let rest_ratio = if duty_cycle > 0.0 && duty_cycle < 1.0 { 1.0 / duty_cycle - 1.0 } else { 0.0 };
        Self { deps, rest_ratio, overdue: None }
    }

    /// 一直做下去，直到这个 future 被丢弃。那时正在做的一次既不写入也不算失败：它还在等待，下次启动后再做。
    pub async fn run(mut self) {
        loop {
            let mut tally = Tally::new();
            let has_more = self.run_batch(&mut tally).await.unwrap_or_else(|error| {
                tracing::error!(target: "seal.deferred", %error, "deferred recognition stopped early");
                false
            });
            if !tally.is_empty() {
                tracing::info!(target: "seal.deferred", ?tally, "deferred recognition");
            }
            sleep(if has_more { NEXT_BATCH_DELAY } else { INTERVAL }).await;
        }
    }

    /// 做一轮，返回是不是还有。
    async fn run_batch(&mut self, tally: &mut Tally) -> Result<bool, OutboxError> {
        if self.overdue.as_ref().is_some_and(|recognition| !recognition.is_finished()) {
            return Ok(false);
        }
        self.overdue = None;
        if !(self.deps.is_allowed)() {
            return Ok(false);
        }
        let tasks = self.deps.queue.pending(BATCH).await?;
        let has_more = tasks.len() >= BATCH;
        for task in tasks {
            if !(self.deps.is_allowed)() {
                return Ok(false);
            }
            let started = Instant::now();
            let surface_id = task.surface_id;
            match self.process(task, tally).await {
                Outcome::Settled(completions) => self.deps.queue.complete(completions).await?,
                Outcome::Later { attempts, delay } => {
                    self.deps.queue.postpone(surface_id, attempts, self.deps.clock.now() + delay).await?;
                }
            }
            if self.overdue.is_some() {
                return Ok(false);
            }
            let rest = started.elapsed().as_secs_f64() * self.rest_ratio;
            sleep(Duration::from_secs_f64(rest.min(MAX_REST.as_secs_f64()))).await;
        }
        Ok(has_more)
    }

    async fn process(&mut self, task: DeferredRecognitionTask, tally: &mut Tally) -> Outcome {
        let mut count = |what| *tally.entry(what).or_default() += 1;
        let is_excluded = self.deps.is_excluded.clone();
        if task.targets.iter().all(|target| is_excluded(target)) {
            count(EXCLUDED);
            return self.give_up(&task, SealedTextState::Skipped, EXCLUDED);
        }

        let task = Arc::new(task);
        let (frames, wanted, keeps_pixels) = (self.deps.frames.clone(), task.clone(), (self.deps.stores_images)());
        let crop = match spawn_blocking(move || Crop::take(frames.as_ref(), &wanted, keeps_pixels)).await {
            Ok(Ok(crop)) => crop,
            Ok(Err(Obstacle::FramePending)) => {
                count("frame-pending");
                return Outcome::Later { attempts: task.attempts, delay: PENDING_FRAME_DELAY };
            }
            Ok(Err(Obstacle::Never(reason))) => {
                count(reason);
                return self.give_up(&task, SealedTextState::Failed, reason);
            }
            Err(_) => return self.failed(&task, tally, "the frame could not be processed"),
        };
        let text = match self.recognize(crop.jpeg.clone()).await {
            Ok(text) => text,
            Err(why) => return self.failed(&task, tally, &why),
        };

        let (sealer, wanted) = (self.deps.sealer.clone(), task.clone());
        match spawn_blocking(move || crop.seal(&sealer, &wanted, text, is_excluded.as_ref())).await {
            Ok(completions) => {
                count("recognized");
                Outcome::Settled(completions)
            }
            Err(_) => self.failed(&task, tally, "the result could not be sealed"),
        }
    }

    /// 没有做成时给出原因，供日志使用。
    async fn recognize(&mut self, jpeg: Bytes) -> Result<OcrResult, String> {
        let recognizer = self.deps.recognizer.clone();
        // 放在自己的任务里：到了时限不丢弃它，才知道它什么时候真的结束。
        let mut recognition: Recognition =
            AbortOnDropHandle::new(tokio::spawn(async move { recognizer.recognize(jpeg).await }));
        match timeout(RECOGNITION_TIMEOUT, &mut recognition).await {
            Ok(Ok(result)) => result.map_err(|error| error.to_string()),
            // 崩溃的消息可能引用了正在处理的内容，不能带出来。
            Ok(Err(_)) => Err("the recognizer crashed".into()),
            Err(_) => {
                self.overdue = Some(recognition);
                Err("the recognizer is overdue".into())
            }
        }
    }

    fn failed(&self, task: &DeferredRecognitionTask, tally: &mut Tally, why: &str) -> Outcome {
        let attempts = task.attempts + 1;
        tracing::warn!(target: "seal.deferred", why, attempts, "a postponed recognition failed");
        if attempts < MAX_ATTEMPTS {
            *tally.entry("retrying").or_default() += 1;
            return Outcome::Later { attempts, delay: RETRY_DELAY };
        }
        *tally.entry(RECOGNITION_FAILED).or_default() += 1;
        self.give_up(task, SealedTextState::Failed, RECOGNITION_FAILED)
    }

    fn give_up(&self, task: &DeferredRecognitionTask, state: SealedTextState, reason: &str) -> Outcome {
        let text = SealedText::new(state, reason);
        let completions = task.targets.iter().map(|it| self.deps.sealer.completion(it.surface_id, text.clone()));
        Outcome::Settled(completions.collect())
    }
}

/// 裁不出画面的原因。
enum Obstacle {
    /// 所在的分段还在写。
    FramePending,
    /// 不会再有了。
    Never(&'static str),
}

/// 裁出来的窗口画面。没有脱敏，只在内存里。
struct Crop {
    /// 送去识别的那一份。
    jpeg: Bytes,
    /// 只在要保存画面时留着。
    pixels: Option<PixelImage>,
    /// 实际裁出的范围（全局坐标）。取整到像素之后与任务里的略有出入，坐标换算以它为准。
    coverage: Rect,
}

impl Crop {
    fn take(frames: &dyn RawFrames, task: &DeferredRecognitionTask, keeps_pixels: bool) -> Result<Self, Obstacle> {
        let frame = task.raw_ref.parse().map_err(|_| Obstacle::Never(FRAME_EXPIRED))?;
        let frame = match frames.frame(&frame) {
            FrameAvailability::Available(image) => image,
            FrameAvailability::Pending => return Err(Obstacle::FramePending),
            FrameAvailability::Expired => return Err(Obstacle::Never(FRAME_EXPIRED)),
        };

        let region = task.region.in_space(&Rect::new(0.0, 0.0, frame.width().into(), frame.height().into()));
        let is_legible = |rect: &Rect| rect.width >= MIN_CROP_SIDE && rect.height >= MIN_CROP_SIDE;
        let (rect, coverage) = PixelRect::covering(&region, &frame)
            .filter(|rect| is_legible(&rect.as_rect()))
            .and_then(|rect| Some((rect, UnitRect::of(&rect.as_rect(), &region)?.in_space(&task.coverage))))
            .ok_or(Obstacle::Never(REGION_TOO_SMALL))?;
        // 别的窗口盖住的地方是黑的，它们的内容不会算到这个窗口头上。
        let visible: Vec<PixelRect> = if task.visible_parts.is_empty() {
            vec![rect]
        } else {
            let parts = task.visible_parts.iter().map(|part| part.in_space(&region));
            parts.filter_map(|part| PixelRect::covering(&part, &frame)).collect()
        };
        let pixels = pixels::crop(&frame, rect, &visible);
        drop(frame);
        // 与实时识别用同一种编码。
        let jpeg = PixelView::whole(pixels.clone()).to_recognition_jpeg();
        let jpeg = jpeg.map_err(|_| Obstacle::Never(UNREADABLE_FRAME))?;
        Ok(Self { jpeg, pixels: keeps_pixels.then_some(pixels), coverage })
    }

    /// 封装识别的结果，每个面一条。画面相同，图像只封装一次；L4 按各个面自己的应用判定。
    fn seal(
        self,
        sealer: &Sealer,
        task: &DeferredRecognitionTask,
        mut text: OcrResult,
        is_excluded: &dyn Fn(&RecognitionTarget) -> bool,
    ) -> Vec<RecognitionCompletion> {
        // 识别给出的是裁剪图里的坐标，入库的坐标相对窗口的完整范围。
        for line in &mut text.lines {
            let bounds = line.bounds.and_then(|bounds| bounds.converted(&self.coverage, &task.frame));
            line.bounds = bounds.map(|bounds| bounds.clamped());
        }
        let image = self.pixels.map(|pixels| {
            // 采集那一刻的密码框位置没有留下来，只按识别出的凭据行遮挡。
            let (coverage, frame) = (self.coverage, task.frame);
            sealer.seal_picture(
                Picture { pixels, coverage, frame, text: &text, exact: &ExactSecrets::default(), hidden_elements: &[] },
                1.0,
            )
        });
        let complete = |target: &RecognitionTarget| {
            if is_excluded(target) {
                return sealer.completion(target.surface_id, SealedText::new(SealedTextState::Skipped, EXCLUDED));
            }
            let completion = sealer.seal_recognition(target.surface_id, target.app_id.as_deref(), &text);
            RecognitionCompletion { image: image.clone(), ..completion }
        };
        task.targets.iter().map(complete).collect()
    }
}
