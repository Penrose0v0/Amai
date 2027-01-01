//! 系统权限：查询、请求、打开系统设置里对应的一页。

use amai_node_core::platform::{Permission, PermissionSource, PermissionStatus};
use objc2::rc::autoreleasepool;
use objc2_app_kit::NSWorkspace;
use objc2_application_services::{AXIsProcessTrusted, AXIsProcessTrustedWithOptions, kAXTrustedCheckOptionPrompt};
use objc2_core_foundation::{CFBoolean, CFDictionary};
use objc2_core_graphics::{CGPreflightScreenCaptureAccess, CGRequestScreenCaptureAccess};
use objc2_foundation::{NSString, NSURL};

/// macOS 的授权按应用的签名记录，授权之后往往要重新启动应用才生效；屏幕录制的查询在同一个进程里可能一直是旧结果，
/// 采集以实际截图是否成功为准。
#[derive(Clone, Copy, Debug, Default)]
pub struct SystemPermissionSource;

impl PermissionSource for SystemPermissionSource {
    fn status(&self, permission: Permission) -> PermissionStatus {
        let is_granted = autoreleasepool(|_| match permission {
            Permission::ScreenRecording => CGPreflightScreenCaptureAccess(),
            Permission::Accessibility => is_accessibility_trusted(),
        });
        if is_granted { PermissionStatus::Granted } else { PermissionStatus::Denied }
    }

    /// 屏幕录制的提示系统只弹一次，之后要用户自己到系统设置里打开。
    fn request(&self, permission: Permission) -> bool {
        autoreleasepool(|_| match permission {
            Permission::ScreenRecording => CGRequestScreenCaptureAccess(),
            Permission::Accessibility => {
                // SAFETY: 读取系统提供的常量。
                let prompt = unsafe { kAXTrustedCheckOptionPrompt };
                let options = CFDictionary::from_slices(&[prompt], &[CFBoolean::new(true)]);
                // SAFETY: 选项的键与值都是文档规定的类型。
                unsafe { AXIsProcessTrustedWithOptions(Some(options.as_opaque())) }
            }
        })
    }

    fn open_settings(&self, permission: Permission) {
        let pane = match permission {
            Permission::ScreenRecording => "Privacy_ScreenCapture",
            Permission::Accessibility => "Privacy_Accessibility",
        };
        let address = format!("x-apple.systempreferences:com.apple.preference.security?{pane}");
        let is_open = autoreleasepool(|_| {
            NSURL::URLWithString(&NSString::from_str(&address))
                .is_some_and(|url| NSWorkspace::sharedWorkspace().openURL(&url))
        });
        if !is_open {
            tracing::error!(pane, "could not open System Settings");
        }
    }
}

pub(super) fn is_accessibility_trusted() -> bool {
    // SAFETY: 没有参数，也没有调用条件。
    unsafe { AXIsProcessTrusted() }
}
