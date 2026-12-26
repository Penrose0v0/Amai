//! 长时间运行：反复做一次采集里的全部画面工作，看内存、线程、Mach 端口与文件描述符有没有增长。
//!
//! ```text
//! mac_screen_soak [--minutes 10] [--interval-ms 1000] [--without ocr,heic,…] [--screen]
//! ```
//!
//! 画面都是合成的。`--screen` 另外截整屏与合成窗口：整屏画面截到就丢掉，不编码、不识别、不保存。
//! 不为测试点亮屏幕：熄屏时改走失败的路径（同样不能泄漏），锁屏时跳过。
//! 每 10 秒打印一行，最后给出每小时的增长与每一步的平均耗时。

#[cfg(not(target_os = "macos"))]
fn main() {}

#[cfg(target_os = "macos")]
#[path = "../tests/mac_screen_support/mod.rs"]
mod mac_screen_support;

#[cfg(target_os = "macos")]
#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() {
    soak::run(soak::Options::parse()).await;
}

#[cfg(target_os = "macos")]
mod soak {
    use std::collections::BTreeMap;
    use std::path::PathBuf;
    use std::time::{Duration, Instant};

    use amai_node_core::image::PixelImage;
    use amai_node_core::platform::{
        FrameCodec, ImageEncoder, ScreenCaptureRequest, ScreenSource, SegmentSettings, SegmentWriter, TextRecognizer,
        WindowListSource,
    };
    use amai_node_platform::macos::{
        HeicEncoder, HevcFrameCodec, ScreenCaptureKitSource, SystemWindowListSource, VisionTextRecognizer,
    };
    use bytes::Bytes;

    use super::mac_screen_support::metrics::{Usage, cpu, usage};
    use super::mac_screen_support::stage::{ASLEEP, Stage, unavailable};
    use super::mac_screen_support::{images, page};

    /// 与核心使用的参数一致。
    const SETTINGS: SegmentSettings =
        SegmentSettings { quality: 0.55, key_frame_interval: 30, fallback_bit_rate: 2_000_000 };
    /// 一个分段的帧数（每 10 秒一帧、每 10 分钟换一段）。
    const SEGMENT_FRAMES: u32 = 60;
    const PAGES: usize = 6;

    pub struct Options {
        length: Duration,
        interval: Duration,
        without: Vec<String>,
        uses_screen: bool,
    }

    impl Options {
        pub fn parse() -> Self {
            let mut options = Self {
                length: minutes(10.0),
                interval: Duration::from_secs(1),
                without: Vec::new(),
                uses_screen: false,
            };
            let mut arguments = std::env::args().skip(1);
            while let Some(argument) = arguments.next() {
                let mut value = || arguments.next().expect("a value");
                match argument.as_str() {
                    "--minutes" => options.length = minutes(value().parse().expect("minutes")),
                    "--interval-ms" => options.interval = Duration::from_millis(value().parse().expect("milliseconds")),
                    "--without" => options.without = value().split(',').map(str::to_owned).collect(),
                    "--screen" => options.uses_screen = true,
                    _ => panic!("unknown option {argument}"),
                }
            }
            options
        }

        fn does(&self, step: &str) -> bool {
            !self.without.iter().any(|it| it == step)
        }
    }

    fn minutes(value: f64) -> Duration {
        Duration::from_secs_f64(value * 60.0)
    }

    pub async fn run(options: Options) {
        let directory = tempfile::tempdir().expect("temporary directory");
        // 整屏大小的画面与窗口图都事先画好：只量适配层自己的开销。
        let frames: Vec<PixelImage> = (0..PAGES).map(screen_sized).collect();
        let windows: Vec<PixelImage> = (0..PAGES).map(|index| page::render(index, 2.0)).collect();
        let jpegs: Vec<Bytes> = windows.iter().map(|image| images::jpeg(image, 0.9).into()).collect();
        let mut stage = options.uses_screen.then(|| Stage::launch(&["Amai synthetic page,120,120,760,560,page"]));
        let recognizer = VisionTextRecognizer::new();

        let mut steps = Steps::default();
        let mut segment: Option<(PathBuf, Box<dyn SegmentWriter>, u32)> = None;
        let mut samples = Vec::new();
        let mut next_sample = Duration::ZERO;
        let started = Instant::now();
        let mut tick = 0;
        while started.elapsed() < options.length {
            let tick_started = Instant::now();
            let index = tick % PAGES;

            if options.does("windows") {
                steps.measure("windows", async { drop(SystemWindowListSource.snapshot()) }).await;
            }
            if let Some(stage) = &mut stage {
                let request = ScreenCaptureRequest { target_height: 1440, ..Default::default() };
                let displays = ScreenCaptureKitSource.capture_displays(request);
                let window = ScreenCaptureKitSource.capture_window(stage.windows[0], 1440);
                match unavailable() {
                    None => {
                        stage.show_page(index);
                        steps.measure("displays", async { drop(displays.await.expect("capture displays")) }).await;
                        steps.measure("window", async { drop(window.await.expect("capture window")) }).await;
                    }
                    Some(ASLEEP) => {
                        // 屏幕可能刚好在这时亮起，不要求一定失败。
                        steps.measure("asleep", async { drop((displays.await, window.await)) }).await;
                    }
                    Some(_) => steps.skipped += 1,
                }
            }
            if options.does("frames") {
                let (path, writer, count) = segment.get_or_insert_with(|| {
                    let path = directory.path().join(format!("{tick}.mp4"));
                    let writer = HevcFrameCodec
                        .create(&path, frames[0].width(), frames[0].height(), &SETTINGS)
                        .expect("create segment");
                    (path, writer, 0)
                });
                steps.measure("append", async { writer.append(&frames[index]).expect("append") }).await;
                *count += 1;
                if *count == SEGMENT_FRAMES {
                    let path = path.clone();
                    let (_, writer, _) = segment.take().expect("open segment");
                    steps.measure("finish", async { writer.finish().expect("finish") }).await;
                    for frame in [0, 17, 45, SEGMENT_FRAMES - 1] {
                        let read = async { drop(HevcFrameCodec.read(&path, frame).expect("read")) };
                        steps.measure("read", read).await;
                    }
                    let recover = async { assert_eq!(HevcFrameCodec.recover(&path).expect("recover"), SEGMENT_FRAMES) };
                    steps.measure("recover", recover).await;
                    std::fs::remove_file(&path).expect("remove segment");
                }
            }
            if options.does("heic") {
                steps.measure("heic", async { drop(HeicEncoder.encode(&windows[index]).expect("encode")) }).await;
            }
            if options.does("ocr") {
                let recognize = recognizer.recognize(jpegs[index].clone());
                steps.measure("ocr", async { assert!(recognize.await.expect("recognize").lines.len() > 8) }).await;
            }

            tick += 1;
            if started.elapsed() >= next_sample {
                next_sample += Duration::from_secs(10);
                let usage = usage();
                println!(
                    "{:6.0}s tick {tick:5}  footprint {:6.1} MB  threads {:2}  ports {:4}  files {:3}  cpu {:.1}s",
                    started.elapsed().as_secs_f64(),
                    megabytes(&usage),
                    usage.threads,
                    usage.mach_ports,
                    usage.files,
                    usage.cpu.as_secs_f64(),
                );
                samples.push((started.elapsed(), usage));
            }
            tokio::time::sleep(options.interval.saturating_sub(tick_started.elapsed())).await;
        }
        drop(stage);
        report(tick, &samples, &steps);
    }

    /// 2560×1440，页面铺在上面：与一块外接显示器的截图一样大。
    fn screen_sized(index: usize) -> PixelImage {
        page::render_with(1280.0, 720.0, 2.0, || page::draw(index))
    }

    #[derive(Default)]
    struct Steps {
        times: BTreeMap<&'static str, (u32, Duration, Duration)>,
        skipped: u32,
    }

    impl Steps {
        async fn measure(&mut self, name: &'static str, work: impl Future<Output = ()>) {
            let (start, cpu_before) = (Instant::now(), cpu());
            work.await;
            let entry = self.times.entry(name).or_default();
            entry.0 += 1;
            entry.1 += start.elapsed();
            entry.2 += cpu() - cpu_before;
        }
    }

    fn report(ticks: usize, samples: &[(Duration, Usage)], steps: &Steps) {
        println!("\n{ticks} ticks, {} with the screen locked", steps.skipped);
        for (name, (count, time, cpu)) in &steps.times {
            let average = |total: &Duration| total.as_secs_f64() * 1000.0 / f64::from(*count);
            println!("{name:>9}: {count:5} times, {:7.2} ms, cpu {:6.2} ms", average(time), average(cpu));
        }
        // 开头的五分之一是各个系统框架装入模型、建立缓存的时间，不算增长。
        let warmed_up = &samples[samples.len() / 5..];
        let slope = |name: &str, value: fn(&Usage) -> f64| {
            let points: Vec<_> =
                warmed_up.iter().map(|(at, usage)| (at.as_secs_f64() / 3600.0, value(usage))).collect();
            let (low, high) =
                points.iter().fold((f64::MAX, f64::MIN), |(low, high), (_, y)| (low.min(*y), high.max(*y)));
            println!("{name:>9}: {:+8.2} per hour, between {low:.1} and {high:.1}", fitted_slope(&points));
        };
        slope("footprint", megabytes);
        slope("threads", |usage| f64::from(usage.threads));
        slope("ports", |usage| f64::from(usage.mach_ports));
        slope("files", |usage| f64::from(usage.files));
    }

    fn megabytes(usage: &Usage) -> f64 {
        usage.footprint as f64 / 1_048_576.0
    }

    /// 最小二乘拟合的斜率。
    fn fitted_slope(points: &[(f64, f64)]) -> f64 {
        let count = points.len() as f64;
        let (mean_x, mean_y) =
            (points.iter().map(|(x, _)| x).sum::<f64>() / count, points.iter().map(|(_, y)| y).sum::<f64>() / count);
        let covariance: f64 = points.iter().map(|(x, y)| (x - mean_x) * (y - mean_y)).sum();
        covariance / points.iter().map(|(x, _)| (x - mean_x).powi(2)).sum::<f64>()
    }
}
