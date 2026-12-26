//! macOS 适配：ScreenCaptureKit、Vision、辅助功能、AVFoundation 等（objc2）。
//!
//! 核心在自己的工作线程上调用这些接口，那里没有自动释放池：碰到 Objective-C 对象的入口各自开一个，
//! 否则每次调用都漏掉几十到几百字节，直到线程退出。系统的 C 接口内部也会用到它们（偏好、钥匙串）。

mod accessibility;
mod apps;
mod ax;
mod cf;
mod clipboard;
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
mod selection;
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
pub use preferences::DefaultsPreferences;
pub use screen::ScreenCaptureKitSource;
pub use secrets::KeychainSecretStore;
pub use selection::SystemSelectionSource;
pub use system_events::SystemNotificationSource;
pub use vision::VisionTextRecognizer;
pub use windows::SystemWindowListSource;
