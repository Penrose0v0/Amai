//! 在真机上看系统适配：`cargo run -p amai-node-platform --example win_system_watch -- <命令>`。
//!
//! - `watch [秒数]`：打印系统事件与前台应用的切换。只有事件的种类与应用标识是否读到，没有应用名。锁屏、睡眠、切换应用
//!   与窗口、开关网络时各应出现一行。
//! - `apps <应用标识>…`：逐个查显示名与图标，图标写到当前目录。

#[cfg(windows)]
fn main() {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    match arguments.split_first().map(|(command, rest)| (command.as_str(), rest)) {
        Some(("watch", rest)) => watch::run(rest.first().map_or(60, |seconds| seconds.parse().expect("seconds"))),
        Some(("apps", app_ids)) => apps::run(app_ids),
        _ => eprintln!("usage: watch [seconds] | apps <app id>..."),
    }
}

#[cfg(not(windows))]
fn main() {}

#[cfg(windows)]
mod watch {
    use std::sync::Arc;
    use std::time::{Duration, Instant};

    use amai_node_core::platform::{
        FrontmostAppSource, IdleTimeSource, PowerSource, SecureInputDetector, SystemEventSource,
    };
    use amai_node_platform::windows::{
        SystemFrontmostAppSource, SystemIdleTimeSource, SystemNotificationSource, SystemPowerSource,
        SystemSecureInputDetector,
    };

    pub fn run(seconds: u64) {
        let started = Instant::now();
        let _events = SystemNotificationSource.subscribe(Arc::new(move |event| {
            println!("{:8.2} {event:?}", started.elapsed().as_secs_f64());
        }));
        let frontmost = SystemFrontmostAppSource::default();
        let _activations = frontmost.on_activation(Arc::new(move |app| {
            let known = (app.name.is_some(), app.app_id.is_some());
            println!("{:8.2} activated pid {} (name, id): {known:?}", started.elapsed().as_secs_f64(), app.pid);
        }));
        println!(
            "secure input {:?}, idle {:.1} s, frontmost pid {:?}, {:?}",
            SystemSecureInputDetector::default().secure_input(),
            SystemIdleTimeSource.seconds_since_last_input(),
            frontmost.frontmost_app().map(|app| app.pid),
            SystemPowerSource.snapshot(),
        );
        std::thread::sleep(Duration::from_secs(seconds));
    }
}

#[cfg(windows)]
mod apps {
    use std::time::Instant;

    use amai_node_core::platform::AppCatalog;
    use amai_node_platform::windows::SystemAppCatalog;

    pub fn run(app_ids: &[String]) {
        let catalog = SystemAppCatalog::default();
        for (index, app_id) in app_ids.iter().enumerate() {
            let started = Instant::now();
            let app = catalog.info(app_id, 64);
            let first = started.elapsed();
            let started = Instant::now();
            catalog.info(app_id, 64);
            let again = started.elapsed();
            match app {
                Some(app) => {
                    let icon = app.icon.unwrap_or_default();
                    println!("{app_id}: {:?}, icon {} bytes, {first:.1?} then {again:.1?}", app.name, icon.len());
                    std::fs::write(format!("{index}.png"), icon).expect("writing the icon");
                }
                None => println!("{app_id}: not installed, {first:.1?} then {again:.1?}"),
            }
        }
    }
}
