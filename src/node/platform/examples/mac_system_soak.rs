//! 长时间运行：反复调用轮询类的接口，看内存、线程、Mach 端口与文件描述符有没有增长。
//!
//! ```text
//! cargo run --release -p amai-node-platform --example mac_system_soak -- [分钟，缺省 5] [只跑哪一项]
//! ```
//!
//! 每一轮相当于核心几秒钟的工作量，一轮接一轮地跑，所以几分钟抵得上几天的调用次数。有增长时再逐项单独跑，找出是哪一项。
//! 只读系统状态：不截图、不碰剪贴板，钥匙串只查不存在的条目，偏好用测试自己的域，结束时删掉。

#[cfg(not(target_os = "macos"))]
fn main() {}

#[cfg(target_os = "macos")]
#[path = "../tests/mac_screen_support/metrics.rs"]
mod metrics;

#[cfg(target_os = "macos")]
fn main() {
    let mut arguments = std::env::args().skip(1);
    let minutes: f64 = arguments.next().map_or(5.0, |value| value.parse().expect("minutes"));
    let only = arguments.next();
    let runtime = tokio::runtime::Runtime::new().expect("starting the runtime");
    // 订阅的通知与"前台应用是谁"都经主线程的 run loop 送达，与真实的宿主一样。
    amai_node_platform::macos::main_loop::block_on(&runtime, async move {
        soak::run(std::time::Duration::from_secs_f64(minutes * 60.0), only.as_deref());
    });
}

#[cfg(target_os = "macos")]
mod soak {
    use std::hint::black_box;
    use std::sync::Arc;
    use std::time::{Duration, Instant};

    use amai_node_core::geometry::Rect;
    use amai_node_core::platform::{
        AccessibilityReader, AppCatalog, AxReadLimits, AxTarget, EventCounterSource, FrontmostAppSource,
        IdleTimeSource, Permission, PermissionSource, PowerSource, SecretStore, SecureInputDetector, SelectionSource,
        SystemEventSource,
    };
    use amai_node_core::preferences::{Preference, PreferenceStore};
    use amai_node_platform::macos::{
        DefaultsPreferences, KeychainSecretStore, SystemAccessibilityReader, SystemAppCatalog,
        SystemEventCounterSource, SystemFrontmostAppSource, SystemIdleTimeSource, SystemNotificationSource,
        SystemPermissionSource, SystemPowerSource, SystemSecureInputDetector, SystemSelectionSource, device,
        login_item,
    };

    use super::metrics::{Usage, usage};

    /// 第一段时间里系统库还在建立各种缓存，不计入增长。
    const WARM_UP: f64 = 0.25;
    /// 单独跑一项时每秒可达几百万次，漏得再少也很快积成几个 GB：到这里就停，不拖垮机器。
    const MEMORY_LIMIT: u64 = 512 << 20;

    pub fn run(length: Duration, only: Option<&str>) {
        let mut parts = parts();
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
                println!(
                    "{:5.0}s round {rounds:8}  footprint {:6.2} MB  threads {:2}  ports {:4}  files {:3}  cpu {:.1}s",
                    started.elapsed().as_secs_f64(),
                    megabytes(usage.footprint),
                    usage.threads,
                    usage.mach_ports,
                    usage.files,
                    usage.cpu.as_secs_f64(),
                );
                samples.push((started.elapsed(), rounds, usage));
                assert!(usage.footprint < MEMORY_LIMIT, "too much memory is in use");
            }
        }
        let warm = samples.iter().find(|(at, ..)| *at >= length.mul_f64(WARM_UP));
        let (Some((_, from, first)), Some((_, to, last))) = (warm, samples.last()) else { return };
        println!(
            "after warm-up: {} rounds, footprint {:+.2} MB, threads {:+}, ports {:+}, files {:+}",
            to - from,
            megabytes(last.footprint) - megabytes(first.footprint),
            i64::from(last.threads) - i64::from(first.threads),
            i64::from(last.mach_ports) - i64::from(first.mach_ports),
            i64::from(last.files) - i64::from(first.files),
        );
    }

    fn megabytes(bytes: u64) -> f64 {
        bytes as f64 / f64::from(1 << 20)
    }

    struct Part {
        name: &'static str,
        /// 每几轮跑一次。真实使用里几分钟到几小时才调用一次的，不必每轮都跑。
        every: u32,
        /// 参数是第几轮。
        work: Box<dyn Fn(u32)>,
    }

    fn parts() -> Vec<Part> {
        let part = |name, every, work: Box<dyn Fn(u32)>| Part { name, every, work };
        vec![
            part("input", 1, Box::new(|_| (0..10).for_each(|_| read_input()))),
            part("power", 1, Box::new(|_| ignore(SystemPowerSource.snapshot()))),
            part("permissions", 1, Box::new(|_| read_permissions())),
            part("frontmost", 1, Box::new(|_| ignore(SystemFrontmostAppSource.frontmost_app()))),
            part("accessibility", 1, read_front_window()),
            part("apps", 1, look_up_apps()),
            part("preferences", 100, change_preferences()),
            part("device", 20, Box::new(|_| ignore((device::device_name(), device::local_addresses())))),
            part("login item", 20, Box::new(|_| ignore(login_item::status()))),
            part("keychain", 20, Box::new(|_| look_for_a_secret())),
            part("subscriptions", 20, subscribe()),
        ]
    }

    /// 结果没有用处，但调用不能被优化掉。
    fn ignore<T>(value: T) {
        black_box(value);
    }

    fn read_input() {
        ignore(SystemEventCounterSource.sample());
        ignore(SystemIdleTimeSource.seconds_since_last_input());
        ignore(SystemIdleTimeSource.seconds_since_last_key_down());
        ignore(SystemSecureInputDetector.secure_input());
    }

    fn read_permissions() {
        for permission in [Permission::ScreenRecording, Permission::Accessibility] {
            ignore(SystemPermissionSource.status(permission));
        }
    }

    /// 没有授权时只走到权限检查为止。授权之后会真的去读前台窗口的控件树：读到就丢掉，不打印、不保存。
    fn read_front_window() -> Box<dyn Fn(u32)> {
        let selection = SystemSelectionSource::default();
        Box::new(move |_| {
            let Some(app) = SystemFrontmostAppSource.frontmost_app() else { return };
            selection.prepare(&app);
            ignore(selection.read(&app, false));
            let frame = Rect::new(0.0, 0.0, 1.0, 1.0);
            let target = AxTarget { window_id: 0, pid: app.pid, title: None, frame, visible_region: vec![frame] };
            ignore(SystemAccessibilityReader.read(&target, &AxReadLimits::default()));
        })
    }

    /// 大多数查询命中缓存；每二十轮换一个应用与边长，让缓存一直在淘汰。
    fn look_up_apps() -> Box<dyn Fn(u32)> {
        const APPS: [&str; 10] = [
            "com.apple.finder",
            "com.apple.Safari",
            "com.apple.mail",
            "com.apple.Notes",
            "com.apple.iCal",
            "com.apple.Music",
            "com.apple.Photos",
            "com.apple.Preview",
            "com.apple.TextEdit",
            "com.amai.node-test.not-installed",
        ];
        let apps = SystemAppCatalog::default();
        Box::new(move |round| {
            ignore(apps.info(APPS[0], 64));
            if round.is_multiple_of(20) {
                let turn = round / 20;
                ignore(apps.info(APPS[(turn % 10) as usize], 33 + turn / 10 % 32));
            }
        })
    }

    fn look_for_a_secret() {
        let missing = KeychainSecretStore.get("amai-node-test.soak", "missing");
        assert_eq!(missing.expect("reading the keychain"), None);
    }

    /// 一直留着一个订阅，与真实的进程一样：最后一个睡眠通知的订阅取消时，AppKit 不收回它的监听者，每次约 500 字节。
    fn subscribe() -> Box<dyn Fn(u32)> {
        let kept = SystemNotificationSource.subscribe(Arc::new(|_| {}));
        Box::new(move |_| {
            ignore(&kept);
            drop(SystemNotificationSource.subscribe(Arc::new(|_| {})));
            drop(SystemFrontmostAppSource.on_activation(Arc::new(|_| {})));
        })
    }

    fn change_preferences() -> Box<dyn Fn(u32)> {
        let preferences = TestPreferences::new();
        Box::new(move |round| {
            let store = &preferences.store;
            ignore(store.get("AppleLanguages"));
            let list = vec![round.to_string(), "ja".into()];
            store.set("list", Preference::List(list.clone())).expect("writing a preference");
            assert_eq!(store.get("list"), Some(Preference::List(list)));
            store.remove("list").expect("removing a preference");
        })
    }

    struct TestPreferences {
        store: DefaultsPreferences,
        domain: String,
    }

    impl TestPreferences {
        fn new() -> Self {
            let domain = format!("com.amai.node-test.mac-system.soak.{}", std::process::id());
            Self { store: DefaultsPreferences::new(&*domain), domain }
        }
    }

    impl Drop for TestPreferences {
        fn drop(&mut self) {
            let _ = std::process::Command::new("/usr/bin/defaults").args(["delete", &self.domain]).output();
            if let Some(home) = std::env::home_dir() {
                let _ = std::fs::remove_file(home.join(format!("Library/Preferences/{}.plist", self.domain)));
            }
        }
    }
}
