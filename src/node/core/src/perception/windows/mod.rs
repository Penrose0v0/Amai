//! 逐个窗口的采集：屏幕上有哪些窗口、哪些必须抹掉、各自露出来的画面、这一次要不要重新提取。
//!
//! 窗口的画面从整块显示器的截图里按可见区域裁出，不单独截图：被遮挡的部分因此不会进入窗口图像——用户当时也没有看到它。

mod accessibility;
mod changes;
mod exclusion;
mod image;
mod inventory;
mod privacy;
mod private;
mod region;

pub use accessibility::{AccessibilityStats, TreeRequest, WindowTrees};
pub use changes::{
    AxChanges, AxPlan, AxReadBudget, ChangeLimits, RedoReason, ResultPlan, WindowObservation, WindowResults,
};
pub use exclusion::{RedactedDisplay, RedactedScreens, WindowExclusionPass};
pub use image::{DisplayMapping, PixelRect, PixelView, WindowImage, crop_window, downscaled};
pub use inventory::{WindowFilter, WindowInfo, WindowInventory};
pub use privacy::{PrivateBrowsing, WindowDecision, WindowExclusionReason, WindowPrivacyPolicy, WindowPrivacyRule};
pub use private::PrivateWindows;

#[cfg(test)]
pub(crate) mod fixtures;
