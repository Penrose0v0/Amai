use std::sync::atomic::{AtomicBool, Ordering};

use jiff::Timestamp;

use super::fixtures::{FakeRecognizer, RecordingSink, recognized};
use super::*;
use crate::capture::TriggerKind;
use crate::geometry::UnitRect;
use crate::image::PixelImage;
use crate::perception::windows::fixtures::{MAIN, RED, excluding, inventory, window};

const FRAME: Rect = Rect::new(100.0, 100.0, 400.0, 200.0);

struct Rig {
    generation: Generation,
    recognizer: Arc<FakeRecognizer>,
    sink: Arc<RecordingSink>,
    may_recognize: Arc<AtomicBool>,
    queue: ExtractionQueue,
}

impl Rig {
    fn new(recognizer: FakeRecognizer) -> Self {
        let generation = Generation::default();
        let recognizer = Arc::new(recognizer);
        let sink = Arc::new(RecordingSink::default());
        let may_recognize = Arc::new(AtomicBool::new(true));
        let allowed = may_recognize.clone();
        let gate: RecognitionGate = Arc::new(move || allowed.load(Ordering::SeqCst));
        let queue = ExtractionQueue::spawn(recognizer.clone(), sink.clone(), gate, &generation);
        Self { generation, recognizer, sink, may_recognize, queue }
    }

    fn submit(&self, second: u64, windows: Vec<PendingWindow>) {
        self.queue.submit(PendingBatch { batch: batch(second), windows, generation: self.generation.current() });
    }

    /// 提交一批，等它处理完，返回交给下游的那一份。
    async fn deliver(&self, second: u64, windows: Vec<PendingWindow>) -> CaptureBatch {
        self.submit(second, windows);
        self.queue.flush().await;
        let mut batches = self.sink.take();
        assert_eq!(batches.len(), 1);
        batches.remove(0)
    }

    async fn wait_for_recognition(&self, calls: u64) {
        while self.recognizer.calls() < calls {
            tokio::task::yield_now().await;
        }
    }
}

/// 第 `second` 秒的批次：主屏一块显示器，画面在原始缓冲里的帧号就是秒数。
fn batch(second: u64) -> CaptureBatch {
    let at = Timestamp::from_second(second as i64).unwrap();
    let mut batch = CaptureBatch::new(CaptureBatch::make_id(at), at, second * 1_000_000_000, TriggerKind::Timer.into());
    batch.displays =
        vec![CapturedDisplay { display_id: 1, bounds: MAIN.bounds, pixel_width: 2000, pixel_height: 1600 }];
    batch.surfaces = vec![CapturedSurface {
        display_id: Some(1),
        raw_ref: Some(format!("2026-12-27/a.mp4#{second}")),
        text: TextExtraction::Skipped("windows".into()),
        ..CapturedSurface::new(Uuid::new_v4(), SurfaceScope::Display)
    }];
    batch
}

/// `image` 决定画面的指纹：相同就是同一屏。
fn pending(window_id: u32, image: u64) -> PendingWindow {
    let mut windows = inventory(&[window(window_id, FRAME)], Some(100), &excluding([])).windows;
    PendingWindow {
        info: windows.remove(0),
        surface_id: Uuid::new_v4(),
        fingerprint: ScreenFingerprint::layout_only(image),
        image: Some(PixelView::whole(PixelImage::filled(40, 20, RED))),
        coverage: FRAME,
        accessibility: AccessibilityExtraction::Skipped("none".into()),
    }
}

const A: u64 = 0;
const B: u64 = 0xFFFF;
const C: u64 = 0xFFFF_0000;

/// 识别结果在窗口铺满画面时的样子。
fn text(call: u64) -> OcrResult {
    recognized(call, FakeRecognizer::BOUNDS)
}

fn texts(batch: &CaptureBatch) -> Vec<&TextExtraction> {
    batch.surfaces.iter().skip(1).map(|surface| &surface.text).collect()
}

fn deferral(surface: &CapturedSurface) -> &DeferredRecognition {
    match &surface.text {
        TextExtraction::Deferred(deferred) => deferred,
        other => panic!("expected a deferral, got {other:?}"),
    }
}

#[tokio::test]
async fn batches_arrive_complete_and_in_order() {
    let rig = Rig::new(FakeRecognizer::new());
    rig.submit(1, vec![pending(7, A), pending(8, A)]);
    let mut skipped = batch(2);
    skipped.surfaces.clear();
    skipped.skip_reason = Some("secureInput".into());
    rig.queue.submit(PendingBatch { batch: skipped, windows: Vec::new(), generation: 0 });
    // 只露出右半边的窗口：识别出的坐标换成相对整个窗口的。
    let half = Rect::new(300.0, 100.0, 200.0, 200.0);
    rig.submit(3, vec![PendingWindow { coverage: half, ..pending(7, B) }]);
    rig.queue.flush().await;

    let batches = rig.sink.take();
    assert_eq!(batches.iter().map(|batch| batch.mono_time / 1_000_000_000).collect::<Vec<_>>(), [1, 2, 3]);
    let first = &batches[0].surfaces;
    assert_eq!(first.iter().map(|surface| surface.window_id).collect::<Vec<_>>(), [None, Some(7), Some(8)]);
    assert_eq!(first[1].text, TextExtraction::Fresh(text(1)));
    assert_eq!(first[1].window_title.as_deref(), Some("Untitled"));
    let image = first[1].image.as_ref().unwrap();
    assert_eq!(image.display_pixel_height, 1600);
    assert!(image.jpeg.starts_with(&[0xFF, 0xD8]));
    assert_eq!(first[1].window.as_ref().unwrap().image_state, ImageState::Changed);

    assert!(batches[1].surfaces.is_empty() && batches[1].skip_reason.is_some());
    let placed = recognized(3, UnitRect::new(0.5, 0.0, 0.25, 0.5));
    assert_eq!(batches[2].surfaces[1].text, TextExtraction::Fresh(placed));
    let stats = rig.queue.stats();
    assert_eq!((stats.batches, stats.skip_batches, stats.window_surfaces, stats.ocr_fresh), (3, 1, 3, 3));
}

#[tokio::test]
async fn an_unchanged_window_keeps_its_text() {
    let rig = Rig::new(FakeRecognizer::new());
    rig.deliver(1, vec![pending(7, A)]).await;
    let mut skipped = batch(2);
    skipped.skip_reason = Some("userPaused".into());
    rig.queue.submit(PendingBatch { batch: skipped, windows: Vec::new(), generation: 0 });
    rig.queue.flush().await;
    rig.sink.take();

    // 中间跳过的一次不说明窗口不在了。
    let unchanged = rig.deliver(3, vec![pending(7, A)]).await;
    let surface = &unchanged.surfaces[1];
    assert_eq!(surface.text, TextExtraction::Reused(text(1)));
    assert_eq!(surface.window.as_ref().unwrap().image_state, ImageState::Unchanged);
    assert!(surface.image.is_none(), "the image belongs to the batch that recognized it");

    let changed = rig.deliver(4, vec![pending(7, B)]).await;
    assert_eq!(texts(&changed), [&TextExtraction::Fresh(text(2))]);

    // 沿用得太久：再识别一次，但画面仍是没变的。
    let refreshed = rig.deliver(400, vec![pending(7, B)]).await;
    assert_eq!(texts(&refreshed), [&TextExtraction::Fresh(text(3))]);
    assert_eq!(refreshed.surfaces[1].window.as_ref().unwrap().image_state, ImageState::Unchanged);

    // 离开过屏幕的窗口重新识别。
    rig.deliver(401, vec![pending(8, A)]).await;
    let back = rig.deliver(402, vec![pending(7, B)]).await;
    assert_eq!(texts(&back), [&TextExtraction::Fresh(text(5))]);
}

/// 识别跟不上时只有前几批留着画面，后面的指向各自写进原始缓冲的那一帧。
#[tokio::test]
async fn a_backlog_defers_recognition_to_the_raw_frames() {
    let rig = Rig::new(FakeRecognizer::held());
    let images = [A, B, C, B, B, C];
    let surface_ids: Vec<Uuid> = (1..)
        .zip(images)
        .map(|(second, image)| {
            let window = pending(7, image);
            let id = window.surface_id;
            rig.submit(second, vec![window]);
            id
        })
        .collect();
    rig.recognizer.release(images.len());
    rig.queue.flush().await;

    let batches = rig.sink.take();
    let fresh: Vec<_> = batches[..3].iter().flat_map(texts).cloned().collect();
    assert_eq!(fresh, [1, 2, 3].map(|call| TextExtraction::Fresh(text(call))));
    let fourth = deferral(&batches[3].surfaces[1]);
    assert_eq!((fourth.reason.as_str(), fourth.raw_ref.as_str()), ("backlog", "2026-12-27/a.mp4#4"));
    assert_eq!(fourth.region, UnitRect::new(0.1, 0.125, 0.4, 0.25));
    assert_eq!((fourth.coverage, fourth.same_as), (FRAME, None));
    // 与第四批是同一屏：事后只识别一次。
    assert_eq!(deferral(&batches[4].surfaces[1]).same_as, Some(surface_ids[3]));
    // 与第三批识别过的是同一屏：没有画面也能沿用。
    assert_eq!(texts(&batches[5]), [&TextExtraction::Reused(text(3))]);

    let stats = rig.queue.stats();
    assert_eq!((stats.ocr_backlog, stats.ocr_deferred_shared, stats.ocr_unrecoverable), (2, 1, 0));
    // 名额已经让出：之后的批次照常识别。
    rig.recognizer.release(1);
    let next = rig.deliver(7, vec![pending(7, A)]).await;
    assert_eq!(texts(&next), [&TextExtraction::Fresh(text(4))]);
}

#[tokio::test]
async fn recognition_waits_while_heavy_work_is_not_allowed() {
    let rig = Rig::new(FakeRecognizer::new());
    rig.may_recognize.store(false, Ordering::SeqCst);
    let first = rig.deliver(1, vec![pending(7, A)]).await;
    let deferred = deferral(&first.surfaces[1]);
    assert_eq!((deferred.reason.as_str(), deferred.same_as), ("deferred", None));
    assert!(first.surfaces[1].image.is_none());
    let same = rig.deliver(2, vec![pending(7, A)]).await;
    assert_eq!(deferral(&same.surfaces[1]).same_as, Some(first.surfaces[1].id));

    rig.may_recognize.store(true, Ordering::SeqCst);
    let allowed = rig.deliver(3, vec![pending(7, B)]).await;
    assert_eq!(texts(&allowed), [&TextExtraction::Fresh(text(1))]);
    rig.may_recognize.store(false, Ordering::SeqCst);
    assert_eq!(texts(&rig.deliver(4, vec![pending(7, B)]).await), [&TextExtraction::Reused(text(1))]);
    // 中间识别过一次之后，不再指向更早那个待识别的面。
    let again = rig.deliver(5, vec![pending(7, A)]).await;
    assert_eq!(deferral(&again.surfaces[1]).same_as, None);
}

/// 原始缓冲里没有那一帧（没写成，或窗口不在任何一块截到的屏幕上）：事后也没有东西可以识别。
#[tokio::test]
async fn a_deferral_needs_a_raw_frame() {
    let rig = Rig::new(FakeRecognizer::new());
    rig.may_recognize.store(false, Ordering::SeqCst);
    let mut without_frame = batch(1);
    without_frame.surfaces.clear();
    let elsewhere = PendingWindow { coverage: Rect::new(5000.0, 0.0, 400.0, 200.0), ..pending(7, A) };
    rig.queue.submit(PendingBatch { batch: without_frame, windows: vec![pending(7, A)], generation: 0 });
    rig.submit(2, vec![elsewhere]);
    rig.queue.flush().await;
    let skipped = TextExtraction::Skipped("deferred".into());
    let batches = rig.sink.take();
    assert_eq!(batches[0].surfaces[0].text, skipped);
    assert_eq!(texts(&batches[1]), [&skipped]);
    assert_eq!(rig.queue.stats().ocr_unrecoverable, 2);
    // 没有存下来的面不会被指向。
    let next = rig.deliver(3, vec![pending(7, A)]).await;
    assert_eq!(deferral(&next.surfaces[1]).same_as, None);
}

#[tokio::test]
async fn a_failed_recognition_is_tried_again() {
    let rig = Rig::new(FakeRecognizer::new());
    rig.recognizer.fail_next("busy");
    let failed = rig.deliver(1, vec![pending(7, A), pending(8, A)]).await;
    assert_eq!(texts(&failed), [&TextExtraction::Failed, &TextExtraction::Fresh(text(2))]);
    assert!(failed.surfaces[1].image.is_none());
    let retried = rig.deliver(2, vec![pending(7, A), pending(8, A)]).await;
    assert_eq!(texts(&retried), [&TextExtraction::Fresh(text(3)), &TextExtraction::Reused(text(2))]);
    assert_eq!(rig.queue.stats().ocr_failed, 1);
}

#[tokio::test(start_paused = true)]
async fn a_recognizer_that_hangs_costs_one_window_at_a_time() {
    let rig = Rig::new(FakeRecognizer::held());
    let started = Instant::now();
    // 第一次要加载模型，等得久一些。
    assert_eq!(texts(&rig.deliver(1, vec![pending(7, A)]).await), [&TextExtraction::Failed]);
    assert_eq!(started.elapsed().as_secs(), 120);
    rig.recognizer.release(1);
    rig.deliver(2, vec![pending(7, A)]).await;
    let started = Instant::now();
    assert_eq!(texts(&rig.deliver(3, vec![pending(7, B)]).await), [&TextExtraction::Failed]);
    assert_eq!(started.elapsed().as_secs(), 30);
}

/// 暂停、停止、改规则：正在识别的（不等它做完）与排在后面的都不交给下游，之前的文字也不带到之后。
#[tokio::test]
async fn a_control_operation_discards_everything_before_it() {
    let rig = Rig::new(FakeRecognizer::held());
    rig.recognizer.release(1);
    rig.deliver(1, vec![pending(7, A)]).await;
    rig.submit(2, vec![pending(7, B)]);
    rig.submit(3, vec![pending(7, A)]);
    rig.wait_for_recognition(2).await;
    rig.generation.advance();
    rig.queue.flush().await;
    assert!(rig.sink.take().is_empty());
    assert_eq!(rig.queue.stats().discarded_batches, 2);

    rig.recognizer.release(1);
    let after = rig.deliver(4, vec![pending(7, A)]).await;
    assert_eq!(texts(&after), [&TextExtraction::Fresh(text(3))]);
}

#[tokio::test]
async fn the_queue_is_bounded() {
    let rig = Rig::new(FakeRecognizer::held());
    rig.submit(1, vec![pending(7, A)]);
    rig.wait_for_recognition(1).await;
    for second in 2..=20 {
        rig.submit(second, vec![pending(7, A)]);
    }
    assert_eq!(rig.queue.stats().dropped_batches, 3);
    rig.recognizer.release(1);
    rig.queue.flush().await;
    assert_eq!(rig.sink.take().len(), 17);
}

#[tokio::test]
async fn trouble_downstream_does_not_stop_the_queue() {
    let rig = Rig::new(FakeRecognizer::new());
    rig.may_recognize.store(false, Ordering::SeqCst);
    for trouble in [&rig.sink.rejects, &rig.sink.panics] {
        trouble.store(true, Ordering::SeqCst);
        rig.submit(1, vec![pending(7, A)]);
        rig.queue.flush().await;
        trouble.store(false, Ordering::SeqCst);
        // 被拒收的那一批里的面没有存下来：不能指向它。
        let next = rig.deliver(2, vec![pending(7, A)]).await;
        assert_eq!(deferral(&next.surfaces[1]).same_as, None);
        rig.generation.advance();
    }
    assert_eq!(rig.queue.stats().sink_failures, 1);
}
