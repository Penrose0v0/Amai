//! 要识别的画面，与从里面取出、放大之后送给引擎的一块。

use std::borrow::Cow;

use amai_node_core::platform::RecognizeError;
use fast_image_resize as fir;
use windows::Graphics::Imaging::{BitmapPixelFormat, SoftwareBitmap};
use windows::Storage::Streams::DataWriter;
use zune_jpeg::JpegDecoder;
use zune_jpeg::zune_core::bytestream::ZCursor;
use zune_jpeg::zune_core::colorspace::ColorSpace;
use zune_jpeg::zune_core::options::DecoderOptions;

use super::merge::Word;

/// 画面里的一块，单位像素，不含右边与下边。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Area {
    pub left: u32,
    pub top: u32,
    pub right: u32,
    pub bottom: u32,
}

impl Area {
    pub fn width(&self) -> u32 {
        self.right - self.left
    }

    pub fn height(&self) -> u32 {
        self.bottom - self.top
    }

    pub fn pixels(&self) -> usize {
        self.width() as usize * self.height() as usize
    }

    pub fn union(&self, other: &Self) -> Self {
        Self {
            left: self.left.min(other.left),
            top: self.top.min(other.top),
            right: self.right.max(other.right),
            bottom: self.bottom.max(other.bottom),
        }
    }

    pub fn overlaps(&self, other: &Self) -> bool {
        self.left < other.right && other.left < self.right && self.top < other.bottom && other.top < self.bottom
    }
}

/// 解码之后的灰度图：引擎不看颜色。
pub(super) struct Page {
    pub pixels: Vec<u8>,
    pub width: u32,
    pub height: u32,
}

impl Page {
    /// 截图里的界面文字常只有十几个像素高，放大之后识别错误少一半；再大没有改进。耗时主要取决于有多少字，不取决于放大多少。
    const ENLARGE: f64 = 2.0;
    /// 放大之后的像素上限（一屏 4K）：更大的图来自高分屏，文字本来就大，放大只增加计算。
    const MAX_PIXELS: f64 = 3840.0 * 2160.0;
    /// 引擎对任一边不到 40 像素的图没有输出：只有一行字的加宽到这个尺寸。
    const MIN_SIDE: f64 = 64.0;
    /// 从画面中间取出的一块，四周留这么宽的空白：紧贴着边的字容易漏掉。
    const MARGIN: u32 = 16;
    /// 防止异常的数据要求巨大的内存。
    const MAX_SIDE: usize = 16384;

    pub fn decode(jpeg: &[u8]) -> Result<Self, RecognizeError> {
        let options = DecoderOptions::default()
            .jpeg_set_out_colorspace(ColorSpace::Luma)
            .set_max_width(Self::MAX_SIDE)
            .set_max_height(Self::MAX_SIDE);
        let mut decoder = JpegDecoder::new_with_options(ZCursor::new(jpeg), options);
        let pixels = decoder.decode().ok();
        match (pixels, decoder.dimensions()) {
            (Some(pixels), Some((width, height))) if width > 0 && height > 0 && pixels.len() == width * height => {
                Ok(Self { pixels, width: width as u32, height: height as u32 })
            }
            _ => Err(RecognizeError("unreadable image".into())),
        }
    }

    pub fn whole(&self) -> Area {
        Area { left: 0, top: 0, right: self.width, bottom: self.height }
    }

    /// 取出一块，放大到引擎读得清的大小。引擎接受的边长不超过 `longest`。
    pub fn picture(&self, area: &Area, longest: u32) -> Option<Picture> {
        let scale = self.scale(longest);
        let is_whole = *area == self.whole();
        let margin = |side: u32| {
            let missing = ((Self::MIN_SIDE / scale).ceil() as u32).saturating_sub(side).div_ceil(2);
            if is_whole { missing } else { missing.max(Self::MARGIN) }
        };
        let (x, y) = (margin(area.width()), margin(area.height()));
        let pixels = match is_whole && (x, y) == (0, 0) {
            true => Cow::Borrowed(self.pixels.as_slice()),
            false => Cow::Owned(self.framed(area, x, y)),
        };
        let (width, height) = (area.width() + 2 * x, area.height() + 2 * y);
        let size = |side: u32| ((f64::from(side) * scale) as u32).clamp(1, longest);
        let enlarged = (size(width), size(height));
        let pixels = if enlarged == (width, height) {
            pixels.into_owned()
        } else {
            let source = fir::images::ImageRef::new(width, height, &pixels, fir::PixelType::U8).ok()?;
            let mut target = fir::images::Image::new(enlarged.0, enlarged.1, fir::PixelType::U8);
            let options = fir::ResizeOptions::new().resize_alg(fir::ResizeAlg::Convolution(fir::FilterType::Lanczos3));
            fir::Resizer::new().resize(&source, &mut target, &options).ok()?;
            target.into_vec()
        };
        Some(Picture {
            pixels,
            size: enlarged,
            origin: (area.left as f32 - x as f32, area.top as f32 - y as f32),
            step: (width as f32 / enlarged.0 as f32, height as f32 / enlarged.1 as f32),
        })
    }

    /// 放大多少倍。同一幅画面里各块都一样。
    fn scale(&self, longest: u32) -> f64 {
        let (width, height) = (f64::from(self.width), f64::from(self.height));
        let enlarged = Self::ENLARGE.min((Self::MAX_PIXELS / (width * height)).sqrt()).max(1.0);
        let scale = enlarged.min(f64::from(longest) / width.max(height));
        // 差别很小时不值得重采样。
        if (1.0..1.1).contains(&scale) { 1.0 } else { scale }
    }

    /// `area` 里的像素，左右各加 `x`、上下各加 `y` 的空白。
    fn framed(&self, area: &Area, x: u32, y: u32) -> Vec<u8> {
        let row = |y: u32| &self.pixels[(y * self.width + area.left) as usize..][..area.width() as usize];
        // 空白的颜色取边上最常见的，看上去是同一片底色。
        let mut edge: Vec<u8> = [row(area.top), row(area.bottom - 1)].concat();
        edge.extend((area.top..area.bottom).flat_map(|y| [row(y)[0], row(y)[area.width() as usize - 1]]));
        edge.sort_unstable();
        let width = (area.width() + 2 * x) as usize;
        let mut pixels = vec![edge[edge.len() / 2]; width * (area.height() + 2 * y) as usize];
        for (target, y) in pixels.chunks_exact_mut(width).skip(y as usize).zip(area.top..area.bottom) {
            target[x as usize..][..area.width() as usize].copy_from_slice(row(y));
        }
        pixels
    }
}

/// 送给引擎的一块。
pub(super) struct Picture {
    pixels: Vec<u8>,
    size: (u32, u32),
    /// 左上角在画面里的位置；加宽过的可以在画面之外。
    origin: (f32, f32),
    /// 这里的一个像素相当于画面里多少。
    step: (f32, f32),
}

impl Picture {
    pub fn bitmap(&self) -> windows::core::Result<SoftwareBitmap> {
        let writer = DataWriter::new()?;
        writer.WriteBytes(&self.pixels)?;
        let (width, height) = (self.size.0 as i32, self.size.1 as i32);
        SoftwareBitmap::CreateCopyFromBuffer(&writer.DetachBuffer()?, BitmapPixelFormat::Gray8, width, height)
    }

    /// 引擎给出的位置换成画面里的。
    pub fn place(&self, word: Word) -> Word {
        let (across, down) = (|x: f32| self.origin.0 + x * self.step.0, |y: f32| self.origin.1 + y * self.step.1);
        let (left, top, right, bottom) = (across(word.left), down(word.top), across(word.right), down(word.bottom));
        Word { left, top, right, bottom, ..word }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn page(width: u32, height: u32) -> Page {
        Page { pixels: vec![7; width as usize * height as usize], width, height }
    }

    fn picture(width: u32, height: u32) -> Picture {
        let page = page(width, height);
        let picture = page.picture(&page.whole(), 10000).unwrap();
        assert_eq!(picture.pixels.len(), picture.size.0 as usize * picture.size.1 as usize);
        picture
    }

    #[test]
    fn small_text_is_enlarged_within_the_limits() {
        for (size, enlarged) in [
            ((1200, 800), (2400, 1600)),
            ((2560, 1440), (3840, 2160)),
            ((3840, 2160), (3840, 2160)),
            ((2880, 1800), (3642, 2276)),
            ((12000, 600), (10000, 500)),
        ] {
            assert_eq!(picture(size.0, size.1).size, enlarged);
        }
    }

    #[test]
    fn narrow_images_get_a_margin_that_does_not_move_the_result() {
        let picture = picture(300, 24);
        assert_eq!((picture.size, picture.origin, picture.step), ((600, 64), (0.0, -4.0), (0.5, 0.5)));
        let word = Word { text: "x".into(), left: 60.0, top: 20.0, right: 120.0, bottom: 44.0 };
        let word = picture.place(word);
        assert_eq!((word.left, word.top, word.right, word.bottom), (30.0, 6.0, 60.0, 18.0));
    }

    #[test]
    fn a_part_is_cut_out_with_the_colour_around_it() {
        let mut page = page(100, 60);
        // 一块深色的面板，里面一个亮点。
        for y in 10..50 {
            page.pixels[y * 100 + 20..y * 100 + 80].fill(40);
        }
        page.pixels[30 * 100 + 50] = 250;
        let area = Area { left: 30, top: 20, right: 70, bottom: 40 };
        let picture = page.picture(&area, 10000).unwrap();
        assert_eq!((picture.size, picture.origin), ((144, 104), (14.0, 4.0)));
        assert_eq!(picture.pixels[0], 40);
        let brightest = (0..picture.pixels.len()).max_by_key(|&i| picture.pixels[i]).unwrap() as u32;
        let (x, y) = (brightest % picture.size.0, brightest / picture.size.0);
        let word = Word { text: String::new(), left: x as f32, top: y as f32, right: 0.0, bottom: 0.0 };
        let word = picture.place(word);
        assert!((word.left - 50.0).abs() <= 1.0 && (word.top - 30.0).abs() <= 1.0, "{}, {}", word.left, word.top);
    }

    #[test]
    fn damaged_images_are_an_error() {
        assert!(Page::decode(b"not a jpeg").is_err());
    }
}
