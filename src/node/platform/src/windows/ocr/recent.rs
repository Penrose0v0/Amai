//! 记着最近识别过的几张图。
//!
//! 一个窗口两次识别之间多半只变了一点：多了一行字、走了一下时钟。与同样大小的上一张比一比，只识别变了的地方，
//! 其余沿用上次的读数。没有变的 8×8 块经过同样的 JPEG 编码，解出来逐字节相同，所以比的就是像素。
//!
//! 内容只在内存里，张数与大小有上限；识别闲置一阵之后全部丢掉。

use super::merge::{Readings, Word};
use super::page::{Area, Page};

/// 最近识别过的图，最久没有用到的在前。
#[derive(Default)]
pub(super) struct Recent(Vec<Snapshot>);

/// 一张图与它的读数。
struct Snapshot {
    page: Page,
    readings: Readings,
    /// 上次整张识别之后，一处一处重新识别过的一共有多少像素。
    patched: usize,
}

/// 一张新的图怎么识别。
pub(super) struct Plan {
    /// 沿用的读数。
    pub readings: Readings,
    /// 要识别的地方，加上沿用的就是整张。
    pub areas: Vec<Area>,
    patched: usize,
}

impl Recent {
    /// 最多记这么多张、这么多像素（一张 4K 约 8 MB）。
    const CAPACITY: usize = 6;
    const PIXELS: usize = 24 << 20;

    pub fn plan(&mut self, page: &Page) -> Plan {
        let size = |areas: &[Area]| areas.iter().map(Area::pixels).sum::<usize>();
        let candidates = self.0.iter().enumerate();
        let candidates = candidates.filter_map(|(index, snapshot)| Some((index, snapshot.changed(page)?)));
        if let Some((index, areas)) = candidates.min_by_key(|(_, areas)| size(areas)) {
            let Snapshot { mut readings, patched, .. } = self.0.remove(index);
            let patched = patched + size(&areas);
            // 零零碎碎识别过的加起来够一整张时，整张重来一次：读数不会一直由许多小块拼成。
            if patched <= page.pixels.len() {
                for lines in [&mut readings.latin, &mut readings.chinese, &mut readings.japanese] {
                    lines.retain(|line| {
                        bounds(line, page).is_some_and(|line| !areas.iter().any(|area| area.overlaps(&line)))
                    });
                }
                return Plan { readings, areas, patched };
            }
        }
        Plan { readings: Readings::default(), areas: vec![page.whole()], patched: 0 }
    }

    /// 照 `plan` 识别完了。
    pub fn remember(&mut self, page: Page, Plan { readings, patched, .. }: Plan) {
        self.0.push(Snapshot { page, readings, patched });
        let size = |snapshots: &[Snapshot]| snapshots.iter().map(|snapshot| snapshot.page.pixels.len()).sum::<usize>();
        while self.0.len() > Self::CAPACITY || size(&self.0) > Self::PIXELS {
            self.0.remove(0);
        }
    }
}

impl Snapshot {
    /// 与 `page` 不同的地方，不切断任何一行读出来的文字。大小不同、或者变了一大半时为 `None`。
    fn changed(&self, page: &Page) -> Option<Vec<Area>> {
        /// 变得很零碎时，一处一处识别不比整张省。
        const MOST: usize = 24;
        if (self.page.width, self.page.height) != (page.width, page.height) {
            return None;
        }
        let Readings { latin, chinese, japanese } = &self.readings;
        let lines: Vec<Area> =
            [latin, chinese, japanese].into_iter().flatten().filter_map(|line| bounds(line, page)).collect();
        let areas = with_whole_lines(differences(&self.page, page), &lines);
        let pixels: usize = areas.iter().map(Area::pixels).sum();
        (areas.len() <= MOST && pixels <= page.pixels.len() / 5 * 3).then_some(areas)
    }
}

/// 两张同样大小的图哪里不同：以 JPEG 的 8×8 块为单位，离得近的连成一片。
fn differences(old: &Page, new: &Page) -> Vec<Area> {
    const BLOCK: usize = 8;
    /// 隔一块（一个空格的宽度）也算连着。
    const REACH: usize = 2;
    let (width, height) = (new.width as usize, new.height as usize);
    let (columns, rows) = (width.div_ceil(BLOCK), height.div_ceil(BLOCK));
    let mut changed = vec![false; columns * rows];
    for (y, (old, new)) in old.pixels.chunks_exact(width).zip(new.pixels.chunks_exact(width)).enumerate() {
        if old != new {
            let blocks = old.chunks(BLOCK).zip(new.chunks(BLOCK));
            for (changed, (old, new)) in changed[y / BLOCK * columns..][..columns].iter_mut().zip(blocks) {
                *changed |= old != new;
            }
        }
    }

    let mut areas = Vec::new();
    let mut connected = Vec::new();
    for start in 0..changed.len() {
        if !std::mem::take(&mut changed[start]) {
            continue;
        }
        connected.push(start);
        let (mut left, mut top, mut right, mut bottom) = (columns, rows, 0, 0);
        while let Some(block) = connected.pop() {
            let (x, y) = (block % columns, block / columns);
            (left, top, right, bottom) = (left.min(x), top.min(y), right.max(x + 1), bottom.max(y + 1));
            for y in y.saturating_sub(REACH)..(y + REACH + 1).min(rows) {
                for x in x.saturating_sub(REACH)..(x + REACH + 1).min(columns) {
                    if std::mem::take(&mut changed[y * columns + x]) {
                        connected.push(y * columns + x);
                    }
                }
            }
        }
        areas.push(Area {
            left: (left * BLOCK) as u32,
            top: (top * BLOCK) as u32,
            right: (right * BLOCK).min(width) as u32,
            bottom: (bottom * BLOCK).min(height) as u32,
        });
    }
    areas
}

/// 把 `areas` 扩到包括它们碰到的整行文字：一行只重读一半，两半拼不起来。有重叠的并成一块。
fn with_whole_lines(mut areas: Vec<Area>, lines: &[Area]) -> Vec<Area> {
    let mut is_settled = false;
    while !is_settled {
        is_settled = true;
        for area in &mut areas {
            for line in lines {
                // 接着一行的末尾写的，与它是同一行：隔着的距离与合并时分开两列的一样。
                let reach = line.height() * 5 / 2;
                let is_near = line.top < area.bottom + 2
                    && area.top < line.bottom + 2
                    && line.left < area.right + reach
                    && area.left < line.right + reach;
                let joined = area.union(line);
                if is_near && joined != *area {
                    *area = joined;
                    is_settled = false;
                }
            }
        }
        let mut separate: Vec<Area> = Vec::with_capacity(areas.len());
        for mut area in areas {
            while let Some(index) = separate.iter().position(|other| other.overlaps(&area)) {
                area = area.union(&separate.swap_remove(index));
                is_settled = false;
            }
            separate.push(area);
        }
        areas = separate;
    }
    areas
}

/// 一行的范围，取整到像素。
fn bounds(line: &[Word], page: &Page) -> Option<Area> {
    let word = |word: &Word| Area {
        left: (word.left.max(0.0) as u32).min(page.width - 1),
        top: (word.top.max(0.0) as u32).min(page.height - 1),
        right: (word.right.ceil() as u32).clamp(1, page.width),
        bottom: (word.bottom.ceil() as u32).clamp(1, page.height),
    };
    line.iter().map(word).reduce(|bounds, word| bounds.union(&word))
}

#[cfg(test)]
mod tests {
    use super::*;

    const WIDTH: u32 = 400;
    const HEIGHT: u32 = 240;

    fn page(changes: &[Area]) -> Page {
        let mut pixels = vec![255; (WIDTH * HEIGHT) as usize];
        for area in changes {
            for y in area.top..area.bottom {
                pixels[(y * WIDTH + area.left) as usize..(y * WIDTH + area.right) as usize].fill(0);
            }
        }
        Page { pixels, width: WIDTH, height: HEIGHT }
    }

    fn area(left: u32, top: u32, right: u32, bottom: u32) -> Area {
        Area { left, top, right, bottom }
    }

    /// 一行字，左上角在 (`left`, `top`)，高 16。
    fn line(text: &str, left: u32, top: u32) -> Vec<Word> {
        let words = text.split(' ').scan(left as f32, |left, word| {
            let right = *left + word.len() as f32 * 8.0;
            let word = Word { text: word.into(), left: *left, top: top as f32, right, bottom: top as f32 + 16.0 };
            *left = right + 8.0;
            Some(word)
        });
        words.collect()
    }

    /// 记着一张图：四行字，行距 40，每行从 20 到 172。
    fn recent() -> Recent {
        let lines = (0..4).map(|i| line(&format!("line{i} abcdefg hijkl"), 20, 40 * i + 20)).collect();
        let mut recent = Recent::default();
        recent.remember(page(&[]), Plan { readings: Readings { latin: lines, ..Readings::default() }, ..whole() });
        recent
    }

    fn whole() -> Plan {
        Plan { readings: Readings::default(), areas: vec![page(&[]).whole()], patched: 0 }
    }

    fn kept(plan: &Plan) -> Vec<&str> {
        plan.readings.latin.iter().map(|line| line[0].text.as_str()).collect()
    }

    #[test]
    fn an_unchanged_image_is_not_read_again() {
        let plan = recent().plan(&page(&[]));
        assert_eq!((plan.areas.len(), plan.patched), (0, 0));
        assert_eq!(kept(&plan), ["line0", "line1", "line2", "line3"]);
    }

    #[test]
    fn only_the_changed_line_is_read_again_and_as_a_whole() {
        // 第二行中间变了一个字。
        let plan = recent().plan(&page(&[area(100, 62, 106, 74)]));
        assert_eq!(plan.areas, [area(20, 56, 172, 80)]);
        assert_eq!(kept(&plan), ["line0", "line2", "line3"]);
        // 接着第三行的末尾写。
        let plan = recent().plan(&page(&[area(200, 104, 212, 112)]));
        assert_eq!(plan.areas, [area(20, 100, 216, 116)]);
        assert_eq!(kept(&plan), ["line0", "line1", "line3"]);
        // 右边隔得远的一列、下面新的一行，都与已有的行无关。
        let plan = recent().plan(&page(&[area(304, 24, 340, 36), area(24, 184, 120, 200)]));
        assert_eq!(plan.areas, [area(304, 24, 344, 40), area(24, 184, 120, 200)]);
        assert_eq!(kept(&plan), ["line0", "line1", "line2", "line3"]);
    }

    #[test]
    fn a_different_or_mostly_different_image_is_read_as_a_whole() {
        let other = Page { pixels: vec![255; 320 * 240], width: 320, height: 240 };
        assert_eq!(recent().plan(&other).areas, [other.whole()]);
        let plan = recent().plan(&page(&[area(0, 0, 400, 160)]));
        assert_eq!((plan.areas, plan.readings.latin.len()), (vec![page(&[]).whole()], 0));
        // 到处都是小变化。
        let speck = |i: u32| area(200 + i % 5 * 40, i / 5 * 40, 208 + i % 5 * 40, 8 + i / 5 * 40);
        let scattered: Vec<Area> = (0..30).map(speck).collect();
        assert_eq!(recent().plan(&page(&scattered)).areas, [page(&[]).whole()]);
    }

    #[test]
    fn many_small_readings_are_replaced_by_one_of_the_whole() {
        let mut recent = recent();
        let (mut parts, mut changes) = (0, vec![area(0, 184, 400, 232)]);
        loop {
            let page = page(&changes);
            let plan = recent.plan(&page);
            if plan.areas == [page.whole()] {
                break;
            }
            (parts, changes[0].bottom) = (parts + 1, if parts % 2 == 0 { 216 } else { 232 });
            recent.remember(page, plan);
        }
        // 每次大约五分之一张，再往后是十五分之一张。
        assert!((5..=20).contains(&parts), "{parts}");
    }

    #[test]
    fn the_closest_of_several_images_is_used_and_the_number_is_bounded() {
        let mut recent = Recent::default();
        let shade = |shade: u8| Page { pixels: vec![shade; 100 * 100], width: 100, height: 100 };
        for i in 0..=Recent::CAPACITY as u8 {
            let plan = recent.plan(&shade(i));
            assert_eq!(plan.areas, [area(0, 0, 100, 100)]);
            recent.remember(shade(i), plan);
        }
        assert_eq!(recent.0.len(), Recent::CAPACITY);
        assert!(recent.plan(&shade(3)).areas.is_empty());
        assert_eq!(recent.plan(&shade(0)).areas.len(), 1);
        // 大图按像素数算，正在用的一张总是留着。
        for _ in 0..3 {
            let large = Page { pixels: vec![9; 5000 * 3000], width: 5000, height: 3000 };
            recent.remember(large, whole());
        }
        assert_eq!(recent.0.len(), 1);
    }

    #[test]
    fn parts_that_overlap_after_growing_become_one() {
        let lines = [area(20, 20, 180, 36), area(20, 40, 180, 56)];
        let areas = with_whole_lines(vec![area(24, 24, 32, 32), area(120, 32, 128, 48)], &lines);
        assert_eq!(areas, [area(20, 20, 180, 56)]);
    }
}
