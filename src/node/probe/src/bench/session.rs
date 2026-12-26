//! 主循环：按评测的命令推进场景，让被测的 Node 跟着跑。

use std::sync::Arc;
use std::time::{Duration, Instant};

use amai_node_core::capture::{CaptureBatch, OcrResult};
use amai_node_core::clock::Clock;
use bytes::Bytes;
use futures::future::BoxFuture;
use jiff::Timestamp;

use super::link::{Commands, Link};
use super::protocol::{
    Beat, Finished, FromBench, LineShape, Notice, SealReport, SealedShape, Start, Tick, ToBench, UploadShape, VERSION,
};
use super::system::ScenarioSystem;
use super::time::Time;

// MARK: 被测的一侧

/// 正在跑一个场景的 Node。
pub trait Node {
    /// 时钟与系统都已经到了这一刻，触发循环还没有运行。没有通知时也会调用。
    ///
    /// 要在第一次让出之前就把通知交给触发循环：它醒来时，切换与到期的计时已经在同一个时刻，该合并的合并。
    fn notify(&mut self, notices: Vec<Notice>) -> BoxFuture<'_, ()>;

    /// 用户暂停期间的一次定时采集：应当只得到"已暂停"的占位。
    fn capture_while_paused(&mut self) -> BoxFuture<'_, ()>;

    /// 等这一刻引起的采集全部结束，连同识别、封装与入库。返回其间的各次采集。
    ///
    /// 场景的时钟不随真实耗时前进。等到这里全部结束再往下走，每次运行的结果才一样，也与机器的快慢无关。
    fn settle(&mut self) -> BoxFuture<'_, Vec<Tick>>;

    fn finish(self: Box<Self>) -> BoxFuture<'static, Finished>;
}

/// 装配 Node 要用到的东西。
pub struct Scene {
    pub settings: Start,
    pub interval: Duration,
    pub clock: Arc<dyn Clock>,
    pub system: Arc<ScenarioSystem>,
    pub delivery: Arc<Delivery>,
}

/// 一种 Node 的实现：能起一个场景，也能单独用它的封装、脱敏与文字识别。
pub trait Implementation: Send + Sync {
    fn start(&self, scene: Scene) -> BoxFuture<'_, Result<Box<dyn Node>, String>>;
    fn seal(&self, batch: CaptureBatch) -> BoxFuture<'_, Result<Sealed, String>>;
    /// 规则的版本，与逐条脱敏之后的文字。
    fn redact(&self, texts: Vec<String>) -> Result<(u32, Vec<String>), String>;
    fn recognize(&self, jpeg: Bytes) -> BoxFuture<'_, Result<OcrResult, String>>;
}

// MARK: 交出去

/// 封装好的一批：离开 Node 的就是这些。
pub struct Sealed {
    pub protobuf: Bytes,
    pub images: Vec<Upload>,
    pub report: SealReport,
    pub elapsed: Duration,
}

pub struct Upload {
    pub sha256: String,
    pub content_type: &'static str,
    pub data: Bytes,
}

impl Sealed {
    fn into_parts(self) -> (SealedShape, Vec<Bytes>) {
        let images = self
            .images
            .iter()
            .map(|image| UploadShape {
                sha256: image.sha256.clone(),
                content_type: image.content_type,
                bytes: image.data.len(),
            })
            .collect();
        let shape = SealedShape {
            protobuf_bytes: self.protobuf.len(),
            images,
            report: self.report,
            milliseconds: milliseconds(self.elapsed),
        };
        (shape, std::iter::once(self.protobuf).chain(self.images.into_iter().map(|image| image.data)).collect())
    }
}

/// 采集器的下游：把一批连同评分要的记录交给评测，等它存进 Hub。
pub struct Delivery {
    link: Arc<Link>,
}

#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
#[error("the batch was not stored: {0}")]
pub struct NotStored(String);

impl Delivery {
    pub async fn deliver(&self, batch: &CaptureBatch, sealed: Sealed) -> Result<(), NotStored> {
        let (sealed, body) = sealed.into_parts();
        let gone = |error: String| NotStored(error);
        let answer = self
            .link
            .request(|id| ToBench::Batch { id, record: batch.into(), sealed }, &body)
            .map_err(|error| gone(error.to_string()))?
            .await
            .map_err(|_| gone("the evaluation process is gone".into()))?;
        match answer {
            (FromBench::Stored { error: None, .. }, _) => Ok(()),
            (FromBench::Stored { error: Some(error), .. }, _) => Err(NotStored(error)),
            _ => Err(gone("an unrelated answer".into())),
        }
    }
}

pub fn milliseconds(elapsed: Duration) -> f64 {
    elapsed.as_secs_f64() * 1000.0
}

// MARK: 主循环

struct Session {
    node: Box<dyn Node>,
    system: Arc<ScenarioSystem>,
    time: Time,
}

impl Session {
    async fn start(implementation: &dyn Implementation, link: &Arc<Link>, settings: Start) -> Result<Self, String> {
        let begin = Timestamp::from_millisecond(settings.start_ms).map_err(|_| "the start is out of range")?;
        let interval =
            Duration::try_from_secs_f64(settings.interval_seconds).map_err(|_| "the interval is out of range")?;
        let time = Time::hold(begin);
        let system = Arc::new(ScenarioSystem::new(link.clone()));
        let scene = Scene {
            settings,
            interval,
            clock: time.clock(),
            system: system.clone(),
            delivery: Arc::new(Delivery { link: link.clone() }),
        };
        Ok(Self { node: implementation.start(scene).await?, system, time })
    }

    async fn beat(&mut self, mut beat: Beat) -> Vec<Tick> {
        self.system.update(&mut beat);
        self.time.advance_to(beat.ms);
        self.node.notify(beat.notices).await;
        if beat.is_placeholder_due {
            self.node.capture_while_paused().await;
        }
        self.node.settle().await
    }
}

/// 处理命令直到评测关闭连接。出错时返回说明，调用方报告它并结束进程。
pub async fn serve(link: Arc<Link>, mut commands: Commands, implementation: &dyn Implementation) -> Result<(), String> {
    let ready =
        ToBench::Ready { protocol: VERSION, version: env!("CARGO_PKG_VERSION"), is_debug: cfg!(debug_assertions) };
    link.send(&ready, &[]).map_err(|error| error.to_string())?;
    let mut session: Option<Session> = None;
    while let Some((message, body)) = commands.recv().await {
        let (reply, body) = match message {
            FromBench::Start(_) if session.is_some() => return Err("a scenario is already running".into()),
            FromBench::Start(start) => {
                session = Some(Session::start(implementation, &link, start).await?);
                (ToBench::Started, Vec::new())
            }
            FromBench::Beat(beat) => {
                let session = session.as_mut().ok_or("no scenario is running")?;
                (ToBench::BeatDone { ticks: session.beat(beat).await }, Vec::new())
            }
            FromBench::Finish => {
                // 场景的时钟留到收尾结束：收尾里也有等待。
                let Session { node, time: _time, .. } = session.take().ok_or("no scenario is running")?;
                let mut finished = node.finish().await;
                finished.receiving_seconds = link.receiving_seconds();
                (ToBench::Finished(Box::new(finished)), Vec::new())
            }
            FromBench::Seal { batch } => {
                let batch = batch.into_batch().ok_or("the batch has an unknown trigger or time")?;
                let (sealed, body) = implementation.seal(batch).await?.into_parts();
                (ToBench::Sealed(sealed), body)
            }
            FromBench::Redact { texts } => {
                let (version, texts) = implementation.redact(texts)?;
                (ToBench::Redacted { version, texts }, Vec::new())
            }
            FromBench::Recognize => {
                let started = Instant::now();
                let OcrResult { lines } = implementation.recognize(body).await?;
                let milliseconds = milliseconds(started.elapsed());
                let lines = lines
                    .into_iter()
                    .map(|line| LineShape { text: line.text, confidence: line.confidence, bounds: line.bounds })
                    .collect();
                (ToBench::Recognized { lines, milliseconds }, Vec::new())
            }
            FromBench::Screen { .. }
            | FromBench::Window { .. }
            | FromBench::Accessibility { .. }
            | FromBench::Stored { .. } => unreachable!("answers go to whoever asked"),
        };
        link.send(&reply, &body).map_err(|error| error.to_string())?;
    }
    link.failure().map_or(Ok(()), |reason| Err(reason.to_owned()))
}

#[cfg(test)]
mod tests {
    use std::io::{PipeReader, PipeWriter, pipe};
    use std::thread::JoinHandle;

    use serde_json::{Value, json};
    use sha2::{Digest, Sha256};

    use super::super::fake::Fake;
    use super::super::protocol::{read_frame, write_frame};
    use super::*;

    /// 评测的一侧，对面是跑在另一个线程上的主循环。
    struct Bench {
        to_node: PipeWriter,
        from_node: PipeReader,
        node: JoinHandle<Result<(), String>>,
    }

    impl Bench {
        fn new() -> Self {
            let (input, to_node) = pipe().unwrap();
            let (from_node, output) = pipe().unwrap();
            let node = std::thread::spawn(move || {
                let (link, commands) = Link::open(input, output);
                let runtime = super::super::time::runtime().unwrap();
                let result = runtime.block_on(serve(link, commands, &Fake));
                runtime.shutdown_background();
                result
            });
            let mut bench = Self { to_node, from_node, node };
            let ready = bench.hear("ready").0;
            assert_eq!((&ready["protocol"], &ready["isDebug"]), (&json!(VERSION), &json!(cfg!(debug_assertions))));
            bench
        }

        fn say(&mut self, message: Value, body: Bytes) {
            write_frame(&mut self.to_node, &serde_json::to_vec(&message).unwrap(), &[body]).unwrap();
        }

        fn hear(&mut self, kind: &str) -> (Value, Bytes) {
            let frame = read_frame(&mut self.from_node).unwrap().expect("the node is still there");
            let message: Value = serde_json::from_slice(&frame.header).unwrap();
            assert_eq!(message["type"], kind, "{message}");
            (message, frame.body)
        }

        fn start(&mut self, stores_images: bool) {
            let start = json!({
                "type": "start", "startMs": 1_766_700_000_000_i64, "timeZone": "Asia/Shanghai", "intervalSeconds": 10,
                "excludedAppIds": [], "spoolDirectory": "/nonexistent", "storesImages": stores_images,
            });
            self.say(start, Bytes::new());
            self.hear("started");
        }

        fn leave(self) -> Result<(), String> {
            drop((self.to_node, self.from_node));
            self.node.join().unwrap()
        }
    }

    fn beat(ms: u64, notices: Value) -> Value {
        json!({
            "type": "beat", "ms": ms, "idleSeconds": 0.5, "keyIdleSeconds": 3600, "isSecureInput": false, "isLocked": false,
            "counters": {"keyDown": 0, "leftMouseDown": 0, "scrollWheel": 0}, "notices": notices, "isPlaceholderDue": false,
        })
    }

    fn pixels(seed: u8, count: usize) -> Bytes {
        (0..count).map(|index| (index % 241) as u8 ^ seed).collect()
    }

    fn digest(bytes: &[u8]) -> String {
        hex::encode(Sha256::digest(bytes))
    }

    #[test]
    fn a_scene_travels_to_the_node_and_its_batches_travel_back_unchanged() {
        let mut bench = Bench::new();
        bench.start(true);
        let mut first = beat(400, json!([{"type": "focusedWindowChanged", "windowId": 100, "pid": 500}]));
        let window = |id: u32, title: &str| {
            json!({"id": id, "pid": 500, "appId": "com.example.app", "appName": "Example", "title": title, "layer": 0,
                "frame": {"x": 0, "y": 0, "width": 400, "height": 300}})
        };
        first["desktop"] = json!({
            "windows": [window(100, "One"), window(101, "Two")], "frontmost": {"id": "com.example.app", "name": "Example", "pid": 500},
            "displays": [{"id": 1, "bounds": {"x": 0, "y": 0, "width": 1440, "height": 900}}],
        });
        bench.say(first, Bytes::new());

        // 两块屏幕共约 20 MB，行尾带填充。
        let screens = [pixels(1, 7680 * 1200), pixels(2, 5184 * 2000)];
        let (need, _) = bench.hear("needScreen");
        let frames = json!([
            {"displayId": 1, "width": 1900, "height": 1200, "stride": 7680},
            {"displayId": 2, "width": 1296, "height": 2000, "stride": 5184},
        ]);
        let answer = json!({"type": "screen", "id": need["id"], "frames": frames, "focusDisplayId": 2});
        bench.say(answer, screens.concat().into());

        // 两个窗口的请求都到了才回答，而且次序相反。
        let mut needs = [bench.hear("needWindow").0, bench.hear("needWindow").0];
        needs.reverse();
        for need in needs {
            let (id, shape) = (need["windowId"].as_u64().unwrap(), json!({"width": 4, "height": 5, "stride": 16}));
            let image = (id == 100).then_some(shape);
            let body = if image.is_some() { pixels(3, 80) } else { Bytes::new() };
            bench.say(json!({"type": "window", "id": need["id"], "image": image}), body);
        }
        for _ in 0..2 {
            let need = bench.hear("needAccessibility").0;
            let node =
                json!({"role": "AXStaticText", "value": "text", "depth": 2, "childCount": 0, "isFocused": false});
            let reading = if need["windowId"] == 101 {
                json!({"snapshot": {"nodes": [node], "elapsedMs": 4}})
            } else {
                json!({"unavailable": "windowNotFound"})
            };
            bench.say(json!({"type": "accessibility", "id": need["id"], "reading": reading}), Bytes::new());
        }

        let (batch, body) = bench.hear("batch");
        let record = &batch["record"];
        assert_eq!((&record["trigger"], &record["timeMs"]), (&json!("windowFocus"), &json!(1_766_700_000_400_i64)));
        let texts: Vec<&Value> =
            record["surfaces"].as_array().unwrap().iter().map(|surface| &surface["ocrLines"]).collect();
        assert_eq!(texts[0], &json!([format!("1900x1200 {}", digest(&screens[0]))]));
        assert_eq!(texts[1], &json!([format!("1296x2000 {}", digest(&screens[1]))]));
        assert_eq!(texts[2], &json!([format!("4x5 {}", digest(&pixels(3, 80)))]));
        assert_eq!(
            (&record["surfaces"][2]["title"], &record["surfaces"][2]["axState"]),
            (&json!("One"), &json!("unavailable:windowNotFound"))
        );
        assert_eq!(
            (&record["surfaces"][3]["ocrState"], &record["surfaces"][3]["axState"]),
            (&json!("skipped"), &json!("fresh"))
        );
        let sealed = &batch["sealed"];
        let split = sealed["protobufBytes"].as_u64().unwrap() as usize;
        assert_eq!(
            serde_json::from_slice::<Value>(&body[..split]).unwrap(),
            *record,
            "the sealed part starts the body"
        );
        assert_eq!(sealed["images"][0]["sha256"], digest(&screens[0]));
        assert!(body[split..] == screens[0], "and the image follows");

        bench.say(json!({"type": "stored", "id": batch["id"], "error": "refused"}), Bytes::new());
        let (done, _) = bench.hear("beatDone");
        assert_eq!(
            (&done["ticks"][0]["trigger"], &done["ticks"][0]["outcome"]),
            (&json!("windowFocus"), &json!("captured"))
        );

        bench.say(json!({"type": "finish"}), Bytes::new());
        let (finished, _) = bench.hear("finished");
        assert_eq!((&finished["windows"]["batches"], &finished["windows"]["sinkFailures"]), (&json!(1), &json!(1)));
        assert_eq!(finished["signals"], json!({"windowFocus": 1}));
        assert!(finished["receivingSeconds"].as_f64().unwrap() > 0.0);
        bench.leave().unwrap();
    }

    #[test]
    fn pauses_secure_input_and_the_lock_screen_arrive_with_the_beat() {
        let mut bench = Bench::new();
        bench.start(false);
        let mut skipped = |message: Value, reason: &str| {
            bench.say(message, Bytes::new());
            let (batch, _) = bench.hear("batch");
            assert_eq!(batch["record"]["skipReason"], reason);
            bench.say(json!({"type": "stored", "id": batch["id"]}), Bytes::new());
            bench.hear("beatDone");
        };
        let mut paused = beat(0, json!([{"type": "userPaused", "isPaused": true}]));
        paused["isPlaceholderDue"] = json!(true);
        skipped(paused, "userPaused");
        let mut secure =
            beat(200, json!([{"type": "userPaused", "isPaused": false}, {"type": "appActivated", "pid": 7}]));
        secure["isSecureInput"] = json!(true);
        skipped(secure, "secureInput");

        let mut locked = beat(3_600_000, json!([]));
        locked["isLocked"] = json!(true);
        bench.say(locked, Bytes::new());
        assert_eq!(bench.hear("beatDone").0["ticks"], json!([]), "the interval is long over, but nothing is captured");
        bench.leave().unwrap();
    }

    #[test]
    fn the_sealing_the_redaction_and_the_recognizer_can_be_used_on_their_own() {
        let mut bench = Bench::new();
        let batch = json!({"id": "0193F5C2-8B00-7000-8000-000000000001", "timeMs": 1_766_700_000_000_i64, "monoTime": 1,
            "trigger": "timer", "surfaces": [], "displays": []});
        bench.say(json!({"type": "seal", "batch": batch}), Bytes::new());
        let (sealed, body) = bench.hear("sealed");
        assert_eq!(
            sealed["report"],
            json!({"redactions": 1, "withheldTexts": 2, "truncatedAxContents": 3, "deferredSurfaces": 4})
        );
        assert_eq!(sealed["protobufBytes"], json!(body.len()));
        bench.say(json!({"type": "redact", "texts": ["a", "b"]}), Bytes::new());
        assert_eq!(bench.hear("redacted").0["texts"], json!(["a", "b"]));
        bench.say(json!({"type": "recognize"}), pixels(4, 50));
        assert_eq!(bench.hear("recognized").0["lines"][0]["text"], digest(&pixels(4, 50)));
        bench.leave().unwrap();
    }

    #[test]
    fn commands_out_of_order_end_the_session() {
        let mut bench = Bench::new();
        bench.say(beat(0, json!([])), Bytes::new());
        assert_eq!(bench.leave().unwrap_err(), "no scenario is running");
    }
}
