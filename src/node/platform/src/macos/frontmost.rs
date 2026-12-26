//! 前台应用。不需要任何权限；更新与通知都依赖主线程的 run loop，见 [`super::main_loop`]。

use std::sync::Arc;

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
        main_loop::expect_running("app activation");
        // SAFETY: 读取系统提供的常量。
        let name = unsafe { NSWorkspaceDidActivateApplicationNotification };
        notifications::observe_workspace(name, move |notification| {
            if let Some(app) = activated_app(notification) {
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
