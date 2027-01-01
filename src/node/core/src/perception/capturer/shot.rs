//! 一次截图涂黑之后的处理：写进原始缓冲的整屏画面，与逐个窗口的画面。

use std::collections::HashSet;

use uuid::Uuid;

use super::Attempt;
use crate::capture::{AccessibilityExtraction, CaptureTrigger, CapturedDisplay, TriggerKind};
use crate::image::PixelImage;
use crate::perception::extraction::PendingWindow;
use crate::perception::fingerprint::ScreenFingerprint;
use crate::perception::windows::{
    DisplayMapping, PixelView, WindowExclusionPass, WindowInventory, crop_window, downscaled,
};
use crate::platform::{FrontmostApp, ScreenCapture, WindowListSnapshot};
use crate::rules::ExactSecrets;

/// 涂黑、裁剪之后的一次截图，还没有写入。
pub(super) struct Shot {
    pub idle_seconds: f64,
    pub key_idle_seconds: Option<f64>,
    pub frontmost: Option<FrontmostApp>,
    pub window_title: Option<String>,
    pub focus_display_id: Option<u32>,
    pub screens: Vec<Screen>,
    pub displays: Vec<CapturedDisplay>,
    pub windows: Vec<PendingWindow>,
    pub excluded_window_count: u32,
}

/// 一块显示器的画面，已经涂黑，缩小到原始缓冲的尺寸。
#[derive(Clone)]
pub(super) struct Screen {
    pub display_id: u32,
    pub image: PixelImage,
    pub fingerprint: ScreenFingerprint,
}

/// 截图里要用重计算取出的部分。
pub(super) struct Prepared {
    /// 截图之前的清单。
    pub inventory: WindowInventory,
    pub screens: Vec<Screen>,
    pub displays: Vec<CapturedDisplay>,
    pub windows: Vec<PendingWindow>,
    pub discarded: u32,
}

impl Prepared {
    /// 一次最多处理这么多个窗口，从最前面的开始。防的是失控，平时到不了。
    const MAX_WINDOWS: usize = 24;

    pub fn new(
        pass: WindowExclusionPass,
        captured: ScreenCapture,
        after: &WindowListSnapshot,
        target_height: u32,
    ) -> Self {
        let redacted = pass.redact(captured, after);
        let mut discarded = redacted.discarded;
        let mut screens = Vec::new();
        // 识别用的画面：涂黑之后、缩小之前。
        let mut sources = Vec::new();
        for display in redacted.displays {
            let Ok(image) = downscaled(&display.image, target_height) else {
                discarded += 1;
                continue;
            };
            let fingerprint = ScreenFingerprint::of(&PixelView::whole(image.clone()));
            screens.push(Screen { display_id: display.display_id, image, fingerprint });
            sources.extend(display.mapping.map(|mapping| (display.image, mapping)));
        }
        let displays = sources.iter().map(|(_, mapping)| CapturedDisplay {
            display_id: mapping.display.display_id,
            bounds: mapping.display.bounds,
            pixel_width: mapping.pixel_width,
            pixel_height: mapping.pixel_height,
        });
        let windows = redacted.windows.into_iter().take(Self::MAX_WINDOWS).filter_map(|info| {
            let is_source = |mapping: &DisplayMapping| Some(mapping.display.display_id) == info.display_id;
            let (image, mapping) = sources.iter().find(|(_, mapping)| is_source(mapping))?;
            let crop = crop_window(&info, image, mapping)?;
            Some(PendingWindow {
                info,
                surface_id: Uuid::new_v4(),
                fingerprint: ScreenFingerprint::of(&crop.view),
                image: Some(crop.view),
                coverage: crop.coverage,
                accessibility: AccessibilityExtraction::Skipped("none".into()),
                known_secrets: ExactSecrets::default(),
            })
        });
        let (displays, windows) = (displays.collect(), windows.collect());
        Self { inventory: pass.inventory, screens, displays, windows, discarded }
    }
}

/// 引起这次采集的操作落在哪些窗口上：点击与滚动看位置，输入算在焦点窗口上。
pub(super) fn windows_with_events(inventory: &WindowInventory, attempt: &Attempt) -> HashSet<u32> {
    let CaptureTrigger { kind, detail } = &attempt.trigger;
    let typing = TriggerKind::TypingPause;
    let is_typing = *kind == typing || detail.as_deref().is_some_and(|detail| detail.contains(typing.as_str()));
    let at_pointer = attempt.pointer_locations.iter().filter_map(|location| inventory.window_at(*location));
    let focused = inventory.focused_window().filter(|_| is_typing);
    at_pointer.chain(focused).map(|window| window.window_id).collect()
}
