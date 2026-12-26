//! macOS 适配：ScreenCaptureKit、Vision、辅助功能、AVFoundation 等（objc2）。

mod accessibility;
mod apps;
mod ax;
mod cf;
pub mod device;
mod frames;
mod frontmost;
mod images;
mod input;
pub mod login_item;
pub mod main_loop;
mod notifications;
mod permissions;
mod pixels;
mod power;
mod preferences;
mod screen;
mod secrets;
mod system_events;
mod vision;
mod windows;

pub use accessibility::SystemAccessibilityReader;
pub use apps::SystemAppCatalog;
pub use frames::HevcFrameCodec;
pub use frontmost::SystemFrontmostAppSource;
pub use images::HeicEncoder;
pub use input::{SystemEventCounterSource, SystemIdleTimeSource, SystemSecureInputDetector};
pub use permissions::SystemPermissionSource;
pub use power::SystemPowerSource;
pub use preferences::{DefaultsPreferences, Preference};
pub use screen::ScreenCaptureKitSource;
pub use secrets::KeychainSecretStore;
pub use system_events::SystemNotificationSource;
pub use vision::VisionTextRecognizer;
pub use windows::SystemWindowListSource;
