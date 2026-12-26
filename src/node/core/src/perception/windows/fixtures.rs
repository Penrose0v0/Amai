//! 合成的窗口与屏幕，供采集侧的测试共用。

use std::collections::HashMap;
use std::sync::{Arc, Mutex, mpsc};
use std::time::Duration;

use super::{PixelRect, WindowFilter, WindowInventory, WindowPrivacyPolicy};
use crate::capture::{AxCapture, AxNode, AxSnapshot};
use crate::clock::ManualClock;
use crate::geometry::{DisplayGeometry, Rect};
use crate::image::PixelImage;
use crate::perception::privacy::ExcludedApps;
use crate::platform::{AccessibilityReader, AxReadLimits, AxTarget, RawWindow, WindowListSnapshot};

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

// MARK: 控件树

/// 只有窗口自己的控件树。
pub(crate) fn tree(title: &str) -> AxSnapshot {
    let window = AxNode {
        platform_role: "AXWindow".into(),
        editable: None,
        title: Some(title.into()).filter(|title: &String| !title.is_empty()),
        value: None,
        description: None,
        frame: None,
        depth: 0,
        child_count: 0,
        is_focused: false,
    };
    AxSnapshot { nodes: vec![window], ..Default::default() }
}

/// 每个窗口给出什么由测试定；没有定的窗口标题与清单里的相同。
pub(crate) struct FakeTrees {
    /// 每次读取用掉的时间算在它上面。
    pub clock: Arc<ManualClock>,
    cost: Mutex<Duration>,
    answers: Mutex<HashMap<u32, AxCapture>>,
    reads: Mutex<Vec<u32>>,
    hangs: Mutex<Option<(u32, mpsc::Receiver<()>)>>,
}

impl Default for FakeTrees {
    fn default() -> Self {
        let clock = Arc::new(ManualClock::new("2025-10-09T08:53:20Z".parse().unwrap()));
        Self {
            clock,
            cost: Mutex::default(),
            answers: Mutex::default(),
            reads: Mutex::default(),
            hangs: Mutex::default(),
        }
    }
}

impl FakeTrees {
    pub fn set(&self, window_id: u32, answer: AxCapture) {
        self.answers.lock().unwrap().insert(window_id, answer);
    }

    pub fn set_cost(&self, cost: Duration) {
        *self.cost.lock().unwrap() = cost;
    }

    /// 下一次读这个窗口时没有回应，直到放开返回值。
    pub fn hang(&self, window_id: u32) -> mpsc::Sender<()> {
        let (release, released) = mpsc::channel();
        *self.hangs.lock().unwrap() = Some((window_id, released));
        release
    }

    pub fn has_reads(&self) -> bool {
        !self.reads.lock().unwrap().is_empty()
    }

    /// 取走到现在为止读过的窗口，按读的顺序。
    pub fn take_reads(&self) -> Vec<u32> {
        std::mem::take(&mut self.reads.lock().unwrap())
    }
}

impl AccessibilityReader for FakeTrees {
    fn read(&self, target: &AxTarget, _: &AxReadLimits) -> AxCapture {
        self.reads.lock().unwrap().push(target.window_id);
        let hang = self.hangs.lock().unwrap().take_if(|(window_id, _)| *window_id == target.window_id);
        if let Some((_, released)) = hang {
            let _ = released.recv();
        }
        let cost = *self.cost.lock().unwrap();
        self.clock.advance(cost);
        let answer = self.answers.lock().unwrap().get(&target.window_id).cloned();
        let answer = answer.unwrap_or_else(|| Ok(tree(target.title.as_deref().unwrap_or_default())));
        answer.map(|snapshot| AxSnapshot { elapsed_ms: cost.as_millis() as u32, ..snapshot })
    }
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
