//! 在真机上看系统事件与前台应用的切换：`cargo run -p amai-node-platform --example mac_system_watch -- [秒数]`。
//!
//! 只打印事件的种类与应用标识是否读到，不打印应用名。锁屏、睡眠、切换应用、开关 Wi-Fi 时各应出现一行。

#[cfg(target_os = "macos")]
fn main() {
    use std::sync::Arc;
    use std::time::{Duration, Instant};

    use amai_node_core::platform::{FrontmostAppSource, IdleTimeSource, SecureInputDetector, SystemEventSource};
    use amai_node_platform::macos::{
        SystemFrontmostAppSource, SystemIdleTimeSource, SystemNotificationSource, SystemSecureInputDetector, main_loop,
    };

    let seconds = std::env::args().nth(1).and_then(|value| value.parse().ok()).unwrap_or(60);
    let started = Instant::now();
    let _events = SystemNotificationSource.subscribe(Arc::new(move |event| {
        println!("{:8.2} {event:?} on {:?}", started.elapsed().as_secs_f64(), std::thread::current().name());
    }));
    let _activations = SystemFrontmostAppSource.on_activation(Arc::new(move |app| {
        let known = (app.name.is_some(), app.app_id.is_some());
        println!("{:8.2} activated pid {} (name, id): {known:?}", started.elapsed().as_secs_f64(), app.pid);
    }));
    println!(
        "secure input {:?}, idle {:.1} s, frontmost pid {:?}",
        SystemSecureInputDetector.secure_input(),
        SystemIdleTimeSource.seconds_since_last_input(),
        SystemFrontmostAppSource.frontmost_app().map(|app| app.pid),
    );
    let runtime = tokio::runtime::Runtime::new().expect("starting the runtime");
    main_loop::block_on(&runtime, async { tokio::time::sleep(Duration::from_secs(seconds)).await });
}

#[cfg(not(target_os = "macos"))]
fn main() {}
