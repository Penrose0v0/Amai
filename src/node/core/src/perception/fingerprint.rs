//! 判断两帧画面是否是"同一屏"的指纹。
//!
//! 由两部分组成：
//!
//! - **版式**：缩到 9×8 比较相邻明暗（dHash）。光标、时钟不会翻转多少位，切页、滚动会翻转大量位；
//!   但它看不出"版式不变、只换了文字"（聊天、列表、阅读里很常见）。
//! - **细节**：128×128 灰度网格，每格是原图对应区域的平均亮度。换掉一行文字会让这一行经过的几十个格子明显变亮或变暗，
//!   光标闪烁、时钟跳动只影响个位数格子。
//!
//! 每个窗口每一批都要算，所以直接在截图上按行累加，不复制也不缩放图像。常驻 16 KB，克隆只增加引用计数。

use std::collections::HashSet;
use std::ops::Range;
use std::sync::Arc;

use unicode_segmentation::UnicodeSegmentation;

use super::windows::PixelView;

/// 网格边长。
const SIDE: usize = 128;
const LAYOUT_COLUMNS: usize = 9;
const LAYOUT_ROWS: usize = 8;

#[derive(Clone, PartialEq, Eq)]
pub struct ScreenFingerprint {
    layout: u64,
    detail: Arc<[u8]>,
}

impl ScreenFingerprint {
    /// 版式的汉明距离不超过此值视为版式相同。
    pub const SAME_LAYOUT_DISTANCE: u32 = 5;
    /// 一格亮度变化超过此值（0–255）才算这一格变了。
    const CELL_DELTA: u8 = 8;
    /// 变化的格数不超过此值视为同一屏：容纳光标、时钟、小图标的跳动。
    const CHANGED_CELLS: usize = 6;

    pub fn of(view: &PixelView) -> Self {
        let detail = gray_grid(view);
        Self { layout: layout_hash(&detail), detail: detail.into() }
    }

    /// 只在同一个版本里可比较，写进原始缓冲供排查。
    pub fn layout_hash(&self) -> u64 {
        self.layout
    }

    pub fn layout_distance(&self, other: &Self) -> u32 {
        (self.layout ^ other.layout).count_ones()
    }

    fn changed_cells(&self, other: &Self) -> usize {
        self.detail.iter().zip(other.detail.iter()).filter(|(a, b)| a.abs_diff(**b) > Self::CELL_DELTA).count()
    }

    /// 是否同一屏：版式相同，且文字区域没有成片变化。
    pub fn is_same_screen(&self, other: &Self) -> bool {
        self.layout_distance(other) <= Self::SAME_LAYOUT_DISTANCE && self.changed_cells(other) <= Self::CHANGED_CELLS
    }

    /// 细节全部相同、只有版式不同的指纹。
    #[cfg(test)]
    pub(crate) fn layout_only(layout: u64) -> Self {
        Self { layout, detail: vec![0; SIDE * SIDE].into() }
    }
}

impl std::fmt::Debug for ScreenFingerprint {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "ScreenFingerprint({:016x})", self.layout)
    }
}

/// 第 `index` 格对应的行（或列）。图像比网格还小时，相邻的格子共用同一行。
fn cell(index: usize, length: usize) -> Range<usize> {
    let start = index * length / SIDE;
    start..((index + 1) * length / SIDE).max(start + 1)
}

/// 每格的平均亮度。先把一格高的若干行逐列加起来（可以向量化），再横向合并成格。
fn gray_grid(view: &PixelView) -> Vec<u8> {
    /// 16 位累加不溢出的行数。
    const MAX_ROWS: usize = 257;
    let (width, height) = (view.width() as usize, view.height() as usize);
    let mut grid = Vec::with_capacity(SIDE * SIDE);
    let mut columns = vec![0u16; width * 4];
    for cell_y in 0..SIDE {
        columns.fill(0);
        let rows = cell(cell_y, height);
        let step = rows.len().div_ceil(MAX_ROWS);
        let counted = rows.len().div_ceil(step);
        for y in rows.step_by(step) {
            for (start, pixels) in view.spans(y as u32) {
                for (sum, value) in columns[start * 4..].iter_mut().zip(pixels) {
                    *sum += u16::from(*value);
                }
            }
        }
        for cell_x in 0..SIDE {
            let range = cell(cell_x, width);
            let count = (range.len() * counted) as u64;
            let [mut b, mut g, mut r] = [0u32; 3];
            for sums in columns[range.start * 4..range.end * 4].as_chunks::<4>().0 {
                b += u32::from(sums[0]);
                g += u32::from(sums[1]);
                r += u32::from(sums[2]);
            }
            let luma = 29 * u64::from(b) + 150 * u64::from(g) + 77 * u64::from(r);
            grid.push((luma / (256 * count)) as u8);
        }
    }
    grid
}

/// 由网格再平均成 9×8，左边比右边亮的记 1，从最低位开始、先行后列。
///
/// 先取整再比较：大片同色的区域恰好相等，细微的亮度差不会翻转它们。
fn layout_hash(grid: &[u8]) -> u64 {
    let rows_per_cell = SIDE / LAYOUT_ROWS;
    let mut hash = 0;
    for (row, cells) in grid.chunks_exact(SIDE * rows_per_cell).enumerate() {
        let mut sums = [0usize; LAYOUT_COLUMNS];
        for (index, value) in cells.iter().enumerate() {
            // 128 列分成 9 份除不尽：跨在两份之间的一列按重叠的宽度（以 1/9 列为单位）分给两边。
            let (start, end) = (index % SIDE * LAYOUT_COLUMNS, (index % SIDE + 1) * LAYOUT_COLUMNS);
            let first = start / SIDE;
            let split = end.min((first + 1) * SIDE);
            sums[first] += usize::from(*value) * (split - start);
            if split < end {
                sums[first + 1] += usize::from(*value) * (end - split);
            }
        }
        let means = sums.map(|sum| sum / (SIDE * rows_per_cell));
        for (column, pair) in means.windows(2).enumerate() {
            hash |= u64::from(pair[0] > pair[1]) << (row * (LAYOUT_COLUMNS - 1) + column);
        }
    }
    hash
}

// MARK: 文字

/// 一屏文字的各行，用来比较两段屏幕文字（识别出的，或控件树里读到的）是否基本相同。
///
/// 行内的空白折叠后比较；只有一个字符的行多半是图标被认成的，不算。
#[derive(Clone, PartialEq, Eq)]
pub struct ScreenLines(HashSet<String>);

impl ScreenLines {
    pub fn of(text: &str) -> Self {
        let is_newline = |c| matches!(c, '\n'..='\r' | '\u{85}' | '\u{2028}' | '\u{2029}');
        let collapse = |line: &str| line.split_whitespace().collect::<Vec<_>>().join(" ");
        Self(text.split(is_newline).map(collapse).filter(|line| line.graphemes(true).nth(1).is_some()).collect())
    }

    /// 两边共有的行占全部行的比例，0–1。都没有文字时算相同。
    pub fn similarity(&self, other: &Self) -> f64 {
        let shared = self.0.intersection(&other.0).count();
        let all = self.0.len() + other.0.len() - shared;
        if all == 0 { 1.0 } else { shared as f64 / all as f64 }
    }
}

/// 只有行数。
impl std::fmt::Debug for ScreenLines {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "ScreenLines({})", self.0.len())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::geometry::Rect;
    use crate::image::PixelImage;
    use crate::perception::windows::fixtures::{DESKTOP, MAIN, RED, canvas, excluding, fill, inventory, window};
    use crate::perception::windows::{DisplayMapping, PixelRect, crop_window};

    /// 合成的"文字画面"：浅色背景、彩色顶栏（右上角有时钟）、若干行深色文字，可选一条闪烁的光标。
    ///
    /// 字形是每个字符固定的 5×7 点阵，疏密与真实字体相近；真实字体（CoreText）下的变化格数与 macOS 版逐一比较过，一致。
    struct TextScreen {
        width: u32,
        height: u32,
        /// 点阵的一个点是几个像素。
        dot: u32,
    }

    const SCREENS: [TextScreen; 3] = [
        TextScreen { width: 1920, height: 1080, dot: 1 },
        TextScreen { width: 1800, height: 1400, dot: 2 },
        TextScreen { width: 1206, height: 2622, dot: 4 },
    ];

    impl TextScreen {
        fn draw(&self, image: &mut PixelImage, text: &str, x: u32, y: u32, color: [u8; 3]) {
            for (index, letter) in text.chars().enumerate().filter(|(_, letter)| *letter != ' ') {
                // 每个点三分之一的机会是黑的，由字符决定。
                let bits = u64::from(letter).wrapping_mul(0x9E37_79B9_7F4A_7C15);
                for dot in 0..35u32 {
                    if (bits.rotate_left(dot * 7) ^ bits.rotate_right(dot * 3)) % 3 == 0 {
                        let left = x + (index as u32 * 6 + dot % 5) * self.dot;
                        fill(image, PixelRect::new(left, y + dot / 5 * self.dot, self.dot, self.dot), color);
                    }
                }
            }
        }

        fn show(&self, lines: &[String], cursor: bool, clock: &str) -> ScreenFingerprint {
            let mut image = PixelImage::filled(self.width, self.height, [245, 245, 245]);
            fill(&mut image, PixelRect::new(0, 0, self.width, 60), [204, 102, 51]);
            self.draw(&mut image, clock, self.width - 40 * self.dot, 24, [255; 3]);
            for (index, line) in lines.iter().enumerate() {
                self.draw(&mut image, line, 40, 100 + index as u32 * 13 * self.dot, [25; 3]);
            }
            if cursor {
                fill(&mut image, PixelRect::new(300, 100, 2, 9 * self.dot), [0; 3]);
            }
            ScreenFingerprint::of(&PixelView::whole(image))
        }
    }

    fn lines(rest: &str) -> Vec<String> {
        (0..20).map(|index| format!("line {index}: {rest}")).collect()
    }

    const TEXT: &str = "the quick brown fox jumps over the lazy dog near riverbank";

    #[test]
    fn same_layout_with_different_text_is_a_different_screen() {
        let mut one_line = lines(TEXT);
        one_line[5] = "line 5: completely different message arrived from someone else today".into();
        for screen in &SCREENS {
            let base = screen.show(&lines(TEXT), false, "10:41");
            for changed in [&lines("a slow purple cat walks under the busy log near mountains"), &one_line] {
                let changed = screen.show(changed, false, "10:41");
                assert!(!base.is_same_screen(&changed), "{} cells", base.changed_cells(&changed));
            }
        }
        // 只看版式会把它当成同一屏：细节网格就是为它加的。
        let base = SCREENS[0].show(&lines(TEXT), false, "10:41");
        let changed = SCREENS[0].show(&one_line, false, "10:41");
        assert!(base.layout_distance(&changed) <= ScreenFingerprint::SAME_LAYOUT_DISTANCE);
    }

    #[test]
    fn a_blinking_cursor_and_a_ticking_clock_stay_the_same_screen() {
        for screen in &SCREENS {
            let base = screen.show(&lines(TEXT), false, "10:41");
            assert_eq!(base, screen.show(&lines(TEXT), false, "10:41"));
            for variant in [screen.show(&lines(TEXT), true, "10:41"), screen.show(&lines(TEXT), false, "10:42")] {
                assert!(base.is_same_screen(&variant), "{} cells", base.changed_cells(&variant));
            }
        }
    }

    #[test]
    fn a_different_layout_is_a_different_screen() {
        let base = SCREENS[0].show(&lines(TEXT), false, "10:41");
        let other = canvas(1920, 1080, &[(PixelRect::new(0, 540, 640, 540), RED)]);
        assert!(!base.is_same_screen(&ScreenFingerprint::of(&PixelView::whole(other))));
        let zero = ScreenFingerprint::layout_only(0);
        assert!(zero.is_same_screen(&ScreenFingerprint::layout_only(0b1_1111)));
        assert!(!zero.is_same_screen(&ScreenFingerprint::layout_only(0b11_1111)));
    }

    #[test]
    fn every_cell_is_the_mean_of_its_area_at_any_size() {
        // 比网格小的窗口、除不尽的边长、一格高过 16 位累加上限的长图。
        for (width, height) in [(16, 16), (129, 200), (1001, 77), (40, 40_000)] {
            let white = ScreenFingerprint::of(&PixelView::whole(PixelImage::filled(width, height, [255; 3])));
            assert!(white.detail.iter().all(|cell| *cell == 255), "{width}x{height}");
            assert_eq!(white.layout_hash(), 0);
        }
        // 左半黑、右半白，中间一格恰好一半。
        let mut half = PixelImage::filled(129 * 2, 128, [0; 3]);
        fill(&mut half, PixelRect::new(129, 0, 129, 128), [255; 3]);
        let grid = ScreenFingerprint::of(&PixelView::whole(half)).detail;
        assert_eq!((grid[0], grid[62], grid[65], grid[127]), (0, 0, 255, 255));
    }

    /// 上层窗口动了、下层窗口露出来的部分没变：盖住的地方是黑的，不能把上层窗口的内容算进来。
    #[test]
    fn content_of_covering_windows_does_not_count() {
        let list = [window(2, Rect::new(500.0, 400.0, 300.0, 300.0)), window(1, Rect::new(100.0, 100.0, 600.0, 500.0))];
        let inventory = inventory(&list, None, &excluding([]));
        let of = |color| {
            let image = canvas(1000, 800, &[(PixelRect::new(500, 400, 300, 300), color)]);
            let crop = crop_window(&inventory.windows[1], &image, &DisplayMapping::new(MAIN, &image)).unwrap();
            ScreenFingerprint::of(&crop.view)
        };
        assert_eq!(of(RED), of([255; 3]));
        assert_ne!(of(RED), ScreenFingerprint::of(&PixelView::whole(PixelImage::filled(600, 500, DESKTOP))));
    }

    #[test]
    fn text_similarity_ignores_spacing_and_single_characters() {
        let similarity = |a: &str, b: &str| ScreenLines::of(a).similarity(&ScreenLines::of(b));
        assert_eq!(similarity("Inbox\n  3 new   messages \n×", "Inbox\r\n3 new messages"), 1.0);
        assert_eq!(similarity("", "\n \n"), 1.0);
        let before = "周末购物清单\n牛奶两盒\n全麦面包一袋\n咖啡豆五百克";
        assert_eq!(similarity(before, "今日日程安排\n上午十点 组会"), 0.0);
        assert_eq!(similarity(before, &before.replace("牛奶两盒", "牛奶三盒")), 3.0 / 5.0);
    }
}
