//! Windows 适配：Windows.Graphics.Capture、Windows.Media.Ocr、UI Automation、Raw Input 等。

mod accessibility;
mod apartment;
mod apps;
mod clipboard;
pub mod control;
mod controls;
mod d3d;
pub mod device;
mod engine;
mod focus;
pub mod frames;
mod frontmost;
pub mod images;
mod input;
mod messages;
pub mod ocr;
mod permissions;
mod pipe;
mod power;
mod process;
pub mod screen;
mod secrets;
mod secure_input;
mod selection;
mod system_events;
mod uia;
mod web_selection;
#[expect(clippy::module_inception, reason = "这里的 windows 是屏幕上的窗口")]
pub mod windows;
mod worker;

use std::sync::Arc;

use amai_node_core::instance::{Environment, Instance, NodePaths};
use amai_node_core::node::Device;
use amai_node_core::platform::Platform;
use amai_node_core::preferences::{JsonPreferences, PreferenceError, PreferenceStore};
use jiff::tz::TimeZone;

pub use accessibility::SystemAccessibilityReader;
pub use apps::SystemAppCatalog;
pub use frontmost::SystemFrontmostAppSource;
pub use input::{SystemEventCounterSource, SystemIdleTimeSource};
pub use permissions::SystemPermissionSource;
pub use pipe::SystemPipeConnector;
pub use power::SystemPowerSource;
pub use secrets::CredentialSecretStore;
pub use secure_input::SystemSecureInputDetector;
pub use selection::SystemSelectionSource;
pub use system_events::SystemNotificationSource;

/// 这个程序属于哪个实例。Windows 的程序没有应用包可以写明身份：打包时用 `AMAI_VARIANT` 编译进来。
pub fn instance(environment: Environment) -> Instance {
    Instance::resolve(option_env!("AMAI_VARIANT"), environment)
}

/// 这个应用自己的窗口在窗口清单里的应用标识：可执行文件名。
pub fn own_app_id(_: &Instance) -> String {
    let executable = std::env::current_exe().unwrap_or_default();
    executable.file_name().unwrap_or_default().to_string_lossy().into_owned()
}

/// 这个系统的全部适配器。
pub fn platform() -> Platform {
    Platform {
        name: "windows",
        screen: Arc::new(screen::GraphicsCapture::new()),
        windows: Arc::new(windows::DesktopWindows::new()),
        accessibility: Arc::new(SystemAccessibilityReader::default()),
        recognizer: Arc::new(ocr::MediaOcr::new()),
        images: Arc::new(images::JpegImages),
        frames: Arc::new(frames::SegmentFiles::new()),
        counters: Arc::new(SystemEventCounterSource),
        idle: Arc::new(SystemIdleTimeSource),
        secure_input: Arc::new(SystemSecureInputDetector::default()),
        frontmost: Arc::new(SystemFrontmostAppSource::default()),
        system: Arc::new(SystemNotificationSource),
        power: Arc::new(SystemPowerSource),
        permissions: Arc::new(SystemPermissionSource),
        selection: Arc::new(SystemSelectionSource::default()),
        secrets: Arc::new(CredentialSecretStore),
        apps: Arc::new(SystemAppCatalog::default()),
        control: control::sources(),
        pipes: Arc::new(SystemPipeConnector),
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

/// 只在 macOS 上有意义。
pub fn uid() -> u32 {
    0
}

/// 这个实例的偏好：数据目录里的一个文件。
pub fn preferences(_: &Instance, paths: &NodePaths) -> Result<Arc<dyn PreferenceStore>, PreferenceError> {
    Ok(Arc::new(JsonPreferences::open(paths.preferences())?))
}
