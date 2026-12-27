//! 菜单里的退出、注销、关机都走 AppKit 的 `terminate:`：应用的代理说"等一下"，收尾之后再答复。SIGINT 与 SIGTERM 也转到那里。

use std::io;
use std::os::unix::process::CommandExt;
use std::process::{Command, Stdio};
use std::sync::OnceLock;

use objc2::ffi::class_addMethod;
use objc2::runtime::{AnyObject, Imp, NSObjectProtocol, Sel};
use objc2::{MainThreadMarker, sel};
use objc2_app_kit::{NSApplication, NSApplicationTerminateReply};
use rustix::process::{Signal, getpid, kill_process};
use tauri::{AppHandle, Manager};
use tokio::signal::unix::{SignalKind, signal};

use crate::app::Parts;
use crate::macos::{When, bundle_path, on_main_loop};

/// 代理的方法是一个普通函数，要从这里取到应用。
static APP: OnceLock<AppHandle> = OnceLock::new();

/// 从现在起，无论怎样退出都先收尾。在主线程上、tokio 的运行时里调用一次。
pub(crate) fn install(app: &AppHandle) {
    delay_termination(app);
    if let Err(error) = quit_on_signals(app) {
        tracing::error!(%error, "signals are not handled; they will end the app without winding down");
    }
}

/// 终端或者系统的工具要求结束。第二次就不再等，立即结束。
fn quit_on_signals(app: &AppHandle) -> io::Result<()> {
    let mut interrupt = signal(SignalKind::interrupt())?;
    let mut terminate = signal(SignalKind::terminate())?;
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        let mut next = async || {
            tokio::select! {
                _ = interrupt.recv() => "SIGINT",
                _ = terminate.recv() => "SIGTERM",
            }
        };
        let name = next().await;
        tracing::info!(signal = name, "asked to quit");
        quit(&app);
        let name = next().await;
        tracing::warn!(signal = name, "asked to quit again; not waiting any longer");
        if let Some(parts) = app.try_state::<Parts>() {
            parts.node.terminate_now();
        }
        // 正常退出时还要做一些清理，没有响应的可能正是它们。
        let _ = kill_process(getpid(), Signal::KILL);
    });
    Ok(())
}

/// 让应用的代理在退出之前先收尾。事件循环的库自己定义了代理，没有实现这个方法，这里给它补上。
fn delay_termination(app: &AppHandle) {
    let main = MainThreadMarker::new().expect("the app is set up on the main thread");
    let application = NSApplication::sharedApplication(main);
    let Some(delegate) = application.delegate() else {
        tracing::error!("the application has no delegate; it will not wind down when the user logs out");
        return;
    };
    if APP.set(app.clone()).is_err() {
        return;
    }
    let selector = sel!(applicationShouldTerminate:);
    let class = std::ptr::from_ref(AsRef::<AnyObject>::as_ref(&*delegate).class()).cast_mut();
    // SAFETY: 函数的参数与返回值同 `NSApplicationDelegate` 的声明，类型编码与之一致（返回 `NSUInteger`）。
    let is_added = unsafe {
        let method = std::mem::transmute::<ShouldTerminate, Imp>(should_terminate);
        class_addMethod(class, selector, method, c"Q@:@".as_ptr())
    };
    if !is_added.as_bool() || !delegate.respondsToSelector(selector) {
        tracing::error!("the application delegate could not be extended; it will not wind down when the user logs out");
        return;
    }
    // AppKit 在设置代理时记下它实现了哪些方法，重新设置一次才看得到新加的。
    application.setDelegate(None);
    application.setDelegate(Some(&delegate));
}

type ShouldTerminate = unsafe extern "C-unwind" fn(&AnyObject, Sel, Option<&AnyObject>) -> NSApplicationTerminateReply;

unsafe extern "C-unwind" fn should_terminate(
    _: &AnyObject,
    _: Sel,
    _: Option<&AnyObject>,
) -> NSApplicationTerminateReply {
    // 还没有准备好，或者已经收尾。
    let Some(app) =
        APP.get().filter(|app| app.try_state::<Parts>().is_some_and(|parts| !parts.lifecycle.is_finished()))
    else {
        return NSApplicationTerminateReply::TerminateNow;
    };
    tauri::async_runtime::spawn(async move {
        super::finish(app).await;
        on_main_loop(When::Now, |main| {
            NSApplication::sharedApplication(main).replyToApplicationShouldTerminate(true);
        });
    });
    // 等答复期间 AppKit 转着一层事件循环，主线程上别的事照常进行。
    NSApplicationTerminateReply::TerminateLater
}

pub(super) fn quit(_: &AppHandle) {
    on_main_loop(When::Now, |main| NSApplication::sharedApplication(main).terminate(None));
}

/// 收尾之后退出。
pub(crate) fn exit(app: &AppHandle) {
    quit(app);
}

/// 等 `$1` 结束，打开应用包 `$2`；打不开就再试，最多十秒。
///
/// 进程结束后的几十毫秒里，系统还当它在运行：`open` 去激活它，以 -600（procNotFound）失败，什么也没有打开。
const REOPEN: &str = r#"while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.1; done
tries=50; until /usr/bin/open "$2"; do tries=$((tries - 1)); [ $tries -gt 0 ] || exit 1; /bin/sleep 0.2; done"#;
/// 等 `$1` 结束，运行其余的参数。
const RERUN: &str = r#"while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.1; done; shift; exec "$@""#;

/// 等这个进程结束，再用系统的办法打开应用包。不在应用包里时（开发）直接再运行一次。
pub(super) fn open_after_exit() -> io::Result<()> {
    let mut command = Command::new("/bin/sh");
    let own = std::process::id().to_string();
    match bundle_path() {
        Some(bundle) => command.args(["-c", REOPEN, "amai-reopen", &own]).arg(bundle),
        None => {
            command.args(["-c", RERUN, "amai-reopen", &own]);
            command.arg(std::env::current_exe()?).args(std::env::args_os().skip(1))
        }
    };
    // 自己一个进程组：不随这个进程一起结束。
    command.process_group(0).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn()?;
    Ok(())
}
