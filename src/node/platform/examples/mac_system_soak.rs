//! 长时间运行：反复调用轮询类的接口，看内存、线程、Mach 端口与文件描述符有没有增长。
//!
//! ```text
//! cargo run --release -p amai-node-platform --example mac_system_soak -- [分钟，缺省 5]
//! ```
//!
//! 每一轮相当于核心几秒钟的工作量，一轮接一轮地跑，所以几分钟抵得上几天的调用次数。只读系统状态：
//! 不截图、不碰剪贴板与钥匙串，偏好用测试自己的域，结束时删掉。

#[cfg(not(target_os = "macos"))]
fn main() {}

#[cfg(target_os = "macos")]
#[path = "../tests/mac_screen_support/metrics.rs"]
mod metrics;

#[cfg(target_os = "macos")]
fn main() {
    let minutes: f64 = std::env::args().nth(1).map_or(5.0, |value| value.parse().expect("minutes"));
    let runtime = tokio::runtime::Runtime::new().expect("starting the runtime");
    // 订阅的通知与"前台应用是谁"都经主线程的 run loop 送达，与真实的宿主一样。
    amai_node_platform::macos::main_loop::block_on(&runtime, async move {
        tokio::task::spawn_blocking(move || soak::run(std::time::Duration::from_secs_f64(minutes * 60.0)))
            .await
            .expect("the soak loop");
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

    pub fn run(length: Duration) {
        let preferences = TestPreferences::new();
        let sources = Sources::default();
        let started = Instant::now();
        let mut next_sample = Duration::ZERO;
        let mut samples: Vec<(Duration, u32, Usage)> = Vec::new();
        let mut rounds = 0;
        while started.elapsed() < length {
            sources.poll(rounds);
            preferences.poll(rounds);
            rounds += 1;
            if started.elapsed() >= next_sample {
                next_sample += Duration::from_secs(10);
                let usage = usage();
                println!(
                    "{:5.0}s round {rounds:7}  footprint {:6.2} MB  threads {:2}  ports {:4}  files {:3}  cpu {:.1}s",
                    started.elapsed().as_secs_f64(),
                    megabytes(usage.footprint),
                    usage.threads,
                    usage.mach_ports,
                    usage.files,
                    usage.cpu.as_secs_f64(),
                );
                samples.push((started.elapsed(), rounds, usage));
            }
        }
        drop(sources);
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

    #[derive(Default)]
    struct Sources {
        apps: SystemAppCatalog,
        selection: SystemSelectionSource,
    }

    impl Sources {
        fn poll(&self, round: u32) {
            for _ in 0..10 {
                black_box(SystemEventCounterSource.sample());
                black_box(SystemIdleTimeSource.seconds_since_last_input());
                black_box(SystemIdleTimeSource.seconds_since_last_key_down());
                black_box(SystemSecureInputDetector.secure_input());
            }
            black_box(SystemPowerSource.snapshot());
            for permission in [Permission::ScreenRecording, Permission::Accessibility] {
                black_box(SystemPermissionSource.status(permission));
            }
            let frontmost = SystemFrontmostAppSource.frontmost_app();
            // 没有授权时只走到权限检查为止。授权之后会真的去读前台窗口的控件树：读到就丢掉，不打印、不保存。
            if let Some(app) = &frontmost {
                self.selection.prepare(app);
                black_box(self.selection.read(app, false));
                let frame = Rect::new(0.0, 0.0, 1.0, 1.0);
                let target = AxTarget { window_id: 0, pid: app.pid, title: None, frame, visible_region: vec![frame] };
                black_box(SystemAccessibilityReader.read(&target, &AxReadLimits::default()).is_ok());
            }
            black_box(self.apps.info("com.apple.finder", 64));

            // 下面几项在真实使用里几分钟到几小时才调用一次。
            if round.is_multiple_of(20) {
                // 边长每次不同，不走缓存。
                black_box(self.apps.info("com.apple.finder", 16 + round / 20 % 512));
                black_box(self.apps.info("com.amai.node-test.not-installed", 64));
                black_box((device::device_name(), device::local_addresses()));
                black_box(login_item::status());
                let missing = KeychainSecretStore.get("amai-node-test.soak", "missing");
                assert_eq!(missing.expect("reading the keychain"), None);
                drop(SystemNotificationSource.subscribe(Arc::new(|_| {})));
                drop(SystemFrontmostAppSource.on_activation(Arc::new(|_| {})));
            }
        }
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

        fn poll(&self, round: u32) {
            black_box(self.store.get("AppleLanguages"));
            if round.is_multiple_of(100) {
                let list = vec![round.to_string(), "ja".into()];
                self.store.set("list", Preference::List(list.clone())).expect("writing a preference");
                assert_eq!(self.store.get("list"), Some(Preference::List(list)));
                self.store.remove("list").expect("removing a preference");
            }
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
