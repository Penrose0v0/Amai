//! 一次采集里除系统调用之外的部分要用多少时间与内存。只报告数字，不判断对错，所以平时不运行：
//!
//! `cargo test --release -p amai-node-core --lib capturer::timing -- --ignored --nocapture`
//!
//! 内存要逐个单独运行 `memory_…`，看 `/usr/bin/time -l` 给出的峰值。

use std::fs::File;
use std::hint::black_box;
use std::path::Path;

use jiff::tz::TimeZone;
use tempfile::TempDir;

use super::fixtures::{Desk, Painted, editor, vault};
use super::shot::Prepared;
use super::*;
use crate::capture::{AxNode, AxSnapshot, OcrLine, OcrResult, TriggerKind};
use crate::clock::ManualClock;
use crate::geometry::{DisplayGeometry, Rect, UnitRect};
use crate::perception::extraction::fixtures::{FakeRecognizer, RecordingSink};
use crate::perception::privacy::ExcludedApps;
use crate::perception::spool::SpoolSettings;
use crate::perception::windows::fixtures::VAULT;
use crate::perception::windows::{
    AxChanges, AxReadBudget, ChangeLimits, PixelRect, PixelView, WindowObservation, WindowResults, crop_window,
    downscaled,
};
use crate::platform::{
    CapturedFrame, FrameCodec, FrameCodecError, ScreenCapture, ScreenCaptureRequest, SegmentSettings, SegmentWriter,
};

const DISPLAY: DisplayGeometry = DisplayGeometry { display_id: 1, bounds: Rect::new(0.0, 0.0, 2560.0, 1440.0) };
const SETTINGS: CaptureSettings = CaptureSettings { target_height: 1080, recognition_height: 2160 };

/// 重复一秒（至少 5 次），取中位数：机器上通常还有别的事在做。
fn time<T>(what: &str, mut work: impl FnMut() -> T) {
    black_box(work());
    let mut runs = Vec::new();
    let started = Instant::now();
    while started.elapsed() < Duration::from_secs(1) || runs.len() < 5 {
        let run = Instant::now();
        black_box(work());
        runs.push(run.elapsed());
    }
    runs.sort();
    report(what, runs[runs.len() / 2]);
}

fn report(what: &str, elapsed: Duration) {
    println!("{:>9.2} ms  {what}", elapsed.as_secs_f64() * 1e3);
}

/// 看起来像几页文字的画面：浅底，一行行深色的笔画。`front` 之内的内容随 `seed` 变化。
fn screen(front: PixelRect, seed: u32) -> PixelImage {
    let mut image = PixelImage::filled(2560, 1440, [250, 249, 248]);
    let stride = image.stride();
    let pixels = image.make_mut();
    for top in (10..1410).step_by(28) {
        for left in (20..2530).step_by(14) {
            let is_front =
                (front.x..front.x + front.width).contains(&left) && (front.y..front.y + front.height).contains(&top);
            let letter = (top * 2560 + left).wrapping_add(if is_front { seed } else { 0 });
            let mut bits = u64::from(letter).wrapping_mul(0x9E37_79B9_7F4A_7C15);
            for _ in 0..4 {
                let (x, y, length) =
                    (left + (bits % 8) as u32, top + (bits >> 8) as u32 % 14, 2 + (bits >> 16) as u32 % 8);
                let (width, height) = if bits >> 24 & 1 == 0 { (length, 2) } else { (2, length) };
                for row in y..y + height {
                    pixels[row as usize * stride + x as usize * 4..][..width as usize * 4].fill(40);
                }
                bits = bits.rotate_right(29);
            }
        }
    }
    image
}

/// 12 个窗口铺满屏幕。
fn tiled() -> Vec<Painted> {
    let frame = |index: u32| Rect::new(f64::from(index % 4) * 640.0, f64::from(index / 4) * 480.0, 640.0, 480.0);
    (0..12).map(|index| editor(index + 1, frame(index))).collect()
}

/// 12 个窗口层叠：后面的只露出左边与上边的一条，画面的外接矩形却仍是整个窗口。
fn stacked() -> Vec<Painted> {
    let frame = |index: u32| Rect::new(f64::from(11 - index) * 100.0, f64::from(11 - index) * 45.0, 1400.0, 900.0);
    (0..12).map(|index| editor(index + 1, frame(index))).collect()
}

fn desk(windows: Vec<Painted>) -> Desk {
    let desk = Desk::new();
    desk.change(|scene| {
        scene.displays = vec![DISPLAY];
        scene.windows = windows;
        scene.focus(100);
    });
    desk
}

fn rules() -> ExclusionRules {
    ExclusionRules::new(ExcludedApps::new([VAULT], []), Vec::new(), true, ["com.amai.node"])
}

#[test]
#[ignore = "timing only"]
fn each_step() {
    let image = screen(PixelRect::new(0, 0, 0, 0), 0);
    let policy = rules().windows;
    let begin = |list: &WindowListSnapshot| {
        WindowExclusionPass::begin(list, Some(100), WindowFilter::default(), policy.clone(), false)
    };
    let captured = || ScreenCapture {
        frames: vec![CapturedFrame { display_id: 1, image: image.clone() }],
        focus_display_id: Some(1),
    };
    let secret = vault(99, Rect::new(300.0, 300.0, 500.0, 400.0));
    for (layout, windows) in [("tiled", tiled()), ("stacked", stacked())] {
        let with_secret = [vec![secret.clone()], windows.clone()].concat();
        for (what, windows) in [("nothing excluded", windows), ("one window excluded", with_secret)] {
            let list = desk(windows).snapshot().unwrap();
            time(&format!("{layout}, {what}: inventory"), || begin(&list));
            time(&format!("{layout}, {what}: mask"), || begin(&list).redact(captured(), &list).discarded);
            time(&format!("{layout}, {what}: everything between the screenshot and the trees"), || {
                Prepared::new(begin(&list), captured(), &list, SETTINGS.target_height).windows.len()
            });
        }
    }

    time("copy the screenshot", || image.bytes().to_vec());
    let small = downscaled(&image, 1080).unwrap();
    time("scale to 1080", || downscaled(&image, 1080).unwrap());
    let small = PixelView::whole(small);
    time("fingerprint, 1080", || ScreenFingerprint::of(&small));
    for (layout, windows) in [("tiled", tiled()), ("stacked", stacked())] {
        let list = desk(windows).snapshot().unwrap();
        let redacted = begin(&list).redact(captured(), &list);
        let mapping = redacted.displays[0].mapping.unwrap();
        let crops: Vec<_> = redacted.windows.iter().filter_map(|info| crop_window(info, &image, &mapping)).collect();
        let pixels: u32 = crops.iter().map(|crop| crop.view.width() * crop.view.height()).sum();
        println!("{layout}: {} windows, {:.1} megapixels", crops.len(), f64::from(pixels) / 1e6);
        time(&format!("{layout}: fingerprint 12 windows"), || {
            crops.iter().map(|crop| ScreenFingerprint::of(&crop.view).layout_hash()).max()
        });
        time(&format!("{layout}: JPEG of the front window"), || crops[0].view.to_recognition_jpeg().unwrap());
        time(&format!("{layout}: JPEG of 12 windows"), || {
            crops.iter().map(|crop| crop.view.to_recognition_jpeg().unwrap().len()).sum::<usize>()
        });
    }

    // 画面没变的窗口沿用上一次的文字与控件树：每个窗口每一批复制一份。
    let still = ScreenFingerprint::of(&small);
    let text = |index: u32| format!("line {index}: 会议纪要，确认采样间隔 2 秒");
    let bounds = Some(UnitRect::new(0.1, 0.1, 0.5, 0.02));
    let lines = (0..100).map(|index| OcrLine { text: text(index), confidence: Some(0.5), bounds }).collect();
    let recognized = OcrResult { lines };
    let node = |index| AxNode {
        platform_role: "AXStaticText".into(),
        editable: None,
        title: None,
        value: Some(text(index)),
        description: None,
        frame: Some(Rect::new(0.0, 0.0, 100.0, 20.0)),
        depth: 8,
        child_count: 0,
        is_focused: false,
    };
    let tree = AxSnapshot { nodes: (0..400).map(node).collect(), ..Default::default() };
    let (mut texts, mut trees) = (WindowResults::new(ChangeLimits::default()), AxChanges::new(ChangeLimits::default()));
    let observation = |window_id| WindowObservation {
        window_id,
        fingerprint: &still,
        title: Some("Untitled"),
        frame: DISPLAY.bounds,
        is_focused: false,
        event_in_window: false,
    };
    for window in 0..12 {
        texts.plan(window, &still, 0);
        texts.record(window, recognized.clone(), still.clone(), 0);
        trees.plan(&observation(window), AxReadBudget::Allowed, 0);
        trees.record(window, Ok(tree.clone()), still.clone(), 0);
    }
    time("reuse the text of 12 windows, 100 lines each", || {
        (0..12).map(|window| texts.plan(window, &still, 0)).collect::<Vec<_>>()
    });
    time("reuse the control trees of 12 windows, 400 controls each", || {
        (0..12).map(|window| trees.plan(&observation(window), AxReadBudget::Allowed, 0)).collect::<Vec<_>>()
    });
}

/// 轮流给出几张画面，每次是单独的一份，像系统的截图那样。
struct Slides(Mutex<Vec<PixelImage>>);

impl ScreenSource for Slides {
    fn capture_displays(&self, _: ScreenCaptureRequest) -> BoxFuture<'_, Result<ScreenCapture, ScreenCaptureError>> {
        let mut pictures = self.0.lock().unwrap();
        pictures.rotate_left(1);
        let mut image = pictures[0].clone();
        image.make_mut();
        let frames = vec![CapturedFrame { display_id: 1, image }];
        Box::pin(async { Ok(ScreenCapture { frames, focus_display_id: Some(1) }) })
    }

    fn capture_window(&self, _: u32, _: u32) -> BoxFuture<'_, Result<Option<PixelImage>, ScreenCaptureError>> {
        unreachable!("the background capture never captures a single window")
    }
}

/// 不编码。
struct NoCodec;

impl FrameCodec for NoCodec {
    fn extension(&self) -> &'static str {
        "mp4"
    }

    fn create(
        &self,
        path: &Path,
        _: u32,
        _: u32,
        _: &SegmentSettings,
    ) -> Result<Box<dyn SegmentWriter>, FrameCodecError> {
        File::create(path).map_err(|_| FrameCodecError("create".into()))?;
        Ok(Box::new(Self))
    }

    fn read(&self, _: &Path, _: u32) -> Result<PixelImage, FrameCodecError> {
        Err(FrameCodecError("read".into()))
    }

    fn recover(&self, _: &Path) -> Result<u32, FrameCodecError> {
        Ok(0)
    }
}

impl SegmentWriter for NoCodec {
    fn append(&mut self, _: &PixelImage) -> Result<(), FrameCodecError> {
        Ok(())
    }

    fn finish(self: Box<Self>) -> Result<(), FrameCodecError> {
        Ok(())
    }
}

/// 层叠的 12 个窗口里最前面的那个。
const FRONT: PixelRect = PixelRect::new(1100, 495, 1400, 900);
const CAPTURES: u32 = 200;

/// 每 5 秒采一次，画面依次轮换，返回平均每次的时间。`waits` 为假时不等识别做完就采下一次。
async fn capture_repeatedly(pictures: Vec<PixelImage>, recognizer: FakeRecognizer, waits: bool) -> Duration {
    let root = TempDir::new().unwrap();
    let clock = Arc::new(ManualClock::new("2025-10-09T08:53:20Z".parse().unwrap()));
    let settings = SpoolSettings::default();
    let spool = RawSpool::open(root.path().into(), settings, Arc::new(NoCodec), clock.clone(), TimeZone::UTC);
    let power = watch::Sender::new(PowerProfile::Performance);
    let gate = watch::Sender::new(CaptureGate::OpenFrom(Instant::now()));
    let sink = Arc::new(RecordingSink::default());
    let desk = desk(stacked());
    let capturer = ScreenCapturer::new(
        SETTINGS,
        rules(),
        CaptureSources {
            screen: Arc::new(Slides(Mutex::new(pictures))),
            ..desk.sources(Arc::new(recognizer), clock.clone())
        },
        CaptureOutputs { spool: Arc::new(spool.unwrap()), sink: sink.clone(), observer: None },
        CaptureConditions { power: power.subscribe(), gate: gate.subscribe(), may_recognize: Arc::new(|| true) },
    );
    let mut started = Instant::now();
    for index in 0..=CAPTURES {
        let request = CaptureRequest { trigger: TriggerKind::Timer.into(), pointer_locations: Vec::new() };
        let outcome = capturer.capture(request).await;
        assert!(matches!(outcome, CaptureOutcome::Captured(_)), "{outcome:?}");
        clock.advance(Duration::from_secs(5));
        if waits {
            capturer.flush().await;
        }
        sink.take();
        if index == 0 {
            // 第一次每个窗口都是新的，不算在内。
            started = Instant::now();
        }
    }
    started.elapsed() / CAPTURES
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "timing only"]
async fn whole_captures() {
    let still = screen(FRONT, 0);
    time("the screenshot itself (a copy)", || {
        let mut copy = still.clone();
        copy.make_mut()[0]
    });
    let unchanged = capture_repeatedly(vec![still.clone()], FakeRecognizer::new(), true).await;
    report("one capture, nothing changed", unchanged);
    let typing = capture_repeatedly(vec![still, screen(FRONT, 7)], FakeRecognizer::new(), true).await;
    report("one capture, the front window changed", typing);
}

/// 只有两张画面，什么都不做：下面两个的内存减去它，才是采集用的。
#[test]
#[ignore = "memory only"]
fn memory_of_the_pictures() {
    black_box([screen(FRONT, 0), screen(FRONT, 7)]);
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "memory only"]
async fn memory_while_keeping_up() {
    capture_repeatedly(vec![screen(FRONT, 0), screen(FRONT, 7)], FakeRecognizer::new(), true).await;
}

/// 识别器没有回应，等着识别的批次一直占着名额。
#[tokio::test(flavor = "multi_thread")]
#[ignore = "memory only"]
async fn memory_while_recognition_hangs() {
    capture_repeatedly(vec![screen(FRONT, 0), screen(FRONT, 7)], FakeRecognizer::held(), false).await;
}
