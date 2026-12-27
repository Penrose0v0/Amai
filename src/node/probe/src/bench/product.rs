//! 正式的 Node：触发循环、采集器、规则与封装都是产品用的那一份，参数也是产品的缺省值；文字识别与图像、分段的编码是这个
//! 程序所在平台的。场景里的桌面总是 macOS 的（应用标识是 bundle id），所以在 Windows 上缺省的排除名单与批次里的平台名
//! 也照 macOS 的来。
//!
//! 评测只接在两端：系统由场景给出，封装好的一批交回评测而不是写进发件箱。装配与 Swift 版的 `PerceptionSession` 相同，
//! 两个版本的差别因此只来自被测的代码：锁屏与档位直接给出（不经过系统状态与电源的监视），识别总是当场做。
//!
//! 直接装配触发循环与采集器，不经过 `Coordinator`：场景要逐步驱动，每次采集都要等到识别完、交出去了才能拨动时钟，而它
//! 没有"这一刻的事情都做完了"的出口；暂停期间的占位它按自己的节拍写，评测则由两个版本共用的推进逻辑决定。

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Instant;

use amai_node_core::capture::{CaptureBatch, CaptureTrigger, OcrResult, SurfaceScope, TriggerKind};
use amai_node_core::config::{ExclusionConfiguration, ScreenConfiguration};
use amai_node_core::instance::Os;
use amai_node_core::perception::capturer::{
    CaptureConditions, CaptureOutcome, CaptureOutputs, CaptureSettings, CaptureSources, ScreenCapturer,
};
use amai_node_core::perception::extraction::{BatchRejected, BatchSink};
use amai_node_core::perception::live::TargetApp;
use amai_node_core::perception::power::PowerProfile;
use amai_node_core::perception::privacy::ExclusionRules;
use amai_node_core::perception::spool::{RawSpool, SpoolSettings};
use amai_node_core::perception::system_state::CaptureGate;
use amai_node_core::perception::trigger::{CaptureHandler, CaptureRequest, TriggerConfig, TriggerInputs, TriggerLoop};
use amai_node_core::platform::{FrameCodec, Platform, RecognizeError, TextRecognizer};
use amai_node_core::rules::{ExactSecrets, PrivacyRules, REDACTION_VERSION};
use amai_node_core::seal::Sealer;
use amai_node_core::wire;
use buffa::Message;
use bytes::Bytes;
use futures::FutureExt;
use futures::future::BoxFuture;
use jiff::tz::TimeZone;
use jpeg_encoder::{ColorType, Encoder};
use tokio::sync::watch;
use tokio::task::{spawn_blocking, yield_now};
use uuid::Uuid;

use super::protocol::{Finished, Notice, SealReport, Tick, WindowStats};
use super::session::{Delivery, Implementation, Node, Scene, Sealed, Upload, milliseconds};
use super::system::ScenarioSystem;

pub struct Product {
    rules: PrivacyRules,
    sealer: Sealer,
    recognizer: Arc<dyn TextRecognizer>,
    frames: Arc<dyn FrameCodec>,
    spool: Option<PathBuf>,
}

impl Product {
    /// `spool`：原始缓冲放在哪里，不给时放在评测指定的目录。评测在另一台机器上时，它的路径在这里没有意义。
    pub fn new(spool: Option<PathBuf>) -> Self {
        let Platform { recognizer, images, frames, .. } = amai_node_platform::platform();
        let rules = PrivacyRules::default();
        let sealer = Sealer::new(rules.clone(), images, &Uuid::new_v4().to_string());
        Self { rules, sealer, recognizer, frames, spool }
    }

    /// 系统在进程内第一次识别时加载模型，要好几秒。每个场景是一个新的进程，不先做一次的话，每个场景的耗时里都有它。
    async fn warm_up(&self) -> Result<(), String> {
        const SIDE: u16 = 64;
        let mut blank = Vec::new();
        let pixels = vec![0; usize::from(SIDE) * usize::from(SIDE) * 3];
        Encoder::new(&mut blank, 50)
            .encode(&pixels, SIDE, SIDE, ColorType::Rgb)
            .map_err(|error| format!("the warm-up picture could not be encoded: {error}"))?;
        self.recognize(blank.into()).await.map(drop)
    }
}

impl Implementation for Product {
    fn start(&self, scene: Scene) -> BoxFuture<'_, Result<Box<dyn Node>, String>> {
        async {
            self.warm_up().await?;
            Ok(Box::new(ProductNode::start(self, scene)?) as Box<dyn Node>)
        }
        .boxed()
    }

    fn seal(&self, batch: CaptureBatch) -> BoxFuture<'_, Result<Sealed, String>> {
        async move { seal(&self.sealer, Arc::new(batch), true).await }.boxed()
    }

    fn redact(&self, texts: Vec<String>) -> Result<(u32, Vec<String>), String> {
        // 评测问的是正常内容会不会被改动，按识别出的文字的那套问：它是产品里认得最宽的。
        let exact = ExactSecrets::default();
        let redacted = texts.iter().map(|text| Some(self.rules.redact_recognized(text, &exact)?.text.into_owned()));
        let redacted: Option<Vec<String>> = redacted.collect();
        Ok((REDACTION_VERSION, redacted.ok_or("a text could not be redacted")?))
    }

    fn recognize(&self, jpeg: Bytes) -> BoxFuture<'_, Result<OcrResult, String>> {
        self.recognizer.recognize(jpeg).map(|result| result.map_err(|error| error.to_string())).boxed()
    }
}

// MARK: 封装

/// 与产品入库的那一步（`node::sealing`）相同。编码图像要占用 CPU 几十毫秒，在阻塞线程上做。
async fn seal(sealer: &Sealer, batch: Arc<CaptureBatch>, stores_images: bool) -> Result<Sealed, String> {
    let (started, sealer) = (Instant::now(), sealer.clone());
    let sealing = spawn_blocking(move || sealer.seal_all(&batch, stores_images));
    let sealed = sealing.await.map_err(|_| "sealing ended abnormally")?;
    let protobuf = wire::encode_batch(&sealed.batch, "macos").encode_to_vec().into();
    let images = wire::images(&sealed.batch)
        .map(|image| Upload {
            sha256: image.sha256().to_owned(),
            content_type: image.format().content_type(),
            data: image.data().clone(),
        })
        .collect();
    let report = SealReport {
        redactions: sealed.report.redactions,
        withheld_texts: sealed.report.withheld_texts,
        truncated_ax_contents: sealed.report.truncated_accessibility,
        deferred_surfaces: sealed.report.deferred_surfaces,
    };
    Ok(Sealed { protobuf, images, report, elapsed: started.elapsed() })
}

/// 采集器的下游。
struct SealingSink {
    sealer: Sealer,
    delivery: Arc<Delivery>,
    stores_images: bool,
    windows_per_batch: Mutex<Vec<u32>>,
}

impl BatchSink for SealingSink {
    fn receive(&self, batch: CaptureBatch) -> BoxFuture<'_, Result<(), BatchRejected>> {
        async move {
            let batch = Arc::new(batch);
            let sealed = seal(&self.sealer, batch.clone(), self.stores_images).await.map_err(BatchRejected)?;
            self.delivery.deliver(&batch, sealed).await.map_err(|error| BatchRejected(error.to_string()))?;
            if batch.skip_reason.is_none() {
                let windows = batch.surfaces.iter().filter(|surface| surface.scope == SurfaceScope::Window).count();
                self.windows_per_batch.lock().unwrap().push(windows as u32);
            }
            Ok(())
        }
        .boxed()
    }
}

/// 量每次识别真实用了多久：场景的时钟在这期间不走。
struct TimedRecognizer {
    inner: Arc<dyn TextRecognizer>,
    milliseconds: Mutex<Vec<f64>>,
}

impl TextRecognizer for TimedRecognizer {
    fn recognize(&self, jpeg: Bytes) -> BoxFuture<'_, Result<OcrResult, RecognizeError>> {
        async move {
            let started = Instant::now();
            let result = self.inner.recognize(jpeg).await;
            self.milliseconds.lock().unwrap().push(milliseconds(started.elapsed()));
            result
        }
        .boxed()
    }
}

// MARK: 一个场景

/// 触发循环交出去的采集：现在有没有正在做的，做完的结局如何。
struct Captures {
    is_running: watch::Sender<bool>,
    done: Mutex<Vec<Tick>>,
}

struct ProductNode {
    system: Arc<ScenarioSystem>,
    gate: watch::Sender<CaptureGate>,
    /// 评测总是在性能档：与 Swift 版的场景相同，接着电源、没有过热。
    _power: watch::Sender<PowerProfile>,
    capturer: Arc<ScreenCapturer>,
    triggers: TriggerLoop,
    captures: Arc<Captures>,
    sink: Arc<SealingSink>,
    recognizer: Arc<TimedRecognizer>,
}

impl ProductNode {
    /// 连续让出这么多次都没有采集在进行，才算这一刻的事情做完了：循环醒来、交出请求、任务开始运行，各隔一两次让出。
    const QUIET_TURNS: u32 = 16;

    fn start(product: &Product, scene: Scene) -> Result<Self, String> {
        let Scene { settings, interval, clock, system, delivery } = scene;
        let zone = TimeZone::get(&settings.time_zone).map_err(|error| error.to_string())?;
        let directory = product.spool.clone().unwrap_or(settings.spool_directory);
        let frames = product.frames.clone();
        let spool = RawSpool::open(directory, SpoolSettings::default(), frames, clock.clone(), zone);
        let spool = Arc::new(spool.map_err(|error| error.to_string())?);
        let sink = Arc::new(SealingSink {
            sealer: product.sealer.clone(),
            delivery,
            stores_images: settings.stores_images,
            windows_per_batch: Mutex::default(),
        });
        let recognizer =
            Arc::new(TimedRecognizer { inner: product.recognizer.clone(), milliseconds: Mutex::default() });

        let mut exclusions = ExclusionConfiguration::default_for(Os::MacOs);
        exclusions.app_ids.extend(settings.excluded_app_ids);
        let rules = ExclusionRules::configured(&exclusions, [""; 0]);
        let ScreenConfiguration { target_height, recognition_height, .. } = ScreenConfiguration::default();
        let capture = CaptureSettings { target_height, recognition_height };
        let sources = CaptureSources {
            screen: system.clone(),
            windows: system.clone(),
            accessibility: system.clone(),
            recognizer: recognizer.clone(),
            idle: system.clone(),
            secure_input: system.clone(),
            frontmost: system.clone(),
            // 场景里没有 Amai 自己的窗口：0 不是任何应用的进程号。
            target: Arc::new(TargetApp::follow(&*system, 0)),
            clock,
        };
        let outputs = CaptureOutputs { spool, sink: sink.clone(), observer: None };
        let power = watch::Sender::new(PowerProfile::Performance);
        let gate = watch::Sender::new(CaptureGate::OpenFrom(tokio::time::Instant::now()));
        let conditions =
            CaptureConditions { power: power.subscribe(), gate: gate.subscribe(), may_recognize: Arc::new(|| true) };
        let capturer = Arc::new(ScreenCapturer::new(capture, rules, sources, outputs, conditions));

        let captures = Arc::new(Captures { is_running: watch::Sender::new(false), done: Mutex::default() });
        let inputs = TriggerInputs { counters: system.clone(), power: power.subscribe(), gate: gate.subscribe() };
        let handler = Self::handler(capturer.clone(), captures.clone());
        let triggers = TriggerLoop::spawn(TriggerConfig::with_interval(interval), inputs, handler);
        let triggers = triggers.map_err(|error| error.to_string())?;
        Ok(Self { system, gate, _power: power, capturer, triggers, captures, sink, recognizer })
    }

    fn handler(capturer: Arc<ScreenCapturer>, captures: Arc<Captures>) -> CaptureHandler {
        Arc::new(move |request| {
            let (capturer, captures) = (capturer.clone(), captures.clone());
            captures.is_running.send_replace(true);
            async move {
                let (trigger, started) = (request.trigger.kind.as_str(), Instant::now());
                let outcome = capturer.capture(request).await;
                // 等这一批识别完、存进 Hub 才算做完：场景的时钟在这期间不走，批次按顺序处理，每次运行的结果才一样。
                capturer.flush().await;
                let milliseconds = milliseconds(started.elapsed());
                captures.done.lock().unwrap().push(Tick { trigger, outcome: describe(&outcome), milliseconds });
                captures.is_running.send_replace(false);
                outcome.feedback()
            }
            .boxed()
        })
    }
}

impl Node for ProductNode {
    fn notify(&mut self, notices: Vec<Notice>) -> BoxFuture<'_, ()> {
        async move {
            let is_locked = self.system.is_locked();
            if is_locked != (*self.gate.borrow() == CaptureGate::Blocked) {
                let now = tokio::time::Instant::now();
                self.gate.send_replace(if is_locked { CaptureGate::Blocked } else { CaptureGate::OpenFrom(now) });
            }
            let mut is_pausing = false;
            for notice in notices {
                match notice {
                    Notice::UserPaused { is_paused: false } => {
                        // 没有要收尾的，不会让出。
                        self.capturer.set_paused(false).await;
                        self.triggers.set_paused(false);
                    }
                    Notice::UserPaused { is_paused: true } => {
                        self.triggers.set_paused(true);
                        is_pausing = true;
                    }
                    Notice::AppActivated { pid } => self.triggers.app_activated(pid),
                    Notice::FocusedWindowChanged { window_id, pid } => {
                        self.triggers.focused_window_changed(Some(window_id), pid);
                    }
                }
            }
            if is_pausing {
                self.capturer.set_paused(true).await;
            }
        }
        .boxed()
    }

    fn capture_while_paused(&mut self) -> BoxFuture<'_, ()> {
        async {
            let trigger = CaptureTrigger::from(TriggerKind::Timer);
            let (kind, request) = (trigger.kind, CaptureRequest { trigger, pointer_locations: Vec::new() });
            let outcome = describe(&self.capturer.capture(request).await);
            self.capturer.flush().await;
            // 占位不是采集，不计耗时。
            self.captures.done.lock().unwrap().push(Tick { trigger: kind.as_str(), outcome, milliseconds: 0.0 });
        }
        .boxed()
    }

    fn settle(&mut self) -> BoxFuture<'_, Vec<Tick>> {
        async {
            let mut is_running = self.captures.is_running.subscribe();
            let mut quiet = 0;
            while quiet < Self::QUIET_TURNS {
                if is_running.wait_for(|is_running| !is_running).await.is_err() {
                    break;
                }
                yield_now().await;
                quiet = if *is_running.borrow() { 0 } else { quiet + 1 };
            }
            std::mem::take(&mut *self.captures.done.lock().unwrap())
        }
        .boxed()
    }

    fn finish(self: Box<Self>) -> BoxFuture<'static, Finished> {
        async move {
            let signals = self.triggers.stats().signals.into_iter().map(|(kind, count)| (kind.as_str(), count));
            let signals: BTreeMap<_, _> = signals.collect();
            self.triggers.stop().await;
            self.capturer.flush().await;
            self.capturer.stop().await;
            let (stats, extraction) = (self.capturer.stats(), self.capturer.extraction_stats());
            let windows = WindowStats {
                batches: extraction.batches,
                skip_batches: extraction.skip_batches,
                dropped_batches: extraction.dropped_batches,
                discarded_batches: extraction.discarded_batches,
                sink_failures: extraction.sink_failures,
                window_surfaces: extraction.window_surfaces,
                windows_per_batch: std::mem::take(&mut self.sink.windows_per_batch.lock().unwrap()),
                ocr_fresh: extraction.ocr_fresh,
                ocr_reused: extraction.ocr_reused,
                ocr_backlog: extraction.ocr_backlog,
                ocr_deferred: extraction.ocr_deferred,
                ocr_deferred_shared: extraction.ocr_deferred_shared,
                ocr_unrecoverable: extraction.ocr_unrecoverable,
                ocr_failed: extraction.ocr_failed,
                ax_fresh: stats.accessibility.fresh,
                ax_reused: stats.accessibility.reused,
                ax_budget_skipped: stats.accessibility.budget_skipped,
                ax_unpaired: stats.accessibility.unpaired,
                ax_unavailable: stats.accessibility.unavailable,
                window_list_failures: stats.window_list_failures,
                discarded_frames: stats.discarded_frames,
            };
            let recognition_milliseconds = std::mem::take(&mut *self.recognizer.milliseconds.lock().unwrap());
            Finished { windows, signals, recognition_milliseconds, receiving_seconds: 0.0 }
        }
        .boxed()
    }
}

/// 结局的写法与评测里 Swift 版的相同。
fn describe(outcome: &CaptureOutcome) -> String {
    match outcome {
        CaptureOutcome::Captured(_) => "captured".into(),
        CaptureOutcome::Skipped(reason) => format!("skipped:{}", reason.as_str()),
        CaptureOutcome::Blocked(_) => "blocked".into(),
        CaptureOutcome::BackingOff => "backingOff".into(),
        CaptureOutcome::Failed(_) => "failed".into(),
    }
}
