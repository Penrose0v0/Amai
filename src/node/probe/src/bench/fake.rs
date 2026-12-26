//! 测试协议用的假 Node：不识别、不脱敏，只让每一种消息都走一遍。只有测试用它（`bench-node --fake`）。
//!
//! 切换了窗口、或距上一次满一个间隔就"采集"一次。"识别"出的是收到的字节的摘要，评测一侧据此核对画面逐字节送到了；
//! "封装"出的 protobuf 是评分记录的 JSON，图像是第一块屏幕的全部像素，用来走一遍很大的回程。

use std::collections::BTreeMap;
use std::time::{Duration, Instant};

use amai_node_core::capture::{
    AccessibilityExtraction, CaptureBatch, CaptureTrigger, CapturedSurface, OcrLine, OcrResult, SurfaceScope,
    TextExtraction, TriggerKind,
};
use amai_node_core::image::PixelImage;
use amai_node_core::platform::{
    AccessibilityReader, AxReadLimits, AxTarget, IdleTimeSource, RawWindow, ScreenCaptureError, ScreenCaptureRequest,
    ScreenSource, SecureInput, SecureInputDetector, WindowListSource,
};
use bytes::Bytes;
use futures::FutureExt;
use futures::future::{BoxFuture, try_join_all};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use super::protocol::{BatchRecord, Finished, Notice, SealReport, Tick, WindowStats};
use super::session::{Implementation, Node, Scene, Sealed, Upload, milliseconds};

pub struct Fake;

impl Implementation for Fake {
    fn start(&self, scene: Scene) -> BoxFuture<'_, Result<Box<dyn Node>, String>> {
        let node = FakeNode {
            scene,
            is_paused: false,
            due: None,
            captured_at: 0,
            windows: WindowStats::default(),
            signals: BTreeMap::new(),
            recognition_milliseconds: Vec::new(),
        };
        async { Ok(Box::new(node) as Box<dyn Node>) }.boxed()
    }

    fn seal(&self, batch: CaptureBatch) -> BoxFuture<'_, Result<Sealed, String>> {
        async move { Ok(sealed(&batch, None)) }.boxed()
    }

    fn redact(&self, texts: Vec<String>) -> Result<(u32, Vec<String>), String> {
        Ok((0, texts))
    }

    fn recognize(&self, jpeg: Bytes) -> BoxFuture<'_, Result<OcrResult, String>> {
        async move { Ok(OcrResult { lines: vec![line(digest(&jpeg))] }) }.boxed()
    }
}

struct FakeNode {
    scene: Scene,
    is_paused: bool,
    due: Option<TriggerKind>,
    /// 上一次采集的单调时刻。
    captured_at: u64,
    windows: WindowStats,
    signals: BTreeMap<&'static str, u64>,
    recognition_milliseconds: Vec<f64>,
}

impl Node for FakeNode {
    fn notify(&mut self, notices: Vec<Notice>) -> BoxFuture<'_, ()> {
        for notice in notices {
            let kind = match notice {
                Notice::UserPaused { is_paused } => {
                    self.is_paused = is_paused;
                    continue;
                }
                Notice::AppActivated { .. } => TriggerKind::AppSwitch,
                Notice::FocusedWindowChanged { .. } => TriggerKind::WindowFocus,
            };
            *self.signals.entry(kind.as_str()).or_default() += 1;
            self.due.get_or_insert(kind);
        }
        async {}.boxed()
    }

    fn capture_while_paused(&mut self) -> BoxFuture<'_, ()> {
        async {
            let mut batch = self.batch(TriggerKind::Timer);
            batch.skip_reason = Some("userPaused".into());
            self.deliver(&batch, None).await;
        }
        .boxed()
    }

    fn settle(&mut self) -> BoxFuture<'_, Vec<Tick>> {
        async {
            let now = self.scene.clock.monotonic_nanos();
            let is_interval_over = Duration::from_nanos(now - self.captured_at) >= self.scene.interval;
            let due = self.due.take().or(is_interval_over.then_some(TriggerKind::Timer));
            let Some(kind) = due.filter(|_| !self.is_paused && !self.scene.system.is_locked()) else {
                return Vec::new();
            };
            self.captured_at = now;
            let started = Instant::now();
            let outcome = match self.capture(kind).await {
                Ok(outcome) => outcome.into(),
                Err(_) => "failed".into(),
            };
            vec![Tick { trigger: kind.as_str(), outcome, milliseconds: milliseconds(started.elapsed()) }]
        }
        .boxed()
    }

    fn finish(self: Box<Self>) -> BoxFuture<'static, Finished> {
        let FakeNode { windows, signals, recognition_milliseconds, .. } = *self;
        async { Finished { windows, signals, recognition_milliseconds, receiving_seconds: 0.0 } }.boxed()
    }
}

impl FakeNode {
    fn batch(&self, kind: TriggerKind) -> CaptureBatch {
        let Scene { clock, system, .. } = &self.scene;
        let now = clock.now();
        let id = CaptureBatch::make_id(now);
        let mut batch = CaptureBatch::new(id, now, clock.monotonic_nanos(), CaptureTrigger::from(kind));
        batch.idle_seconds = Some(system.seconds_since_last_input());
        batch.key_idle_seconds = system.seconds_since_last_key_down();
        batch
    }

    async fn capture(&mut self, kind: TriggerKind) -> Result<&'static str, ScreenCaptureError> {
        let mut batch = self.batch(kind);
        let system = self.scene.system.clone();
        if system.secure_input() != SecureInput::Inactive {
            batch.skip_reason = Some("secureInput".into());
            self.deliver(&batch, None).await;
            return Ok("skipped:secureInput");
        }
        let request = ScreenCaptureRequest { target_height: 1080, ..Default::default() };
        let screens = system.capture_displays(request).await?;
        let list = system.snapshot().map_err(|_| ScreenCaptureError::NoDisplay)?;
        let focused = screens.focus_display_id;
        for frame in &screens.frames {
            let started = Instant::now();
            let mut surface = CapturedSurface::new(Uuid::new_v4(), SurfaceScope::Display);
            surface.display_id = Some(frame.display_id);
            surface.is_focused = focused == Some(frame.display_id);
            surface.text = TextExtraction::Fresh(OcrResult { lines: vec![line(described(&frame.image))] });
            batch.surfaces.push(surface);
            self.recognition_milliseconds.push(milliseconds(started.elapsed()));
        }
        // 各个窗口同时读：回答不一定按请求的次序到。
        let reads = list.windows.into_iter().map(|window| {
            let system = system.clone();
            async move {
                let image = system.capture_window(window.window_id, 600).await?;
                let read = move || (system.read(&target(&window), &AxReadLimits::default()), window);
                let (tree, window) = tokio::task::spawn_blocking(read).await.expect("the reader does not panic");
                Ok::<_, ScreenCaptureError>((window, image, tree))
            }
        });
        for (window, image, tree) in try_join_all(reads).await? {
            let mut surface = CapturedSurface::new(Uuid::new_v4(), SurfaceScope::Window);
            surface.window_id = Some(window.window_id);
            surface.app_name = window.app_name;
            surface.app_id = window.app_id;
            surface.window_title = window.title;
            surface.text = image.map_or_else(
                || TextExtraction::Skipped("not on screen".into()),
                |image| TextExtraction::Fresh(OcrResult { lines: vec![line(described(&image))] }),
            );
            surface.accessibility =
                tree.map_or_else(AccessibilityExtraction::Unavailable, AccessibilityExtraction::Fresh);
            batch.surfaces.push(surface);
            self.windows.window_surfaces += 1;
        }
        let image = self.scene.settings.stores_images.then(|| screens.frames.into_iter().next()).flatten();
        self.deliver(&batch, image.map(|frame| Bytes::copy_from_slice(frame.image.bytes()))).await;
        Ok("captured")
    }

    async fn deliver(&mut self, batch: &CaptureBatch, image: Option<Bytes>) {
        self.windows.batches += 1;
        self.windows.skip_batches += u64::from(batch.skip_reason.is_some());
        if self.scene.delivery.deliver(batch, sealed(batch, image)).await.is_err() {
            self.windows.sink_failures += 1;
        }
    }
}

fn target(window: &RawWindow) -> AxTarget {
    AxTarget {
        window_id: window.window_id,
        pid: window.pid,
        title: window.title.clone(),
        frame: window.frame,
        visible_region: vec![window.frame],
    }
}

fn sealed(batch: &CaptureBatch, image: Option<Bytes>) -> Sealed {
    let started = Instant::now();
    let protobuf = serde_json::to_vec(&BatchRecord::from(batch)).expect("records have no fallible fields").into();
    let images = image
        .into_iter()
        .map(|data| Upload { sha256: digest(&data), content_type: "application/octet-stream", data })
        .collect();
    let report = SealReport { redactions: 1, withheld_texts: 2, truncated_ax_contents: 3, deferred_surfaces: 4 };
    Sealed { protobuf, images, report, elapsed: started.elapsed() }
}

fn described(image: &PixelImage) -> String {
    format!("{}x{} {}", image.width(), image.height(), digest(image.bytes()))
}

fn digest(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}

fn line(text: String) -> OcrLine {
    OcrLine { text, confidence: None, bounds: None }
}
