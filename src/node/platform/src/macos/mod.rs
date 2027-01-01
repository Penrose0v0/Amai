//! macOS 适配：ScreenCaptureKit、Vision、辅助功能、AVFoundation 等（objc2）。
//!
//! 核心在自己的工作线程上调用这些接口，那里没有自动释放池：碰到 Objective-C 对象的入口各自开一个，
//! 否则每次调用都漏掉几十到几百字节，直到线程退出。系统的 C 接口内部也会用到它们（偏好、钥匙串）。

mod accessibility;
mod apps;
mod ax;
mod bundle;
mod cf;
mod clipboard;
pub mod control;
pub mod device;
mod frames;
mod frontmost;
mod images;
mod input;
pub mod login_item;
pub mod main_loop;
mod memory;
mod notifications;
mod permissions;
mod pixels;
mod power;
mod preferences;
mod screen;
mod secrets;
mod selection;
mod system_events;
mod vision;
mod windows;

use std::sync::Arc;

use amai_node_core::instance::{Environment, Instance, NodePaths};
use amai_node_core::node::Device;
use amai_node_core::platform::Platform;
use amai_node_core::preferences::{PreferenceError, PreferenceStore};
use jiff::tz::TimeZone;

pub use accessibility::SystemAccessibilityReader;
pub use apps::SystemAppCatalog;
pub use frames::HevcFrameCodec;
pub use frontmost::SystemFrontmostAppSource;
pub use images::HeicEncoder;
pub use input::{SystemEventCounterSource, SystemIdleTimeSource, SystemSecureInputDetector};
pub use memory::LargeBlocks;
pub use permissions::SystemPermissionSource;
pub use power::SystemPowerSource;
pub use preferences::DefaultsPreferences;
pub use screen::ScreenCaptureKitSource;
pub use secrets::KeychainSecretStore;
pub use selection::SystemSelectionSource;
pub use system_events::SystemNotificationSource;
pub use vision::VisionTextRecognizer;
pub use windows::{SystemWindowListSource, windows as windows_on_screen};

/// 这个程序属于哪个实例。
pub fn instance(environment: Environment) -> Instance {
    Instance::resolve(bundle::package().as_deref(), environment)
}

/// 这个应用自己的窗口在窗口清单里的应用标识。
pub fn own_app_id(instance: &Instance) -> String {
    instance.bundle_identifier()
}

/// 这个系统的全部适配器。
pub fn platform() -> Platform {
    Platform {
        name: "macos",
        screen: Arc::new(ScreenCaptureKitSource),
        windows: Arc::new(SystemWindowListSource),
        accessibility: Arc::new(SystemAccessibilityReader),
        recognizer: Arc::new(VisionTextRecognizer::new()),
        images: Arc::new(HeicEncoder),
        frames: Arc::new(HevcFrameCodec),
        counters: Arc::new(SystemEventCounterSource),
        idle: Arc::new(SystemIdleTimeSource),
        secure_input: Arc::new(SystemSecureInputDetector),
        frontmost: Arc::new(SystemFrontmostAppSource),
        system: Arc::new(SystemNotificationSource),
        power: Arc::new(SystemPowerSource),
        permissions: Arc::new(SystemPermissionSource),
        selection: Arc::new(SystemSelectionSource::default()),
        secrets: Arc::new(KeychainSecretStore),
        apps: Arc::new(SystemAppCatalog::default()),
        control: control::sources(),
    }
}

pub fn device() -> Device {
    Device {
        name: device::device_name(),
        languages: device::languages(),
        regional_format: device::regional_format(),
        time_zone: TimeZone::system(),
        uid: uid(),
        local_addresses: Arc::new(device::local_addresses),
    }
}

/// 当前用户的编号。
pub fn uid() -> u32 {
    // SAFETY: 总是成功，没有别的作用。
    unsafe { libc::getuid() }
}

/// 这个实例的偏好：以它的包标识命名的偏好域。早先的 Swift 应用用的是同一份。
pub fn preferences(instance: &Instance, _: &NodePaths) -> Result<Arc<dyn PreferenceStore>, PreferenceError> {
    Ok(Arc::new(DefaultsPreferences::new(instance.bundle_identifier())))
}
