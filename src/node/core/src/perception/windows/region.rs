//! 区域：互不重叠的矩形数组。窗口是几十个的量级，用不着扫描线之类的结构。

use crate::geometry::{DisplayGeometry, Point, Rect};

/// 边长小于此值的碎片直接丢弃：浮点误差切出来的细条没有内容。
const MINIMUM_SIDE: f64 = 0.5;

pub(crate) fn area(region: &[Rect]) -> f64 {
    region.iter().map(Rect::area).sum()
}

fn keep(rect: Rect) -> Option<Rect> {
    (rect.width >= MINIMUM_SIDE && rect.height >= MINIMUM_SIDE).then_some(rect)
}

/// 从 `rect` 里挖掉 `hole`：至多四块，上下两条通栏加上洞的左右两侧。
fn subtract_from_rect(rect: &Rect, hole: &Rect) -> impl Iterator<Item = Rect> {
    let (whole, pieces) = match rect.intersection(hole).and_then(keep) {
        None => (Some(*rect), [None; 4]),
        Some(cut) => {
            let (right, bottom) = (rect.max_x(), rect.max_y());
            let pieces = [
                keep(Rect::from_edges(rect.x, rect.y, right, cut.y)),
                keep(Rect::from_edges(rect.x, cut.max_y(), right, bottom)),
                keep(Rect::from_edges(rect.x, cut.y, cut.x, cut.max_y())),
                keep(Rect::from_edges(cut.max_x(), cut.y, right, cut.max_y())),
            ];
            (None, pieces)
        }
    };
    whole.into_iter().chain(pieces.into_iter().flatten())
}

pub(crate) fn subtract(region: &[Rect], hole: &Rect) -> Vec<Rect> {
    region.iter().flat_map(|rect| subtract_from_rect(rect, hole)).collect()
}

pub(crate) fn intersection(region: &[Rect], with: &Rect) -> Vec<Rect> {
    region.iter().filter_map(|piece| piece.intersection(with).and_then(keep)).collect()
}

pub(crate) fn contains(region: &[Rect], point: Point) -> bool {
    region.iter().any(|piece| piece.contains(point))
}

pub(crate) fn intersects(region: &[Rect], rect: &Rect) -> bool {
    region.iter().any(|piece| piece.intersects(rect))
}

/// `rect` 落在各显示器范围内的部分。镜像的显示器互相重叠，重叠的部分只算一次。
pub(crate) fn clip_to_displays(rect: &Rect, displays: &[DisplayGeometry]) -> Vec<Rect> {
    let mut region: Vec<Rect> = Vec::new();
    for display in displays {
        let mut pieces = intersection(&[*rect], &display.bounds);
        for existing in &region {
            pieces = subtract(&pieces, existing);
        }
        region.extend(pieces);
    }
    region
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::perception::windows::fixtures::{MAIN, SIDE};

    #[test]
    fn subtracting_a_hole_leaves_disjoint_pieces_with_the_right_area() {
        let rect = Rect::new(0.0, 0.0, 100.0, 100.0);
        let pieces = subtract(&[rect], &Rect::new(25.0, 25.0, 50.0, 50.0));
        assert_eq!(pieces.len(), 4);
        assert_eq!(area(&pieces), 7500.0);
        for (index, a) in pieces.iter().enumerate() {
            assert!(pieces[index + 1..].iter().all(|b| !a.intersects(b)));
        }
        assert!(!contains(&pieces, Point::new(50.0, 50.0)));
        assert!(contains(&pieces, Point::new(10.0, 50.0)));
    }

    #[test]
    fn holes_that_miss_cover_or_clip_an_edge() {
        let rect = Rect::new(0.0, 0.0, 100.0, 100.0);
        assert_eq!(subtract(&[rect], &Rect::new(200.0, 0.0, 10.0, 10.0)), [rect]);
        assert!(subtract(&[rect], &Rect::new(-10.0, -10.0, 200.0, 200.0)).is_empty());
        let clipped = subtract(&[rect], &Rect::new(60.0, -10.0, 100.0, 200.0));
        assert_eq!(clipped, [Rect::new(0.0, 0.0, 60.0, 100.0)]);
        // 只擦到一条浮点误差宽的边：当作没有遮挡，也不留下细条。
        assert_eq!(subtract(&[rect], &Rect::new(99.9, 0.0, 50.0, 100.0)), [rect]);
    }

    #[test]
    fn clipping_counts_mirrored_displays_once() {
        let rect = Rect::new(900.0, 100.0, 200.0, 100.0);
        assert_eq!(area(&clip_to_displays(&rect, &[MAIN, SIDE])), 20_000.0);
        assert_eq!(area(&clip_to_displays(&rect, &[MAIN, MAIN])), 10_000.0);
        assert!(clip_to_displays(&Rect::new(5000.0, 0.0, 10.0, 10.0), &[MAIN, SIDE]).is_empty());
    }
}
