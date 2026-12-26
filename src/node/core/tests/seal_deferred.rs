//! 事后识别：从原始缓冲里那一帧补上当时没有做的识别。时间全部是虚拟的。

mod seal_fixtures;

use std::collections::BTreeSet;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_node_core::capture::{OcrLine, OcrResult, TextExtraction};
use amai_node_core::clock::Clock;
use amai_node_core::geometry::{Rect, UnitRect};
use amai_node_core::image::PixelImage;
use amai_node_core::outbox::{DeferredRecognitionTask, OutboxError, RecognitionTarget};
use amai_node_core::perception::spool::{FrameAvailability, FrameRef};
use amai_node_core::platform::{RecognizeError, TextRecognizer};
use amai_node_core::seal::deferred::{DeferredDependencies, DeferredRecognizer, RawFrames, RecognitionQueue};
use amai_node_core::sealed::{ImageRedactionState, RecognitionCompletion, SealedImage, SealedText, SealedTextState};
use bytes::Bytes;
use futures::FutureExt;
use futures::future::BoxFuture;
use jiff::Timestamp;
use seal_fixtures::{SECRET, batch, color, decoded, line, recognized, sealer, window};
use tokio::sync::Notify;
use tokio::time::{Instant, sleep};
use tokio_util::task::AbortOnDropHandle;
use uuid::Uuid;

/// 整屏的画面：灰底，尺寸与原始缓冲里的帧相当。
const SCREEN: (u32, u32) = (1350, 1080);
/// 显示器是 1000×800，画面放大到 1.35 倍。窗口占左上方的一块。
const WINDOW: Rect = Rect::new(100.0, 80.0, 500.0, 400.0);
const REGION: UnitRect = UnitRect::new(0.1, 0.1, 0.5, 0.5);

// MARK: 替身

struct VirtualClock {
    start: Timestamp,
    origin: Instant,
}

impl Clock for VirtualClock {
    fn now(&self) -> Timestamp {
        self.start + self.origin.elapsed()
    }

    fn monotonic_nanos(&self) -> u64 {
        u64::try_from(self.origin.elapsed().as_nanos()).unwrap()
    }
}

/// 与发件箱的约定相同：推迟的到了时刻才再给，做完的不再给。
struct Queue {
    clock: Arc<VirtualClock>,
    waiting: Mutex<Vec<(DeferredRecognitionTask, Option<Timestamp>)>>,
    completed: Mutex<Vec<RecognitionCompletion>>,
    is_broken: AtomicBool,
}

impl RecognitionQueue for Queue {
    fn pending(&self, limit: usize) -> BoxFuture<'_, Result<Vec<DeferredRecognitionTask>, OutboxError>> {
        async move {
            if self.is_broken.load(Ordering::SeqCst) {
                return Err(OutboxError::Database(13));
            }
            let now = self.clock.now();
            let waiting = self.waiting.lock().unwrap();
            let due = waiting.iter().filter(|(_, retry_at)| retry_at.is_none_or(|at| at <= now));
            Ok(due.take(limit).map(|(task, _)| task.clone()).collect())
        }
        .boxed()
    }

    fn postpone(&self, id: Uuid, attempts: u32, retry_at: Timestamp) -> BoxFuture<'_, Result<(), OutboxError>> {
        async move {
            let mut waiting = self.waiting.lock().unwrap();
            let (task, due) = waiting.iter_mut().find(|(task, _)| task.surface_id == id).unwrap();
            (task.attempts, *due) = (attempts, Some(retry_at));
            Ok(())
        }
        .boxed()
    }

    fn complete(&self, completions: Vec<RecognitionCompletion>) -> BoxFuture<'_, Result<(), OutboxError>> {
        async move {
            let done: BTreeSet<Uuid> = completions.iter().map(|completion| completion.surface_id).collect();
            self.waiting.lock().unwrap().retain(|(task, _)| !done.contains(&task.surface_id));
            self.completed.lock().unwrap().extend(completions);
            Ok(())
        }
        .boxed()
    }
}

/// 分段名决定结果：`gone…` 已经没有了，`writing…` 在 `finished` 之前还在写，`cursed…` 会崩溃，其余总能取到。
struct Frames {
    picture: PixelImage,
    finished: AtomicBool,
}

impl RawFrames for Frames {
    fn frame(&self, frame: &FrameRef) -> FrameAvailability {
        assert_eq!(frame.index, 3);
        let segment = frame.segment.strip_prefix("2026-12-27/").unwrap();
        if segment.starts_with("writing") && !self.finished.load(Ordering::SeqCst) {
            return FrameAvailability::Pending;
        }
        assert!(!segment.starts_with("cursed"), "a decoder crash");
        if segment.starts_with("gone") {
            FrameAvailability::Expired
        } else {
            FrameAvailability::Available(self.picture.clone())
        }
    }
}

/// 第几次调用（从 0 起）给出什么、要多久，由测试决定。
type Reading = Box<dyn Fn(usize) -> BoxFuture<'static, Result<OcrResult, RecognizeError>> + Send + Sync>;

struct Recognizer {
    reading: Reading,
    /// 每次调用的时刻与收到的画面。
    calls: Mutex<Vec<(Instant, Bytes)>>,
}

impl TextRecognizer for Recognizer {
    fn recognize(&self, jpeg: Bytes) -> BoxFuture<'_, Result<OcrResult, RecognizeError>> {
        let mut calls = self.calls.lock().unwrap();
        calls.push((Instant::now(), jpeg));
        (self.reading)(calls.len() - 1)
    }
}

fn reads(text: OcrResult) -> Reading {
    Box::new(move |_| std::future::ready(Ok(text.clone())).boxed())
}

struct World {
    queue: Arc<Queue>,
    frames: Arc<Frames>,
    recognizer: Arc<Recognizer>,
    is_allowed: Arc<AtomicBool>,
    stores_images: bool,
    excluded: Arc<Mutex<Option<&'static str>>>,
    started: Instant,
}

impl World {
    fn new(tasks: Vec<DeferredRecognitionTask>, reading: Reading) -> Self {
        let started = Instant::now();
        let clock = Arc::new(VirtualClock { start: "2026-12-27T08:30:00Z".parse().unwrap(), origin: started });
        let picture = PixelImage::filled(SCREEN.0, SCREEN.1, [128, 128, 128]);
        Self {
            queue: Arc::new(Queue {
                clock,
                waiting: Mutex::new(tasks.into_iter().map(|task| (task, None)).collect()),
                completed: Mutex::default(),
                is_broken: AtomicBool::new(false),
            }),
            frames: Arc::new(Frames { picture, finished: AtomicBool::new(false) }),
            recognizer: Arc::new(Recognizer { reading, calls: Mutex::default() }),
            is_allowed: Arc::new(AtomicBool::new(true)),
            stores_images: true,
            excluded: Arc::default(),
            started,
        }
    }

    /// 丢弃返回值就停下。
    fn start(&self) -> AbortOnDropHandle<()> {
        let (is_allowed, stores_images, excluded) =
            (self.is_allowed.clone(), self.stores_images, self.excluded.clone());
        let recognizer = DeferredRecognizer::new(DeferredDependencies {
            queue: self.queue.clone(),
            frames: self.frames.clone(),
            recognizer: self.recognizer.clone(),
            sealer: sealer(),
            clock: self.queue.clock.clone(),
            is_allowed: Box::new(move || is_allowed.load(Ordering::SeqCst)),
            is_excluded: Arc::new(move |target| target.app_id.as_deref() == *excluded.lock().unwrap()),
            stores_images: Box::new(move || stores_images),
            duty_cycle: 0.3,
        });
        AbortOnDropHandle::new(tokio::spawn(recognizer.run()))
    }

    /// 一直做到 `seconds` 秒。
    async fn run_until(&self, seconds: u64) {
        let _running = self.start();
        tokio::time::sleep_until(self.started + Duration::from_secs(seconds)).await;
    }

    fn completed(&self) -> Vec<RecognitionCompletion> {
        self.queue.completed.lock().unwrap().clone()
    }

    fn states(&self) -> Vec<(SealedTextState, String)> {
        self.completed().into_iter().map(|completion| (completion.text.state, completion.text.reason)).collect()
    }

    /// 每次识别开始的时刻（秒）。
    fn call_times(&self) -> Vec<u64> {
        self.recognizer.calls.lock().unwrap().iter().map(|(at, _)| (*at - self.started).as_secs()).collect()
    }

    /// 送去识别的画面。
    fn picture(&self, call: usize) -> PixelImage {
        decoded(&self.recognizer.calls.lock().unwrap()[call].1)
    }

    fn attempts(&self) -> Vec<u32> {
        self.queue.waiting.lock().unwrap().iter().map(|(task, _)| task.attempts).collect()
    }
}

fn target(app_id: &str) -> RecognitionTarget {
    RecognitionTarget {
        surface_id: Uuid::new_v4(),
        wall_time: "2026-12-27T08:00:00Z".parse().unwrap(),
        app_name: None,
        app_id: Some(app_id.into()),
        window_title: None,
        is_window: true,
    }
}

fn task_for(segment: &str, targets: Vec<RecognitionTarget>) -> DeferredRecognitionTask {
    DeferredRecognitionTask {
        surface_id: targets[0].surface_id,
        wall_time: targets[0].wall_time,
        reason: "deferred".into(),
        raw_ref: format!("2026-12-27/{segment}.mp4#3"),
        region: REGION,
        visible_parts: Vec::new(),
        coverage: WINDOW,
        frame: WINDOW,
        attempts: 0,
        targets,
    }
}

fn task(segment: &str) -> DeferredRecognitionTask {
    task_for(segment, vec![target("com.example.editor")])
}

fn failed(reason: &str) -> (SealedTextState, String) {
    (SealedTextState::Failed, reason.into())
}

fn fresh() -> (SealedTextState, String) {
    (SealedTextState::Fresh, String::new())
}

// MARK: 补上的内容

#[tokio::test(start_paused = true)]
async fn one_recognition_fills_in_every_window_that_showed_the_picture() {
    let shared = task_for("a", vec![target("com.example.editor"), target("com.example.editor")]);
    let ids: Vec<Uuid> = shared.targets.iter().map(|target| target.surface_id).collect();
    let text = recognized(&format!("export API_KEY={SECRET}\n密码：hunter2\nDeploy checklist"));
    let world = World::new(vec![shared], reads(text));
    world.run_until(1).await;

    let completed = world.completed();
    assert_eq!(world.call_times(), [0]);
    assert_eq!(completed.iter().map(|completion| completion.surface_id).collect::<Vec<_>>(), ids);
    assert_eq!(completed[0].text, completed[1].text);
    let texts: Vec<_> = completed[0].text.blocks.iter().map(|block| (block.text.as_str(), block.l4)).collect();
    assert_eq!(texts, [("export API_KEY=[已脱敏]", true), ("密码：hunter2", true), ("Deploy checklist", false)]);
    let (Some(SealedImage::Encoded(first)), Some(SealedImage::Encoded(second))) =
        (&completed[0].image, &completed[1].image)
    else {
        panic!("expected an image for each window");
    };
    assert_eq!(first, second);
    assert_eq!(first.describe().redaction_state, ImageRedactionState::Masked);
}

#[tokio::test(start_paused = true)]
async fn the_result_is_the_same_as_if_it_had_been_recognized_live() {
    let text = recognized(&format!("export KEY={SECRET}\n密码：hunter2\n\nDeploy checklist"));
    let apps = ["com.example.editor", "com.1password.1password"];
    let world = World::new(vec![task_for("a", apps.map(target).to_vec())], reads(text.clone()));
    world.run_until(1).await;
    for (completion, app) in world.completed().iter().zip(apps) {
        let mut live = window(TextExtraction::Fresh(text.clone()));
        live.app_id = Some(app.into());
        let live = sealer().seal(&batch(vec![live])).batch;
        let without_bounds = |mut text: SealedText| {
            text.blocks.iter_mut().for_each(|block| block.bounds = None);
            text
        };
        assert_eq!(without_bounds(completion.text.clone()), without_bounds(live.surfaces[0].text.clone()));
        assert_eq!(completion.l4_rules_version, live.l4_rules_version);
        assert_eq!(completion.redaction_version, Some(live.redaction_version));
    }
}

#[tokio::test(start_paused = true)]
async fn only_what_the_window_showed_is_recognized() {
    let mut covered = task("a");
    // 右下角被别的窗口盖住。裁剪的边不在整像素上，向外取整。
    covered.region = UnitRect::new(0.1, 0.2, 0.333, 0.5);
    covered.visible_parts = vec![UnitRect::new(0.0, 0.0, 1.0, 0.5), UnitRect::new(0.0, 0.5, 0.5, 0.5)];
    let mut hidden = task("b");
    hidden.visible_parts = vec![UnitRect::new(0.5, 0.5, 0.0, 0.0)];
    let world = World::new(vec![covered, hidden], reads(OcrResult::default()));
    world.run_until(1).await;

    let picture = world.picture(0);
    assert_eq!((picture.width(), picture.height()), (450, 540));
    for (x, y, expected) in [(10, 10, 128), (440, 260, 128), (215, 530, 128), (235, 280, 0), (440, 530, 0)] {
        assert!(color(&picture, x, y).iter().all(|value| value.abs_diff(expected) < 8), "({x}, {y})");
    }
    // 说不出哪一块属于它时全是黑的，不会退回整块。
    let picture = world.picture(1);
    assert!((0..picture.height()).all(|y| picture.row(y).iter().step_by(4).all(|&value| value < 8)));
    assert_eq!(world.states(), vec![(SealedTextState::Empty, String::new()); 2]);
}

#[tokio::test(start_paused = true)]
async fn positions_and_the_image_are_relative_to_the_whole_window() {
    // 窗口的左边在屏幕外，右边被裁掉一点：裁出来的宽是 449.55 像素，取整成 450（显示器上的 1000/3）。
    let mut offscreen = task("a");
    offscreen.region = UnitRect::new(0.0, 0.125, 0.333, 0.5);
    offscreen.coverage = Rect::new(0.0, 100.0, 333.0, 400.0);
    offscreen.frame = Rect::new(-200.0, 100.0, 600.0, 400.0);
    let bounds = Some(UnitRect::new(0.5, 0.5, 0.25, 0.1));
    let text = OcrResult { lines: vec![OcrLine { bounds, ..line("一行", 0.0) }] };
    let world = World::new(vec![offscreen], reads(text));
    world.run_until(1).await;

    let completed = world.completed();
    let block = completed[0].text.blocks[0].bounds.unwrap();
    let expected = [(200.0 + 500.0 / 3.0) / 600.0, 0.5, 250.0 / 3.0 / 600.0, 0.1];
    for (value, expected) in [block.x, block.y, block.width, block.height].into_iter().zip(expected) {
        assert!((value - expected).abs() < 1e-9, "{block:?}");
    }
    let Some(SealedImage::Encoded(image)) = &completed[0].image else { panic!("expected an image") };
    let about = image.describe();
    assert_eq!((about.width, about.height), (810, 540));
}

#[tokio::test(start_paused = true)]
async fn no_image_is_kept_when_images_are_not_stored() {
    let world = World { stores_images: false, ..World::new(vec![task("a")], reads(recognized("一行"))) };
    world.run_until(1).await;
    assert_eq!(world.states(), [fresh()]);
    assert_eq!(world.completed()[0].image, None);
}

// MARK: 做不成的

#[tokio::test(start_paused = true)]
async fn a_picture_that_is_gone_or_unusable_is_given_up_with_the_reason() {
    let malformed = DeferredRecognitionTask { raw_ref: "seg.mp4".into(), ..task("a") };
    let tiny = DeferredRecognitionTask { region: UnitRect::new(0.5, 0.5, 0.001, 0.001), ..task("a") };
    let unknown = DeferredRecognitionTask { region: UnitRect::new(f64::NAN, 0.0, 0.5, 0.5), ..task("a") };
    let world = World::new(vec![task("gone"), malformed, tiny, unknown], reads(recognized("一行")));
    world.run_until(1).await;
    let reasons = ["frame-expired", "frame-expired", "region-too-small", "region-too-small"];
    assert_eq!(world.states(), reasons.map(failed));
    assert!(world.call_times().is_empty());
    assert!(world.completed().iter().all(|completion| completion.image.is_none()));
}

#[tokio::test(start_paused = true)]
async fn a_frame_still_being_written_is_looked_at_again_later() {
    let world = World::new(vec![task("writing")], reads(recognized("一行")));
    let _running = world.start();
    sleep(Duration::from_secs(100)).await;
    assert!(world.completed().is_empty() && world.call_times().is_empty());
    assert_eq!(world.attempts(), [0]);
    world.frames.finished.store(true, Ordering::SeqCst);
    sleep(Duration::from_secs(30)).await;
    assert_eq!(world.states(), [fresh()]);
}

#[tokio::test(start_paused = true)]
async fn a_failed_recognition_is_tried_again_and_then_given_up() {
    let failing: Reading = Box::new(|_| std::future::ready(Err(RecognizeError("no model".into()))).boxed());
    let world = World::new(vec![task("a")], failing);
    let _running = world.start();
    sleep(Duration::from_secs(50)).await;
    assert_eq!((world.attempts(), world.completed().len()), (vec![1], 0));
    sleep(Duration::from_secs(600)).await;
    // 每 30 秒看一次，失败之后隔 60 秒再试。
    assert_eq!(world.call_times(), [0, 60, 120]);
    assert_eq!(world.states(), [failed("recognition")]);
}

/// 一帧让解码崩溃时，不能一直挡在最前面。
#[tokio::test(start_paused = true)]
async fn a_frame_that_crashes_the_decoder_does_not_block_the_others() {
    let world = World::new(vec![task("cursed"), task("a")], reads(recognized("一行")));
    world.run_until(600).await;
    assert_eq!(world.states(), [fresh(), failed("recognition")]);
}

#[tokio::test(start_paused = true)]
async fn an_overdue_recognition_must_end_before_another_starts() {
    let release = Arc::new(Notify::new());
    let reading: Reading = {
        let release = release.clone();
        Box::new(move |call| {
            let release = release.clone();
            async move {
                if call == 0 {
                    release.notified().await;
                    return Ok(recognized("迟到的结果"));
                }
                Ok(recognized("一行"))
            }
            .boxed()
        })
    };
    let world = World::new(vec![task("a"), task("b")], reading);
    let _running = world.start();
    sleep(Duration::from_secs(900)).await;
    assert_eq!(world.call_times(), [0]);
    assert_eq!(world.attempts(), [1, 0]);
    release.notify_one();
    sleep(Duration::from_secs(31)).await;
    let texts: Vec<_> = world.completed().iter().map(|completion| completion.text.blocks[0].text.clone()).collect();
    assert_eq!(texts, ["一行", "一行"]);
}

#[tokio::test(start_paused = true)]
async fn trouble_with_the_outbox_is_survived() {
    let world = World::new(vec![task("a")], reads(recognized("一行")));
    world.queue.is_broken.store(true, Ordering::SeqCst);
    let _running = world.start();
    sleep(Duration::from_secs(100)).await;
    world.queue.is_broken.store(false, Ordering::SeqCst);
    sleep(Duration::from_secs(30)).await;
    assert_eq!(world.states(), [fresh()]);
}

// MARK: 什么时候做

fn takes(seconds: u64) -> Reading {
    Box::new(move |_| {
        async move {
            sleep(Duration::from_secs(seconds)).await;
            Ok(recognized("一行"))
        }
        .boxed()
    })
}

#[tokio::test(start_paused = true)]
async fn it_works_only_while_heavy_work_is_allowed() {
    let world = World::new(vec![task("a"), task("b"), task("c")], takes(3));
    let allow = |is_allowed| world.is_allowed.store(is_allowed, Ordering::SeqCst);
    let _running = world.start();
    sleep(Duration::from_secs(2)).await;
    // 正在做的做完，后面的等到允许的时候。
    allow(false);
    sleep(Duration::from_secs(600)).await;
    assert_eq!((world.call_times(), world.states()), (vec![0], vec![fresh()]));
    allow(true);
    sleep(Duration::from_secs(60)).await;
    assert_eq!(world.completed().len(), 3);
}

#[tokio::test(start_paused = true)]
async fn it_rests_after_each_recognition() {
    let world = World::new(vec![task("a"), task("b"), task("c")], takes(3));
    world.run_until(100).await;
    assert_eq!(world.call_times(), [0, 10, 20]);
    // 一次做了很久时最多歇 30 秒。
    let world = World::new(vec![task("a"), task("b")], takes(20));
    world.run_until(100).await;
    assert_eq!(world.call_times(), [0, 50]);
}

#[tokio::test(start_paused = true)]
async fn a_long_backlog_is_worked_off_without_waiting_for_the_next_round() {
    let world = World::new((0..45).map(|_| task("a")).collect(), reads(recognized("一行")));
    world.run_until(5).await;
    assert_eq!(world.completed().len(), 45);
}

#[tokio::test(start_paused = true)]
async fn stopping_halfway_writes_nothing_and_is_not_a_failure() {
    let world = World::new(vec![task("a")], takes(10));
    world.run_until(5).await;
    sleep(Duration::from_secs(60)).await;
    assert!(world.completed().is_empty());
    assert_eq!(world.attempts(), [0]);
    // 识别本身也停了，没有谁还留着它。
    assert_eq!(Arc::strong_count(&world.recognizer), 1);
    let _running = world.start();
    sleep(Duration::from_secs(11)).await;
    assert_eq!(world.states(), [fresh()]);
}

// MARK: 规则改过之后

#[tokio::test(start_paused = true)]
async fn windows_excluded_by_the_rules_in_force_now_get_no_text() {
    let excluded = (SealedTextState::Skipped, "excluded".to_owned());
    let reader = || target("com.example.reader");
    let shared = task_for("b", vec![reader(), target("com.example.editor")]);
    let world = World::new(vec![task_for("a", vec![reader()]), shared], takes(5));
    *world.excluded.lock().unwrap() = Some("com.example.reader");
    world.run_until(60).await;
    // 只剩被排除的窗口时根本不去识别。
    assert_eq!(world.call_times().len(), 1);
    assert_eq!(world.states(), [excluded.clone(), excluded.clone(), fresh()]);
    let completed = world.completed();
    assert!(completed[1].text.blocks.is_empty() && completed[1].image.is_none());

    // 识别进行到一半时才排除的也不写。
    let world = World::new(vec![task("a")], takes(5));
    let _running = world.start();
    sleep(Duration::from_secs(2)).await;
    *world.excluded.lock().unwrap() = Some("com.example.editor");
    sleep(Duration::from_secs(10)).await;
    assert_eq!(world.states(), [excluded]);
}
