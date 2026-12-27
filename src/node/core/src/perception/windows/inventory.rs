//! 某一时刻的可见窗口清单：由系统的窗口列表算出可见区域、焦点与必须抹掉的部分。纯计算。

use std::fmt;
use std::ops::RangeInclusive;

use super::privacy::{WindowDecision, WindowExclusionReason, WindowPrivacyPolicy};
use super::region;
use crate::geometry::{DisplayGeometry, Point, Rect};
use crate::platform::{ExcludedWindow, ExclusionPlan, RawWindow, VisibleWindow, WindowListSnapshot};

/// 哪些窗口值得单独成为一个"面"。
#[derive(Clone, Debug, PartialEq)]
pub struct WindowFilter {
    /// 普通窗口所在的层。浮动面板、任务栏、弹出菜单在更高的层，不单独采集。
    pub layers: RangeInclusive<i32>,
    /// 宽或高小于它的窗口不单独采集（工具提示、小浮层），但仍然遮挡下面的窗口。全局坐标的单位，见 [`crate::geometry`]。
    pub minimum_width: f64,
    pub minimum_height: f64,
    /// 整体不透明度低于它的窗口当作不存在：既不采集，也不算遮挡。
    pub minimum_alpha: f64,
    /// 可见比例低于它的窗口不单独采集：只露出一条边的窗口没有可用的内容。
    pub minimum_visible_fraction: f64,
}

impl Default for WindowFilter {
    fn default() -> Self {
        Self {
            layers: 0..=0,
            minimum_width: 120.0,
            minimum_height: 80.0,
            minimum_alpha: 0.5,
            minimum_visible_fraction: 0.05,
        }
    }
}

/// 不低于此不透明度才算"完全不透明"。
const OPAQUE_ALPHA: f64 = 0.99;

/// 一个可见窗口：元数据、层级与可见区域。
#[derive(Clone, PartialEq)]
pub struct WindowInfo {
    pub window_id: u32,
    pub pid: u32,
    pub app_id: Option<String>,
    pub app_name: Option<String>,
    pub title: Option<String>,
    pub frame: Rect,
    pub layer: i32,
    /// 在清单里的前后次序，0 最靠前。
    pub z_order: u32,
    /// 与窗口重叠面积最大的显示器。
    pub display_id: Option<u32>,
    pub is_focused: bool,
    /// 被上层窗口遮挡、被显示器边界裁掉之后剩下的部分。
    pub visible_region: Vec<Rect>,
    /// 可见区域占窗口面积的比例，0–1。
    pub visible_fraction: f64,
}

impl WindowInfo {
    pub fn is_visible_on(&self, display: &DisplayGeometry) -> bool {
        region::intersects(&self.visible_region, &display.bounds)
    }
}

/// 不带应用与标题。
impl fmt::Debug for WindowInfo {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "WindowInfo({}, pid {}, {:?}, focused: {})", self.window_id, self.pid, self.frame, self.is_focused)
    }
}

/// 可见区域是**按窗口几何估算**的：
///
/// - 只有普通层里不透明度足够的窗口算遮挡。系统只给得出窗口的整体不透明度，分不清"不透明的面板"与"铺满全屏的透明浮层"，
///   把后者算作遮挡会让整块屏幕变成不可见。因此落在菜单栏、任务栏、弹出菜单上的文字与点击会归到它们下面的窗口。
/// - 窗口内部的透明部分（圆角、阴影）不考虑。
#[derive(Clone, Debug, PartialEq)]
pub struct WindowInventory {
    /// 从前到后。
    pub windows: Vec<WindowInfo>,
    /// 被排除的窗口在屏幕上的可见区域。只有几何，没有任何应用与标题信息。
    pub excluded_regions: Vec<Rect>,
    /// 屏幕上被排除的窗口，含完全被盖住的。
    pub excluded_windows: Vec<ExcludedWindow>,
    pub displays: Vec<DisplayGeometry>,
    /// 前台应用最靠前的那个窗口被排除了。此时没有焦点窗口，而且原因不是"前台应用没有窗口"：
    /// 交互式读屏据此拒绝读取，而不是改读别的窗口或整块屏幕。
    pub frontmost_window_excluded: bool,
    /// 允许采集的窗口露出来的部分，含小得不单独成为一个面的，从前到后。
    allowed: Vec<VisibleWindow>,
}

impl WindowInventory {
    /// - `frontmost_pid`：前台应用。它最靠前的那个窗口记为焦点窗口——不读控件树时的近似：应用的关键窗口通常就是它最靠前的
    ///   普通窗口。那个窗口被排除时，没有窗口被记为焦点窗口。
    /// - `apps_removed_by_system`：被排除的应用已经由系统从截图里去掉（[`crate::platform::ScreenSource::removes_excluded_apps`]）。
    pub fn build(
        snapshot: &WindowListSnapshot,
        frontmost_pid: Option<u32>,
        filter: &WindowFilter,
        privacy: &WindowPrivacyPolicy,
        apps_removed_by_system: bool,
    ) -> Self {
        let displays = &snapshot.displays;
        let mut inventory = Self {
            windows: Vec::new(),
            excluded_regions: Vec::new(),
            excluded_windows: Vec::new(),
            displays: displays.clone(),
            frontmost_window_excluded: false,
            allowed: Vec::new(),
        };
        let mut occluders: Vec<(Rect, f64)> = Vec::new();
        let mut focus_decided = false;

        for raw in &snapshot.windows {
            if raw.frame.width < 1.0 || raw.frame.height < 1.0 {
                continue;
            }
            if !filter.layers.contains(&raw.layer) || raw.alpha < filter.minimum_alpha {
                if raw.alpha > 0.0 && is_known_excluded(privacy, raw, apps_removed_by_system) {
                    inventory.exclude(raw, &occluders);
                }
                continue;
            }
            let on_screen = region::clip_to_displays(&raw.frame, displays);
            if on_screen.is_empty() {
                occluders.push((raw.frame, raw.alpha));
                continue;
            }
            let is_frontmost = frontmost_pid == Some(raw.pid);
            if privacy.decide(raw) != WindowDecision::Allowed {
                inventory.exclude(raw, &occluders);
                if is_frontmost && !focus_decided {
                    inventory.frontmost_window_excluded = true;
                    focus_decided = true;
                }
                occluders.push((raw.frame, raw.alpha));
                continue;
            }

            let mut visible = on_screen;
            for (occluder, _) in &occluders {
                visible = region::subtract(&visible, occluder);
            }
            occluders.push((raw.frame, raw.alpha));
            if visible.is_empty() {
                continue;
            }
            inventory.allowed.push(VisibleWindow {
                window_id: raw.window_id,
                frame: raw.frame,
                visible_region: visible.clone(),
            });
            let fraction = region::area(&visible) / raw.frame.area();
            if raw.frame.width < filter.minimum_width
                || raw.frame.height < filter.minimum_height
                || fraction < filter.minimum_visible_fraction
            {
                continue;
            }
            let is_focused = is_frontmost && !focus_decided;
            focus_decided |= is_focused;
            inventory.windows.push(WindowInfo {
                window_id: raw.window_id,
                pid: raw.pid,
                app_id: raw.app_id.clone(),
                app_name: raw.app_name.clone(),
                title: raw.title.clone(),
                frame: raw.frame,
                layer: raw.layer,
                z_order: u32::try_from(inventory.windows.len()).unwrap_or(u32::MAX),
                display_id: display_with_largest_overlap(&raw.frame, displays),
                is_focused,
                visible_region: visible,
                visible_fraction: fraction.min(1.0),
            });
        }
        inventory
    }

    /// 记下一个被排除的窗口与它要涂黑的范围。半透明的窗口挡不住下面的内容：只有完全不透明的上层窗口才算遮挡。
    fn exclude(&mut self, raw: &RawWindow, occluders: &[(Rect, f64)]) {
        let mut visible = region::clip_to_displays(&raw.frame, &self.displays);
        for (occluder, _) in occluders.iter().filter(|(_, alpha)| *alpha >= OPAQUE_ALPHA) {
            visible = region::subtract(&visible, occluder);
        }
        self.excluded_regions.extend(visible);
        self.excluded_windows.push(ExcludedWindow { window_id: raw.window_id, frame: raw.frame });
    }

    pub fn focused_window(&self) -> Option<&WindowInfo> {
        self.windows.iter().find(|window| window.is_focused)
    }

    pub fn window(&self, window_id: u32) -> Option<&WindowInfo> {
        self.windows.iter().find(|window| window.window_id == window_id)
    }

    /// 点落在哪个窗口上（用于把点击归到窗口）。在被排除的窗口上、桌面上或屏幕外时没有结果：
    /// 不会归到被排除窗口下面的那个窗口。
    pub fn window_at(&self, point: Point) -> Option<&WindowInfo> {
        self.windows.iter().find(|window| region::contains(&window.visible_region, point))
    }

    pub fn display(&self, display_id: u32) -> Option<&DisplayGeometry> {
        self.displays.iter().find(|display| display.display_id == display_id)
    }

    /// 交给截图的平台实现：哪里不能进入画面，哪些窗口可以。
    pub fn exclusion_plan(&self) -> ExclusionPlan {
        ExclusionPlan { excluded_windows: self.excluded_windows.clone(), allowed: self.allowed.clone() }
    }
}

/// 不在普通层、或半透明的窗口，只有**确认**属于被排除之列才抹掉。判定不了的不算：系统界面里有铺满全屏的透明浮层，
/// 它们的归属常常解析不出来，抹掉它们等于抹掉整块屏幕。
fn is_known_excluded(privacy: &WindowPrivacyPolicy, raw: &RawWindow, apps_removed_by_system: bool) -> bool {
    match privacy.decide(raw) {
        WindowDecision::Excluded(WindowExclusionReason::ExcludedApp) => {
            // 系统按标识去掉应用；只按名字命中的，不能指望它。
            let is_removed_by_id = raw.app_id.as_deref().is_some_and(|id| privacy.excluded_apps.ids.contains(id));
            !(apps_removed_by_system && is_removed_by_id)
        }
        WindowDecision::Excluded(WindowExclusionReason::TitleRule | WindowExclusionReason::PrivateBrowsing) => true,
        WindowDecision::Excluded(WindowExclusionReason::Undetermined) | WindowDecision::Allowed => false,
    }
}

fn display_with_largest_overlap(frame: &Rect, displays: &[DisplayGeometry]) -> Option<u32> {
    displays
        .iter()
        .filter_map(|display| Some((display.display_id, display.bounds.intersection(frame)?.area())))
        .max_by(|a, b| a.1.total_cmp(&b.1))
        .map(|(display_id, _)| display_id)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::perception::privacy::ExcludedApps;
    use crate::perception::windows::WindowPrivacyRule;
    use crate::perception::windows::fixtures::{MAIN, SIDE, VAULT, excluding, inventory, window};

    fn ids(inventory: &WindowInventory) -> Vec<u32> {
        inventory.windows.iter().map(|window| window.window_id).collect()
    }

    fn whole_screen(id: u32) -> RawWindow {
        window(id, MAIN.bounds)
    }

    #[test]
    fn the_lower_window_loses_the_area_the_upper_one_covers() {
        let upper = Rect::new(100.0, 100.0, 400.0, 300.0);
        let list = [window(1, upper), window(2, Rect::new(300.0, 200.0, 400.0, 400.0))];
        let inventory = inventory(&list, None, &excluding([]));
        assert_eq!(ids(&inventory), [1, 2]);
        assert_eq!(inventory.windows[1].z_order, 1);
        assert_eq!(inventory.windows[0].visible_region, [upper]);
        assert_eq!(inventory.windows[0].visible_fraction, 1.0);
        let lower = &inventory.windows[1];
        assert_eq!(region::area(&lower.visible_region), 400.0 * 400.0 - 200.0 * 200.0);
        assert!((lower.visible_fraction - 0.75).abs() < 1e-9);

        let hit = |x, y| inventory.window_at(Point::new(x, y)).map(|window| window.window_id);
        assert_eq!(hit(350.0, 250.0), Some(1));
        assert_eq!(hit(650.0, 550.0), Some(2));
        assert_eq!(hit(50.0, 50.0), None);
        assert_eq!(hit(5000.0, 50.0), None);
    }

    #[test]
    fn other_layers_are_neither_kept_nor_occluding() {
        let list = [
            // 铺满全屏的透明浮层：不能让下面的窗口变成不可见。
            RawWindow { layer: 25, ..whole_screen(9) },
            window(1, Rect::new(100.0, 100.0, 400.0, 300.0)),
            RawWindow { layer: -1, ..whole_screen(8) },
        ];
        let inventory = inventory(&list, None, &excluding([]));
        assert_eq!(ids(&inventory), [1]);
        assert_eq!(inventory.windows[0].visible_fraction, 1.0);
    }

    #[test]
    fn small_windows_occlude_and_nearly_transparent_ones_are_ignored() {
        let list = [
            window(3, Rect::new(100.0, 100.0, 100.0, 40.0)),
            RawWindow { alpha: 0.05, ..whole_screen(4) },
            window(1, Rect::new(100.0, 100.0, 400.0, 300.0)),
        ];
        let inventory = inventory(&list, None, &excluding([]));
        assert_eq!(ids(&inventory), [1]);
        assert_eq!(region::area(&inventory.windows[0].visible_region), 400.0 * 300.0 - 100.0 * 40.0);
        assert_eq!(inventory.window_at(Point::new(150.0, 120.0)), None);
        // 截图的平台实现要把小窗口也画进去：它是允许采集的。
        let plan = inventory.exclusion_plan();
        assert_eq!(plan.allowed.iter().map(|window| window.window_id).collect::<Vec<_>>(), [3, 1]);
        assert!(plan.excluded_windows.is_empty());
    }

    #[test]
    fn windows_showing_only_a_sliver_are_dropped() {
        let list = [window(1, Rect::new(0.0, 0.0, 600.0, 600.0)), window(2, Rect::new(0.0, 0.0, 610.0, 600.0))];
        assert_eq!(ids(&inventory(&list, None, &excluding([]))), [1]);
        let snapshot = WindowListSnapshot { windows: list.to_vec(), displays: vec![MAIN] };
        let lenient = WindowFilter { minimum_visible_fraction: 0.01, ..WindowFilter::default() };
        let kept = WindowInventory::build(&snapshot, None, &lenient, &excluding([]), false);
        assert_eq!(ids(&kept), [1, 2]);
        // 完全被盖住的窗口无论阈值多低都不保留。
        let hidden = [whole_screen(1), window(3, Rect::new(10.0, 10.0, 200.0, 200.0))];
        let snapshot = WindowListSnapshot { windows: hidden.to_vec(), displays: vec![MAIN] };
        let filter = WindowFilter { minimum_visible_fraction: 0.0, ..WindowFilter::default() };
        assert_eq!(ids(&WindowInventory::build(&snapshot, None, &filter, &excluding([]), false)), [1]);
    }

    #[test]
    fn the_part_beyond_every_display_is_not_visible() {
        let partly = inventory(&[window(1, Rect::new(800.0, 600.0, 400.0, 400.0))], None, &excluding([]));
        assert_eq!(partly.windows[0].visible_region, [Rect::new(800.0, 600.0, 200.0, 200.0)]);
        assert_eq!(partly.windows[0].visible_fraction, 0.25);
        let outside = inventory(&[window(2, Rect::new(3000.0, 0.0, 400.0, 400.0))], None, &excluding([]));
        assert!(outside.windows.is_empty());
    }

    #[test]
    fn a_window_belongs_to_the_display_it_overlaps_most_and_is_visible_on_both() {
        // 副屏在主屏左上方：全局坐标为负。
        let left = DisplayGeometry { display_id: 5, bounds: Rect::new(-1600.0, -900.0, 1600.0, 1000.0) };
        let snapshot = WindowListSnapshot {
            windows: vec![
                window(1, Rect::new(900.0, 100.0, 400.0, 300.0)),
                window(2, Rect::new(-300.0, -500.0, 200.0, 200.0)),
                window(3, Rect::new(-50.0, 0.0, 800.0, 90.0)),
            ],
            displays: vec![MAIN, SIDE, left],
        };
        let filter = WindowFilter::default();
        let inventory = WindowInventory::build(&snapshot, None, &filter, &excluding([]), false);
        let displays: Vec<_> = inventory.windows.iter().map(|window| window.display_id).collect();
        assert_eq!(displays, [Some(2), Some(5), Some(1)]);
        let on = |display| {
            let on_display = inventory.windows.iter().filter(|window| window.is_visible_on(display));
            on_display.map(|window| window.window_id).collect::<Vec<_>>()
        };
        assert_eq!(on(&MAIN), [1, 3]);
        assert_eq!(on(&SIDE), [1]);
        assert_eq!(on(&left), [2, 3]);
    }

    #[test]
    fn the_frontmost_apps_topmost_kept_window_is_focused() {
        let of = |pid, window: RawWindow| RawWindow { pid, ..window };
        let mut list = [
            of(200, window(1, Rect::new(0.0, 0.0, 300.0, 300.0))),
            // 前台应用的小浮层不算焦点窗口。
            of(100, window(2, Rect::new(400.0, 0.0, 60.0, 30.0))),
            of(100, window(3, Rect::new(400.0, 100.0, 300.0, 300.0))),
            of(100, window(4, Rect::new(400.0, 450.0, 300.0, 300.0))),
        ];
        let focused = |pid| inventory(&list, pid, &excluding([])).focused_window().map(|window| window.window_id);
        assert_eq!(focused(Some(100)), Some(3));
        assert_eq!(focused(None), None);
        assert_eq!(focused(Some(999)), None);

        // 用户正在看的那个窗口被排除了：同一个应用后面的窗口不能顶替它。
        let rule = WindowPrivacyRule { app_id: None, title_contains: "secret".into() };
        let policy = WindowPrivacyPolicy { rules: vec![rule], ..excluding([]) };
        list[2].title = Some("Secret plan".into());
        let inventory = inventory(&list, Some(100), &policy);
        assert_eq!((ids(&inventory), inventory.focused_window()), (vec![1, 4], None));
        assert!(inventory.frontmost_window_excluded);
    }

    #[test]
    fn an_excluded_window_leaves_only_its_visible_region_and_still_occludes() {
        let vault = RawWindow {
            pid: 300,
            app_id: Some(VAULT.into()),
            title: Some("Vault".into()),
            ..window(2, Rect::new(300.0, 200.0, 400.0, 400.0))
        };
        let list = [window(1, Rect::new(100.0, 100.0, 300.0, 300.0)), vault, whole_screen(3)];
        let inventory = inventory(&list, Some(300), &excluding([VAULT]));
        assert_eq!(ids(&inventory), [1, 3]);
        assert_eq!(inventory.excluded_windows.len(), 1);
        // 自己的范围减去盖在它上面的窗口。
        assert_eq!(region::area(&inventory.excluded_regions), 400.0 * 400.0 - 100.0 * 200.0);
        // 点在被排除的窗口上：不归给它下面的窗口。
        assert_eq!(inventory.window_at(Point::new(600.0, 500.0)), None);
        assert_eq!(inventory.window_at(Point::new(350.0, 250.0)).map(|window| window.window_id), Some(1));
        // 前台应用最靠前的窗口被排除：不把焦点让给后面的窗口。
        assert_eq!(inventory.focused_window(), None);
        assert!(inventory.frontmost_window_excluded);
        assert!(inventory.exclusion_plan().allowed.iter().all(|window| window.window_id != 2));
    }

    #[test]
    fn small_and_partly_covered_excluded_windows_are_fully_blacked_out() {
        let vault = |rect| RawWindow { app_id: Some(VAULT.into()), ..window(1, rect) };
        let small = Rect::new(10.0, 10.0, 50.0, 20.0);
        let tiny = inventory(&[vault(small)], None, &excluding([VAULT]));
        assert!(tiny.windows.is_empty());
        assert_eq!(tiny.excluded_regions, [small]);

        // 半透明的窗口挡不住它。对普通窗口而言，半透明的窗口仍算遮挡。
        let translucent = RawWindow { alpha: 0.7, ..window(2, Rect::new(0.0, 0.0, 400.0, 400.0)) };
        let below = Rect::new(200.0, 200.0, 400.0, 400.0);
        let covered = inventory(&[translucent, vault(below), whole_screen(3)], None, &excluding([VAULT]));
        assert_eq!(covered.excluded_regions, [below]);
        assert!(!region::contains(&covered.windows[1].visible_region, Point::new(100.0, 100.0)));
    }

    /// 盖住它的窗口可能背景透明，清单里看不出来：截图的平台实现仍然要知道它在那里。
    #[test]
    fn excluded_windows_are_kept_out_of_the_picture_even_when_completely_covered() {
        let below = Rect::new(200.0, 200.0, 300.0, 300.0);
        let vault = RawWindow { app_id: Some(VAULT.into()), ..window(2, below) };
        let inventory = inventory(&[whole_screen(1), vault], None, &excluding([VAULT]));
        assert!(inventory.excluded_regions.is_empty());
        let expected = [ExcludedWindow { window_id: 2, frame: below }];
        assert_eq!(inventory.exclusion_plan().excluded_windows, expected);
    }

    #[test]
    fn a_window_whose_owner_cannot_be_resolved_is_excluded() {
        let unknown = Rect::new(0.0, 0.0, 400.0, 400.0);
        let list = [
            RawWindow { is_owner_known: false, app_id: None, ..window(1, unknown) },
            window(2, Rect::new(500.0, 0.0, 400.0, 400.0)),
        ];
        let inventory = inventory(&list, None, &excluding([]));
        assert_eq!(ids(&inventory), [2]);
        assert_eq!(inventory.excluded_regions, [unknown]);
    }

    /// 平台没有系统级排除时（Windows），密码管理器的置顶小窗与 Amai 自己的助手面板不在普通层，也必须抹掉。
    #[test]
    fn floating_windows_of_excluded_apps_are_blacked_out_unless_the_system_already_removed_them() {
        let panel = Rect::new(200.0, 100.0, 300.0, 60.0);
        let floating = |layer, alpha, app: Option<&str>| {
            [
                RawWindow {
                    layer,
                    alpha,
                    app_id: app.map(Into::into),
                    is_owner_known: app.is_some(),
                    ..window(7, panel)
                },
                whole_screen(1),
            ]
        };
        let regions = |list: &[RawWindow], removed| {
            let snapshot = WindowListSnapshot { windows: list.to_vec(), displays: vec![MAIN] };
            let filter = WindowFilter::default();
            WindowInventory::build(&snapshot, None, &filter, &excluding([VAULT]), removed).excluded_regions
        };
        assert_eq!(regions(&floating(3, 1.0, Some(VAULT)), false), [panel]);
        assert_eq!(regions(&floating(0, 0.3, Some(VAULT)), false), [panel]);
        assert!(regions(&floating(3, 1.0, Some(VAULT)), true).is_empty());
        // 完全透明的窗口什么也没有画。
        assert!(regions(&floating(3, 0.0, Some(VAULT)), false).is_empty());
        // 归属不明的系统浮层、别的应用的面板不抹。
        assert!(regions(&floating(25, 1.0, None), false).is_empty());
        assert!(regions(&floating(3, 1.0, Some("com.example.palette")), false).is_empty());
        // 普通层上的窗口不受影响：系统去掉的是应用，不是按标题规则排除的窗口。
        assert_eq!(regions(&floating(0, 1.0, Some(VAULT)), true), [panel]);
    }

    #[test]
    fn debug_output_has_no_titles_or_app_names() {
        let policy = WindowPrivacyPolicy { excluded_apps: ExcludedApps::default(), ..excluding([]) };
        let list = [RawWindow { title: Some("机密标题".into()), ..window(1, Rect::new(0.0, 0.0, 400.0, 300.0)) }];
        let printed = format!("{:?}", inventory(&list, None, &policy));
        assert!(!printed.contains("机密") && !printed.contains("Editor"), "{printed}");
    }
}
