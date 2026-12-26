//! 日志里没有屏幕上的内容，不管哪一步出了什么错。
//!
//! 单独一个文件：要看到阻塞线程上写的日志，得装上整个进程的订阅者。

mod seal_fixtures;

use std::io;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use amai_node_core::capture::{OcrResult, TextExtraction};
use amai_node_core::clock::SystemClock;
use amai_node_core::image::PixelImage;
use amai_node_core::outbox::{DeferredRecognitionTask, OutboxError, RecognitionTarget};
use amai_node_core::perception::spool::{FrameAvailability, FrameRef};
use amai_node_core::platform::{EncodeError, ImageEncoder, RecognizeError, TextRecognizer};
use amai_node_core::rules::PrivacyRules;
use amai_node_core::seal::deferred::{DeferredDependencies, DeferredRecognizer, RawFrames, RecognitionQueue};
use amai_node_core::seal::egress::{EgressContext, EgressGate, screen_image};
use amai_node_core::seal::{ImageSource, Sealer};
use amai_node_core::sealed::{ImageFormat, RecognitionCompletion};
use bytes::Bytes;
use futures::FutureExt;
use futures::future::BoxFuture;
use jiff::Timestamp;
use seal_fixtures::{FRAME, SECRET, batch, jpeg, pictured, recognized, window};
use tracing_subscriber::fmt::MakeWriter;
use uuid::Uuid;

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

struct Broken;

impl ImageEncoder for Broken {
    fn format(&self) -> ImageFormat {
        ImageFormat::Heic
    }

    fn encode(&self, _: &PixelImage) -> Result<Bytes, EncodeError> {
        Err(EncodeError("encoder#7".into()))
    }
}

/// 第一次出错，第二次崩溃，之后正常。
#[derive(Default)]
struct Recognizer(Mutex<u32>);

impl TextRecognizer for Recognizer {
    fn recognize(&self, _: Bytes) -> BoxFuture<'_, Result<OcrResult, RecognizeError>> {
        let mut calls = self.0.lock().unwrap();
        *calls += 1;
        let call = *calls;
        async move {
            assert_ne!(call, 2, "{SECRET}");
            if call == 1 { Err(RecognizeError("vision#9".into())) } else { Ok(recognized("密码：hunter2")) }
        }
        .boxed()
    }
}

struct Queue;

impl RecognitionQueue for Queue {
    fn pending(&self, _: usize) -> BoxFuture<'_, Result<Vec<DeferredRecognitionTask>, OutboxError>> {
        let target = RecognitionTarget {
            surface_id: Uuid::new_v4(),
            wall_time: Timestamp::now(),
            app_name: Some("Notes".into()),
            app_id: None,
            window_title: Some("机密计划".into()),
            is_window: true,
        };
        let task = |segment: &str| DeferredRecognitionTask {
            surface_id: target.surface_id,
            wall_time: target.wall_time,
            reason: "deferred".into(),
            raw_ref: format!("2026-12-27/{segment}.mp4#0"),
            region: amai_node_core::geometry::UnitRect::new(0.0, 0.0, 1.0, 1.0),
            visible_parts: Vec::new(),
            coverage: FRAME,
            frame: FRAME,
            attempts: 0,
            targets: vec![target.clone()],
        };
        let tasks = ["a", "b", "c", "crash", "gone"].map(task).to_vec();
        async move { Ok(tasks) }.boxed()
    }

    fn postpone(&self, _: Uuid, _: u32, _: Timestamp) -> BoxFuture<'_, Result<(), OutboxError>> {
        async { Ok(()) }.boxed()
    }

    fn complete(&self, completions: Vec<RecognitionCompletion>) -> BoxFuture<'_, Result<(), OutboxError>> {
        let is_last = completions[0].text.reason == "frame-expired";
        async move { if is_last { Err(OutboxError::Database(13)) } else { Ok(()) } }.boxed()
    }
}

struct Frames;

impl RawFrames for Frames {
    fn frame(&self, frame: &FrameRef) -> FrameAvailability {
        assert!(!frame.segment.contains("crash"), "{SECRET}");
        if frame.segment.contains("gone") {
            return FrameAvailability::Expired;
        }
        FrameAvailability::Available(PixelImage::filled(400, 300, [128; 3]))
    }
}

#[tokio::test(start_paused = true)]
async fn nothing_from_the_screen_reaches_the_log() {
    let log = Log::default();
    let everything = tracing_subscriber::fmt().with_max_level(tracing::Level::TRACE).with_writer(log.clone());
    tracing::subscriber::set_global_default(everything.finish()).unwrap();
    // 崩溃的消息由标准库直接写到标准错误，不经过日志；这里要崩溃几次，不让它们干扰测试的输出。
    std::panic::set_hook(Box::new(|_| {}));

    let picture = PixelImage::filled(400, 300, [128; 3]);
    let text = recognized(&format!("export KEY={SECRET}\n密码：hunter2"));
    let mut surface = pictured(window(TextExtraction::Fresh(text.clone())), &picture, FRAME);
    surface.window_title = Some("机密计划".into());
    let sealer = Sealer::new(PrivacyRules::default(), Arc::new(Broken), "boot-1");
    sealer.seal_image(&ImageSource::of(&surface).unwrap());
    tracing::info!(sealed = ?sealer.seal(&batch(vec![surface.clone()])).report, captured = ?surface, "sealed");

    let recognizer = Arc::new(Recognizer::default());
    let context = EgressContext { window_title: Some("机密计划"), ..EgressContext::default() };
    let (gate, screenshot) = (EgressGate::default(), jpeg(&picture));
    assert_eq!(screen_image(&gate, screenshot.clone(), recognizer.as_ref(), &context).await, None);
    let crashing = Arc::new(Recognizer::default());
    let deferred = DeferredRecognizer::new(DeferredDependencies {
        queue: Arc::new(Queue),
        frames: Arc::new(Frames),
        recognizer: crashing,
        sealer,
        clock: Arc::new(SystemClock),
        is_allowed: Box::new(|| true),
        is_excluded: Arc::new(|_| false),
        stores_images: Box::new(|| true),
        duty_cycle: 1.0,
    });
    assert!(tokio::time::timeout(Duration::from_secs(20), deferred.run()).await.is_err());
    let _ = std::panic::take_hook();

    let log = String::from_utf8(log.0.lock().unwrap().clone()).unwrap();
    for expected in ["encoder#7", "vision#9", "the recognizer crashed", "could not be processed", "sqlite 13"] {
        assert!(log.contains(expected), "{expected} is missing from:\n{log}");
    }
    for content in [SECRET, "AbCdEf", "hunter2", "密码", "机密"] {
        assert!(!log.contains(content), "{content} is in:\n{log}");
    }
}
