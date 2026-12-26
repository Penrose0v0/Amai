//! macOS 适配：ScreenCaptureKit、Vision、辅助功能、AVFoundation 等（objc2）。

mod frames;
mod images;
mod pixels;
mod screen;
mod vision;
mod windows;

pub use frames::HevcFrameCodec;
pub use images::HeicEncoder;
pub use screen::ScreenCaptureKitSource;
pub use vision::VisionTextRecognizer;
pub use windows::SystemWindowListSource;
