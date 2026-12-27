//! 交给 Agent 的截图，以及截它们的时候屏幕上有什么。Agent 说"点这张图的 (x, y)"时，据此换算位置、判断画面是不是还一样。

use std::collections::VecDeque;
use std::time::Duration;

use crate::geometry::{DisplayGeometry, Point};
use crate::platform::RawWindow;

#[derive(Clone)]
pub(super) struct TakenScreenshot {
    pub id: String,
    /// 交出去的图的大小（像素）。
    pub width: u32,
    pub height: u32,
    pub display: DisplayGeometry,
    /// 截图时前台应用（不算 Amai 自己）的进程。
    pub front_pid: Option<u32>,
    /// 截图**之前**的窗口，从前到后，不含 Amai 自己的：之后才出现的窗口画面里没有，也就不会被当成"没变"。
    pub windows: Vec<RawWindow>,
    /// 单调时钟的读数。
    pub taken_at: u64,
}

impl TakenScreenshot {
    /// 图上一个像素的中心在屏幕上的位置（全局坐标）。不在图里时为 `None`。
    pub fn point(&self, x: i32, y: i32) -> Option<Point> {
        let inside = |value: i32, size: u32| u32::try_from(value).ok().filter(|value| *value < size).map(f64::from);
        let (x, y) = (inside(x, self.width)?, inside(y, self.height)?);
        let bounds = &self.display.bounds;
        Some(Point::new(
            bounds.x + (x + 0.5) * bounds.width / f64::from(self.width),
            bounds.y + (y + 0.5) * bounds.height / f64::from(self.height),
        ))
    }
}

/// 最近的几张截图。只在内存里，过一会儿就不认了。
#[derive(Default)]
pub(super) struct ScreenshotLedger(VecDeque<TakenScreenshot>);

impl ScreenshotLedger {
    pub const LIFETIME: Duration = Duration::from_secs(300);
    pub const CAPACITY: usize = 8;

    pub fn add(&mut self, screenshot: TakenScreenshot) {
        if self.0.len() == Self::CAPACITY {
            self.0.pop_front();
        }
        self.0.push_back(screenshot);
    }

    pub fn find(&self, id: &str, now: u64) -> Option<TakenScreenshot> {
        let is_recent = |taken: u64| Duration::from_nanos(now.saturating_sub(taken)) <= Self::LIFETIME;
        self.0.iter().find(|taken| taken.id == id && is_recent(taken.taken_at)).cloned()
    }
}

/// 屏幕上一个位置从上到下叠着哪些窗口，直到第一个挡住下面的普通窗口为止。
///
/// 浮层（菜单、菜单栏、别的应用铺满屏幕的透明层）在更高的层，不当作"挡住了"：只看最上面一个，下面的窗口换了也看不出来。
pub(super) fn stack_at(point: Point, windows: &[RawWindow]) -> Vec<&RawWindow> {
    let mut stack = Vec::new();
    for window in windows.iter().filter(|window| window.alpha > 0.0 && window.frame.contains(point)) {
        stack.push(window);
        if window.layer <= 0 && window.alpha >= 0.99 {
            break;
        }
    }
    stack
}

/// 两次看到的是不是同样的窗口、在同样的位置。
pub(super) fn is_same_stack(a: &[&RawWindow], b: &[&RawWindow]) -> bool {
    let place = |window: &&RawWindow| (window.window_id, window.frame);
    a.iter().map(place).eq(b.iter().map(place))
}

/// 应用最靠前的普通窗口。键盘输入到它那里。
pub(super) fn front_window(pid: u32, windows: &[RawWindow]) -> Option<&RawWindow> {
    windows.iter().find(|window| window.pid == pid && window.layer == 0 && window.alpha > 0.0)
}
