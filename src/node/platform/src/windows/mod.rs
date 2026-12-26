//! Windows 适配：Windows.Graphics.Capture、Windows.Media.Ocr、UI Automation、Raw Input 等。

mod accessibility;
mod apartment;
mod controls;
mod d3d;
mod engine;
mod frontmost;
mod input;
mod messages;
mod process;
pub mod screen;
mod secure_input;
mod uia;
#[expect(clippy::module_inception, reason = "这里的 windows 是屏幕上的窗口")]
pub mod windows;
mod worker;

pub use accessibility::SystemAccessibilityReader;
pub use frontmost::SystemFrontmostAppSource;
pub use input::{SystemEventCounterSource, SystemIdleTimeSource};
pub use secure_input::SystemSecureInputDetector;
