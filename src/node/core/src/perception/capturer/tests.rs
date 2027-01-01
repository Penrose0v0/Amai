use std::path::Path;
use std::sync::atomic::Ordering;

use jiff::tz::TimeZone;
use serde_json::Value;
use tempfile::TempDir;
use tokio::task::JoinHandle;
use zune_jpeg::JpegDecoder;
use zune_jpeg::zune_core::bytestream::ZCursor;

use super::fixtures::{Desk, DeskCodec, RecordingObserver, Step, browser, editor, vault};
use super::*;
use crate::capture::{AccessibilityExtraction, TriggerKind};
use crate::clock::ManualClock;
use crate::geometry::Rect;
use crate::perception::extraction::fixtures::{FakeRecognizer, RecordingSink};
use crate::perception::privacy::ExcludedApps;
use crate::perception::spool::fixtures::PlainCodec;
use crate::perception::spool::{FrameAvailability, SpoolSettings};
use crate::perception::windows::WindowPrivacyRule;
use crate::perception::windows::fixtures::{BLACK, MAIN, SECRET, SIDE, VAULT, pixel};
use crate::platform::{RawWindow, SecureInput};

const SETTINGS: CaptureSettings = CaptureSettings { target_height: 400, recognition_height: 800 };
const TICK: Duration = Duration::from_secs(10);

fn rules<const N: usize>(app_ids: [&str; N]) -> ExclusionRules {
    ExclusionRules::new(ExcludedApps::new(app_ids, []), Vec::new(), true, ["com.amai.node"])
}

struct Rig {
    desk: Desk,
    clock: Arc<ManualClock>,
    codec: Arc<DeskCodec>,
    recognizer: Arc<FakeRecognizer>,
    sink: Arc<RecordingSink>,
    observer: Arc<RecordingObserver>,
    power: watch::Sender<PowerProfile>,
    gate: watch::Sender<CaptureGate>,
    capturer: Arc<ScreenCapturer>,
    spool: Arc<RawSpool>,
    root: TempDir,
}

impl Rig {
    fn new() -> Self {
        Self::with_rules(rules([VAULT]))
    }

    fn with_rules(rules: ExclusionRules) -> Self {
        let desk = Desk::new();
        let root = TempDir::new().unwrap();
        let clock = Arc::new(ManualClock::new("2025-10-09T08:53:20.123Z".parse().unwrap()));
        let codec = Arc::new(DeskCodec { desk: desk.clone(), plain: PlainCodec::default() });
        let spool =
            RawSpool::open(root.path().into(), SpoolSettings::default(), codec.clone(), clock.clone(), TimeZone::UTC);
        let spool = Arc::new(spool.unwrap());
        let (recognizer, sink) = (Arc::new(FakeRecognizer::new()), Arc::new(RecordingSink::default()));
        let observer = Arc::new(RecordingObserver::default());
        let power = watch::Sender::new(PowerProfile::Performance);
        let gate = watch::Sender::new(CaptureGate::OpenFrom(Instant::now()));
        let outputs =
            CaptureOutputs { spool: spool.clone(), sink: sink.clone(), observer: Some(observer.clone() as Arc<_>) };
        let conditions =
            CaptureConditions { power: power.subscribe(), gate: gate.subscribe(), may_recognize: Arc::new(|| true) };
        let sources = desk.sources(recognizer.clone(), clock.clone());
        let capturer = Arc::new(ScreenCapturer::new(SETTINGS, rules, sources, outputs, conditions));
        Self { desk, clock, codec, recognizer, sink, observer, power, gate, capturer, spool, root }
    }

    async fn capture(&self) -> CaptureOutcome {
        self.capture_for(TriggerKind::Timer.into(), Vec::new()).await
    }

    /// 采一次，之后把时间拨到下一次。
    async fn capture_for(&self, trigger: CaptureTrigger, pointer_locations: Vec<Point>) -> CaptureOutcome {
        let outcome = self.capturer.capture(CaptureRequest { trigger, pointer_locations }).await;
        self.clock.advance(TICK);
        outcome
    }

    async fn captured(&self) -> Vec<Uuid> {
        match self.capture().await {
            CaptureOutcome::Captured(ids) => ids,
            other => panic!("expected a capture, got {other:?}"),
        }
    }

    /// 在旁边开始采一次。
    fn start(&self) -> JoinHandle<CaptureOutcome> {
        let capturer = self.capturer.clone();
        let request = CaptureRequest { trigger: TriggerKind::Timer.into(), pointer_locations: Vec::new() };
        tokio::spawn(async move { capturer.capture(request).await })
    }

    /// 到现在为止交给下游的批次。
    async fn batches(&self) -> Vec<CaptureBatch> {
        self.capturer.flush().await;
        self.sink.take()
    }

    async fn batch(&self) -> CaptureBatch {
        let mut batches = self.batches().await;
        assert_eq!(batches.len(), 1);
        batches.remove(0)
    }

    fn files(&self) -> Vec<std::path::PathBuf> {
        let entries = |path: &Path| std::fs::read_dir(path).unwrap().map(|entry| entry.unwrap().path());
        entries(self.root.path()).flat_map(|day| entries(&day).collect::<Vec<_>>()).collect()
    }

    /// 索引里的各行。
    fn events(&self) -> Vec<Value> {
        let is_index = |path: &std::path::PathBuf| path.extension().is_some_and(|extension| extension == "jsonl");
        let lines: String = self
            .files()
            .iter()
            .filter(|path| is_index(path))
            .map(|path| std::fs::read_to_string(path).unwrap())
            .collect();
        lines.lines().map(|line| serde_json::from_str(line).unwrap()).collect()
    }

    fn frames(&self) -> Vec<Value> {
        self.events().into_iter().filter(|event| event["sensitivity"] == "normal").collect()
    }

    fn event(&self, id: Uuid) -> Value {
        self.events().into_iter().find(|event| event["id"] == id.to_string()).unwrap()
    }

    /// 写入中的分段数。
    fn open_segments(&self) -> usize {
        self.files().iter().filter(|path| path.extension().is_some_and(|extension| extension == "part")).count()
    }

    fn raw_frame(&self, event: &Value) -> PixelImage {
        let segment = event["payloadRef"].as_str().unwrap();
        let reference = format!("{segment}#{}", event["metadata"]["frameIndex"]);
        match self.spool.frame(&reference.parse().unwrap()) {
            FrameAvailability::Available(image) => image,
            other => panic!("the frame should be readable, got {other:?}"),
        }
    }
}

fn window_surfaces(batch: &CaptureBatch) -> Vec<&CapturedSurface> {
    batch.surfaces.iter().filter(|surface| surface.scope == SurfaceScope::Window).collect()
}

fn window_ids(batch: &CaptureBatch) -> Vec<u32> {
    window_surfaces(batch).iter().map(|surface| surface.window_id.unwrap()).collect()
}

/// 画面里有没有被排除的窗口的颜色。JPEG 与缩小会让颜色略有出入。
fn shows_secret(image: &PixelImage) -> bool {
    let is_near = |pixel: &[u8; 4]| pixel.iter().zip(SECRET).all(|(value, secret)| value.abs_diff(secret) < 60);
    (0..image.height()).any(|y| image.row(y).as_chunks::<4>().0.iter().any(is_near))
}

fn decoded(jpeg: &[u8]) -> PixelImage {
    let mut decoder = JpegDecoder::new(ZCursor::new(jpeg));
    let rgb = decoder.decode().unwrap();
    let info = decoder.info().unwrap();
    let pixels = rgb.as_chunks::<3>().0.iter().flat_map(|[r, g, b]| [*b, *g, *r, 255]).collect();
    let (width, height) = (u32::from(info.width), u32::from(info.height));
    PixelImage::from_bgra(width, height, width as usize * 4, pixels).unwrap()
}

// MARK: 采到一次

#[tokio::test]
async fn a_capture_is_stored_and_handed_on() {
    let rig = Rig::new();
    let chat = Rect::new(500.0, 300.0, 400.0, 400.0);
    rig.desk.change(|scene| {
        scene.idle_seconds = 12.0;
        scene.windows.push(browser(2, chat));
    });
    let started = rig.clock.now();
    let trigger = CaptureTrigger { kind: TriggerKind::Click, detail: Some("+typingPause".into()) };
    let CaptureOutcome::Captured(ids) = rig.capture_for(trigger.clone(), vec![Point::new(850.0, 650.0)]).await else {
        panic!("expected a capture");
    };

    let request = rig.desk.last_screenshot();
    assert_eq!((request.target_height, request.frontmost_pid), (800, Some(100)));
    assert!(request.excluded_app_ids.contains(VAULT) && request.excluded_app_ids.contains("com.amai.node"));

    // 原始缓冲里的一帧与它的索引。只有一块屏幕时不记哪块是焦点。
    let event = rig.event(ids[0]);
    assert_eq!(event["wallTime"], "2025-10-09T08:53:20Z");
    assert_eq!(event["payloadRef"], "2025-10-09/20251009_085320123_d1.mp4");
    let metadata = &event["metadata"];
    assert_eq!((metadata["frameIndex"].as_u64(), metadata["displayId"].as_u64()), (Some(0), Some(1)));
    assert_eq!((metadata["bundleId"].as_str(), metadata["app"].as_str()), (Some("com.example.editor"), Some("Editor")));
    assert_eq!((metadata["idleSeconds"].as_f64(), metadata["trigger"].as_str()), (Some(12.0), Some("click")));
    assert!(metadata["focusDisplayId"].is_null() && metadata["duplicateOf"].is_null());

    let batch = rig.batch().await;
    assert_eq!((batch.wall_time, &batch.trigger), (started, &trigger));
    assert_eq!((batch.idle_seconds, batch.key_idle_seconds), (Some(12.0), Some(24.0)));
    assert_eq!((batch.skip_reason.as_deref(), batch.excluded_window_count), (None, 0));
    let display = &batch.displays[0];
    assert_eq!((display.bounds, display.pixel_width, display.pixel_height), (MAIN.bounds, 1000, 800));
    // 整屏的面指向原始缓冲里的那一帧，文字在各个窗口上。
    let screen = &batch.surfaces[0];
    assert_eq!((screen.id, screen.scope, screen.is_focused), (ids[0], SurfaceScope::Display, true));
    assert_eq!(screen.raw_ref.as_deref(), Some("2025-10-09/20251009_085320123_d1.mp4#0"));
    assert_eq!(screen.text, TextExtraction::Skipped("windows".into()));
    let [editor, browser] = window_surfaces(&batch)[..] else { panic!("expected two windows") };
    assert_eq!((editor.window_id, editor.is_focused), (Some(1), true));
    assert_eq!((browser.window_id, browser.is_focused), (Some(2), false));
    for surface in [editor, browser] {
        assert!(matches!(surface.text, TextExtraction::Fresh(_)));
        let tree = surface.accessibility.snapshot().unwrap();
        assert!(tree.text().contains(&format!("text of window {}", surface.window_id.unwrap())));
    }
    // 送去识别的是识别用的分辨率，不是原始缓冲里缩小过的。
    let picture = decoded(&editor.image.as_ref().unwrap().jpeg);
    assert_eq!((picture.width(), picture.height()), (600, 400));

    let screens = rig.observer.take();
    assert_eq!(screens.len(), 1);
    assert_eq!((screens[0].image.width(), screens[0].image.height()), (500, 400));
    assert_eq!((screens[0].window_title.as_deref(), screens[0].captured_at), (Some("Untitled"), started));

    // 停止之后分段收尾，画面读得出来。
    assert_eq!(rig.open_segments(), 1);
    rig.capturer.interrupt().await;
    assert_eq!(rig.open_segments(), 0);
    let stored = rig.raw_frame(&event);
    assert_eq!((stored.width(), stored.height()), (500, 400));
    assert_eq!(stored.bytes(), screens[0].image.bytes());

    let stats = rig.capturer.stats();
    assert_eq!((stats.captured, stats.displays, stats.last_capture_at), (1, 1, Some(started)));
    assert_eq!((stats.accessibility.fresh, rig.capturer.extraction_stats().ocr_fresh), (2, 2));
}

#[tokio::test]
async fn a_screen_that_did_not_change_is_stored_again_but_marked() {
    let rig = Rig::new();
    let first = rig.captured().await[0];
    let second = rig.captured().await[0];
    let (event, repeated) = (rig.event(first), rig.event(second));
    assert_eq!(repeated["metadata"]["duplicateOf"], first.to_string());
    assert_eq!(
        (repeated["metadata"]["changeDistance"].as_u64(), &repeated["payloadRef"]),
        (Some(0), &event["payloadRef"])
    );
    assert_eq!(repeated["metadata"]["frameIndex"].as_u64(), Some(1));

    // 版式几乎没变，但一个窗口里的内容成片变了：不是同一屏。
    rig.desk.change(|scene| scene.window(1).content = 0x0000_1800_1800_0000);
    let edited = rig.event(rig.captured().await[0]);
    assert!(edited["metadata"]["duplicateOf"].is_null());
    assert!(edited["metadata"]["changeDistance"].as_u64().unwrap() <= 5);

    rig.desk.change(|scene| scene.windows.insert(0, browser(2, Rect::new(0.0, 0.0, 500.0, 800.0))));
    let changed = rig.event(rig.captured().await[0]);
    assert!(changed["metadata"]["duplicateOf"].is_null());
    assert!(changed["metadata"]["changeDistance"].as_u64().unwrap() > 5);
    let stats = rig.capturer.stats();
    assert_eq!((stats.captured, stats.duplicates), (4, 1));

    // 画面没变的窗口沿用上一次的文字与控件树，不重新提取。
    let batches = rig.batches().await;
    let editor = window_surfaces(&batches[1])[0];
    assert!(matches!(editor.text, TextExtraction::Reused(_)));
    assert!(matches!(editor.accessibility, AccessibilityExtraction::Reused(_)));
}

#[tokio::test]
async fn one_capture_handles_a_limited_number_of_windows() {
    let rig = Rig::new();
    rig.desk.change(|scene| {
        let tile = |index: u32| Rect::new(f64::from(index % 6) * 160.0, f64::from(index / 6) * 130.0, 150.0, 120.0);
        scene.windows = (0..30).map(|index| editor(index + 1, tile(index))).collect();
    });
    rig.captured().await;
    // 从最前面的开始。
    assert_eq!(window_ids(&rig.batch().await), (1..=24).collect::<Vec<_>>());
}

// MARK: 多块显示器

#[tokio::test]
async fn every_display_has_its_own_segment_and_history() {
    let rig = Rig::new();
    // 省电档只拉长间隔，照样采每一块屏幕。
    rig.power.send_replace(PowerProfile::Saver);
    let playing = |content| {
        let mut video = browser(2, SIDE.bounds);
        video.content = content;
        video
    };
    rig.desk.change(|scene| {
        scene.displays = vec![MAIN, SIDE];
        scene.windows.push(playing(1));
        scene.focus_display_id = Some(SIDE.display_id);
    });
    let mut history = vec![rig.captured().await];
    assert_eq!((history[0].len(), rig.open_segments()), (2, 2));
    let (main, side) = (rig.event(history[0][0]), rig.event(history[0][1]));
    assert!(main["payloadRef"].as_str().unwrap().ends_with("_d1.mp4"));
    assert!(side["payloadRef"].as_str().unwrap().ends_with("_d2.mp4"));
    assert_eq!((&main["metadata"]["focusDisplayId"], &side["metadata"]["focusDisplayId"]), (&2.into(), &2.into()));
    assert_eq!(main["wallTime"], side["wallTime"]);
    let batch = rig.batch().await;
    let screens = &batch.surfaces[..2];
    assert_eq!(screens.iter().map(|screen| screen.is_focused).collect::<Vec<_>>(), [false, true]);
    assert_eq!(batch.displays.iter().map(|display| display.bounds).collect::<Vec<_>>(), [MAIN.bounds, SIDE.bounds]);
    // 助手看到的是用户正在操作的那一块。
    assert_eq!(rig.observer.take()[0].image.width(), 532);

    // 一块在放视频，不影响另一块静止的屏幕。
    for step in 1..4u32 {
        rig.desk.change(|scene| *scene.window(2) = playing(0x00FF_00FF << (step * 8)));
        let ids = rig.captured().await;
        let (main, side) = (rig.event(ids[0]), rig.event(ids[1]));
        assert_eq!(main["metadata"]["duplicateOf"], history.last().unwrap()[0].to_string());
        assert!(side["metadata"]["duplicateOf"].is_null());
        assert_eq!(side["metadata"]["frameIndex"].as_u64(), Some(u64::from(step)));
        history.push(ids);
    }
    assert_eq!((rig.capturer.stats().duplicates, rig.capturer.stats().displays), (3, 2));

    // 拔掉第二块：它的分段收尾，之后读得出来。
    rig.desk.change(|scene| {
        scene.displays = vec![MAIN];
        scene.focus_display_id = Some(MAIN.display_id);
    });
    let ids = rig.captured().await;
    assert_eq!((ids.len(), rig.open_segments()), (1, 1));
    assert_eq!(rig.raw_frame(&side).width(), 532);
    let alone = rig.event(ids[0]);
    assert!(alone["metadata"]["focusDisplayId"].is_null() && !alone["metadata"]["duplicateOf"].is_null());

    // 重新接上：新的分段，没有可以比较的上一帧；第一块的分段接着写。
    rig.desk.change(|scene| scene.displays = vec![MAIN, SIDE]);
    let ids = rig.captured().await;
    let (still, replugged) = (rig.event(ids[0]), rig.event(ids[1]));
    assert_eq!(still["payloadRef"], main["payloadRef"]);
    assert_ne!(replugged["payloadRef"], side["payloadRef"]);
    assert_eq!(replugged["metadata"]["frameIndex"].as_u64(), Some(0));
    assert!(replugged["metadata"]["duplicateOf"].is_null() && replugged["metadata"]["changeDistance"].is_null());
}

// MARK: 不采集

/// 只留下原因：看不出被排除的应用在什么时段出现过。
#[tokio::test]
async fn a_capture_ruled_out_by_privacy_leaves_only_the_reason() {
    type Prepare = fn(&Rig);
    let cases: [(&str, SkipReason, Prepare); 6] = [
        ("typing a password", SkipReason::SecureInput, |rig| {
            rig.desk.change(|scene| scene.secure_input = SecureInput::Active);
        }),
        ("cannot tell", SkipReason::SecureInput, |rig| {
            rig.desk.change(|scene| scene.secure_input = SecureInput::Unknown);
        }),
        ("excluded app in front", SkipReason::ExcludedApp, |rig| {
            rig.desk.change(|scene| {
                scene.windows.push(vault(9, MAIN.bounds));
                scene.focus(300);
            });
        }),
        ("no window list", SkipReason::PolicyUnavailable, |rig| {
            rig.desk.change(|scene| scene.window_list_error = Some(WindowListError::Unavailable));
        }),
        ("no window list after the screenshot", SkipReason::PolicyUnavailable, |rig| {
            rig.desk.on(Step::Screenshot, 1, |desk| {
                desk.change(|scene| scene.window_list_error = Some(WindowListError::Unavailable));
            });
        }),
        ("paused", SkipReason::UserPaused, |rig| {
            rig.desk.change(|scene| scene.frontmost = None);
        }),
    ];
    for (case, reason, prepare) in cases {
        let rig = Rig::new();
        rig.captured().await;
        assert!(rig.observer.has_latest());
        rig.batches().await;
        let looked = rig.desk.count(Step::Screenshot);
        prepare(&rig);
        if reason == SkipReason::UserPaused {
            rig.capturer.set_paused(true).await;
        }
        assert_eq!(rig.capture().await, CaptureOutcome::Skipped(reason), "{case}");
        let is_after = case == "no window list after the screenshot";
        assert_eq!(rig.desk.count(Step::Screenshot) - looked, u32::from(is_after), "{case}");

        let events = rig.events();
        assert_eq!(events.len(), 2);
        let metadata = events[1]["metadata"].as_object().unwrap();
        assert_eq!(metadata.keys().collect::<Vec<_>>(), ["idleSeconds", "skipReason"], "{case}");
        assert_eq!((&events[1]["sensitivity"], &events[1]["payloadRef"]), (&"skipped".into(), &Value::Null));
        let batch = rig.batch().await;
        assert_eq!(batch.skip_reason.as_deref(), Some(reason.as_str()));
        assert!(batch.surfaces.is_empty() && batch.displays.is_empty() && batch.excluded_window_count == 0);
        assert!(!rig.observer.has_latest(), "{case}");
        let stats = rig.capturer.stats();
        assert_eq!((stats.captured, stats.skipped, stats.failures), (1, 1, 0));
        assert_eq!(stats.window_list_failures, u64::from(reason == SkipReason::PolicyUnavailable));

        // 之后与之前的画面不再比较。
        rig.desk.change(|scene| {
            (scene.secure_input, scene.window_list_error) = (SecureInput::Inactive, None);
            scene.focus(100);
        });
        rig.capturer.set_paused(false).await;
        assert!(rig.event(rig.captured().await[0])["metadata"]["duplicateOf"].is_null(), "{case}");
    }
}

#[tokio::test(start_paused = true)]
async fn a_window_list_that_does_not_answer_counts_as_unavailable() {
    let rig = Rig::new();
    let stuck = rig.desk.hold(Step::WindowList, 1);
    let capture = rig.start();
    stuck.reached().await;
    tokio::time::advance(ScreenCapturer::CHECK_LIMIT).await;
    assert_eq!(capture.await.unwrap(), CaptureOutcome::Skipped(SkipReason::PolicyUnavailable));
    assert_eq!(rig.desk.count(Step::Screenshot), 0);
}

#[tokio::test]
async fn nothing_is_written_while_the_system_or_the_power_profile_forbids_it() {
    type Forbid = fn(&mut Rig);
    let cases: [(BlockReason, Forbid); 3] = [
        (BlockReason::SystemState, |rig| {
            rig.gate.send_replace(CaptureGate::Blocked);
        }),
        // 没有人再更新系统状态：锁屏了也不会知道。
        (BlockReason::SystemState, |rig| rig.gate = watch::Sender::new(CaptureGate::Blocked)),
        (BlockReason::PowerProfile, |rig| {
            rig.power.send_replace(PowerProfile::Paused);
        }),
    ];
    for (reason, forbid) in cases {
        let mut rig = Rig::new();
        rig.captured().await;
        forbid(&mut rig);
        assert_eq!(rig.capture().await, CaptureOutcome::Blocked(reason));
        // 分段收尾，写入不跨越睡眠；助手不再把之前的画面当作现在的。
        assert_eq!((rig.events().len(), rig.open_segments()), (1, 0));
        assert!(!rig.observer.has_latest());
        assert_eq!((rig.desk.count(Step::Screenshot), rig.batches().await.len()), (1, 1));
    }
}

/// 屏幕熄灭之后什么都截不到，不是出了错：亮起来就应当马上恢复。
#[tokio::test]
async fn a_dark_screen_is_not_a_failure() {
    let screenshot: fn(&Desk) =
        |desk| desk.change(|scene| scene.screenshot_error = Some(ScreenCaptureError::NoDisplay));
    let window_list: fn(&Desk) = |desk| desk.change(|scene| scene.window_list_error = Some(WindowListError::NoDisplay));
    let in_between: fn(&Desk) = |desk| {
        desk.on(Step::Screenshot, 1, |desk| {
            desk.change(|scene| scene.window_list_error = Some(WindowListError::NoDisplay));
        });
    };
    let unplugged: fn(&Desk) = |desk| desk.change(|scene| scene.displays.clear());
    for go_dark in [screenshot, window_list, in_between, unplugged] {
        let rig = Rig::new();
        rig.captured().await;
        go_dark(&rig.desk);
        for _ in 0..4 {
            let outcome = rig.capture().await;
            assert_eq!(outcome, CaptureOutcome::Blocked(BlockReason::NoDisplay));
            assert_eq!(outcome.feedback(), CaptureFeedback::Skipped);
        }
        assert_eq!((rig.events().len(), rig.open_segments(), rig.batches().await.len()), (1, 0, 1));
        assert!(!rig.observer.has_latest());
        let stats = rig.capturer.stats();
        assert_eq!((stats.failures, stats.consecutive_failures, stats.window_list_failures), (0, 0, 0));
        assert_eq!(stats.last_error, Some(ScreenCaptureError::NoDisplay));

        rig.desk.change(|scene| {
            (scene.screenshot_error, scene.window_list_error) = (None, None);
            scene.displays = vec![MAIN];
        });
        rig.captured().await;
        assert_eq!(rig.capturer.stats().last_error, None);
    }
}

// MARK: 失败

#[tokio::test]
async fn failures_back_off_and_a_success_starts_over() {
    let rig = Rig::new();
    rig.desk.change(|scene| scene.screenshot_error = Some(ScreenCaptureError::PermissionDenied));
    // 每次采集之后时间过去 10 秒。
    for (attempt, seconds) in [60, 120, 300, 600, 600].into_iter().enumerate() {
        let failed = CaptureOutcome::Failed(ScreenCaptureError::PermissionDenied);
        assert_eq!(rig.capture().await, failed);
        assert_eq!(failed.feedback(), CaptureFeedback::Failed);
        let stats = rig.capturer.stats();
        assert_eq!((stats.failures as usize, stats.consecutive_failures as usize), (attempt + 1, attempt + 1));
        assert!(stats.permission_denied && stats.last_error == Some(ScreenCaptureError::PermissionDenied));

        assert_eq!(rig.capture().await, CaptureOutcome::BackingOff);
        rig.clock.advance(Duration::from_secs(seconds - 21));
        assert_eq!(rig.capture().await, CaptureOutcome::BackingOff);
        assert_eq!(rig.desk.count(Step::Screenshot) as usize, attempt + 1);
    }
    assert!(rig.events().is_empty());

    // 用户暂停又继续：马上再试，不等退避结束。
    assert!(matches!(rig.capture().await, CaptureOutcome::Failed(_)));
    rig.desk.change(|scene| scene.screenshot_error = None);
    assert_eq!(rig.capture().await, CaptureOutcome::BackingOff);
    rig.capturer.set_paused(true).await;
    rig.capturer.set_paused(false).await;
    rig.captured().await;
    let stats = rig.capturer.stats();
    assert_eq!((stats.failures, stats.consecutive_failures, stats.last_error), (6, 0, None));
    assert!(!stats.permission_denied);
    rig.desk.change(|scene| scene.screenshot_error = Some(ScreenCaptureError::Failed("stream".into())));
    rig.capture().await;
    rig.clock.advance(Duration::from_secs(50));
    assert!(matches!(rig.capture().await, CaptureOutcome::Failed(_)), "the shortest wait again");
}

#[tokio::test]
async fn a_screen_that_cannot_be_stored_does_not_hold_back_the_others() {
    let rig = Rig::new();
    rig.desk.change(|scene| scene.displays = vec![MAIN, SIDE]);
    let failing = rig.codec.plain.fails_to_append.clone();
    failing.store(true, Ordering::SeqCst);
    let recovered = failing.clone();
    rig.desk.on(Step::FrameWrite, 2, move |_| recovered.store(false, Ordering::SeqCst));
    let ids = rig.captured().await;
    assert_eq!(rig.event(ids[0])["metadata"]["displayId"].as_u64(), Some(2));
    // 那块屏幕没有写成：批次里没有它的画面可以指。
    let batch = rig.batch().await;
    let screens = batch.surfaces.iter().filter(|surface| surface.scope == SurfaceScope::Display);
    assert_eq!(screens.map(|screen| screen.display_id).collect::<Vec<_>>(), [Some(2)]);
    assert_eq!((rig.capturer.stats().store_failures, rig.capturer.stats().failures), (1, 0));

    failing.store(true, Ordering::SeqCst);
    let failed = ScreenCaptureError::Failed("frame store".into());
    assert_eq!(rig.capture().await, CaptureOutcome::Failed(failed));
    assert_eq!(rig.capture().await, CaptureOutcome::BackingOff);
    assert!(rig.batches().await.is_empty());
}

// MARK: 排除

/// 某个时刻被排除的窗口：编号与位置。
type Layout = &'static [(u32, Rect)];

const HERE: Rect = Rect::new(120.0, 140.0, 300.0, 200.0);
const THERE: Rect = Rect::new(600.0, 450.0, 300.0, 200.0);

/// 被排除的窗口可以在任何时候出现、移动、消失：原始缓冲、识别用的画面、助手看到的画面里都不能有它的一个像素。
#[tokio::test]
async fn excluded_windows_never_leave_the_capture() {
    // 三个时刻：截图之前的清单、截图、截图之后的清单。
    let cases: [(&str, [Layout; 3]); 7] = [
        ("always there", [&[(90, HERE)], &[(90, HERE)], &[(90, HERE)]]),
        ("appears before the screenshot", [&[], &[(90, HERE)], &[(90, HERE)]]),
        ("closes after the screenshot", [&[(90, HERE)], &[(90, HERE)], &[]]),
        ("moves before the screenshot", [&[(90, HERE)], &[(90, THERE)], &[(90, THERE)]]),
        ("moves after the screenshot", [&[(90, HERE)], &[(90, HERE)], &[(90, THERE)]]),
        ("another one opens instead", [&[(90, HERE)], &[(91, THERE)], &[(91, THERE)]]),
        ("one closes and another opens", [&[(90, HERE)], &[(90, HERE)], &[(91, THERE)]]),
    ];
    let private = |window_id, frame| {
        let mut window = browser(window_id, frame);
        window.raw.title = Some("Bank — Private Browsing".into());
        window.color = SECRET;
        window
    };
    let unknown = |window_id, frame| {
        let mut window = vault(window_id, frame);
        (window.raw.is_owner_known, window.raw.app_id, window.raw.app_name) = (false, None, None);
        window
    };
    for (case, layouts) in cases {
        for make in [vault, private, unknown] {
            for removes_excluded_apps in [false, true] {
                let rig = Rig::new();
                let place = move |desk: &Desk, layout: Layout| {
                    desk.change(|scene| {
                        scene.windows.retain(|window| window.raw.window_id < 90);
                        scene.windows.splice(0..0, layout.iter().map(|(id, frame)| make(*id, *frame)));
                    });
                };
                rig.desk.change(|scene| {
                    scene.removes_excluded_apps = removes_excluded_apps;
                    scene.window(1).raw.frame = MAIN.bounds;
                });
                place(&rig.desk, layouts[0]);
                rig.desk.on(Step::Screenshot, 1, move |desk| place(desk, layouts[1]));
                rig.desk.on(Step::WindowList, 2, move |desk| place(desk, layouts[2]));
                let id = rig.captured().await[0];
                rig.capturer.flush().await;
                rig.capturer.interrupt().await;

                let stored = rig.raw_frame(&rig.event(id));
                assert!(!shows_secret(&stored), "{case}: in the raw spool");
                assert!(!shows_secret(&rig.observer.take()[0].image), "{case}: shown to the assistant");
                let batch = rig.batch().await;
                assert_eq!(window_ids(&batch), [1], "{case}");
                let picture = decoded(&window_surfaces(&batch)[0].image.as_ref().unwrap().jpeg);
                assert!(!shows_secret(&picture), "{case}: sent to recognition");
                // 截图那一刻在的位置涂黑了（系统已经去掉的不必再涂）。
                if !removes_excluded_apps {
                    let center = layouts[1][0].1.center();
                    assert_eq!(pixel(&stored, center.x as u32 / 2, center.y as u32 / 2), BLACK, "{case}");
                }
            }
        }
    }
}

#[tokio::test]
async fn a_window_that_becomes_excluded_during_the_capture_is_not_read_either() {
    let rule = WindowPrivacyRule { app_id: None, title_contains: "bank".into() };
    let rules = ExclusionRules::new(ExcludedApps::new([VAULT], []), vec![rule], true, ["com.amai.node"]);
    let go_to_bank = |desk: &Desk| desk.change(|scene| scene.window(2).raw.title = Some("My bank".into()));
    // 截图之后跳转：两次清单不一致，那个窗口整个不要。读控件树时跳转：读到的一概不用。
    for (step, nth) in [(Step::WindowList, 2), (Step::ControlTree, 2)] {
        let rig = Rig::with_rules(rules.clone());
        rig.desk.change(|scene| scene.windows.push(browser(2, Rect::new(500.0, 500.0, 400.0, 300.0))));
        rig.desk.on(step, nth, go_to_bank);
        rig.captured().await;
        let batch = rig.batch().await;
        if step == Step::WindowList {
            assert_eq!((window_ids(&batch), rig.desk.take_trees()), (vec![1], vec![1]));
        } else {
            assert_eq!((window_ids(&batch), rig.desk.take_trees()), (vec![1, 2], vec![1, 2]));
            let unpaired = AccessibilityExtraction::Skipped("unpaired".into());
            assert!(window_surfaces(&batch).iter().all(|surface| surface.accessibility == unpaired));
        }
    }
}

/// 截图时才接上的显示器、换了排列的显示器：不知道该涂哪里，就不要那张画面。
#[tokio::test]
async fn a_picture_that_cannot_be_masked_is_discarded() {
    let rig = Rig::new();
    rig.desk.change(|scene| scene.windows.push(vault(9, SIDE.bounds)));
    rig.desk.on(Step::Screenshot, 1, |desk| desk.change(|scene| scene.displays = vec![MAIN, SIDE]));
    let ids = rig.captured().await;
    assert_eq!(rig.event(ids[0])["metadata"]["displayId"].as_u64(), Some(1));
    assert_eq!((ids.len(), rig.capturer.stats().discarded_frames), (1, 1));

    let moved = crate::geometry::DisplayGeometry { bounds: Rect::new(0.0, 0.0, 1600.0, 1200.0), ..MAIN };
    let rig = Rig::new();
    rig.desk.change(|scene| scene.windows.insert(0, vault(9, HERE)));
    rig.desk.on(Step::Screenshot, 1, move |desk| desk.change(|scene| scene.displays = vec![moved]));
    let failed = ScreenCaptureError::Failed("redaction".into());
    assert_eq!(rig.capture().await, CaptureOutcome::Failed(failed));
    assert!(rig.events().is_empty() && rig.batches().await.is_empty() && !rig.observer.has_latest());
}

/// 无痕窗口只在辅助功能的标题里注明时，从第一次采集起就排除。
#[tokio::test]
async fn private_windows_named_only_by_accessibility_are_excluded() {
    let rig = Rig::new();
    rig.desk.change(|scene| {
        let mut incognito = browser(2, HERE);
        incognito.color = SECRET;
        scene.windows.insert(0, incognito);
        scene.tree_titles.insert(2, "News - Google Chrome (Incognito)".into());
    });
    for _ in 0..2 {
        rig.captured().await;
        assert_eq!(window_ids(&rig.batch().await), [1]);
        assert!(!shows_secret(&rig.observer.take()[0].image));
    }
}

// MARK: 控件树

#[tokio::test]
async fn control_trees_are_kept_only_when_the_focus_stayed_the_same() {
    let rig = Rig::new();
    rig.desk.change(|scene| scene.windows.push(browser(2, Rect::new(500.0, 500.0, 400.0, 300.0))));
    rig.desk.on(Step::ControlTree, 2, |desk| desk.change(|scene| scene.focus(200)));
    rig.captured().await;
    let unpaired = AccessibilityExtraction::Skipped("unpaired".into());
    let batch = rig.batch().await;
    assert!(window_surfaces(&batch).iter().all(|surface| surface.accessibility == unpaired));
    assert_eq!(rig.capturer.stats().accessibility.unpaired, 2);
    // 作废的没有记下来：下一次重新读。焦点窗口先读。
    rig.desk.take_trees();
    rig.captured().await;
    assert_eq!(rig.desk.take_trees(), [2, 1]);
    let batch = rig.batch().await;
    assert!(window_surfaces(&batch).iter().all(|surface| surface.accessibility.snapshot().is_some()));
}

#[tokio::test]
async fn an_event_in_a_window_reads_its_tree_again() {
    let rig = Rig::new();
    let background = Rect::new(700.0, 500.0, 300.0, 300.0);
    rig.desk.change(|scene| scene.windows.push(browser(2, background)));
    rig.captured().await;
    let repeat = async |trigger: CaptureTrigger, pointer: Vec<Point>| {
        rig.desk.take_trees();
        rig.capture_for(trigger, pointer).await;
        rig.desk.take_trees()
    };
    let detail = |detail: &str| CaptureTrigger { kind: TriggerKind::Click, detail: Some(detail.into()) };
    assert_eq!(repeat(TriggerKind::Timer.into(), vec![]).await, [] as [u32; 0]);
    assert_eq!(repeat(TriggerKind::Click.into(), vec![background.center()]).await, [2]);
    // 输入停顿算在焦点窗口上，不论它是主因还是被并进来的。
    assert_eq!(repeat(TriggerKind::TypingPause.into(), vec![]).await, [1]);
    assert_eq!(repeat(detail("+typingPause"), vec![background.center()]).await, [1, 2]);
    assert_eq!(repeat(TriggerKind::ScrollStop.into(), vec![Point::new(5.0, 5.0)]).await, [] as [u32; 0]);
}

// MARK: 前台是 Amai 自己

/// 打开 Amai 的一个窗口，它成为前台窗口。
fn open_amai(desk: &Desk, layer: i32) {
    desk.change(|scene| {
        let mut window = vault(80 + layer as u32, Rect::new(650.0, 50.0, 300.0, 200.0));
        window.raw.pid = Desk::OWN_PID;
        (window.raw.app_id, window.raw.app_name) = (Some("com.amai.node".into()), Some("Amai".into()));
        window.raw.layer = layer;
        // 面板总在最前面，普通窗口在它后面。
        let index = scene.windows.iter().take_while(|other| other.raw.layer > layer).count();
        scene.windows.insert(index, window);
    });
    desk.activate(Desk::OWN_PID);
}

const PANEL: i32 = 3;
const MAIN_WINDOW: i32 = 0;

/// 索引里这一帧的应用，以及焦点窗口。
async fn app_in_use(rig: &Rig) -> (Option<String>, Option<u32>) {
    let id = rig.captured().await[0];
    let batch = rig.batch().await;
    let focused =
        window_surfaces(&batch).iter().find(|surface| surface.is_focused).and_then(|surface| surface.window_id);
    let app = rig.event(id)["metadata"]["bundleId"].as_str().map(str::to_owned);
    assert_eq!(batch.surfaces[0].app_id, app);
    (app, focused)
}

/// 在 Windows 上助手面板要成为前台窗口才能打字，用户在用的仍是它后面的应用。
#[tokio::test]
async fn with_the_assistant_panel_in_front_the_app_behind_it_is_in_use() {
    let editor = (Some("com.example.editor".to_owned()), Some(1));
    let rig = Rig::new();
    rig.desk.change(|scene| scene.windows.push(browser(2, Rect::new(500.0, 500.0, 400.0, 300.0))));
    // 读控件树的时候弹出来，焦点没有变。
    rig.desk.on(Step::ControlTree, 1, |desk| open_amai(desk, PANEL));
    assert_eq!(app_in_use(&rig).await, editor);
    assert_eq!(rig.capturer.stats().accessibility.unpaired, 0);
    assert_eq!(app_in_use(&rig).await, editor);
    assert_eq!(rig.desk.last_screenshot().frontmost_pid, Some(100));
    // 面板自己照样不留在画面里。
    assert!(!shows_secret(&rig.observer.take()[1].image));
    // 从面板切到别的应用。
    rig.desk.activate(200);
    rig.desk.change(|scene| scene.windows.retain(|window| window.raw.pid != Desk::OWN_PID));
    open_amai(&rig.desk, PANEL);
    assert_eq!(app_in_use(&rig).await, (Some("com.google.Chrome".into()), Some(2)));

    // 主窗口与设置不同：用户在看它们。面板同时钉在前面也一样。
    for windows in [&[MAIN_WINDOW][..], &[MAIN_WINDOW, PANEL]] {
        let rig = Rig::new();
        windows.iter().for_each(|layer| open_amai(&rig.desk, *layer));
        assert_eq!(app_in_use(&rig).await, (Some("com.amai.node".into()), None));
    }
    // 主窗口开着但不在前面。
    let rig = Rig::new();
    open_amai(&rig.desk, MAIN_WINDOW);
    rig.desk.change(|scene| scene.windows.rotate_left(1));
    rig.desk.activate(100);
    open_amai(&rig.desk, PANEL);
    assert_eq!(app_in_use(&rig).await, editor);
}

/// 面板盖着被排除的应用时，与它自己在前台一样，什么都不留。
#[tokio::test]
async fn an_excluded_app_behind_the_assistant_panel_still_rules_out_the_capture() {
    let rig = Rig::new();
    rig.desk.change(|scene| scene.windows.insert(0, vault(9, HERE)));
    rig.desk.activate(300);
    open_amai(&rig.desk, PANEL);
    assert_eq!(rig.capture().await, CaptureOutcome::Skipped(SkipReason::ExcludedApp));
    assert_eq!(rig.desk.count(Step::Screenshot), 0);
}

// MARK: 控制

#[derive(Clone, Copy, Debug, PartialEq)]
enum Control {
    Pause,
    Interrupt,
    NewRules,
    Erase,
    Stop,
}

impl Control {
    async fn perform(self, rig: &Rig) {
        match self {
            Self::Pause => rig.capturer.set_paused(true).await,
            Self::Interrupt => rig.capturer.interrupt().await,
            Self::NewRules => rig.capturer.apply(SETTINGS, rules([VAULT, "com.example.editor"])),
            Self::Erase => {
                rig.capturer.erase(Timestamp::MIN, Timestamp::MAX).await.unwrap();
            }
            Self::Stop => rig.capturer.stop().await,
        }
    }
}

/// 截到一半时暂停、停止、改规则、删除数据：不论停在哪一步，都不等那一步做完，截到的一概不留。
#[tokio::test(start_paused = true)]
async fn a_control_operation_discards_the_capture_in_progress() {
    let steps = [
        (Step::WindowList, 1),
        (Step::Screenshot, 1),
        (Step::WindowList, 2),
        (Step::ControlTree, 1),
        (Step::WindowList, 3),
    ];
    for control in [Control::Pause, Control::Interrupt, Control::NewRules, Control::Erase, Control::Stop] {
        for (step, nth) in steps {
            let rig = Rig::new();
            let held = rig.desk.hold(step, nth);
            let capture = rig.start();
            held.reached().await;
            control.perform(&rig).await;
            let expected = match control {
                Control::Pause => CaptureOutcome::Skipped(SkipReason::UserPaused),
                _ => CaptureOutcome::Blocked(BlockReason::Interrupted),
            };
            let case = format!("{control:?} at {step:?} {nth}");
            assert_eq!(capture.await.unwrap(), expected, "{case}");
            drop(held);

            assert!(rig.frames().is_empty() && rig.open_segments() == 0, "{case}");
            assert!(rig.batches().await.is_empty() && rig.recognizer.calls() == 0, "{case}");
            assert!(rig.observer.take().is_empty() && !rig.observer.has_latest(), "{case}");

            // 下一次照常，按现在的规则；停止之后没有下一次。
            rig.capturer.set_paused(false).await;
            let next = rig.capture().await;
            match control {
                Control::NewRules => assert_eq!(next, CaptureOutcome::Skipped(SkipReason::ExcludedApp), "{case}"),
                Control::Stop => assert_eq!(next, CaptureOutcome::Blocked(BlockReason::Stopped), "{case}"),
                _ => assert!(matches!(next, CaptureOutcome::Captured(_)), "{case}: {next:?}"),
            }
        }
    }
}

/// 正在写原始缓冲时暂停：写完的那块屏幕留下，其余的不再写，也不交给任何人。
#[tokio::test(start_paused = true)]
async fn a_pause_while_storing_stops_before_the_next_screen() {
    let rig = Rig::new();
    rig.desk.change(|scene| scene.displays = vec![MAIN, SIDE]);
    let writing = rig.desk.hold(Step::FrameWrite, 1);
    let capture = rig.start();
    writing.reached().await;
    let capturer = rig.capturer.clone();
    let mut pausing = tokio::spawn(async move { capturer.set_paused(true).await });
    let is_waiting = tokio::time::timeout(Duration::ZERO, &mut pausing).await.is_err();
    assert!(is_waiting, "a pause returns only after the write in progress");
    drop(writing);

    let CaptureOutcome::Captured(ids) = capture.await.unwrap() else { panic!("one screen was stored") };
    pausing.await.unwrap();
    assert_eq!((ids.len(), rig.events().len(), rig.open_segments()), (1, 1, 0));
    assert!(rig.batches().await.is_empty() && rig.observer.take().is_empty());
}

#[tokio::test]
async fn pausing_finishes_the_segment_and_drops_what_waits_for_recognition() {
    let mut rig = Rig::new();
    rig.recognizer = Arc::new(FakeRecognizer::held());
    let sources = rig.desk.sources(rig.recognizer.clone(), rig.clock.clone());
    let outputs = CaptureOutputs { spool: rig.spool.clone(), sink: rig.sink.clone(), observer: None };
    let conditions = CaptureConditions {
        power: rig.power.subscribe(),
        gate: rig.gate.subscribe(),
        may_recognize: Arc::new(|| true),
    };
    rig.capturer = Arc::new(ScreenCapturer::new(SETTINGS, rules([VAULT]), sources, outputs, conditions));
    rig.captured().await;
    rig.captured().await;
    assert_eq!(rig.open_segments(), 1);
    rig.capturer.set_paused(true).await;
    assert_eq!(rig.open_segments(), 0);
    // 占位照常交给下游：这段时间是用户暂停的，不是没有数据。
    assert_eq!(rig.capture().await, CaptureOutcome::Skipped(SkipReason::UserPaused));
    let batch = rig.batch().await;
    assert_eq!(batch.skip_reason.as_deref(), Some("userPaused"));
    assert_eq!(rig.capturer.extraction_stats().discarded_batches, 2);
}

#[tokio::test]
async fn erasing_removes_the_frames_and_nothing_from_before_arrives_afterwards() {
    let rig = Rig::new();
    let started = rig.clock.now();
    rig.captured().await;
    rig.captured().await;
    let erased = rig.capturer.erase(started, started + Duration::from_secs(5)).await.unwrap();
    // 分段是删除的最小单位：里面后一帧的画面也没有了，它的记录还在。
    assert_eq!((erased, rig.frames().len()), (1, 1));
    let delivered = rig.sink.take().len() as u64;
    let stats = rig.capturer.extraction_stats();
    assert_eq!(delivered + stats.discarded_batches, 2);
    assert!(rig.batches().await.is_empty());
    assert!(!rig.observer.has_latest());
    // 之后的采集照常，与删掉的画面没有关系。
    assert!(rig.event(rig.captured().await[0])["metadata"]["duplicateOf"].is_null());
}

/// 正在交给下游的那一批已经收不回来：删除等它交完才返回，调用方接着删下游的数据就不会漏掉它。
#[tokio::test(start_paused = true)]
async fn erasing_waits_for_the_batch_being_handed_on() {
    let rig = Rig::new();
    let turn = rig.sink.turn.lock().await;
    rig.captured().await;
    // 其他任务都做完能做的之后，时钟才往前走。
    tokio::time::sleep(Duration::from_millis(1)).await;
    let capturer = rig.capturer.clone();
    let mut erasing = tokio::spawn(async move { capturer.erase(Timestamp::MIN, Timestamp::MAX).await });
    let is_waiting = tokio::time::timeout(Duration::from_millis(1), &mut erasing).await.is_err();
    assert!(is_waiting && rig.sink.take().is_empty());
    drop(turn);
    assert!(erasing.await.unwrap().is_ok());
    assert_eq!(rig.sink.take().len(), 1);
}

#[tokio::test]
async fn new_settings_apply_to_the_next_capture_without_discarding_anything() {
    let rig = Rig::new();
    rig.captured().await;
    rig.capturer.apply(CaptureSettings { target_height: 200, recognition_height: 100 }, rules([VAULT]));
    let id = rig.captured().await[0];
    assert_eq!(rig.desk.last_screenshot().target_height, 200);
    assert_eq!(rig.batches().await.len(), 2);
    rig.capturer.interrupt().await;
    assert_eq!(rig.raw_frame(&rig.event(id)).height(), 200);
}

// MARK: 内容不外泄

#[test]
fn debug_output_shows_no_content() {
    let desk = Desk::new();
    let raw: RawWindow = desk.change(|scene| scene.window(1).raw.clone());
    let screen = CapturedScreen {
        image: PixelImage::filled(4, 4, BLACK),
        fingerprint: ScreenFingerprint::layout_only(0),
        app: desk.change(|scene| scene.frontmost.clone()),
        window_title: raw.title.clone(),
        display_id: 1,
        captured_at: Timestamp::UNIX_EPOCH,
    };
    let text = format!("{screen:?} {raw:?}");
    assert!(!text.contains("Untitled") && !text.contains("Editor"), "{text}");
}
