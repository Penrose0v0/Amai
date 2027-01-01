//! 前台应用。不需要任何权限；更新与通知都依赖主线程的 run loop，见 [`super::main_loop`]。

use std::sync::Arc;
use std::sync::atomic::{AtomicU32, Ordering};

use amai_node_core::platform::{FrontmostApp, FrontmostAppSource, Subscription};
use objc2::rc::autoreleasepool;
use objc2_app_kit::{
    NSRunningApplication, NSWorkspace, NSWorkspaceApplicationKey, NSWorkspaceDidActivateApplicationNotification,
};
use objc2_foundation::NSNotification;

use super::{main_loop, notifications};

#[derive(Clone, Copy, Debug, Default)]
pub struct SystemFrontmostAppSource;

impl FrontmostAppSource for SystemFrontmostAppSource {
    fn frontmost_app(&self) -> Option<FrontmostApp> {
        autoreleasepool(|_| describe(&*NSWorkspace::sharedWorkspace().frontmostApplication()?))
    }

    fn on_activation(&self, handler: Arc<dyn Fn(FrontmostApp) + Send + Sync>) -> Subscription {
        main_loop::expect_running();
        // SAFETY: 读取系统提供的常量。
        let name = unsafe { NSWorkspaceDidActivateApplicationNotification };
        // 同一个应用再报一次，意思是它换了窗口。这里的通知只说应用，重复的去掉；没有应用的进程号是 0。
        let last = AtomicU32::new(0);
        notifications::observe_workspace(name, move |notification| {
            if let Some(app) = activated_app(notification)
                && last.swap(app.pid, Ordering::Relaxed) != app.pid
            {
                handler(app);
            }
        })
    }
}

pub(super) fn frontmost_pid() -> Option<u32> {
    let app = NSWorkspace::sharedWorkspace().frontmostApplication()?;
    u32::try_from(app.processIdentifier()).ok()
}

fn activated_app(notification: &NSNotification) -> Option<FrontmostApp> {
    let info = notification.userInfo()?;
    // SAFETY: 读取系统提供的常量。
    let app = info.objectForKey(unsafe { NSWorkspaceApplicationKey })?;
    describe(app.downcast_ref::<NSRunningApplication>()?)
}

/// 已经退出的应用没有进程号，不算。
fn describe(app: &NSRunningApplication) -> Option<FrontmostApp> {
    Some(FrontmostApp {
        name: app.localizedName().map(|name| name.to_string()),
        app_id: app.bundleIdentifier().map(|id| id.to_string()),
        pid: u32::try_from(app.processIdentifier()).ok()?,
    })
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use objc2_foundation::NSDictionary;

    use super::*;

    /// 通知在这个进程里直接发出，不必等主线程的 run loop；其中的应用借用正在运行的两个，只看进程号。
    #[test]
    fn an_application_activated_again_is_reported_once() {
        let workspace = NSWorkspace::sharedWorkspace();
        let running = workspace.runningApplications();
        let mut running = running.iter().filter(|app| app.processIdentifier() > 0);
        let (first, second) = running.next().zip(running.next()).expect("two running applications");
        let reported = Arc::new(Mutex::new(Vec::new()));
        let pids = reported.clone();
        let activations =
            SystemFrontmostAppSource.on_activation(Arc::new(move |app| pids.lock().unwrap().push(app.pid)));
        for app in [&first, &first, &second, &second, &first] {
            // SAFETY: 读取系统提供的常量；内容的类型与系统发出的通知相同。
            unsafe {
                let info = NSDictionary::from_slices(&[NSWorkspaceApplicationKey], &[&**app]);
                workspace.notificationCenter().postNotificationName_object_userInfo(
                    NSWorkspaceDidActivateApplicationNotification,
                    None,
                    Some(info.cast_unchecked()),
                );
            }
        }
        drop(activations);
        let expected = [&first, &second, &first].map(|app| app.processIdentifier().cast_unsigned());
        assert_eq!(*reported.lock().unwrap(), expected);
    }
}
