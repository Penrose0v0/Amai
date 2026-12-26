//! 长时间运行：反复调用轮询类的接口，看内存、线程、句柄与界面对象有没有增长。
//!
//! ```text
//! cargo run --release -p amai-node-platform --example win_system_soak -- [分钟，缺省 5] [只跑哪一项]
//! ```
//!
//! 每一轮相当于核心几秒钟的工作量，一轮接一轮地跑，所以几分钟抵得上几天的调用次数。有增长时再逐项单独跑，找出是哪一项。
//! 需要已登录的桌面。只读自己打开的合成窗口：它不在前台时，要看焦点的几项就停下来等。不碰剪贴板，凭据只查不存在的条目。

#[cfg(not(windows))]
fn main() {}

#[cfg(windows)]
#[path = "../tests/win_system_fixture/mod.rs"]
mod fixture;

#[cfg(windows)]
fn main() {
    // 合成窗口在另一个进程里：这个程序再启动一次自己。
    if fixture::is_requested() {
        return fixture::serve();
    }
    let mut arguments = std::env::args().skip(1);
    let minutes: f64 = arguments.next().map_or(5.0, |value| value.parse().expect("minutes"));
    soak::run(std::time::Duration::from_secs_f64(minutes * 60.0), arguments.next().as_deref());
}

#[cfg(windows)]
mod soak {
    use std::cell::RefCell;
    use std::hint::black_box;
    use std::rc::Rc;
    use std::sync::Arc;
    use std::time::{Duration, Instant};

    use amai_node_core::platform::{
        AccessibilityReader, AppCatalog, AxReadLimits, EventCounterSource, FrontmostApp, FrontmostAppSource,
        IdleTimeSource, Permission, PermissionSource, PowerSource, SecretStore, SecureInputDetector, SelectionSource,
        SystemEventSource,
    };
    use amai_node_platform::windows::{
        CredentialSecretStore, SystemAccessibilityReader, SystemAppCatalog, SystemEventCounterSource,
        SystemFrontmostAppSource, SystemIdleTimeSource, SystemNotificationSource, SystemPermissionSource,
        SystemPowerSource, SystemSecureInputDetector, SystemSelectionSource,
    };
    use windows::Win32::UI::WindowsAndMessaging::GetForegroundWindow;

    use super::fixture::{Fixture, Turn, bring_to_front};
    use super::usage::{Usage, usage};

    /// 第一段时间里系统库还在建立各种缓存，不计入增长。
    const WARM_UP: f64 = 0.25;
    /// 漏得再少，每秒几万次也很快积成几个 GB：到这里就停，不拖垮机器。
    const MEMORY_LIMIT: usize = 512 << 20;

    pub fn run(length: Duration, only: Option<&str>) {
        let _turn = Turn::take();
        let app = Rc::new(RefCell::new(Fixture::open("Amai Test Soak")));
        assert!(bring_to_front(app.borrow().window()), "the synthetic window must be in front");
        // 只跑一项时，留下的那一项不一定用着合成窗口：由这里留着它。
        let mut parts = parts(app.clone());
        if let Some(only) = only {
            let names: Vec<_> = parts.iter().map(|part| part.name).collect();
            parts.retain(|part| part.name == only);
            assert!(!parts.is_empty(), "there are only: {}", names.join(", "));
            parts[0].every = 1;
        }
        let started = Instant::now();
        let mut next_sample = Duration::ZERO;
        let mut samples: Vec<(Duration, u32, Usage)> = Vec::new();
        let mut rounds: u32 = 0;
        while started.elapsed() < length {
            for part in parts.iter().filter(|part| rounds.is_multiple_of(part.every)) {
                (part.work)(rounds);
            }
            rounds += 1;
            if started.elapsed() >= next_sample {
                next_sample += Duration::from_secs(5);
                let usage = usage();
                println!("{:5.0}s round {rounds:8}  {usage}", started.elapsed().as_secs_f64());
                samples.push((started.elapsed(), rounds, usage));
                assert!(usage.memory < MEMORY_LIMIT, "too much memory is in use");
            }
        }
        let warm = samples.iter().find(|(at, ..)| *at >= length.mul_f64(WARM_UP));
        let (Some((_, from, first)), Some((_, to, last))) = (warm, samples.last()) else { return };
        let grown = |last: u32, first: u32| i64::from(last) - i64::from(first);
        println!(
            "after warm-up: {} rounds, memory {:+.2} MB, threads {:+}, handles {:+}, user {:+}, gdi {:+}",
            to - from,
            (last.memory as f64 - first.memory as f64) / f64::from(1 << 20),
            grown(last.threads, first.threads),
            grown(last.handles, first.handles),
            grown(last.user_objects, first.user_objects),
            grown(last.gdi_objects, first.gdi_objects),
        );
    }

    struct Part {
        name: &'static str,
        /// 每几轮跑一次。真实使用里几分钟到几小时才调用一次的，不必每轮都跑。
        every: u32,
        /// 参数是第几轮。
        work: Box<dyn Fn(u32)>,
    }

    fn parts(app: Rc<RefCell<Fixture>>) -> Vec<Part> {
        let part = |name, every, work: Box<dyn Fn(u32)>| Part { name, every, work };
        vec![
            part("input", 1, Box::new(|_| (0..10).for_each(|_| read_input()))),
            part("secure input", 1, look_at_the_focus(app.clone())),
            part("tree", 1, read_the_tree(app.clone())),
            part("selection", 1, read_the_selection(app.clone())),
            part("frontmost", 1, look_at_the_front()),
            part("power", 1, Box::new(|_| ignore(SystemPowerSource.snapshot()))),
            part("permissions", 1, Box::new(|_| ignore(SystemPermissionSource.status(Permission::Accessibility)))),
            part("apps", 1, look_up_apps()),
            part("secrets", 20, Box::new(|_| look_for_a_secret())),
            part("subscriptions", 20, subscribe()),
            part("new readers", 100, Box::new(move |_| start_readers(&app_of(&app)))),
        ]
    }

    /// 结果没有用处，但调用不能被优化掉。
    fn ignore<T>(value: T) {
        black_box(value);
    }

    fn app_of(app: &RefCell<Fixture>) -> FrontmostApp {
        FrontmostApp { name: None, app_id: None, pid: app.borrow().pid() }
    }

    /// 焦点在哪里就会问到哪里：前台换成别的窗口时等它回来，不去问用户的应用。
    fn wait_for_the_front(app: &RefCell<Fixture>) {
        // SAFETY: 没有前提。
        while unsafe { GetForegroundWindow() } != app.borrow().window() {
            std::thread::sleep(Duration::from_millis(200));
            bring_to_front(app.borrow().window());
        }
    }

    fn read_input() {
        ignore(SystemEventCounterSource.sample());
        ignore(SystemIdleTimeSource.seconds_since_last_input());
        ignore(SystemIdleTimeSource.seconds_since_last_key_down());
    }

    /// 在不同的控件之间移动：有的看窗口的样式就知道，有的要问应用。
    fn look_at_the_focus(app: Rc<RefCell<Fixture>>) -> Box<dyn Fn(u32)> {
        const CONTROLS: [&str; 4] = ["rich", "secret", "name", "rich secret"];
        let detector = SystemSecureInputDetector::default();
        Box::new(move |round| {
            wait_for_the_front(&app);
            let control = CONTROLS[(round % 4) as usize];
            app.borrow_mut().command(&format!("focus {control}"));
            ignore(detector.secure_input());
        })
    }

    fn read_the_tree(app: Rc<RefCell<Fixture>>) -> Box<dyn Fn(u32)> {
        let reader = SystemAccessibilityReader::default();
        let target = app.borrow().target();
        Box::new(move |_| {
            ignore(reader.read(&target, &AxReadLimits::default()).expect("a control tree"));
        })
    }

    fn read_the_selection(app: Rc<RefCell<Fixture>>) -> Box<dyn Fn(u32)> {
        let source = SystemSelectionSource::default();
        Box::new(move |round| {
            wait_for_the_front(&app);
            let length = 1 + round % 200;
            app.borrow_mut().command(&format!("select area 0 {length}"));
            let front = app_of(&app);
            source.prepare(&front);
            ignore(source.read(&front, false));
        })
    }

    fn look_at_the_front() -> Box<dyn Fn(u32)> {
        let frontmost = SystemFrontmostAppSource::default();
        Box::new(move |_| ignore((frontmost.frontmost_app(), frontmost.focused_window())))
    }

    /// 一半的查询命中缓存；另一半每次换一个应用与边长，热身结束之前就装满缓存，之后一直在淘汰。
    fn look_up_apps() -> Box<dyn Fn(u32)> {
        const APPS: [&str; 6] = [
            "explorer.exe",
            "notepad.exe",
            "cmd.exe",
            "Microsoft.WindowsCalculator_8wekyb3d8bbwe!App",
            "taskmgr.exe",
            "amai-node-test.not-installed.exe",
        ];
        let apps = SystemAppCatalog::default();
        Box::new(move |round| {
            ignore(apps.info(APPS[0], 64));
            if round.is_multiple_of(2) {
                let turn = round / 2;
                ignore(apps.info(APPS[(turn % 6) as usize], 33 + turn / 6 % 64));
            }
        })
    }

    fn look_for_a_secret() {
        let missing = CredentialSecretStore.get("com.amai.node-test.win-system.soak", "missing");
        assert_eq!(missing.expect("reading the credentials"), None);
    }

    fn subscribe() -> Box<dyn Fn(u32)> {
        let kept = SystemNotificationSource.subscribe(Arc::new(|_| {}));
        let frontmost = SystemFrontmostAppSource::default();
        Box::new(move |_| {
            ignore(&kept);
            drop(SystemNotificationSource.subscribe(Arc::new(|_| {})));
            drop(frontmost.on_activation(Arc::new(|_| {})));
        })
    }

    /// 专用线程随各自的主人结束。
    fn start_readers(app: &FrontmostApp) {
        read_input();
        ignore(SystemSelectionSource::default().read(app, false));
    }
}

#[cfg(windows)]
mod usage {
    use std::fmt;
    use std::time::Duration;

    use windows::Win32::Foundation::{CloseHandle, FILETIME};
    use windows::Win32::System::Diagnostics::ToolHelp::{
        CreateToolhelp32Snapshot, TH32CS_SNAPTHREAD, THREADENTRY32, Thread32First, Thread32Next,
    };
    use windows::Win32::System::ProcessStatus::{
        GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS, PROCESS_MEMORY_COUNTERS_EX,
    };
    use windows::Win32::System::Threading::{
        GR_GDIOBJECTS, GR_USEROBJECTS, GetCurrentProcess, GetGuiResources, GetProcessHandleCount, GetProcessTimes,
    };

    #[derive(Clone, Copy)]
    pub struct Usage {
        /// 本进程独占的内存。
        pub memory: usize,
        pub threads: u32,
        pub handles: u32,
        pub user_objects: u32,
        pub gdi_objects: u32,
        cpu: Duration,
    }

    impl fmt::Display for Usage {
        fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            write!(
                f,
                "memory {:6.2} MB  threads {:2}  handles {:4}  user {:3}  gdi {:3}  cpu {:.1}s",
                self.memory as f64 / f64::from(1 << 20),
                self.threads,
                self.handles,
                self.user_objects,
                self.gdi_objects,
                self.cpu.as_secs_f64(),
            )
        }
    }

    /// 本进程现在的用量。
    pub fn usage() -> Usage {
        let mut memory = PROCESS_MEMORY_COUNTERS_EX::default();
        let mut handles = 0;
        let [mut created, mut exited, mut kernel, mut user] = [FILETIME::default(); 4];
        // SAFETY: 都是本进程的伪句柄；输出指针有效，结构的大小照实给出。
        unsafe {
            let process = GetCurrentProcess();
            let size = size_of::<PROCESS_MEMORY_COUNTERS_EX>() as u32;
            let counters = (&raw mut memory).cast::<PROCESS_MEMORY_COUNTERS>();
            GetProcessMemoryInfo(process, counters, size).expect("reading the memory in use");
            GetProcessHandleCount(process, &mut handles).expect("counting handles");
            GetProcessTimes(process, &mut created, &mut exited, &mut kernel, &mut user).expect("reading the times");
            Usage {
                memory: memory.PrivateUsage,
                threads: threads(),
                handles,
                user_objects: GetGuiResources(process, GR_USEROBJECTS),
                gdi_objects: GetGuiResources(process, GR_GDIOBJECTS),
                cpu: duration(kernel) + duration(user),
            }
        }
    }

    /// 以 100 纳秒为单位。
    fn duration(time: FILETIME) -> Duration {
        Duration::from_nanos((u64::from(time.dwHighDateTime) << 32 | u64::from(time.dwLowDateTime)) * 100)
    }

    fn threads() -> u32 {
        let mut entry = THREADENTRY32 { dwSize: size_of::<THREADENTRY32>() as u32, ..THREADENTRY32::default() };
        let mut count = 0;
        // SAFETY: 快照的句柄用完关闭；结构的大小已经填好。
        unsafe {
            let snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0).expect("listing threads");
            let mut has_entry = Thread32First(snapshot, &mut entry).is_ok();
            while has_entry {
                count += u32::from(entry.th32OwnerProcessID == std::process::id());
                has_entry = Thread32Next(snapshot, &mut entry).is_ok();
            }
            let _ = CloseHandle(snapshot);
        }
        count
    }
}
