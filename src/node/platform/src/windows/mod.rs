//! Windows 适配：Windows.Graphics.Capture、Windows.Media.Ocr、UI Automation、Raw Input 等。

mod accessibility;
mod apartment;
mod d3d;
mod engine;
pub mod frames;
pub mod images;
pub mod ocr;
mod process;
pub mod screen;
mod uia;
#[expect(clippy::module_inception, reason = "这里的 windows 是屏幕上的窗口")]
pub mod windows;
mod worker;

pub use accessibility::SystemAccessibilityReader;
