//! Windows 适配：Windows.Graphics.Capture、Windows.Media.Ocr、UI Automation、Raw Input 等。

mod apartment;
mod d3d;
pub mod images;
pub mod ocr;
pub mod screen;
#[expect(clippy::module_inception, reason = "这里的 windows 是屏幕上的窗口")]
pub mod windows;
mod worker;
