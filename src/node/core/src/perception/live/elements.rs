//! 用控件树的文字代替文字识别：什么时候可以，怎样排成一段文字。
//!
//! 控件树的文字没有认错的字，读起来也比识别快得多，但它常常不全：没有打开辅助功能的浏览器只给出标签页与工具栏，
//! 画布（在线表格、设计工具）与图片里的文字它根本看不见，而同一个窗口换一个页面就可能完全不同。所以不按应用判断，
//! 每一次都拿同一时刻的画面核对：画面上有内容的地方，控件树都给出了与之相称的文字，才算数。拿不准时宁可去识别。

use std::ops::Range;

use unicode_segmentation::UnicodeSegmentation;

use crate::capture::{AxNode, AxSnapshot};
use crate::geometry::Rect;
use crate::image::PixelImage;

/// 画面分成这么大的格子（全局坐标的单位），大约一行文字高。
const CELL: f64 = 16.0;
/// 相邻两个像素的亮度差达到它，算一处笔画的边缘。
const EDGE: u8 = 32;
/// 一格里有边缘的列达到这个比例才算有内容：文字与图标的边缘铺满整格，分隔线、边框只占一两列。
const BUSY_COLUMNS: f64 = 0.25;

/// 一个半角字符最多占这么大的面积（约相当于 48 单位高的字）。一段文字配不上那么大的内容时，
/// 说明那里画的是别的东西：一张图，或者一整页没有给出来的内容。
const AREA_PER_COLUMN: f64 = 1600.0;
/// 没有子元素的节点，宽高都达到它、文字又配不上它的范围时，按一张图看待。
const PICTURE_SIDE: f64 = 64.0;

/// 字形常常比控件报告的范围高出或宽出一点。
const OVERHANG: f64 = 3.0;

/// 允许没有对应文字的内容（图标、头像）：总共不超过这个比例，横向最多连着这么多格——缺了的文字总是横着排的，
/// 列表左边的一列图标是竖着的。按合成的页面定的，还没有用真实的应用核对过。
const UNEXPLAINED_SHARE: f64 = 0.2;
const LONGEST_GAP: usize = 4;

/// 控件树里的文字，按文档顺序，一段一行。画面上有内容它没有给出文字时为 `None`。
///
/// 超过 `limit` 个字素簇时也为 `None`：控件树会把整篇文档都给出来，截短的话，丢掉的可能正是用户在看的那一段。
///
/// `window`：窗口的完整范围，也是 `image` 覆盖的范围。
pub(super) fn complete_text(tree: &AxSnapshot, image: &PixelImage, window: &Rect, limit: usize) -> Option<String> {
    if tree.is_truncated() || window.is_empty() {
        return None;
    }
    let text = text(tree);
    if text.is_empty() || text.graphemes(true).nth(limit).is_some() {
        return None;
    }
    let mut screen = Content::of(image, window);
    (!screen.has_picture(&tree.nodes) && screen.is_explained_by(&tree.nodes)).then_some(text)
}

/// 与上层节点相同的文字不重复：链接、按钮、列表行常常把里面的文字再报告一遍。
fn text(tree: &AxSnapshot) -> String {
    let mut lines: Vec<&str> = Vec::new();
    let mut parents: Vec<(u32, Vec<&str>)> = Vec::new();
    for node in &tree.nodes {
        while parents.last().is_some_and(|(depth, _)| *depth >= node.depth) {
            parents.pop();
        }
        let texts: Vec<&str> = node.texts().into_iter().map(str::trim).filter(|text| !text.is_empty()).collect();
        let is_new = |text: &&&str| !parents.iter().any(|(_, known)| known.contains(text));
        lines.extend(texts.iter().filter(is_new));
        parents.push((node.depth, texts));
    }
    lines.join("\n")
}

/// 节点的文字最多能占多大的面积。汉字、假名按两个半角字符计。
fn room(node: &AxNode) -> f64 {
    let columns = node.texts().into_iter().flat_map(str::chars).map(|c| if c.is_ascii() { 1.0 } else { 2.0 });
    columns.sum::<f64>() * AREA_PER_COLUMN
}

/// 没有子元素，也不是文本框：节点就是它画出来的那一块。
fn is_leaf(node: &AxNode) -> bool {
    node.child_count == 0 && node.editable.is_none()
}

#[derive(Clone, Copy)]
struct Cell {
    is_busy: bool,
    is_explained: bool,
    /// 最暗与最亮的像素。
    darkest: u8,
    lightest: u8,
}

/// 窗口画面上哪些地方有内容。
struct Content {
    window: Rect,
    columns: usize,
    rows: usize,
    cells: Vec<Cell>,
}

impl Content {
    fn of(image: &PixelImage, window: &Rect) -> Self {
        let (width, height) = (image.width() as usize, image.height() as usize);
        let columns = (window.width / CELL).ceil() as usize;
        let rows = (window.height / CELL).ceil() as usize;
        let mut cells = Vec::with_capacity(columns * rows);
        // 一行格子里每一列像素的亮度范围，以及有没有边缘。
        let mut lines = vec![(u8::MAX, u8::MIN, false); width];
        for row in 0..rows {
            lines.fill((u8::MAX, u8::MIN, false));
            for y in row * height / rows..(row + 1) * height / rows {
                let mut left = None;
                for (pixel, (darkest, lightest, has_edge)) in
                    image.row(y as u32).as_chunks::<4>().0.iter().zip(&mut lines)
                {
                    let luma = (29 * u32::from(pixel[0]) + 150 * u32::from(pixel[1]) + 77 * u32::from(pixel[2])) >> 8;
                    let luma = luma as u8;
                    *darkest = luma.min(*darkest);
                    *lightest = luma.max(*lightest);
                    *has_edge |= luma.abs_diff(left.replace(luma).unwrap_or(luma)) >= EDGE;
                }
            }
            for column in 0..columns {
                let lines = &lines[column * width / columns..(column + 1) * width / columns];
                let edges = lines.iter().filter(|(_, _, has_edge)| *has_edge).count();
                cells.push(Cell {
                    is_busy: edges >= 2 && edges as f64 >= lines.len() as f64 * BUSY_COLUMNS,
                    is_explained: false,
                    darkest: lines.iter().map(|line| line.0).min().unwrap_or(u8::MAX),
                    lightest: lines.iter().map(|line| line.1).max().unwrap_or(u8::MIN),
                });
            }
        }
        Self { window: *window, columns, rows, cells }
    }

    /// `frame` 碰到的格子；`inside` 为真时只要完全在它里面的。
    fn cells_in(&self, frame: &Rect, inside: bool) -> impl Iterator<Item = usize> + use<> {
        let span = |from: f64, to: f64, count: usize| -> Range<usize> {
            let (from, to) = (from / CELL, to / CELL);
            let (from, to) = if inside { (from.ceil(), to.floor()) } else { (from.floor(), to.ceil()) };
            let end = (to.max(0.0) as usize).min(count);
            (from.max(0.0) as usize).min(end)..end
        };
        let rows = span(frame.y - self.window.y, frame.max_y() - self.window.y, self.rows);
        let columns = span(frame.x - self.window.x, frame.max_x() - self.window.x, self.columns);
        let width = self.columns;
        rows.flat_map(move |row| columns.clone().map(move |column| row * width + column))
    }

    /// 有没有一块控件树没有展开的内容：图片、画布、没有给出内容的网页。只有说明文字的也算，说明不是图里的文字。
    fn has_picture(&self, nodes: &[AxNode]) -> bool {
        nodes.iter().filter(|node| is_leaf(node)).any(|node| {
            let Some(frame) = node.frame.and_then(|frame| frame.intersection(&self.window)) else { return false };
            if frame.width < PICTURE_SIDE || frame.height < PICTURE_SIDE || frame.area() <= room(node) {
                return false;
            }
            // 一片纯色只是留白。
            let range = self.cells_in(&frame, true).map(|index| self.cells[index]);
            let (darkest, lightest) = range.fold((u8::MAX, u8::MIN), |(darkest, lightest), cell| {
                (darkest.min(cell.darkest), lightest.max(cell.lightest))
            });
            lightest.saturating_sub(darkest) >= EDGE
        })
    }

    fn is_explained_by(&mut self, nodes: &[AxNode]) -> bool {
        for node in nodes {
            let Some(frame) = node.frame else { continue };
            let room = room(node);
            // 容器的文字是给读屏用的说明，不画在它的整个范围里：装得下自己的范围才算（图标按钮、列表行）。
            let is_container = node.child_count > 0 && node.editable.is_none();
            if room == 0.0 || is_container && frame.area() > room {
                continue;
            }
            let drawn = self.cells_in(&frame.outset(OVERHANG, OVERHANG), false);
            let busy: Vec<usize> = drawn.filter(|index| self.cells[*index].is_busy).collect();
            if is_container || busy.len() as f64 * CELL * CELL <= room {
                for index in busy {
                    self.cells[index].is_explained = true;
                }
            }
        }
        let busy = self.cells.iter().filter(|cell| cell.is_busy).count();
        let unexplained = self.cells.iter().filter(|cell| cell.is_busy && !cell.is_explained).count();
        unexplained as f64 <= busy as f64 * UNEXPLAINED_SHARE && self.longest_gap() <= LONGEST_GAP
    }

    /// 没有文字对应的内容，横向最多连着几格。隔着一格空白（词与词之间）仍算连着。
    fn longest_gap(&self) -> usize {
        let mut longest = 0;
        for row in self.cells.chunks(self.columns) {
            let (mut length, mut blank) = (0, false);
            for cell in row {
                if cell.is_busy && !cell.is_explained {
                    length += 1 + usize::from(blank);
                    blank = false;
                    longest = longest.max(length);
                } else if !cell.is_busy && !blank && length > 0 {
                    blank = true;
                } else {
                    (length, blank) = (0, false);
                }
            }
        }
        longest
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::capture::{AxTruncation, EditableRole};
    use crate::perception::windows::PixelRect;
    use crate::perception::windows::fixtures::fill;

    const WINDOW: Rect = Rect::new(200.0, 100.0, 800.0, 600.0);
    const LIMIT: usize = 6000;

    /// 一页合成的内容：在画面上画出文字的样子，也往控件树里放节点。两边各放什么，由测试决定。
    struct Page {
        image: PixelImage,
        nodes: Vec<AxNode>,
    }

    impl Page {
        fn new() -> Self {
            let mut page = Self { image: PixelImage::filled(1600, 1200, [250; 3]), nodes: Vec::new() };
            page.node("Notes", WINDOW, 0, 3);
            page
        }

        /// 画一行字：每个字符宽 8、高 14 单位，是三道竖的笔画。坐标相对窗口，画面每单位两个像素。
        fn draw(&mut self, text: &str, x: u32, y: u32) -> Rect {
            for (index, _) in (0u32..).zip(text.chars()).filter(|(_, c)| *c != ' ') {
                for stroke in 0..3 {
                    let left = (x + index * 8) * 2 + stroke * 5;
                    fill(&mut self.image, PixelRect::new(left, y * 2, 2, 28), [30; 3]);
                }
            }
            Rect::new(WINDOW.x + f64::from(x), WINDOW.y + f64::from(y), text.chars().count() as f64 * 8.0, 14.0)
        }

        fn node(&mut self, text: &str, frame: Rect, depth: u32, child_count: u32) -> &mut AxNode {
            self.nodes.push(AxNode {
                platform_role: "AXGroup".into(),
                editable: None,
                title: None,
                value: (!text.is_empty()).then(|| text.into()),
                description: None,
                frame: Some(frame),
                depth,
                child_count,
                is_focused: false,
            });
            self.nodes.last_mut().unwrap()
        }

        /// 画面上与控件树里都有的一段文字，每行一条。
        fn text(&mut self, lines: &[&str], x: u32, y: u32) {
            let frames = self.draw_lines(lines, x, y);
            let width = frames.iter().map(|frame| frame.width).fold(0.0, f64::max);
            let frame = Rect { width, height: lines.len() as f64 * 20.0, ..frames[0] };
            self.node(&lines.join(" "), frame, 2, 0);
        }

        fn draw_lines(&mut self, lines: &[&str], x: u32, y: u32) -> Vec<Rect> {
            (0..).zip(lines).map(|(row, line)| self.draw(line, x, y + row * 20)).collect()
        }

        fn complete_text(self) -> Option<String> {
            complete_text(&AxSnapshot { nodes: self.nodes, ..Default::default() }, &self.image, &WINDOW, LIMIT)
        }
    }

    const PARAGRAPH: [&str; 3] = [
        "The quarterly plan covers the budget and the hiring schedule",
        "for the second half of the year and lists the open questions",
        "that need a decision before the review in the last week.",
    ];

    /// 侧栏、标题与两段正文。
    fn notes() -> Page {
        let mut page = Page::new();
        for (row, item) in (0..).zip(["Inbox", "Drafts", "Archive", "Shared with me"]) {
            page.text(&[item], 20, 60 + row * 28);
        }
        page.text(&["Planning notes"], 220, 60);
        page.text(&PARAGRAPH, 220, 100);
        page.text(&PARAGRAPH, 220, 200);
        page
    }

    #[test]
    fn a_page_whose_text_is_all_there_is_read_in_document_order() {
        let text = notes().complete_text().unwrap();
        let lines: Vec<_> = text.lines().collect();
        assert_eq!(lines[..6], ["Notes", "Inbox", "Drafts", "Archive", "Shared with me", "Planning notes"]);
        assert_eq!(lines[6..], [PARAGRAPH.join(" "), PARAGRAPH.join(" ")]);
    }

    #[test]
    fn icons_and_controls_without_text_do_not_matter() {
        let mut page = notes();
        // 列表左边的一列图标：控件树里没有它们。
        for row in 0..4 {
            page.draw("|||", 730, 60 + row * 28);
        }
        // 工具栏上有名字的图标按钮：名字不画在屏幕上，但按钮这么小，里面不会有别的文字。
        let button = page.draw("||||", 700, 20);
        page.node("Share", button, 2, 1);
        assert!(page.complete_text().is_some());
    }

    #[test]
    fn missing_content_is_noticed() {
        let missing_paragraph = {
            let mut page = notes();
            page.draw_lines(&PARAGRAPH, 220, 320);
            page
        };
        let missing_line = {
            let mut page = notes();
            page.draw("Total 4,250.00", 220, 320);
            page
        };
        // 浏览器没有打开辅助功能时：标签页与工具栏都在，网页一个字也没有。
        let only_the_chrome = {
            let mut page = Page::new();
            page.text(&["Planning notes", "Inbox"], 20, 10);
            page.draw_lines(&PARAGRAPH.repeat(4), 120, 100);
            page
        };
        for (name, page) in [("paragraph", missing_paragraph), ("line", missing_line), ("whole page", only_the_chrome)]
        {
            assert_eq!(page.complete_text(), None, "{name}");
        }
    }

    /// 说明文字不是图里的文字；容器的名字也不是它里面的内容。
    #[test]
    fn a_label_does_not_stand_for_a_large_area() {
        let area = Rect::new(WINDOW.x + 220.0, WINDOW.y + 320.0, 500.0, 240.0);
        let picture = |label: &str, child_count: u32| {
            let mut page = notes();
            page.draw("Q1    Q2", 260, 500);
            page.node(label, area, 2, child_count);
            page
        };
        // 图里只有几个短标签：没有对应文字的格子不多，靠节点的范围看出来。
        assert_eq!(picture("", 0).complete_text(), None);
        assert_eq!(picture("Bar chart of revenue by quarter and region", 0).complete_text(), None);
        // 只是留白的一块：没有内容可缺。
        let mut blank = notes();
        blank.node("", area, 2, 0);
        assert!(blank.complete_text().is_some());

        // 一个有名字的容器，里面的内容控件树没有给出来。
        let mut group = notes();
        group.draw_lines(&PARAGRAPH, 230, 330);
        group.node("Comments on this page", area, 2, 5);
        assert_eq!(group.complete_text(), None);
    }

    #[test]
    fn an_editor_is_as_long_as_its_text() {
        let editor = |value: &str| {
            let mut page = Page::new();
            let frame = Rect::new(WINDOW.x, WINDOW.y + 40.0, WINDOW.width, WINDOW.height - 40.0);
            page.draw_lines(&PARAGRAPH[..2], 20, 60);
            page.node(value, frame, 1, 0).editable = Some(EditableRole::TextArea);
            page
        };
        let visible = PARAGRAPH[..2].join("\n");
        assert_eq!(editor(&visible).complete_text(), Some(format!("Notes\n{visible}")));
        // 自绘的编辑器只给出当前一个字。
        assert_eq!(editor("T").complete_text(), None);
    }

    #[test]
    fn partial_and_oversized_trees_are_not_used() {
        let read = |change: fn(&mut AxSnapshot), limit| {
            let page = notes();
            let mut tree = AxSnapshot { nodes: page.nodes, ..Default::default() };
            change(&mut tree);
            complete_text(&tree, &page.image, &WINDOW, limit)
        };
        assert!(read(|_| {}, LIMIT).is_some());
        assert_eq!(read(|tree| tree.truncations.push(AxTruncation::TimeLimit), LIMIT), None);
        assert_eq!(read(|_| {}, 100), None);
        assert_eq!(read(|tree| tree.nodes.clear(), LIMIT), None);
        // 位置全都不明：无从核对。
        assert_eq!(read(|tree| tree.nodes.iter_mut().for_each(|node| node.frame = None), LIMIT), None);
    }

    #[test]
    fn text_repeated_by_a_parent_is_kept_once() {
        let mut page = Page::new();
        let row = page.draw("Report.pdf   Today", 20, 60);
        page.node("Report.pdf", row, 1, 2);
        page.node("Report.pdf", Rect { width: 80.0, ..row }, 2, 0).description = Some("Report.pdf, document".into());
        page.node("Today", Rect { x: row.x + 104.0, width: 40.0, ..row }, 2, 0);
        // 下一行的同名文件不是重复。
        let next = page.draw("Report.pdf", 20, 90);
        page.node("Report.pdf", next, 1, 0);
        assert_eq!(page.complete_text().unwrap(), "Notes\nReport.pdf\nReport.pdf, document\nToday\nReport.pdf");
    }
}
