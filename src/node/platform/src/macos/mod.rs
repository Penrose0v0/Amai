//! macOS 适配：ScreenCaptureKit、Vision、辅助功能、AVFoundation 等（objc2）。

mod accessibility;
mod apps;
mod ax;
mod cf;
mod clipboard;
pub mod device;
mod frontmost;
mod input;
pub mod login_item;
pub mod main_loop;
mod notifications;
mod permissions;
mod power;
mod preferences;
mod secrets;
mod selection;
mod system_events;

pub use accessibility::SystemAccessibilityReader;
pub use apps::SystemAppCatalog;
pub use frontmost::SystemFrontmostAppSource;
pub use input::{SystemEventCounterSource, SystemIdleTimeSource, SystemSecureInputDetector};
pub use permissions::SystemPermissionSource;
pub use power::SystemPowerSource;
pub use preferences::{DefaultsPreferences, Preference};
pub use secrets::KeychainSecretStore;
pub use selection::SystemSelectionSource;
pub use system_events::SystemNotificationSource;
