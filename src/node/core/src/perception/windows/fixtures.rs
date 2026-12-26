//! 合成的窗口与屏幕，供采集侧的测试共用。

use super::{PixelRect, WindowFilter, WindowInventory, WindowPrivacyPolicy};
use crate::geometry::{DisplayGeometry, Rect};
use crate::image::PixelImage;
use crate::perception::privacy::ExcludedApps;
use crate::platform::{RawWindow, WindowListSnapshot};

pub(crate) const MAIN: DisplayGeometry = DisplayGeometry { display_id: 1, bounds: Rect::new(0.0, 0.0, 1000.0, 800.0) };
/// 接在主屏右边的第二块屏。
pub(crate) const SIDE: DisplayGeometry =
    DisplayGeometry { display_id: 2, bounds: Rect::new(1000.0, 0.0, 800.0, 600.0) };

/// 测试里被排除的应用。
pub(crate) const VAULT: &str = "com.example.vault";

pub(crate) fn window(window_id: u32, frame: Rect) -> RawWindow {
    RawWindow {
        window_id,
        pid: 100,
        is_owner_known: true,
        app_id: Some("com.example.editor".into()),
        app_name: Some("Editor".into()),
        title: Some("Untitled".into()),
        frame,
        layer: 0,
        alpha: 1.0,
    }
}

pub(crate) fn excluding<const N: usize>(app_ids: [&str; N]) -> WindowPrivacyPolicy {
    WindowPrivacyPolicy {
        excluded_apps: ExcludedApps::new(app_ids, []),
        rules: Vec::new(),
        excludes_private_browsing: true,
    }
}

/// 主屏上的清单。
pub(crate) fn inventory(
    windows: &[RawWindow],
    frontmost_pid: Option<u32>,
    privacy: &WindowPrivacyPolicy,
) -> WindowInventory {
    let snapshot = WindowListSnapshot { windows: windows.to_vec(), displays: vec![MAIN] };
    WindowInventory::build(&snapshot, frontmost_pid, &WindowFilter::default(), privacy, false)
}

// MARK: 画面

/// 颜色：B、G、R。
pub(crate) type Color = [u8; 3];
pub(crate) const BLACK: Color = [0, 0, 0];
pub(crate) const DESKTOP: Color = [120, 80, 40];
pub(crate) const RED: Color = [30, 30, 220];
pub(crate) const GREEN: Color = [60, 200, 30];
/// 只用来画被排除的窗口：在处理过的画面里一个都不该剩下。
pub(crate) const SECRET: Color = [10, 240, 250];

pub(crate) fn fill(image: &mut PixelImage, rect: PixelRect, color: Color) {
    let stride = image.stride();
    let pixels = image.make_mut();
    for y in rect.y..rect.y + rect.height {
        let start = y as usize * stride + rect.x as usize * 4;
        for pixel in pixels[start..start + rect.width as usize * 4].as_chunks_mut::<4>().0 {
            pixel[..3].copy_from_slice(&color);
        }
    }
}

/// 桌面底色上画若干个纯色矩形，后画的在上面。
pub(crate) fn canvas(width: u32, height: u32, fills: &[(PixelRect, Color)]) -> PixelImage {
    let mut image = PixelImage::filled(width, height, DESKTOP);
    for (rect, color) in fills {
        fill(&mut image, *rect, *color);
    }
    image
}

pub(crate) fn pixel(image: &PixelImage, x: u32, y: u32) -> Color {
    let pixel = &image.row(y)[x as usize * 4..][..3];
    [pixel[0], pixel[1], pixel[2]]
}

pub(crate) fn count(image: &PixelImage, color: Color) -> usize {
    (0..image.height())
        .map(|y| image.row(y).as_chunks::<4>().0.iter().filter(|pixel| pixel[..3] == color).count())
        .sum()
}
