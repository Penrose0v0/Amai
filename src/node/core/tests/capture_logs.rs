//! 采集的日志里没有屏幕上的内容、出现过的应用，也没有这台设备上的路径，不管哪一步出了什么错。
//!
//! 单独一个文件：取窗口清单、写原始缓冲在阻塞线程上，要看到那里写的日志，得装上整个进程的订阅者。

use std::collections::VecDeque;
use std::io;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_node_core::capture::{AxCapture, AxNode, AxSnapshot, CaptureBatch, OcrLine, OcrResult};
use amai_node_core::clock::Clock;
use amai_node_core::config::{CaptureTrigger, ScreenConfiguration};
use amai_node_core::geometry::{DisplayGeometry, Rect};
use amai_node_core::image::PixelImage;
use amai_node_core::perception::capturer::CaptureSources;
use amai_node_core::perception::coordinator::{Coordinator, CoordinatorOptions, CoordinatorSources};
use amai_node_core::perception::extraction::{BatchRejected, BatchSink};
use amai_node_core::perception::live::{LiveContext, LiveSources, TargetApp};
use amai_node_core::perception::privacy::{ExcludedApps, ExclusionRules};
use amai_node_core::perception::spool::{RawSpool, SpoolSettings};
use amai_node_core::platform::*;
use bytes::Bytes;
use futures::FutureExt;
use futures::future::BoxFuture;
use jiff::Timestamp;
use tokio::time::Instant;
use tracing_subscriber::fmt::MakeWriter;

const TITLE: &str = "机密计划.txt";
const APP: &str = "记事金库";
const APP_ID: &str = "com.example.ledger";
const HIDDEN_APP: &str = "密码保险箱";
const HIDDEN_APP_ID: &str = "com.example.vault";
const TEXT: &str = "密码：hunter2";
const FOLDER: &str = "某人的目录";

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

/// 跟着运行时的时钟走：失败之后的等待立即过去。
struct RuntimeClock(Instant);

impl Clock for RuntimeClock {
    fn now(&self) -> Timestamp {
        Timestamp::from_second(1_760_000_000).unwrap() + self.0.elapsed()
    }

    fn monotonic_nanos(&self) -> u64 {
        self.0.elapsed().as_nanos() as u64
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Fault {
    NoWindowList,
    WindowListCrashes,
    ScreenshotFails,
    ScreenshotCrashes,
    TreeCrashes,
    SegmentCannotStart,
    FrameIsRefused,
    WritingCrashes,
    RecognitionFails,
    RecognitionCrashes,
    BatchIsRefused,
    SinkCrashes,
}

/// 屏幕上有一个窗口和一个被排除的窗口。依次出一遍错，每种一次，之后一切正常。
#[derive(Clone)]
struct Desk(Arc<Mutex<VecDeque<Fault>>>);

impl Desk {
    /// 轮到这种错了。
    fn hits(&self, fault: Fault) -> bool {
        let mut faults = self.0.lock().unwrap();
        let is_next = faults.front() == Some(&fault);
        if is_next {
            faults.pop_front();
        }
        is_next
    }

    /// 轮到时崩溃：消息里带着正在处理的内容，这是最坏的情况。
    fn may_crash(&self, fault: Fault) {
        assert!(!self.hits(fault), "{TITLE} {APP} {TEXT}");
    }
}

fn app() -> FrontmostApp {
    FrontmostApp { name: Some(APP.into()), app_id: Some(APP_ID.into()), pid: 100 }
}

impl WindowListSource for Desk {
    fn snapshot(&self) -> Result<WindowListSnapshot, WindowListError> {
        self.may_crash(Fault::WindowListCrashes);
        if self.hits(Fault::NoWindowList) {
            return Err(WindowListError::Unavailable);
        }
        let window = |window_id, pid, id: &str, name: &str, x| RawWindow {
            window_id,
            pid,
            is_owner_known: true,
            app_id: Some(id.into()),
            app_name: Some(name.into()),
            title: Some(TITLE.into()),
            frame: Rect::new(x, 50.0, 300.0, 300.0),
            layer: 0,
            alpha: 1.0,
        };
        Ok(WindowListSnapshot {
            windows: vec![window(1, 100, APP_ID, APP, 20.0), window(2, 200, HIDDEN_APP_ID, HIDDEN_APP, 400.0)],
            displays: vec![DisplayGeometry { display_id: 1, bounds: Rect::new(0.0, 0.0, 800.0, 400.0) }],
        })
    }
}

impl ScreenSource for Desk {
    fn capture_displays(&self, _: ScreenCaptureRequest) -> BoxFuture<'_, Result<ScreenCapture, ScreenCaptureError>> {
        async {
            self.may_crash(Fault::ScreenshotCrashes);
            if self.hits(Fault::ScreenshotFails) {
                return Err(ScreenCaptureError::Failed("stream#3801".into()));
            }
            let frame = CapturedFrame { display_id: 1, image: PixelImage::filled(800, 400, [90; 3]) };
            Ok(ScreenCapture { frames: vec![frame], focus_display_id: Some(1) })
        }
        .boxed()
    }

    fn capture_window(&self, _: u32, _: u32) -> BoxFuture<'_, Result<Option<PixelImage>, ScreenCaptureError>> {
        async { Ok(None) }.boxed()
    }
}

impl AccessibilityReader for Desk {
    fn read(&self, target: &AxTarget, _: &AxReadLimits) -> AxCapture {
        self.may_crash(Fault::TreeCrashes);
        let node = AxNode {
            platform_role: "AXWindow".into(),
            editable: None,
            title: target.title.clone(),
            value: Some(TEXT.into()),
            description: None,
            frame: Some(target.frame),
            depth: 0,
            child_count: 0,
            is_focused: false,
        };
        Ok(AxSnapshot { nodes: vec![node], ..Default::default() })
    }
}

impl TextRecognizer for Desk {
    fn recognize(&self, _: Bytes) -> BoxFuture<'_, Result<OcrResult, RecognizeError>> {
        async {
            self.may_crash(Fault::RecognitionCrashes);
            if self.hits(Fault::RecognitionFails) {
                return Err(RecognizeError("vision#9".into()));
            }
            Ok(OcrResult { lines: vec![OcrLine { text: TEXT.into(), confidence: None, bounds: None }] })
        }
        .boxed()
    }
}

impl FrameCodec for Desk {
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
        if self.hits(Fault::SegmentCannotStart) {
            return Err(FrameCodecError("writer#11".into()));
        }
        std::fs::write(path, "frames").map_err(|_| FrameCodecError("writer#12".into()))?;
        Ok(Box::new(self.clone()))
    }

    fn read(&self, _: &Path, _: u32) -> Result<PixelImage, FrameCodecError> {
        Err(FrameCodecError("reader#13".into()))
    }

    fn recover(&self, _: &Path) -> Result<u32, FrameCodecError> {
        Ok(0)
    }
}

impl SegmentWriter for Desk {
    fn append(&mut self, _: &PixelImage) -> Result<(), FrameCodecError> {
        self.may_crash(Fault::WritingCrashes);
        if self.hits(Fault::FrameIsRefused) { Err(FrameCodecError("writer#14".into())) } else { Ok(()) }
    }

    fn finish(self: Box<Self>) -> Result<(), FrameCodecError> {
        Err(FrameCodecError("writer#15".into()))
    }
}

impl BatchSink for Desk {
    fn receive(&self, _: CaptureBatch) -> BoxFuture<'_, Result<(), BatchRejected>> {
        async {
            self.may_crash(Fault::SinkCrashes);
            if self.hits(Fault::BatchIsRefused) { Err(BatchRejected("sqlite 13".into())) } else { Ok(()) }
        }
        .boxed()
    }
}

impl SelectionSource for Desk {
    fn read(&self, _: &FrontmostApp, _: bool) -> FocusReading {
        FocusReading { window_title: Some(TITLE.into()), selected_text: Some(TEXT.into()), selection_is_copied: false }
    }
}

impl FrontmostAppSource for Desk {
    fn frontmost_app(&self) -> Option<FrontmostApp> {
        Some(app())
    }

    fn on_activation(&self, handler: Arc<dyn Fn(FrontmostApp) + Send + Sync>) -> Subscription {
        handler(app());
        Subscription::new(|| {})
    }
}

impl IdleTimeSource for Desk {
    fn seconds_since_last_input(&self) -> f64 {
        0.0
    }
}

impl SecureInputDetector for Desk {
    fn secure_input(&self) -> SecureInput {
        SecureInput::Inactive
    }
}

impl EventCounterSource for Desk {
    fn sample(&self) -> EventCounterSample {
        EventCounterSample::default()
    }

    fn update_interval(&self) -> f64 {
        0.0
    }
}

impl PowerSource for Desk {
    fn snapshot(&self) -> PowerSnapshot {
        PowerSnapshot {
            on_ac_power: true,
            battery_percent: None,
            low_power_mode: false,
            thermal: ThermalLevel::Nominal,
        }
    }
}

impl SystemEventSource for Desk {
    fn subscribe(&self, handler: Arc<dyn Fn(SystemEvent) + Send + Sync>) -> Subscription {
        // 没有人再报告系统状态时一律不采集：一直留着它，直到取消订阅。
        Subscription::new(move || drop(handler))
    }
}

impl PermissionSource for Desk {
    fn status(&self, _: Permission) -> PermissionStatus {
        PermissionStatus::Granted
    }

    fn request(&self, _: Permission) -> bool {
        true
    }

    fn open_settings(&self, _: Permission) {}
}

#[tokio::test(start_paused = true)]
async fn nothing_from_the_screen_reaches_the_log() {
    let log = Log::default();
    let everything = tracing_subscriber::fmt().with_max_level(tracing::Level::TRACE).with_writer(log.clone());
    tracing::subscriber::set_global_default(everything.finish()).unwrap();
    // 崩溃的消息由标准库直接写到标准错误，不经过日志。安排好的那几次不让它们干扰测试的输出。
    let print = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |panic| {
        if !panic.to_string().contains(TITLE) {
            print(panic);
        }
    }));

    let faults = [
        Fault::NoWindowList,
        Fault::WindowListCrashes,
        Fault::ScreenshotCrashes,
        Fault::ScreenshotFails,
        Fault::TreeCrashes,
        Fault::SegmentCannotStart,
        Fault::FrameIsRefused,
        Fault::WritingCrashes,
        Fault::RecognitionFails,
        Fault::RecognitionCrashes,
        Fault::BatchIsRefused,
        Fault::SinkCrashes,
    ];
    let desk = Desk(Arc::new(Mutex::new(faults.into())));
    let source = Arc::new(desk.clone());
    let clock = Arc::new(RuntimeClock(Instant::now()));
    let target = Arc::new(TargetApp::follow(&desk, std::process::id()));
    let rules = ExclusionRules::new(ExcludedApps::new([HIDDEN_APP_ID], []), Vec::new(), true, ["com.example.amai"]);
    let live_sources = LiveSources {
        screen: source.clone(),
        windows: source.clone(),
        accessibility: source.clone(),
        recognizer: source.clone(),
        selection: source.clone(),
        secure_input: source.clone(),
        permissions: source.clone(),
        clock: clock.clone(),
    };
    let capture = CaptureSources {
        screen: source.clone(),
        windows: source.clone(),
        accessibility: source.clone(),
        recognizer: source.clone(),
        idle: source.clone(),
        secure_input: source.clone(),
        frontmost: source.clone(),
        target: target.clone(),
        clock: clock.clone(),
    };
    let temporary = tempfile::tempdir().unwrap();
    let root = temporary.path().join(FOLDER);
    let zone = jiff::tz::TimeZone::UTC;
    let spool = RawSpool::open(root.clone(), SpoolSettings::default(), source.clone(), clock, zone);
    let coordinator = Coordinator::new(CoordinatorOptions {
        sources: CoordinatorSources {
            capture,
            counters: source.clone(),
            power: source.clone(),
            system: source.clone(),
        },
        spool: Arc::new(spool.unwrap()),
        sink: source.clone(),
        live: Arc::new(LiveContext::new(live_sources, target, rules.clone())),
        screen: ScreenConfiguration {
            trigger: CaptureTrigger::Timer,
            interval: Duration::from_secs(1),
            ..Default::default()
        },
        rules,
        always_recognizes: true,
        warms_up_recognizer: false,
    })
    .await;
    coordinator.start().await;
    let all_happened = async {
        while !desk.0.lock().unwrap().is_empty() {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    };
    let in_time = tokio::time::timeout(Duration::from_secs(3600), all_happened).await;
    assert!(in_time.is_ok(), "never reached {:?}", desk.0.lock().unwrap());
    coordinator.pause().await;
    // 缓冲目录整个不能用了。
    std::fs::remove_dir_all(&root).unwrap();
    std::fs::write(&root, "").unwrap();
    coordinator.start().await;
    // 失败只在第 1、2、4、8……次写进日志，前面已经有几次要看时机，所以等到写出来为止。
    let is_logged = || String::from_utf8_lossy(&log.0.lock().unwrap()).contains("os error");
    for _ in 0..3600 {
        tokio::time::sleep(Duration::from_secs(1)).await;
        if is_logged() {
            break;
        }
    }
    assert!(coordinator.erase(Timestamp::MIN, Timestamp::MAX).await.is_err());
    coordinator.stop().await;

    let log = String::from_utf8(log.0.lock().unwrap().clone()).unwrap();
    for expected in [
        "the window list is unavailable",
        "a capture ended abnormally",
        "stream#3801",
        "writer#11",
        "writer#14",
        "writer#15",
        "writing to the raw spool ended abnormally",
        "vision#9",
        "the recognizer crashed",
        "sqlite 13",
        "processing a batch ended abnormally",
        "os error",
    ] {
        assert!(log.contains(expected), "{expected} is missing from:\n{log}");
    }
    let folder = temporary.path().to_str().unwrap();
    for content in [TITLE, "机密", APP, APP_ID, HIDDEN_APP, HIDDEN_APP_ID, TEXT, "hunter2", FOLDER, folder] {
        assert!(!log.contains(content), "{content} is in:\n{log}");
    }
}
