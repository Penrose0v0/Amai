//! 任务栏的图标：按任务栏的深浅着色，按系统的图标大小缩放。

use tauri::image::Image;
use tauri::tray::TrayIcon;
use windows::Win32::System::Threading::GetCurrentThreadId;
use windows::Win32::UI::HiDpi::{GetDpiForSystem, GetSystemMetricsForDpi};
use windows::Win32::UI::WindowsAndMessaging::{
    GUI_INMENUMODE, GUI_POPUPMENUMODE, GUITHREADINFO, GetGUIThreadInfo, SM_CXSMICON,
};

use super::model::Icon;

/// 任务栏的样子，变了就要重新画。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Look {
    is_light: bool,
    /// 图标的边长（像素）。
    side: usize,
}

impl Look {
    pub fn current() -> Self {
        // SAFETY: 没有调用条件。
        let side = unsafe { GetSystemMetricsForDpi(SM_CXSMICON, GetDpiForSystem()) };
        Self { is_light: crate::win32::is_taskbar_light(), side: usize::try_from(side).unwrap_or(16).clamp(16, 256) }
    }
}

/// 这个线程上有没有菜单正开着。菜单打开期间消息照常分发，更新会在这中间到来；此时换掉它，系统会销毁正在显示的那个。
pub(super) fn is_menu_open(_: &TrayIcon) -> bool {
    let mut info = GUITHREADINFO { cbSize: size_of::<GUITHREADINFO>() as u32, ..Default::default() };
    // SAFETY: `info` 可写，大小已经填好；0 表示前台线程，所以给出自己的线程编号。
    let read = unsafe { GetGUIThreadInfo(GetCurrentThreadId(), &mut info) };
    read.is_ok() && info.flags.0 & (GUI_INMENUMODE | GUI_POPUPMENUMODE).0 != 0
}

pub(super) fn set_icon(tray: &TrayIcon, look: super::Look, description: String) -> tauri::Result<()> {
    let side = look.system.side;
    let color = match (look.has_update, look.system.is_light) {
        // 系统的强调蓝在深浅两种底上的取值。
        (true, true) => [0x00, 0x78, 0xD4],
        (true, false) => [0x4C, 0xC2, 0xFF],
        (false, true) => [0x00, 0x00, 0x00],
        (false, false) => [0xFF, 0xFF, 0xFF],
    };
    let pixels = resample(&shape(look.icon)?, side)
        .into_iter()
        .flat_map(|alpha| [color[0], color[1], color[2], alpha])
        .collect();
    let side = side as u32;
    tray.set_icon(Some(Image::new_owned(pixels, side, side)))?;
    tray.set_tooltip(Some(description))
}

/// 形状的不透明度，[`SHAPE_SIDE`] 见方。四周的留白是给菜单栏的，任务栏的图标自己留，这里裁掉。
fn shape(icon: Icon) -> tauri::Result<Vec<u8>> {
    const PADDING: usize = 2;
    let png: &[u8] = match icon {
        Icon::Recording => include_bytes!("../../icons/tray/recording@2x.png"),
        Icon::Paused => include_bytes!("../../icons/tray/paused@2x.png"),
        Icon::Warning => include_bytes!("../../icons/tray/warning@2x.png"),
    };
    let image = Image::from_bytes(png)?;
    let width = image.width() as usize;
    let rows = image.rgba().chunks_exact(width * 4).skip(PADDING).take(SHAPE_SIDE);
    Ok(rows
        .flat_map(|row| row.as_chunks::<4>().0.iter().skip(PADDING).take(SHAPE_SIDE).map(|pixel| pixel[3]))
        .collect())
}

const SHAPE_SIDE: usize = 32;

/// 缩放到 `side` 见方：每个像素取它盖住的那一块的平均。
fn resample(shape: &[u8], side: usize) -> Vec<u8> {
    let scale = SHAPE_SIDE as f64 / side as f64;
    // 第 `index` 个目标像素盖住哪些源像素、各占多少。
    let covered = |index: usize| {
        let (start, end) = (index as f64 * scale, (index + 1) as f64 * scale);
        (start as usize..SHAPE_SIDE.min(end.ceil() as usize))
            .map(move |source| (source, (end.min((source + 1) as f64) - start.max(source as f64)).max(0.0)))
    };
    let mut pixels = Vec::with_capacity(side * side);
    for y in 0..side {
        for x in 0..side {
            let sum: f64 = covered(y)
                .flat_map(|(row, height)| covered(x).map(move |(column, width)| (row, column, height * width)))
                .map(|(row, column, area)| f64::from(shape[row * SHAPE_SIDE + column]) * area)
                .sum();
            pixels.push((sum / (scale * scale)).round() as u8);
        }
    }
    pixels
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shapes_keep_their_weight_at_every_size() {
        for icon in [Icon::Recording, Icon::Paused, Icon::Warning] {
            let shape = shape(icon).unwrap();
            assert_eq!(shape.len(), SHAPE_SIDE * SHAPE_SIDE);
            let mean = |pixels: &[u8]| pixels.iter().map(|&p| f64::from(p)).sum::<f64>() / pixels.len() as f64;
            assert!(mean(&shape) > 10.0, "{icon:?} is empty");
            for side in [16, 20, 24, 32, 40, 48] {
                let scaled = resample(&shape, side);
                assert_eq!(scaled.len(), side * side);
                assert!((mean(&scaled) - mean(&shape)).abs() < 1.0, "{icon:?} at {side}");
            }
            assert_eq!(resample(&shape, SHAPE_SIDE), shape);
        }
    }
}
