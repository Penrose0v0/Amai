//! 封装用到的像素操作：JPEG 编解码、裁剪、涂黑、与窗口对齐的画布、内容摘要。
//!
//! 做不成就没有结果。调用方据此不保存、不外发这张图像，不会退回原图。

use std::borrow::Cow;

use bytes::Bytes;
use fast_image_resize::images::{Image, ImageRef};
use fast_image_resize::{FilterType, PixelType, ResizeAlg, ResizeOptions, Resizer};
use jpeg_encoder::{ColorType, Encoder, SamplingFactor};
use ring::digest::{Context, SHA256};
use zune_jpeg::JpegDecoder;
use zune_jpeg::zune_core::bytestream::ZCursor;
use zune_jpeg::zune_core::colorspace::ColorSpace;
use zune_jpeg::zune_core::options::DecoderOptions;

use crate::geometry::Rect;
use crate::image::PixelImage;

const BYTES: usize = PixelImage::BYTES_PER_PIXEL;

/// 画布的边长上限（像素）。窗口大部分在屏幕外时画布仍按窗口的完整范围铺开，不让它失控。
const MAX_CANVAS_SIDE: f64 = 8192.0;

// MARK: 编解码

/// 截断、损坏的 JPEG 没有结果：解出半张图时，识别文字看到的与将要涂黑的就不是同一张画面了。
pub(super) fn decode_jpeg(jpeg: &[u8]) -> Option<PixelImage> {
    let options = DecoderOptions::default().jpeg_set_out_colorspace(ColorSpace::BGRA).set_strict_mode(true);
    let mut decoder = JpegDecoder::new_with_options(ZCursor::new(jpeg), options);
    let pixels = decoder.decode().ok()?;
    let info = decoder.info()?;
    let (width, height) = (u32::from(info.width), u32::from(info.height));
    PixelImage::from_bgra(width, height, width as usize * BYTES, pixels).ok()
}

/// 没有任何元数据。`quality` 是 1–100。
pub(super) fn encode_jpeg(image: &PixelImage, quality: u8) -> Option<Bytes> {
    let (width, height) = (u16::try_from(image.width()).ok()?, u16::try_from(image.height()).ok()?);
    let mut jpeg = Vec::with_capacity(image.width() as usize * image.height() as usize / 2);
    let mut encoder = Encoder::new(&mut jpeg, quality);
    // 色度不抽样：抽样之后，屏幕上的彩色小字边缘会糊，识别与模型都更容易读错。
    encoder.set_sampling_factor(SamplingFactor::F_1_1);
    encoder.encode(&tight(image), width, height, ColorType::Bgra).ok()?;
    Some(jpeg.into())
}

/// 不带行填充的像素。
fn tight(image: &PixelImage) -> Cow<'_, [u8]> {
    let row = image.width() as usize * BYTES;
    if image.stride() == row {
        Cow::Borrowed(&image.bytes()[..row * image.height() as usize])
    } else {
        Cow::Owned((0..image.height()).flat_map(|y| image.row(y)).copied().collect())
    }
}

// MARK: 涂黑与裁剪

/// 图像里的一块整像素：右、下边不算在内，一定在图像之内，不为空。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct PixelRect {
    left: u32,
    top: u32,
    right: u32,
    bottom: u32,
}

impl PixelRect {
    /// 完整包住 `rect`（像素坐标）的整像素，裁到 `image` 之内。没有重叠、或 `rect` 不是有限的数时为 `None`。
    pub fn covering(rect: &Rect, image: &PixelImage) -> Option<Self> {
        if ![rect.x, rect.y, rect.width, rect.height].iter().all(|value| value.is_finite()) {
            return None;
        }
        let bounds = Rect::new(0.0, 0.0, f64::from(image.width()), f64::from(image.height()));
        let inside = rect.integral().intersection(&bounds)?;
        Some(Self {
            left: inside.x as u32,
            top: inside.y as u32,
            right: inside.max_x() as u32,
            bottom: inside.max_y() as u32,
        })
    }

    pub fn as_rect(&self) -> Rect {
        Rect::from_edges(self.left.into(), self.top.into(), self.right.into(), self.bottom.into())
    }

    fn columns(&self) -> std::ops::Range<usize> {
        self.left as usize * BYTES..self.right as usize * BYTES
    }
}

/// 整块换成纯黑。不是模糊：模糊可以被还原。
pub(super) fn black_out(image: &mut PixelImage, rect: PixelRect) {
    let stride = image.stride();
    let pixels = image.make_mut();
    for y in rect.top..rect.bottom {
        pixels[y as usize * stride..][rect.columns()].as_chunks_mut::<BYTES>().0.fill([0, 0, 0, 255]);
    }
}

/// 裁出 `rect`。只有落在 `visible` 里的部分有画面，其余是黑的。
pub(super) fn crop(image: &PixelImage, rect: PixelRect, visible: &[PixelRect]) -> PixelImage {
    let mut cropped = PixelImage::filled(rect.right - rect.left, rect.bottom - rect.top, [0, 0, 0]);
    let stride = cropped.stride();
    let pixels = cropped.make_mut();
    for part in visible {
        let (left, right) = (part.left.max(rect.left), part.right.min(rect.right));
        if left >= right {
            continue;
        }
        for y in part.top.max(rect.top)..part.bottom.min(rect.bottom) {
            let source = &image.row(y)[left as usize * BYTES..right as usize * BYTES];
            let start = (y - rect.top) as usize * stride + (left - rect.left) as usize * BYTES;
            pixels[start..start + source.len()].copy_from_slice(source);
        }
    }
    cropped
}

// MARK: 画布

/// 把只覆盖 `coverage` 的画面放到与窗口完整范围（`frame`）对齐的画布上，并缩小到 `scale` 倍。没有画面的部分是黑的。
///
/// 内容块的坐标都相对窗口的完整范围，Hub 在读图时按它们遮挡 L4 的内容：图像必须用同一个坐标系，否则会遮错地方。
pub(super) fn on_window_canvas(image: &PixelImage, coverage: &Rect, frame: &Rect, scale: f64) -> Option<PixelImage> {
    // 画面里超出窗口范围的边缘不属于这个窗口，不要。
    let shown = coverage.intersection(frame)?;
    let (per_x, per_y) = (f64::from(image.width()) / coverage.width, f64::from(image.height()) / coverage.height);
    let mut scale = scale.clamp(0.01, 1.0);
    let longest = (frame.width * per_x).max(frame.height * per_y) * scale;
    if longest > MAX_CANVAS_SIDE {
        scale *= MAX_CANVAS_SIDE / longest;
    }
    let same = |a: f64, b: f64| (a - b).abs() < 1.0;
    if scale >= 0.999
        && same(coverage.x, frame.x)
        && same(coverage.y, frame.y)
        && same(coverage.width, frame.width)
        && same(coverage.height, frame.height)
    {
        return Some(image.clone());
    }

    let side = |length: f64, per: f64| (length * per * scale).round().max(1.0) as u32;
    let (width, height) = (side(frame.width, per_x), side(frame.height, per_y));
    // 两边各自取整到像素：偏差不超过半个像素，远小于读图时遮挡的外扩。
    let span = |from: f64, to: f64, per: f64, limit: u32| {
        let start = ((from * per * scale).round() as u32).min(limit - 1);
        let end = ((to * per * scale).round() as u32).clamp(start + 1, limit);
        (start, end)
    };
    let (left, right) = span(shown.x - frame.x, shown.max_x() - frame.x, per_x, width);
    let (top, bottom) = span(shown.y - frame.y, shown.max_y() - frame.y, per_y, height);
    let source = PixelRect::covering(
        &Rect::new(
            ((shown.x - coverage.x) * per_x).round(),
            ((shown.y - coverage.y) * per_y).round(),
            (shown.width * per_x).round(),
            (shown.height * per_y).round(),
        ),
        image,
    )?;
    let placed = resized(image, source, right - left, bottom - top)?;
    if (left, top, right, bottom) == (0, 0, width, height) {
        return Some(placed);
    }
    let mut canvas = PixelImage::filled(width, height, [0, 0, 0]);
    let stride = canvas.stride();
    let pixels = canvas.make_mut();
    for y in 0..placed.height() {
        let row = placed.row(y);
        let start = (top + y) as usize * stride + left as usize * BYTES;
        pixels[start..start + row.len()].copy_from_slice(row);
    }
    Some(canvas)
}

/// `source` 那一块缩放成 `width` × `height`。大小没变时原样复制，不重新采样。
///
/// 这里只会缩小。屏幕上的文字用 Hamming 缩小之后再识别一遍，错字和用 Lanczos3 的一样少，编码出来小 5%，算得也更快
/// （docs/benchmark.md §7.13）。
fn resized(image: &PixelImage, source: PixelRect, width: u32, height: u32) -> Option<PixelImage> {
    let pixels = tight(image);
    let view = ImageRef::new(image.width(), image.height(), &pixels, PixelType::U8x4).ok()?;
    let mut target = Image::new(width, height, PixelType::U8x4);
    let area = source.as_rect();
    let options = ResizeOptions::new()
        .crop(area.x, area.y, area.width, area.height)
        .use_alpha(false)
        .resize_alg(ResizeAlg::Convolution(FilterType::Hamming));
    Resizer::new().resize(&view, &mut target, &options).ok()?;
    PixelImage::from_bgra(width, height, width as usize * BYTES, target.into_vec()).ok()
}

// MARK: 摘要

/// 画面内容的 SHA-256：宽、高（64 位小端），再逐行的 RGBA。与行填充、通道次序和不使用的 A 无关。
///
/// 同一个面的前后两张用它判断是不是同一幅画面。逐像素相等才算相同：宁可多存一张，不把不同的画面当成同一张。
/// 只对已经涂黑的图像计算——没有脱敏的内容连摘要也不留下。
pub(super) fn pixel_digest(image: &PixelImage) -> Vec<u8> {
    let mut digest = Context::new(&SHA256);
    digest.update(&u64::from(image.width()).to_le_bytes());
    digest.update(&u64::from(image.height()).to_le_bytes());
    let mut row = vec![0; image.width() as usize * BYTES];
    for y in 0..image.height() {
        for (rgba, [b, g, r, _]) in row.as_chunks_mut::<BYTES>().0.iter_mut().zip(image.row(y).as_chunks::<BYTES>().0) {
            *rgba = [*r, *g, *b, 255];
        }
        digest.update(&row);
    }
    digest.finish().as_ref().to_vec()
}
