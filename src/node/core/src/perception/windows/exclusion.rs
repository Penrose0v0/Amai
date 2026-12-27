//! 一次整屏截图的窗口级排除：**取清单 → 截图 → 再取清单 → 涂黑**。
//!
//! 后台采集与交互式读屏共用这一段，两边的判定与涂黑因此不会各走各的。用法固定为两步，中间由调用方截图：
//!
//! 1. [`WindowExclusionPass::begin`]：截图之前的窗口清单。读不到清单就无从确认屏幕上没有需要排除的窗口，不得截图。
//!    截图请求由 [`WindowExclusionPass::capture_request`] 给出。
//! 2. [`WindowExclusionPass::redact`]：截图之后再取一次清单。截图要几十到上百毫秒，这期间才出现、挪了位置，或者换了内容
//!    （浏览器跳到了要排除的网页）的窗口不在第一次的清单里，所以两次的排除区域都涂黑。这一次读不到时必须丢弃截到的画面。

use std::collections::BTreeSet;
use std::sync::Arc;

use super::image::{DisplayMapping, blackout};
use super::inventory::{WindowFilter, WindowInfo, WindowInventory};
use super::privacy::WindowPrivacyPolicy;
use crate::geometry::Rect;
use crate::image::PixelImage;
use crate::platform::{RawWindow, ScreenCapture, ScreenCaptureRequest, WindowListSnapshot};

pub struct WindowExclusionPass {
    /// 截图之前的清单。
    pub inventory: WindowInventory,
    filter: WindowFilter,
    privacy: Arc<WindowPrivacyPolicy>,
    frontmost_pid: Option<u32>,
    apps_removed_by_system: bool,
    excluded_app_ids: BTreeSet<String>,
    /// 截图之前屏幕上有窗口的应用，标识是小写的。
    apps_on_screen: BTreeSet<String>,
}

/// 一块显示器涂黑之后的画面，尺寸与截到的相同。
#[derive(Clone, Debug)]
pub struct RedactedDisplay {
    pub display_id: u32,
    pub image: PixelImage,
    /// 窗口清单里没有这块显示器（且屏幕上没有要涂黑的窗口）时为 `None`。
    pub mapping: Option<DisplayMapping>,
}

#[derive(Clone, Debug, Default)]
pub struct RedactedScreens {
    pub displays: Vec<RedactedDisplay>,
    /// 两次清单都允许采集的窗口，从前到后。只有它们可以单独裁剪、读取。
    pub windows: Vec<WindowInfo>,
    /// 因为无法确认已经涂黑而丢弃的画面数。
    pub discarded: u32,
}

impl WindowExclusionPass {
    /// `apps_removed_by_system` 见 [`crate::platform::ScreenSource::removes_excluded_apps`]。
    pub fn begin(
        before: &WindowListSnapshot,
        frontmost_pid: Option<u32>,
        filter: WindowFilter,
        privacy: Arc<WindowPrivacyPolicy>,
        apps_removed_by_system: bool,
    ) -> Self {
        let inventory = WindowInventory::build(before, frontmost_pid, &filter, &privacy, apps_removed_by_system);
        // 名单里只写了名字的应用，从清单里找出它的标识，一样交给系统去掉。
        let is_excluded = |app_id: &str, name: Option<&str>| privacy.excluded_apps.contains(Some(app_id), name);
        let on_screen = before.windows.iter().filter_map(|window| {
            window.app_id.as_deref().filter(|app_id| is_excluded(app_id, window.app_name.as_deref()))
        });
        let excluded_app_ids = privacy.excluded_apps.ids.iter().chain(on_screen).map(str::to_owned).collect();
        let apps_on_screen =
            before.windows.iter().filter_map(|window| window.app_id.as_deref()).map(str::to_lowercase).collect();
        Self { inventory, filter, privacy, frontmost_pid, apps_removed_by_system, excluded_app_ids, apps_on_screen }
    }

    pub fn capture_request(&self, target_height: u32) -> ScreenCaptureRequest {
        ScreenCaptureRequest {
            excluded_app_ids: self.excluded_app_ids.clone(),
            exclusions: self.inventory.exclusion_plan(),
            target_height,
            frontmost_pid: self.frontmost_pid,
        }
    }

    /// 涂不了的画面不在结果里，绝不退回未涂黑的原图。
    pub fn redact(&self, captured: ScreenCapture, after: &WindowListSnapshot) -> RedactedScreens {
        let now_excluded = self.privacy.excluded_ids(after);
        let is_allowed = |window: &&WindowInfo| !now_excluded.contains(&window.window_id);
        let windows = self.inventory.windows.iter().filter(is_allowed).cloned().collect();
        let appeared = self.appeared_too_late(after);
        let after =
            WindowInventory::build(after, self.frontmost_pid, &self.filter, &self.privacy, self.apps_removed_by_system);
        let excluded = [self.inventory.excluded_regions.as_slice(), &after.excluded_regions, &appeared].concat();
        let mut result = RedactedScreens { windows, ..Default::default() };
        for frame in captured.frames {
            let mut image = frame.image;
            // 第一次清单里没有它（截图时才接上），或两次清单里它的范围不同（截图时换了排列或分辨率）：
            // 画面对应哪一组坐标无从得知。
            let display = self
                .inventory
                .display(frame.display_id)
                .filter(|display| after.display(frame.display_id).is_none_or(|now| now.bounds == display.bounds));
            let mapping = display.map(|display| DisplayMapping::new(*display, &image));
            let redacted = match &mapping {
                Some(mapping) => blackout(&mut image, &excluded, mapping).is_ok(),
                None => excluded.is_empty(),
            };
            if redacted {
                result.displays.push(RedactedDisplay { display_id: frame.display_id, image, mapping });
            } else {
                result.discarded += 1;
            }
        }
        result
    }

    /// 被排除的应用在截图期间才弹出的窗口。
    ///
    /// 由系统去掉应用时，它在系统的名单里才去得掉，而名单只有截图那一刻屏幕上有窗口的应用。平时靠它，
    /// 浮动窗口就不再涂黑（否则下面的内容也没有了）；刚刚才出现的，不知道系统来不来得及，一律涂黑。
    fn appeared_too_late(&self, after: &WindowListSnapshot) -> Vec<Rect> {
        if !self.apps_removed_by_system {
            return Vec::new();
        }
        let is_new = |window: &&RawWindow| {
            let id = window.app_id.as_deref();
            window.alpha > 0.0
                && self.privacy.excluded_apps.contains(id, window.app_name.as_deref())
                && !id.is_some_and(|id| self.apps_on_screen.contains(&id.to_lowercase()))
        };
        after.windows.iter().filter(is_new).map(|window| window.frame).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::geometry::DisplayGeometry;
    use crate::perception::privacy::ExcludedApps;
    use crate::perception::windows::fixtures::{
        BLACK, DESKTOP, MAIN, SECRET, VAULT, canvas, count, excluding, pixel, window,
    };
    use crate::perception::windows::{PixelRect, WindowPrivacyRule};
    use crate::platform::CapturedFrame;

    /// 主屏左上方的显示器：全局坐标为负。
    const LEFT: DisplayGeometry = DisplayGeometry { display_id: 2, bounds: Rect::new(-1600.0, -200.0, 1600.0, 900.0) };

    fn vault(x: f64, y: f64) -> RawWindow {
        RawWindow { app_id: Some(VAULT.into()), ..window(9, Rect::new(x, y, 300.0, 200.0)) }
    }

    fn screen(displays: &[DisplayGeometry], windows: &[RawWindow]) -> WindowListSnapshot {
        WindowListSnapshot { windows: windows.to_vec(), displays: displays.to_vec() }
    }

    fn begin(before: &WindowListSnapshot) -> WindowExclusionPass {
        WindowExclusionPass::begin(before, None, WindowFilter::default(), Arc::new(excluding([VAULT])), false)
    }

    /// 与显示器同样大小的截图，`secrets` 是画着被排除窗口的位置（像素）。
    fn frame(display: &DisplayGeometry, secrets: &[(u32, u32)]) -> CapturedFrame {
        let fills: Vec<_> = secrets.iter().map(|(x, y)| (PixelRect::new(*x, *y, 300, 200), SECRET)).collect();
        let (width, height) = (display.bounds.width as u32, display.bounds.height as u32);
        CapturedFrame { display_id: display.display_id, image: canvas(width, height, &fills) }
    }

    fn capture(frames: Vec<CapturedFrame>) -> ScreenCapture {
        ScreenCapture { frames, focus_display_id: None }
    }

    /// 截图发生在两次清单之间：画面上的窗口可能在前一处、后一处，或（拖动的残影、多块屏先后截取）两处都有。
    #[test]
    fn windows_that_appear_or_move_during_the_capture_are_blacked_out_in_both_places() {
        let cases = [
            (vec![vault(100.0, 100.0)], vec![vault(500.0, 400.0)]),
            (vec![], vec![vault(100.0, 100.0), vault(500.0, 400.0)]),
            (vec![vault(100.0, 100.0), vault(500.0, 400.0)], vec![]),
        ];
        for (before, after) in cases {
            let pass = begin(&screen(&[MAIN], &before));
            let captured = capture(vec![frame(&MAIN, &[(100, 100), (500, 400)])]);
            let redacted = pass.redact(captured, &screen(&[MAIN], &after));
            assert_eq!((redacted.displays.len(), redacted.discarded), (1, 0));
            let image = &redacted.displays[0].image;
            assert_eq!(count(image, SECRET), 0);
            assert_eq!((pixel(image, 250, 200), pixel(image, 650, 500)), (BLACK, BLACK));
            assert_eq!(pixel(image, 450, 350), DESKTOP);
        }
    }

    /// 截图期间网页跳转，标题命中了规则：截到的可能已经是新的网页。
    #[test]
    fn a_window_that_becomes_excluded_during_the_capture_is_treated_as_excluded_throughout() {
        let rule = WindowPrivacyRule { app_id: None, title_contains: "bank".into() };
        let policy = Arc::new(WindowPrivacyPolicy { rules: vec![rule], ..excluding([]) });
        let titled = |title: Option<&str>| {
            let page = RawWindow { title: title.map(Into::into), ..vault(100.0, 100.0) };
            screen(&[MAIN], &[page, window(1, Rect::new(500.0, 400.0, 300.0, 200.0))])
        };
        let ids = |windows: &[WindowInfo]| windows.iter().map(|window| window.window_id).collect::<Vec<_>>();
        for (title, allowed) in [(Some("News"), vec![9, 1]), (Some("My Bank"), vec![1]), (None, vec![1])] {
            let before = titled(Some("News"));
            let pass = WindowExclusionPass::begin(&before, None, WindowFilter::default(), policy.clone(), false);
            assert_eq!(ids(&pass.inventory.windows), [9, 1]);
            let redacted = pass.redact(capture(vec![frame(&MAIN, &[(100, 100)])]), &titled(title));
            assert_eq!(ids(&redacted.windows), allowed);
            assert_eq!(count(&redacted.displays[0].image, SECRET) == 0, allowed.len() == 1);
        }
        // 截图之后才关掉的窗口，截到时是允许的。
        let pass = WindowExclusionPass::begin(&titled(Some("News")), None, WindowFilter::default(), policy, false);
        let redacted = pass.redact(capture(vec![frame(&MAIN, &[(100, 100)])]), &screen(&[MAIN], &[]));
        assert_eq!(ids(&redacted.windows), [9, 1]);
    }

    #[test]
    fn each_display_is_masked_with_its_own_coordinates() {
        // 横跨两块屏的窗口：一半在主屏的左边缘，一半在左屏的右边缘。
        let shared = [vault(-150.0, 300.0)];
        let layout = [MAIN, LEFT];
        let half = |display: &DisplayGeometry, x, y| {
            let (width, height) = (display.bounds.width as u32, display.bounds.height as u32);
            let image = canvas(width, height, &[(PixelRect::new(x, y, 150, 200), SECRET)]);
            CapturedFrame { display_id: display.display_id, image }
        };
        let captured = capture(vec![half(&MAIN, 0, 300), half(&LEFT, 1450, 500)]);
        let redacted = begin(&screen(&layout, &shared)).redact(captured, &screen(&layout, &shared));
        assert_eq!(redacted.displays.len(), 2);
        for display in &redacted.displays {
            assert_eq!(count(&display.image, SECRET), 0);
            // 朝屏幕内的三条边各多涂一个像素。
            assert_eq!(count(&display.image, BLACK), 151 * 202);
        }
    }

    /// 系统按应用去掉窗口，靠的是它自己那一刻的名单：截图期间才弹出浮动窗口的应用可能不在里面。
    #[test]
    fn a_panel_that_an_excluded_app_opens_during_the_capture_is_blacked_out() {
        let panel = RawWindow { layer: 3, ..vault(100.0, 100.0) };
        let small = RawWindow { layer: 3, window_id: 8, frame: Rect::new(600.0, 600.0, 40.0, 40.0), ..panel.clone() };
        let blacked_out = |before: &[RawWindow]| {
            let before = screen(&[MAIN], before);
            let privacy = Arc::new(excluding([VAULT]));
            let pass = WindowExclusionPass::begin(&before, None, WindowFilter::default(), privacy, true);
            let captured = capture(vec![frame(&MAIN, &[(100, 100)])]);
            let redacted = pass.redact(captured, &screen(&[MAIN], &[panel.clone(), small.clone()]));
            count(&redacted.displays[0].image, SECRET) == 0
        };
        assert!(blacked_out(&[]));
        // 早就在屏幕上的由系统去掉，位置上是下面的内容，不涂。
        assert!(!blacked_out(std::slice::from_ref(&small)));
    }

    /// 排除名单里只有名字时，系统的"排除应用"不认得它：普通层之外的小窗也必须抹掉。
    #[test]
    fn floating_windows_of_apps_excluded_by_name_never_reach_the_picture() {
        let policy = Arc::new(WindowPrivacyPolicy {
            excluded_apps: ExcludedApps::new([VAULT], ["Secret Notes"]),
            ..excluding([])
        });
        for app_id in [Some("com.example.notes".to_owned()), None] {
            let panel = RawWindow {
                app_id: app_id.clone(),
                app_name: Some("secret notes".into()),
                layer: 3,
                ..window(9, Rect::new(100.0, 100.0, 300.0, 200.0))
            };
            let list = screen(&[MAIN], &[panel, window(1, MAIN.bounds)]);
            for (before, after) in [(&list, &list), (&screen(&[MAIN], &[]), &list), (&list, &screen(&[MAIN], &[]))] {
                let pass = WindowExclusionPass::begin(before, None, WindowFilter::default(), policy.clone(), true);
                let requested = pass.capture_request(800).excluded_app_ids;
                assert!(requested.contains(VAULT));
                // 截图之前就在屏幕上的，另外交给系统去掉：拖动它时，涂黑的位置可能追不上。
                let is_listed = before == &list && app_id.is_some();
                assert_eq!(requested.contains("com.example.notes"), is_listed);
                let redacted = pass.redact(capture(vec![frame(&MAIN, &[(100, 100)])]), after);
                assert_eq!(count(&redacted.displays[0].image, SECRET), 0);
                assert_eq!(count(&redacted.displays[0].image, BLACK), 302 * 202);
            }
        }
    }

    #[test]
    fn a_display_of_unknown_geometry_is_kept_only_when_nothing_has_to_be_masked() {
        let resized = DisplayGeometry { bounds: Rect::new(0.0, 0.0, 1500.0, 1200.0), ..MAIN };
        let unknown = [(vec![LEFT], vec![MAIN, LEFT]), (vec![MAIN], vec![resized])];
        for (before, after) in unknown {
            let clean = begin(&screen(&before, &[])).redact(capture(vec![frame(&MAIN, &[])]), &screen(&after, &[]));
            assert_eq!((clean.displays.len(), clean.discarded), (1, 0));
            assert!(clean.displays[0].mapping.is_none());

            let present = [vault(100.0, 100.0), vault(-800.0, 100.0)];
            let pass = begin(&screen(&before, &present));
            let masked = pass.redact(capture(vec![frame(&MAIN, &[(100, 100)])]), &screen(&after, &present));
            assert_eq!((masked.displays.len(), masked.discarded), (0, 1));
        }
        // 第二次清单里没有它（截图之后才断开）：第一次的坐标就是截图时的。
        let pass = begin(&screen(&[MAIN, LEFT], &[vault(100.0, 100.0)]));
        let kept = pass.redact(capture(vec![frame(&MAIN, &[(100, 100)])]), &screen(&[LEFT], &[]));
        assert_eq!(count(&kept.displays[0].image, SECRET), 0);
        assert!(kept.displays[0].mapping.is_some());
    }
}
