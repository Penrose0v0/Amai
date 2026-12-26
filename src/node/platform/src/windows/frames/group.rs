//! 等着一起编码的一组画面。

use amai_node_core::image::PixelImage;

use super::FrameCodecError;
use super::media::to_nv12;

/// 一组画面，编码器要的格式（NV12）。
///
/// 第一张完整地留着，后面的只留与前一张不同的部分：几秒之间屏幕上多半没有变，一组通常只要十几 MB，
/// 而打开着的编码器要一百多。
pub(super) struct Group {
    first: Vec<u8>,
    latest: Vec<u8>,
    width: usize,
    changes: Vec<Changes>,
    changed_bytes: usize,
}

/// 与前一张不同的各小段。
#[derive(Default)]
struct Changes {
    places: Vec<u32>,
    bytes: Vec<u8>,
}

/// 按这么长的一小段比较。
const PIECE: usize = 64;

impl Group {
    /// 不同的部分最多留这么多字节，满了就提前编码：整屏都在变的画面也不会占到更多。
    const CAPACITY: usize = 24 << 20;

    pub fn new(image: &PixelImage) -> Self {
        let width = image.width() as usize;
        let mut first = vec![0; width * image.height() as usize * 3 / 2];
        to_nv12(image, |offset, row| first[offset..][..row.len()].copy_from_slice(row));
        Self { latest: first.clone(), first, width, changes: Vec::new(), changed_bytes: 0 }
    }

    pub fn push(&mut self, image: &PixelImage) {
        let mut changes = Changes::default();
        to_nv12(image, |offset, row| {
            let latest = &mut self.latest[offset..][..row.len()];
            if latest == row {
                return;
            }
            for (index, (old, new)) in latest.chunks_mut(PIECE).zip(row.chunks(PIECE)).enumerate() {
                if old != new {
                    changes.places.push((offset + index * PIECE) as u32);
                    changes.bytes.extend_from_slice(new);
                    old.copy_from_slice(new);
                }
            }
        });
        changes.places.shrink_to_fit();
        changes.bytes.shrink_to_fit();
        self.changed_bytes += changes.bytes.len();
        self.changes.push(changes);
    }

    pub fn len(&self) -> usize {
        1 + self.changes.len()
    }

    pub fn is_full(&self) -> bool {
        self.changed_bytes >= Self::CAPACITY
    }

    /// 每一张是不是与前一张完全相同。
    pub fn repeats(&self) -> impl Iterator<Item = bool> {
        std::iter::once(false).chain(self.changes.iter().map(|changes| changes.places.is_empty()))
    }

    /// 依次还原每一张，与前一张相同的跳过。
    pub fn replay(&self, mut each: impl FnMut(&[u8]) -> Result<(), FrameCodecError>) -> Result<(), FrameCodecError> {
        let mut frame = self.first.clone();
        each(&frame)?;
        for Changes { places, bytes } in self.changes.iter().filter(|changes| !changes.places.is_empty()) {
            let mut bytes = bytes.as_slice();
            for &place in places {
                let place = place as usize;
                // 每一行的最后一段可能短一些。
                let (piece, rest) = bytes.split_at(PIECE.min(self.width - place % self.width));
                frame[place..][..piece.len()].copy_from_slice(piece);
                bytes = rest;
            }
            each(&frame)?;
        }
        Ok(())
    }
}
