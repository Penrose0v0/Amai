//! Windows：记住窗口的位置。macOS 由系统按名字记。

use std::fs;
use std::path::Path;

use serde::{Deserialize, Serialize};
use windows::Win32::Foundation::{HWND, RECT};
use windows::Win32::Graphics::Gdi::{MONITOR_DEFAULTTONULL, MonitorFromRect};
use windows::Win32::UI::WindowsAndMessaging::{
    GetWindowPlacement, SW_HIDE, SW_SHOWMAXIMIZED, SetWindowPlacement, WINDOWPLACEMENT, WPF_RESTORETOMAXIMIZED,
};
use windows::core::Result;

/// 没有最大化时的矩形，以及现在是不是最大化。坐标的含义由系统定义，原样存取。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Placement {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
    pub is_maximized: bool,
}

impl Placement {
    pub fn read(file: &Path) -> Option<Self> {
        serde_json::from_slice(&fs::read(file).ok()?).ok()
    }

    /// 窗口现在的位置写进文件。写不进去只是下次回到缺省的位置，不影响使用。
    pub fn remember(window: HWND, file: &Path) {
        let written = Self::of(window)
            .map_err(std::io::Error::from)
            .and_then(|placement| fs::write(file, serde_json::to_vec(&placement)?));
        if let Err(error) = written {
            tracing::warn!(%error, "a window position was not saved");
        }
    }

    fn of(window: HWND) -> Result<Self> {
        let mut placement = empty();
        // SAFETY: `placement` 可写，大小已经填好；窗口不在时调用只是失败。
        unsafe { GetWindowPlacement(window, &mut placement) }?;
        let RECT { left, top, right, bottom } = placement.rcNormalPosition;
        // 最小化着的窗口，恢复之后可能是最大化。
        let is_maximized =
            placement.showCmd == SW_SHOWMAXIMIZED.0 as u32 || placement.flags.contains(WPF_RESTORETOMAXIMIZED);
        Ok(Self { left, top, right, bottom, is_maximized })
    }

    /// 还在某一块显示器上。
    pub fn is_on_screen(&self) -> bool {
        // SAFETY: 矩形在调用期间有效。
        !unsafe { MonitorFromRect(&self.rect(), MONITOR_DEFAULTTONULL) }.is_invalid()
    }

    /// 放到这个位置，窗口仍然不显示。已经不在任何显示器上的，系统会挪到看得见的地方。
    pub fn apply(&self, window: HWND) -> Result<()> {
        let placement = WINDOWPLACEMENT { showCmd: SW_HIDE.0 as u32, rcNormalPosition: self.rect(), ..empty() };
        // 第一次可能换到了缩放不同的显示器，窗口会跟着改大小；已经在那块显示器上之后再放一次，才是原来的大小。
        for _ in 0..2 {
            // SAFETY: 结构体的大小已经填好；窗口不在时调用只是失败。
            unsafe { SetWindowPlacement(window, &placement) }?;
        }
        Ok(())
    }

    fn rect(&self) -> RECT {
        let Self { left, top, right, bottom, .. } = *self;
        RECT { left, top, right, bottom }
    }
}

fn empty() -> WINDOWPLACEMENT {
    WINDOWPLACEMENT { length: size_of::<WINDOWPLACEMENT>() as u32, ..Default::default() }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_position_survives_a_file_and_a_damaged_file_is_ignored() {
        let directory = tempfile::tempdir().unwrap();
        let file = directory.path().join("window.json");
        assert_eq!(Placement::read(&file), None);
        let placement = Placement { left: -10, top: 20, right: 900, bottom: 700, is_maximized: true };
        fs::write(&file, serde_json::to_vec(&placement).unwrap()).unwrap();
        assert_eq!(Placement::read(&file), Some(placement));
        fs::write(&file, b"{").unwrap();
        assert_eq!(Placement::read(&file), None);
    }

    #[test]
    fn a_position_on_a_missing_display_is_noticed() {
        let far = Placement { left: 900_000, top: 0, right: 900_100, bottom: 100, is_maximized: false };
        assert!(!far.is_on_screen());
    }
}
