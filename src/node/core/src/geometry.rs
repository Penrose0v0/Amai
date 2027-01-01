//! 感知用到的几何。
//!
//! **全局坐标**：以主显示器左上角为原点、y 向下，可以为负（别的显示器在左边或上边）。单位由平台决定：
//! macOS 是点（Quartz 全局坐标），Windows 是物理像素（进程必须是 Per-Monitor-V2）。同一平台内窗口、显示器、
//! 辅助功能节点、鼠标位置用同一个坐标系，核心只在它们之间换算，不关心单位。
//!
//! **归一化坐标**（[`UnitRect`]）：相对某个面（显示器、窗口、裁剪图）的 0–1 坐标，原点左上。

use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

impl Point {
    pub const fn new(x: f64, y: f64) -> Self {
        Self { x, y }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    pub const fn new(x: f64, y: f64, width: f64, height: f64) -> Self {
        Self { x, y, width, height }
    }

    pub const fn from_edges(min_x: f64, min_y: f64, max_x: f64, max_y: f64) -> Self {
        Self { x: min_x, y: min_y, width: max_x - min_x, height: max_y - min_y }
    }

    pub const fn max_x(&self) -> f64 {
        self.x + self.width
    }

    pub const fn max_y(&self) -> f64 {
        self.y + self.height
    }

    pub const fn area(&self) -> f64 {
        if self.is_empty() { 0.0 } else { self.width * self.height }
    }

    pub const fn is_empty(&self) -> bool {
        !(self.width > 0.0 && self.height > 0.0)
    }

    pub const fn center(&self) -> Point {
        Point::new(self.x + self.width / 2.0, self.y + self.height / 2.0)
    }

    /// 左、上边算在内，右、下边不算。
    pub fn contains(&self, point: Point) -> bool {
        point.x >= self.x && point.x < self.max_x() && point.y >= self.y && point.y < self.max_y()
    }

    /// 重叠的部分。只有一条边相接、或没有重叠时是 `None`：没有面积的交集没有内容可言。
    pub fn intersection(&self, other: &Rect) -> Option<Rect> {
        let rect = Rect::from_edges(
            self.x.max(other.x),
            self.y.max(other.y),
            self.max_x().min(other.max_x()),
            self.max_y().min(other.max_y()),
        );
        (!rect.is_empty()).then_some(rect)
    }

    pub fn intersects(&self, other: &Rect) -> bool {
        self.intersection(other).is_some()
    }

    /// 四周各扩出（负值为收缩）这么多。
    pub fn outset(&self, dx: f64, dy: f64) -> Rect {
        Rect::new(self.x - dx, self.y - dy, self.width + 2.0 * dx, self.height + 2.0 * dy)
    }

    /// 扩到整数边界：完整包住自己的最小整数矩形。
    pub fn integral(&self) -> Rect {
        Rect::from_edges(self.x.floor(), self.y.floor(), self.max_x().ceil(), self.max_y().ceil())
    }
}

/// 一块显示器在全局坐标里的范围。
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct DisplayGeometry {
    pub display_id: u32,
    pub bounds: Rect,
}

/// 归一化坐标里的矩形（识别出的一行文字、一个控件的位置）。
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct UnitRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl UnitRect {
    pub const fn new(x: f64, y: f64, width: f64, height: f64) -> Self {
        Self { x, y, width, height }
    }

    /// 全局坐标里的 `rect` 相对 `space` 的位置。`space` 没有面积时没有意义，返回 `None`。
    pub fn of(rect: &Rect, space: &Rect) -> Option<Self> {
        if space.is_empty() {
            return None;
        }
        Some(Self {
            x: (rect.x - space.x) / space.width,
            y: (rect.y - space.y) / space.height,
            width: rect.width / space.width,
            height: rect.height / space.height,
        })
    }

    /// 还原成全局坐标。
    pub fn in_space(&self, space: &Rect) -> Rect {
        Rect::new(
            space.x + self.x * space.width,
            space.y + self.y * space.height,
            self.width * space.width,
            self.height * space.height,
        )
    }

    /// 换一个参照范围：例如整屏识别出的行（`from` = 显示器）换成窗口内坐标（`to` = 窗口）。
    pub fn converted(&self, from: &Rect, to: &Rect) -> Option<Self> {
        Self::of(&self.in_space(from), to)
    }

    /// 裁到 0–1 之内（跨出参照范围的行与控件）。本来就在里面的原样返回，不引入舍入误差。
    pub fn clamped(&self) -> Self {
        if self.x >= 0.0 && self.y >= 0.0 && self.x + self.width <= 1.0 && self.y + self.height <= 1.0 {
            return *self;
        }
        let min_x = self.x.clamp(0.0, 1.0);
        let min_y = self.y.clamp(0.0, 1.0);
        let max_x = (self.x + self.width).clamp(0.0, 1.0);
        let max_y = (self.y + self.height).clamp(0.0, 1.0);
        Self { x: min_x, y: min_y, width: max_x - min_x, height: max_y - min_y }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn touching_rects_do_not_intersect() {
        let a = Rect::new(0.0, 0.0, 10.0, 10.0);
        assert_eq!(a.intersection(&Rect::new(10.0, 0.0, 5.0, 5.0)), None);
        assert_eq!(a.intersection(&Rect::new(8.0, 8.0, 5.0, 5.0)), Some(Rect::new(8.0, 8.0, 2.0, 2.0)));
    }

    #[test]
    fn unit_rect_round_trips_through_a_space_with_negative_origin() {
        let space = Rect::new(-541.0, -1440.0, 2560.0, 1440.0);
        let rect = Rect::new(-100.0, -700.0, 300.0, 40.0);
        let unit = UnitRect::of(&rect, &space).unwrap();
        let back = unit.in_space(&space);
        assert!((back.x - rect.x).abs() < 1e-9 && (back.max_y() - rect.max_y()).abs() < 1e-9);
        assert_eq!(UnitRect::of(&rect, &Rect::default()), None);
    }

    #[test]
    fn clamping_keeps_only_the_part_inside() {
        let clamped = UnitRect::new(-0.1, 0.9, 0.3, 0.3).clamped();
        assert!((clamped.width - 0.2).abs() < 1e-12 && (clamped.height - 0.1).abs() < 1e-12);
    }
}
