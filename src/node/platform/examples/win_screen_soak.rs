//! 长时间运行：反复做一次采集里的全部画面工作，看句柄、GDI 与 USER 对象、线程与内存有没有增长。
//!
//! ```text
//! win_screen_soak [--minutes 10] [--interval-ms 0] [--without screen,ocr,jpeg,frames,read]
//! ```
//!
//! 画面都是合成的：截屏时一块幕布盖住用户的桌面，幕布上面出现别的程序的窗口（通知）时这一轮不截整屏。
//! 截屏需要已登录的桌面，其余的不需要（`--without screen`）。
//! 每隔几秒、在一个分段刚写完时打印一行，最后给出每小时与每一千轮的增长、每一步的平均耗时。

#[cfg(not(windows))]
fn main() {}

#[cfg(windows)]
#[path = "../tests/win_screen_fixture/mod.rs"]
mod win_screen_fixture;

#[cfg(windows)]
fn main() {
    soak::run(&soak::Options::parse());
}

#[cfg(windows)]
mod soak {
    use std::collections::BTreeMap;
    use std::path::PathBuf;
    use std::time::{Duration, Instant};

    use amai_node_core::geometry::Rect;
    use amai_node_core::image::PixelImage;
    use amai_node_core::perception::windows::PixelView;
    use amai_node_core::platform::{
        ExcludedWindow, ExclusionPlan, FrameCodec, ImageEncoder, ScreenCaptureRequest, ScreenSource, SegmentSettings,
        SegmentWriter, TextRecognizer, WindowListSource,
    };
    use amai_node_platform::windows::frames::SegmentFiles;
    use amai_node_platform::windows::images::JpegImages;
    use amai_node_platform::windows::ocr::MediaOcr;
    use amai_node_platform::windows::screen::GraphicsCapture;
    use amai_node_platform::windows::windows::DesktopWindows;
    use futures::executor::block_on;
    use windows::Win32::Foundation::{CloseHandle, FILETIME};
    use windows::Win32::System::Diagnostics::ToolHelp::{
        CreateToolhelp32Snapshot, TH32CS_SNAPTHREAD, THREADENTRY32, Thread32First, Thread32Next,
    };
    use windows::Win32::System::ProcessStatus::{GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS_EX};
    use windows::Win32::System::Threading::{
        GR_GDIOBJECTS, GR_USEROBJECTS, GetCurrentProcess, GetCurrentProcessId, GetGuiResources, GetProcessHandleCount,
        GetProcessTimes,
    };
    use windows::Win32::UI::WindowsAndMessaging::{SetWindowDisplayAffinity, WDA_EXCLUDEFROMCAPTURE};

    use super::win_screen_fixture::{Fill, Intruder, RED, Spec, Stage, Window, page, visible};

    /// 与核心使用的参数一致。
    const SETTINGS: SegmentSettings =
        SegmentSettings { quality: 0.55, key_frame_interval: 30, fallback_bit_rate: 2_000_000 };
    /// 一个分段的帧数（每 10 秒一帧、每 10 分钟换一段）。
    const SEGMENT_FRAMES: u32 = 60;
    const PAGES: usize = 6;
    /// 隔这么多轮关掉一个窗口再重新打开。
    const REOPEN: usize = 20;
    /// 识别的窗口：一页写了七行，之后每轮多一行，写满之后换一页。页数比识别器记着的多，换页时总要重读整张。
    const TEXTS: usize = 24;
    const TEXT_ROWS: std::ops::RangeInclusive<usize> = 7..=10;

    pub struct Options {
        length: Duration,
        interval: Duration,
        without: Vec<String>,
    }

    impl Options {
        pub fn parse() -> Self {
            let mut options = Self { length: Duration::from_secs(600), interval: Duration::ZERO, without: Vec::new() };
            let mut arguments = std::env::args().skip(1);
            while let Some(argument) = arguments.next() {
                let value = arguments.next().expect("a value");
                match argument.as_str() {
                    "--minutes" => {
                        options.length = Duration::from_secs_f64(value.parse::<f64>().expect("minutes") * 60.0);
                    }
                    "--interval-ms" => {
                        options.interval = Duration::from_millis(value.parse().expect("milliseconds"));
                    }
                    "--without" => options.without = value.split(',').map(str::to_owned).collect(),
                    _ => panic!("unknown option {argument}"),
                }
            }
            options
        }

        fn does(&self, step: &str) -> bool {
            !self.without.iter().any(|it| it == step)
        }
    }

    pub fn run(options: &Options) {
        let directory = tempfile::tempdir().expect("temporary directory");
        // 画面都事先画好：只量适配层自己的开销。
        let screens: Vec<PixelImage> = (0..PAGES).map(|index| page::render(index, 1920, 1080)).collect();
        let windows: Vec<PixelImage> = (0..PAGES).map(|index| page::render(index, 900, 360)).collect();
        let text = |index, rows| {
            let image = page::render_rows(index, 900, 360, rows);
            (rows, PixelView::whole(image).to_recognition_jpeg().expect("jpeg"))
        };
        let texts: Vec<_> = (0..TEXTS).flat_map(|index| TEXT_ROWS.map(move |rows| text(index, rows))).collect();
        let mut scene = options.does("screen").then(Scene::set);
        let (list, recognizer, codec) = (DesktopWindows::new(), MediaOcr::new(), SegmentFiles::new());

        let mut steps = Steps::default();
        let mut segment: Option<(PathBuf, Box<dyn SegmentWriter>, u32)> = None;
        let mut samples = Vec::new();
        let mut next_sample = Duration::ZERO;
        let started = Instant::now();
        let mut tick = 0;
        while started.elapsed() < options.length {
            let tick_started = Instant::now();
            let index = tick % PAGES;

            if let Some(scene) = &mut scene {
                // 一次采集前后各取一次清单。
                steps.measure("windows", || drop(list.snapshot().expect("window list")));
                steps.measure("windows", || drop(list.snapshot().expect("window list")));
                scene.capture(tick, &mut steps);
            }
            if options.does("jpeg") {
                steps.measure("jpeg", || drop(JpegImages.encode(&windows[index]).expect("encode")));
            }
            if options.does("ocr") {
                let (rows, jpeg) = &texts[tick % texts.len()];
                let step = if rows == TEXT_ROWS.start() { "ocr page" } else { "ocr line" };
                let result = steps.measure(step, || block_on(recognizer.recognize(jpeg.clone())).expect("recognize"));
                assert_eq!(result.lines.len(), *rows);
            }
            if options.does("frames") {
                let (_, writer, count) = segment.get_or_insert_with(|| {
                    let path = directory.path().join(format!("{tick}.frames"));
                    let start = || codec.create(&path, 1920, 1080, &SETTINGS).expect("create segment");
                    let writer = steps.measure("create", start);
                    (path, writer, 0)
                });
                steps.measure("append", || writer.append(&screens[index]).expect("append"));
                *count += 1;
                if *count == SEGMENT_FRAMES {
                    let (path, writer, _) = segment.take().expect("open segment");
                    steps.measure("finish", || writer.finish().expect("finish"));
                    if options.does("read") {
                        for frame in [0, 17, SEGMENT_FRAMES - 1] {
                            steps.measure("read", || drop(codec.read(&path, frame).expect("read")));
                        }
                        let frames = steps.measure("recover", || codec.recover(&path).expect("recover"));
                        assert_eq!(frames, SEGMENT_FRAMES);
                    }
                    std::fs::remove_file(&path).expect("remove segment");
                }
            }

            tick += 1;
            // 攒着还没写的一组画面占几十 MB，要在没有打开的分段时比较。
            if tick % SEGMENT_FRAMES as usize == 0 && started.elapsed() >= next_sample {
                next_sample = started.elapsed() + Duration::from_secs(5);
                let usage = Usage::now();
                println!("{:6.0}s round {tick:5}  {usage}", started.elapsed().as_secs_f64());
                samples.push((started.elapsed(), tick, usage));
            }
            std::thread::sleep(options.interval.saturating_sub(tick_started.elapsed()));
        }
        drop((scene, segment));
        report(tick, &samples, &steps);
        println!("after closing: {}", Usage::now());
    }

    /// 截屏用的一组合成窗口，在幕布上面。
    struct Scene {
        stage: Stage,
        source: GraphicsCapture,
        below: Window,
        secret: Window,
        absent: Window,
        above: Option<Window>,
    }

    impl Scene {
        fn set() -> Self {
            let stage = Stage::set();
            let below = Window::open(Spec { title: "Below", frame: (200, 200, 900, 600), ..Spec::default() });
            let solid = Spec { fill: Fill::Solid(RED), ..Spec::default() };
            let secret = Window::open(Spec { title: "Secret", frame: (700, 400, 600, 400), ..solid });
            let absent = Window::open(Spec {
                title: "Absent",
                frame: (300, 300, 200, 150),
                // SAFETY: 自己的窗口，在创建它的线程上设置。
                setup: |hwnd| unsafe { SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE) }.unwrap(),
                ..solid
            });
            Self { stage, source: GraphicsCapture::new(), below, secret, absent, above: Some(Self::open_above(0)) }
        }

        fn open_above(round: usize) -> Window {
            let size = 300 + (round / REOPEN % 5) as i32 * 40;
            Window::open(Spec { title: "Above", frame: (1100, 700, size, size), ..Spec::default() })
        }

        fn capture(&mut self, tick: usize, steps: &mut Steps) {
            if tick % REOPEN == REOPEN - 1 {
                self.above = None;
                self.above = Some(Self::open_above(tick));
            }
            // 通知之类盖在上面时，把自己的窗口按原来的次序提到前面。
            if self.stage.intruder().is_some() {
                let windows = [&self.stage.curtain, &self.below, &self.secret, &self.absent];
                windows.into_iter().chain(&self.above).for_each(Window::raise);
            }
            let request = |exclusions, target_height| ScreenCaptureRequest {
                exclusions,
                target_height,
                frontmost_pid: Some(std::process::id()),
                ..Default::default()
            };
            if let Some(intruder) = self.stage.intruder() {
                *steps.skipped.entry(intruder).or_default() += 1;
            } else {
                let whole = self.source.capture_displays(request(ExclusionPlan::default(), 1080));
                steps.measure("whole", || drop(block_on(whole).expect("capture displays")));
            }

            let listed = [self.above.as_ref().expect("open"), &self.below].map(|window| self.stage.listed(window));
            let plan = ExclusionPlan {
                excluded_windows: vec![ExcludedWindow { window_id: 0, frame: Rect::new(700.0, 400.0, 600.0, 400.0) }],
                allowed: listed.iter().map(|window| visible(window, &[window.frame])).collect(),
            };
            let composed = self.source.capture_displays(request(plan, 2160));
            steps.measure("composed", || drop(block_on(composed).expect("capture displays")));

            let window = self.source.capture_window(self.below.id(), 2160);
            steps.measure("window", || assert!(block_on(window).expect("capture window").is_some()));
        }
    }

    #[derive(Default)]
    struct Steps {
        times: BTreeMap<&'static str, (u32, Duration, Duration)>,
        skipped: BTreeMap<Intruder, u32>,
    }

    impl Steps {
        fn measure<T>(&mut self, name: &'static str, work: impl FnOnce() -> T) -> T {
            let (start, cpu_before) = (Instant::now(), cpu());
            let result = work();
            let entry = self.times.entry(name).or_default();
            entry.0 += 1;
            entry.1 += start.elapsed();
            entry.2 += cpu() - cpu_before;
            result
        }
    }

    /// 进程到现在用掉的 CPU 时间。精度是一个时钟中断（约 16 毫秒），平均之后才有意义。
    fn cpu() -> Duration {
        let mut times = [FILETIME::default(); 4];
        let [created, exited, kernel, user] = &mut times;
        // SAFETY: 四个指针都指向上面的数组。
        unsafe { GetProcessTimes(GetCurrentProcess(), created, exited, kernel, user) }.expect("process times");
        let ticks = |time: FILETIME| u64::from(time.dwHighDateTime) << 32 | u64::from(time.dwLowDateTime);
        Duration::from_nanos((ticks(times[2]) + ticks(times[3])) * 100)
    }

    /// 这个进程占用的资源。
    struct Usage {
        private: f64,
        peak: f64,
        handles: u32,
        gdi: u32,
        user: u32,
        threads: u32,
    }

    impl Usage {
        fn now() -> Self {
            let size = size_of::<PROCESS_MEMORY_COUNTERS_EX>() as u32;
            let mut memory = PROCESS_MEMORY_COUNTERS_EX { cb: size, ..Default::default() };
            let mut handles = 0;
            // SAFETY: 输出指针指向本函数里的变量，结构的大小照实给出。
            let (gdi, user) = unsafe {
                let process = GetCurrentProcess();
                GetProcessMemoryInfo(process, (&raw mut memory).cast(), size).expect("memory");
                GetProcessHandleCount(process, &mut handles).expect("handles");
                (GetGuiResources(process, GR_GDIOBJECTS), GetGuiResources(process, GR_USEROBJECTS))
            };
            let [private, peak] = [memory.PrivateUsage, memory.PeakPagefileUsage].map(|it| it as f64 / 1_048_576.0);
            Self { private, peak, handles, gdi, user, threads: threads() }
        }
    }

    impl std::fmt::Display for Usage {
        fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            let Self { private, peak, handles, gdi, user, threads } = self;
            write!(f, "private {private:6.1} MB (peak {peak:6.1})  ")?;
            write!(f, "handles {handles:4}  gdi {gdi:3}  user {user:3}  threads {threads:3}")
        }
    }

    fn threads() -> u32 {
        // SAFETY: 快照由我们关闭；结构的大小照实给出。
        unsafe {
            let snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0).expect("threads");
            let mut entry = THREADENTRY32 { dwSize: size_of::<THREADENTRY32>() as u32, ..Default::default() };
            let (mut count, own) = (0, GetCurrentProcessId());
            let mut found = Thread32First(snapshot, &mut entry);
            while found.is_ok() {
                count += u32::from(entry.th32OwnerProcessID == own);
                found = Thread32Next(snapshot, &mut entry);
            }
            let _ = CloseHandle(snapshot);
            count
        }
    }

    fn report(rounds: usize, samples: &[(Duration, usize, Usage)], steps: &Steps) {
        println!("\n{rounds} rounds");
        for (intruder, count) in &steps.skipped {
            println!("{count} of them without the whole screen: {intruder:?}");
        }
        for (name, (count, time, cpu)) in &steps.times {
            let average = |total: &Duration| total.as_secs_f64() * 1000.0 / f64::from(*count);
            println!("{name:>9}: {count:5} times, {:7.2} ms, cpu {:7.2} ms", average(time), average(cpu));
        }
        // 开头的五分之一是系统组件装入与建立缓存的时间，不算增长。
        let warmed_up = &samples[samples.len() / 5..];
        if warmed_up.len() < 3 {
            return println!("too short to tell a trend");
        }
        let slope = |name: &str, value: fn(&Usage) -> f64| {
            let fitted = |x: fn(&(Duration, usize, Usage)) -> f64| {
                fitted_slope(&warmed_up.iter().map(|sample| (x(sample), value(&sample.2))).collect::<Vec<_>>())
            };
            let (hourly, per_thousand) =
                (fitted(|(at, _, _)| at.as_secs_f64() / 3600.0), fitted(|(_, round, _)| *round as f64 / 1000.0));
            let values = warmed_up.iter().map(|(_, _, usage)| value(usage));
            let (low, high) = values.fold((f64::MAX, f64::MIN), |(low, high), it| (low.min(it), high.max(it)));
            println!(
                "{name:>9}: {hourly:+8.2} per hour, {per_thousand:+7.2} per 1000 rounds, between {low:.1} and {high:.1}"
            );
        };
        slope("private", |usage| usage.private);
        slope("handles", |usage| usage.handles.into());
        slope("gdi", |usage| usage.gdi.into());
        slope("user", |usage| usage.user.into());
        slope("threads", |usage| usage.threads.into());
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
