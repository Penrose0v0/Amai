//! 截图上的像素范围：坐标换算、涂黑、按窗口裁剪、识别用的编码。
//!
//! 一张整屏截图有几十 MB，所以裁剪只记下范围（[`PixelView`]），不复制像素；只有涂黑要改像素时才复制一次。

use std::cell::RefCell;
use std::fmt;

use bytes::Bytes;
use fast_image_resize::images::{Image, ImageRef};
use fast_image_resize::{FilterType, PixelType, ResizeAlg, ResizeOptions, Resizer};
use jpeg_encoder::{Encoder, ImageBuffer, JpegColorType, QuantizationTableType, SamplingFactor};

use super::inventory::WindowInfo;
use crate::geometry::{DisplayGeometry, Rect};
use crate::image::PixelImage;
use crate::platform::EncodeError;

const BYTES: usize = PixelImage::BYTES_PER_PIXEL;

/// 图像里的一块像素，原点左上。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PixelRect {
    pub x: u32,
    pub y: u32,
    pub width: u32,
    pub height: u32,
}

impl PixelRect {
    pub const fn new(x: u32, y: u32, width: u32, height: u32) -> Self {
        Self { x, y, width, height }
    }

    const fn max_x(&self) -> u32 {
        self.x + self.width
    }

    const fn max_y(&self) -> u32 {
        self.y + self.height
    }

    fn union(&self, other: &Self) -> Self {
        let (x, y) = (self.x.min(other.x), self.y.min(other.y));
        Self::new(x, y, self.max_x().max(other.max_x()) - x, self.max_y().max(other.max_y()) - y)
    }
}

// MARK: 坐标换算

/// 一块显示器的截图与全局坐标之间的换算。截图按目标高度缩放过、宽高各自取整到偶数，所以两个方向的比例分开算。
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct DisplayMapping {
    pub display: DisplayGeometry,
    pub pixel_width: u32,
    pub pixel_height: u32,
}

impl DisplayMapping {
    pub fn new(display: DisplayGeometry, image: &PixelImage) -> Self {
        Self { display, pixel_width: image.width(), pixel_height: image.height() }
    }

    fn scale_x(&self) -> f64 {
        f64::from(self.pixel_width) / self.display.bounds.width
    }

    fn scale_y(&self) -> f64 {
        f64::from(self.pixel_height) / self.display.bounds.height
    }

    /// 全局坐标的矩形在截图里覆盖到的像素：向外取整，再裁到截图范围内。完全落在这块显示器之外时没有结果。
    pub fn pixel_rect(&self, rect: &Rect) -> Option<PixelRect> {
        let (scale_x, scale_y) = (self.scale_x(), self.scale_y());
        let bounds = &self.display.bounds;
        let scaled = Rect::new(
            (rect.x - bounds.x) * scale_x,
            (rect.y - bounds.y) * scale_y,
            rect.width * scale_x,
            rect.height * scale_y,
        );
        let image = Rect::new(0.0, 0.0, f64::from(self.pixel_width), f64::from(self.pixel_height));
        let inside = scaled.integral().intersection(&image)?;
        // 都是截图范围内的整数。
        Some(PixelRect::new(inside.x as u32, inside.y as u32, inside.width as u32, inside.height as u32))
    }

    pub fn global_rect(&self, rect: &PixelRect) -> Rect {
        let (scale_x, scale_y) = (self.scale_x(), self.scale_y());
        Rect::new(
            self.display.bounds.x + f64::from(rect.x) / scale_x,
            self.display.bounds.y + f64::from(rect.y) / scale_y,
            f64::from(rect.width) / scale_x,
            f64::from(rect.height) / scale_y,
        )
    }
}

// MARK: 涂黑

/// 确认不了涂黑的位置。调用方必须丢弃这张截图，而不是退回未涂黑的原图。
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
#[error("excluded regions could not be masked")]
pub(super) struct RedactionFailed;

/// 把 `regions`（全局坐标）在截图上涂成纯黑。**必须在文字识别与任何后续处理之前调用。**
/// 用纯黑而不是模糊：模糊可以被还原。
///
/// 范围向外多涂一个像素，盖住缩放取整的误差。这块显示器上没有需要涂黑的区域时不复制像素。
pub(super) fn blackout(
    image: &mut PixelImage,
    regions: &[Rect],
    mapping: &DisplayMapping,
) -> Result<(), RedactionFailed> {
    let (scale_x, scale_y) = (mapping.scale_x(), mapping.scale_y());
    let mut targets = Vec::with_capacity(regions.len());
    for region in regions {
        let region = region.outset(1.0 / scale_x, 1.0 / scale_y);
        // 坐标或比例不是有限的数时，换算出的结果会被当成"不在这块屏幕上"。
        let values = [scale_x, scale_y, region.x, region.y, region.width, region.height];
        if !values.iter().all(|value| value.is_finite()) {
            return Err(RedactionFailed);
        }
        targets.extend(mapping.pixel_rect(&region));
    }
    if targets.is_empty() {
        return Ok(());
    }
    let stride = image.stride();
    let pixels = image.make_mut();
    for target in targets {
        let (left, right) = (target.x as usize * BYTES, target.max_x() as usize * BYTES);
        for y in target.y as usize..target.max_y() as usize {
            for pixel in pixels[y * stride + left..y * stride + right].as_chunks_mut::<BYTES>().0 {
                pixel.copy_from_slice(&[0, 0, 0, 255]);
            }
        }
    }
    Ok(())
}

// MARK: 裁剪

/// 一张图里的一块，不复制像素。不属于它的部分（上层窗口盖住的地方）读出来是纯黑。
#[derive(Clone)]
pub struct PixelView {
    image: PixelImage,
    rect: PixelRect,
    /// `rect` 里真正属于它的部分（`image` 的坐标），按左边缘排序。为空表示整块都是。
    parts: Vec<PixelRect>,
}

impl PixelView {
    pub fn whole(image: PixelImage) -> Self {
        let rect = PixelRect::new(0, 0, image.width(), image.height());
        Self { image, rect, parts: Vec::new() }
    }

    pub fn width(&self) -> u32 {
        self.rect.width
    }

    pub fn height(&self) -> u32 {
        self.rect.height
    }

    /// 第 `y` 行里属于它的各段：起始列与像素。从左到右，互不重叠（向外取整会让相邻的两块重叠一个像素）。
    pub(crate) fn spans(&self, y: u32) -> impl Iterator<Item = (usize, &[u8])> {
        let row_y = self.rect.y + y;
        let row = self.image.row(row_y);
        let whole = self.parts.is_empty().then_some(&self.rect);
        let parts = self.parts.iter().filter(move |part| part.y <= row_y && row_y < part.max_y());
        let mut covered = self.rect.x;
        whole.into_iter().chain(parts).filter_map(move |part| {
            let (start, end) = (part.x.max(covered), part.max_x());
            (start < end).then(|| {
                covered = end;
                ((start - self.rect.x) as usize, &row[start as usize * BYTES..end as usize * BYTES])
            })
        })
    }

    /// 第 `y` 行完整的像素，不属于它的部分为黑。
    fn copy_row(&self, y: u32, row: &mut Vec<u8>) {
        row.clear();
        row.resize(self.width() as usize * BYTES, 0);
        for (start, pixels) in self.spans(y) {
            row[start * BYTES..][..pixels.len()].copy_from_slice(pixels);
        }
    }

    /// 复制成独立的图像，不再引用原来的整屏截图。
    pub fn to_image(&self) -> PixelImage {
        let mut pixels = Vec::with_capacity(self.width() as usize * self.height() as usize * BYTES);
        let mut row = Vec::new();
        for y in 0..self.height() {
            self.copy_row(y, &mut row);
            pixels.extend_from_slice(&row);
        }
        PixelImage::from_bgra(self.width(), self.height(), self.width() as usize * BYTES, pixels)
            .expect("the buffer was sized for the view")
    }
}

/// 只有范围，没有像素。
impl fmt::Debug for PixelView {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "PixelView({:?} of {:?}, {} parts)", self.rect, self.image, self.parts.len())
    }
}

/// 从显示器截图里裁出的一个窗口的画面。只存在于内存里（尚未脱敏）。
#[derive(Clone, Debug)]
pub struct WindowImage {
    pub display_id: u32,
    pub view: PixelView,
    /// 这张图覆盖的范围（全局坐标）：窗口可见区域在这块显示器上的外接矩形。
    pub coverage: Rect,
}

/// 小于此边长（像素）的裁剪没有可识别的内容。
const MINIMUM_CROP_SIDE: u32 = 16;

/// 裁出窗口在这块显示器上的可见部分。上层窗口盖住的地方是黑的，别的窗口的内容不会混进这个窗口的图像与文字里。
/// 窗口在这块显示器上不可见、或露出来的太小时没有结果。
pub fn crop_window(window: &WindowInfo, image: &PixelImage, mapping: &DisplayMapping) -> Option<WindowImage> {
    let mut parts: Vec<PixelRect> = window.visible_region.iter().filter_map(|part| mapping.pixel_rect(part)).collect();
    let rect = parts.iter().copied().reduce(|bounds, part| bounds.union(&part))?;
    if rect.width < MINIMUM_CROP_SIDE || rect.height < MINIMUM_CROP_SIDE {
        return None;
    }
    if parts.len() == 1 {
        parts.clear();
    }
    parts.sort_by_key(|part| part.x);
    Some(WindowImage {
        display_id: mapping.display.display_id,
        view: PixelView { image: image.clone(), rect, parts },
        coverage: mapping.global_rect(&rect),
    })
}

// MARK: 识别用的 JPEG

/// 量化表与色度抽样取自 ImageIO 在质量 0.9 时写出的文件（macOS 版识别文字一直用它）：
/// 两个平台送去识别的画面损失相同，识别结果不因编码器而变。
mod recognition_quality {
    pub(super) const LUMA: [u16; 64] = [
        1, 1, 1, 2, 3, 4, 5, 6, //
        1, 1, 1, 2, 3, 4, 5, 6, //
        1, 1, 2, 3, 4, 5, 6, 7, //
        2, 2, 3, 4, 5, 6, 7, 8, //
        3, 3, 4, 5, 6, 7, 8, 9, //
        4, 4, 5, 6, 7, 8, 9, 9, //
        5, 5, 6, 7, 8, 9, 9, 9, //
        6, 6, 7, 8, 9, 9, 9, 9,
    ];
    pub(super) const CHROMA: [u16; 64] = [
        1, 1, 2, 4, 9, 9, 9, 9, //
        1, 2, 2, 6, 9, 9, 9, 9, //
        2, 2, 5, 9, 9, 9, 9, 9, //
        4, 6, 9, 9, 9, 9, 9, 9, //
        9, 9, 9, 9, 9, 9, 9, 9, //
        9, 9, 9, 9, 9, 9, 9, 9, //
        9, 9, 9, 9, 9, 9, 9, 9, //
        9, 9, 9, 9, 9, 9, 9, 9,
    ];
}

impl PixelView {
    /// 编码成送去识别文字的 JPEG。没有任何元数据。
    pub fn to_recognition_jpeg(&self) -> Result<Bytes, EncodeError> {
        let failed = |error: &dyn fmt::Display| EncodeError(error.to_string());
        let width = u16::try_from(self.width()).map_err(|error| failed(&error))?;
        let height = u16::try_from(self.height()).map_err(|error| failed(&error))?;
        // 屏幕内容在这个质量下通常不到每像素 1 字节。
        let mut jpeg = Vec::with_capacity(self.width() as usize * self.height() as usize / 2);
        let mut encoder = Encoder::new(&mut jpeg, 90);
        encoder.set_sampling_factor(SamplingFactor::F_2_2);
        encoder.set_quantization_tables(
            QuantizationTableType::Custom(Box::new(recognition_quality::LUMA)),
            QuantizationTableType::Custom(Box::new(recognition_quality::CHROMA)),
        );
        let rows = YcbcrRows { view: self, width, height, scratch: RefCell::default() };
        encoder.encode_image(rows).map_err(|error| failed(&error))?;
        Ok(jpeg.into())
    }
}

/// 逐行换成 YCbCr。色度取 2×2 的平均：编码器抽样时只取四个像素里的一个，彩色文字的边缘会出现杂色。
struct YcbcrRows<'a> {
    view: &'a PixelView,
    width: u16,
    height: u16,
    scratch: RefCell<RowScratch>,
}

#[derive(Default)]
struct RowScratch {
    current: Vec<u8>,
    next: Vec<u8>,
    cb: Vec<u8>,
    cr: Vec<u8>,
}

impl ImageBuffer for YcbcrRows<'_> {
    fn get_jpeg_color_type(&self) -> JpegColorType {
        JpegColorType::Ycbcr
    }

    fn width(&self) -> u16 {
        self.width
    }

    fn height(&self) -> u16 {
        self.height
    }

    fn fill_buffers(&self, y: u16, buffers: &mut [Vec<u8>; 4]) {
        let RowScratch { current, next, cb, cr } = &mut *self.scratch.borrow_mut();
        let [luma, blue, red, _] = buffers;
        let y = u32::from(y);
        self.view.copy_row(y, current);
        luma.extend(current.as_chunks::<BYTES>().0.iter().map(|pixel| {
            let (b, g, r) = (i32::from(pixel[0]), i32::from(pixel[1]), i32::from(pixel[2]));
            ((19_595 * r + 38_470 * g + 7_471 * b + 0x7FFF) >> 16) as u8
        }));
        // 色度在上下两行之间共用：偶数行算出来，奇数行照抄。
        if y % 2 == 0 {
            self.view.copy_row((y + 1).min(self.view.height() - 1), next);
            cb.clear();
            cr.clear();
            for (above, below) in current.chunks(2 * BYTES).zip(next.chunks(2 * BYTES)) {
                // 宽度为奇数时最后一列只有一个像素，用它自己凑成一对。
                let right = above.len() - BYTES;
                let sum = |channel: usize| {
                    i32::from(above[channel])
                        + i32::from(above[right + channel])
                        + i32::from(below[channel])
                        + i32::from(below[right + channel])
                };
                let (b, g, r) = (sum(0), sum(1), sum(2));
                let chroma = |weighted: i32| ((weighted + (128 << 18) + 0x1FFFF) >> 18) as u8;
                let pair = [chroma(-11_059 * r - 21_709 * g + 32_768 * b), chroma(32_768 * r - 27_439 * g - 5_329 * b)];
                for _ in 0..above.len() / BYTES {
                    cb.push(pair[0]);
                    cr.push(pair[1]);
                }
            }
        }
        blue.extend_from_slice(cb);
        red.extend_from_slice(cr);
    }
}

// MARK: 缩小

/// 高度超过 `max_height` 时等比缩小，宽高取偶数（视频编码的要求）。不超过时原样返回，不复制像素。
pub fn downscaled(image: &PixelImage, max_height: u32) -> Result<PixelImage, EncodeError> {
    if image.height() <= max_height || max_height == 0 {
        return Ok(image.clone());
    }
    let failed = |error: &dyn fmt::Display| EncodeError(error.to_string());
    let even = |length: f64| ((length as u32) & !1).max(2);
    let ratio = f64::from(max_height) / f64::from(image.height());
    let (width, height) = (even(f64::from(image.width()) * ratio), even(f64::from(max_height)));

    // 行尾的填充当作多出来的列，再裁掉。最后一行可以没有填充，那时少看一行也不行，只好先整理成紧密排列。
    let stride_width = image.stride() / BYTES;
    let padded =
        image.stride().is_multiple_of(BYTES) && image.bytes().len() >= image.stride() * image.height() as usize;
    let tight = (!padded).then(|| PixelView::whole(image.clone()).to_image());
    let (source, source_width) = match &tight {
        Some(tight) => (tight.bytes(), image.width()),
        None => (image.bytes(), u32::try_from(stride_width).map_err(|error| failed(&error))?),
    };
    let source =
        ImageRef::new(source_width, image.height(), source, PixelType::U8x4).map_err(|error| failed(&error))?;
    let mut target = Image::new(width, height, PixelType::U8x4);
    let options = ResizeOptions::new()
        .crop(0.0, 0.0, f64::from(image.width()), f64::from(image.height()))
        // A 不使用，不能当作透明度参与计算。
        .use_alpha(false)
        .resize_alg(ResizeAlg::Convolution(FilterType::CatmullRom));
    Resizer::new().resize(&source, &mut target, &options).map_err(|error| failed(&error))?;
    PixelImage::from_bgra(width, height, width as usize * BYTES, target.into_vec()).map_err(|error| failed(&error))
}

#[cfg(test)]
mod tests {
    use zune_jpeg::JpegDecoder;
    use zune_jpeg::zune_core::bytestream::ZCursor;

    use super::*;
    use crate::perception::windows::fixtures::{
        BLACK, Color, DESKTOP, GREEN, MAIN, RED, SECRET, SIDE, VAULT, canvas, count, excluding, fill, inventory, pixel,
        window,
    };
    use crate::perception::windows::{WindowFilter, WindowInventory};
    use crate::platform::{RawWindow, WindowListSnapshot};

    /// 1000×800 的显示器，截图缩到一半。
    const HALF: DisplayMapping = DisplayMapping { display: MAIN, pixel_width: 500, pixel_height: 400 };

    #[test]
    fn global_rects_map_to_pixels_and_back() {
        let mapped = HALF.pixel_rect(&Rect::new(100.0, 200.0, 400.0, 300.0)).unwrap();
        assert_eq!(mapped, PixelRect::new(50, 100, 200, 150));
        assert_eq!(HALF.global_rect(&mapped), Rect::new(100.0, 200.0, 400.0, 300.0));
        // 向外取整，并裁到图像之内。
        let corner = HALF.pixel_rect(&Rect::new(901.0, 701.0, 500.0, 500.0));
        assert_eq!(corner, Some(PixelRect::new(450, 350, 50, 50)));
        assert_eq!(HALF.pixel_rect(&Rect::new(2000.0, 0.0, 100.0, 100.0)), None);
        // 不在原点的显示器，两个方向的比例不同。
        let side = DisplayMapping { display: SIDE, pixel_width: 1440, pixel_height: 1078 };
        let rect = side.pixel_rect(&Rect::new(1100.0, 50.0, 200.0, 100.0)).unwrap();
        assert_eq!((rect.x, rect.width), (180, 360));
        assert_eq!((rect.y, rect.max_y()), (89, 270));
        // 在主屏左上方的显示器：全局坐标为负。
        let display = DisplayGeometry { display_id: 3, bounds: Rect::new(-1600.0, -900.0, 1600.0, 900.0) };
        let left = DisplayMapping { display, pixel_width: 3200, pixel_height: 1800 };
        assert_eq!(
            left.pixel_rect(&Rect::new(-100.0, -50.0, 300.0, 300.0)),
            Some(PixelRect::new(3000, 1700, 200, 100))
        );
    }

    #[test]
    fn a_fully_visible_window_is_cropped_without_copying() {
        let image = canvas(500, 400, &[(PixelRect::new(50, 100, 200, 150), RED)]);
        let inventory = inventory(&[window(1, Rect::new(100.0, 200.0, 400.0, 300.0))], None, &excluding([]));
        let crop = crop_window(&inventory.windows[0], &image, &HALF).unwrap();
        assert_eq!(crop.display_id, 1);
        assert_eq!(crop.coverage, Rect::new(100.0, 200.0, 400.0, 300.0));
        assert_eq!((crop.view.width(), crop.view.height()), (200, 150));
        assert_eq!(crop.view.image.bytes().as_ptr(), image.bytes().as_ptr());
        assert_eq!(count(&crop.view.to_image(), RED), 200 * 150);
    }

    #[test]
    fn the_covered_part_of_a_window_is_black() {
        // 上层窗口（绿）盖住下层窗口（红）的右下角。
        let image =
            canvas(500, 400, &[(PixelRect::new(50, 50, 200, 200), RED), (PixelRect::new(150, 150, 200, 200), GREEN)]);
        let list = [window(2, Rect::new(300.0, 300.0, 400.0, 400.0)), window(1, Rect::new(100.0, 100.0, 400.0, 400.0))];
        let inventory = inventory(&list, None, &excluding([]));
        let crop = |id| crop_window(inventory.window(id).unwrap(), &image, &HALF).unwrap().view.to_image();
        let lower = crop(1);
        assert_eq!((lower.width(), lower.height()), (200, 200));
        for (x, y) in [(10, 10), (190, 10), (10, 190)] {
            assert_eq!(pixel(&lower, x, y), RED);
        }
        assert_eq!(pixel(&lower, 150, 150), BLACK);
        assert_eq!(count(&lower, GREEN), 0);
        assert_eq!(count(&crop(2), GREEN), 200 * 200);
    }

    #[test]
    fn a_window_on_another_display_or_too_small_to_read_has_no_image() {
        let image = canvas(500, 400, &[]);
        let snapshot = WindowListSnapshot {
            windows: vec![window(1, Rect::new(1100.0, 100.0, 300.0, 300.0))],
            displays: vec![MAIN, SIDE],
        };
        let filter = WindowFilter { minimum_visible_fraction: 0.0, ..Default::default() };
        let elsewhere = WindowInventory::build(&snapshot, None, &filter, &excluding([]), false);
        assert!(crop_window(&elsewhere.windows[0], &image, &HALF).is_none());
        // 只露出 20 个单位高（10 个像素）的一条。
        let list = [window(2, Rect::new(0.0, 20.0, 1000.0, 780.0)), window(3, Rect::new(0.0, 0.0, 400.0, 400.0))];
        let snapshot = WindowListSnapshot { windows: list.to_vec(), displays: vec![MAIN] };
        let sliver = WindowInventory::build(&snapshot, None, &filter, &excluding([]), false);
        assert!(crop_window(sliver.window(3).unwrap(), &image, &HALF).is_none());
    }

    #[test]
    fn excluded_windows_are_painted_pure_black() {
        // 被排除的窗口被一个普通窗口（红）盖住一角。
        let original =
            canvas(500, 400, &[(PixelRect::new(100, 100, 200, 200), SECRET), (PixelRect::new(50, 50, 100, 100), RED)]);
        let vault = RawWindow { app_id: Some(VAULT.into()), ..window(2, Rect::new(200.0, 200.0, 400.0, 400.0)) };
        let list = [window(1, Rect::new(100.0, 100.0, 200.0, 200.0)), vault];
        let inventory = inventory(&list, None, &excluding([VAULT]));
        let mut masked = original.clone();
        blackout(&mut masked, &inventory.excluded_regions, &HALF).unwrap();
        assert_eq!(count(&masked, SECRET), 0);
        assert!(count(&original, SECRET) > 0, "the original is untouched");
        for (x, y) in [(151, 151), (299, 299), (100, 299), (299, 100), (200, 200)] {
            assert_eq!(pixel(&masked, x, y), BLACK, "({x}, {y})");
        }
        // 盖在上面的窗口与别处不受影响（边界向外多涂一个像素除外）。
        for (x, y, color) in [(60, 60, RED), (140, 140, RED), (400, 50, DESKTOP), (310, 310, DESKTOP)] {
            assert_eq!(pixel(&masked, x, y), color, "({x}, {y})");
        }
        let above = crop_window(&inventory.windows[0], &masked, &HALF).unwrap();
        assert_eq!(pixel(&above.view.to_image(), 50, 50), RED);
    }

    /// 截图缩小过：窗口边缘与别处混在同一个像素里，只涂窗口自己的范围会留下一条边。
    #[test]
    fn blackout_covers_the_blurred_edge_of_a_scaled_screenshot() {
        let mapping = DisplayMapping { display: MAIN, pixel_width: 300, pixel_height: 240 };
        let window = Rect::new(333.0, 251.0, 100.0, 77.0);
        let mut image = canvas(300, 240, &[]);
        // 缩小之后，露出来的部分向每个方向各多占一个像素。
        let touched = mapping.pixel_rect(&window).unwrap();
        let blurred = PixelRect::new(touched.x, touched.y, touched.width, touched.height);
        fill(&mut image, blurred, SECRET);
        blackout(&mut image, &[window], &mapping).unwrap();
        assert_eq!(count(&image, SECRET), 0);
        assert_eq!(pixel(&image, touched.x - 1, touched.y), BLACK);
        assert_eq!(pixel(&image, touched.x - 2, touched.y), DESKTOP);
    }

    #[test]
    fn nothing_to_black_out_leaves_the_pixels_shared() {
        let image = canvas(500, 400, &[]);
        for regions in [vec![], vec![Rect::new(1200.0, 0.0, 100.0, 100.0)]] {
            let mut same = image.clone();
            blackout(&mut same, &regions, &HALF).unwrap();
            assert_eq!(same.bytes().as_ptr(), image.bytes().as_ptr());
        }
    }

    #[test]
    fn positions_that_cannot_be_computed_fail_instead_of_masking_nothing() {
        let mut image = canvas(500, 400, &[]);
        let broken = [Rect::new(f64::NAN, 0.0, 10.0, 10.0), Rect::new(0.0, 0.0, f64::INFINITY, 10.0)];
        for region in broken {
            assert_eq!(blackout(&mut image, &[region], &HALF), Err(RedactionFailed));
        }
        let empty = DisplayMapping { display: DisplayGeometry { display_id: 1, bounds: Rect::default() }, ..HALF };
        assert_eq!(blackout(&mut image, &[Rect::new(0.0, 0.0, 10.0, 10.0)], &empty), Err(RedactionFailed));
    }

    fn decode(jpeg: &Bytes) -> (usize, usize, Vec<u8>) {
        let mut decoder = JpegDecoder::new(ZCursor::new(jpeg.as_ref()));
        let pixels = decoder.decode().unwrap();
        let info = decoder.info().unwrap();
        (usize::from(info.width), usize::from(info.height), pixels)
    }

    #[test]
    fn recognition_jpeg_keeps_the_picture_and_the_black_parts() {
        // 奇数边长：编码器要自己补齐到 16 的倍数。
        let image = canvas(501, 401, &[(PixelRect::new(0, 0, 301, 233), RED)]);
        let mapping = DisplayMapping::new(MAIN, &image);
        let list = [window(2, Rect::new(300.0, 200.0, 200.0, 100.0)), window(1, MAIN.bounds)];
        let inventory = inventory(&list, None, &excluding([]));
        let crop = crop_window(inventory.window(1).unwrap(), &image, &mapping).unwrap();
        let (width, height, rgb) = decode(&crop.view.to_recognition_jpeg().unwrap());
        assert_eq!((width, height), (501, 401));
        let at = |x: usize, y: usize| &rgb[(y * width + x) * 3..][..3];
        let close = |x, y, [b, g, r]: Color| at(x, y).iter().zip([r, g, b]).all(|(a, b)| a.abs_diff(b) <= 3);
        assert!(close(20, 20, RED), "{:?}", at(20, 20));
        assert!(close(480, 380, DESKTOP), "{:?}", at(480, 380));
        assert!(close(200, 120, BLACK), "{:?}", at(200, 120));
    }

    #[test]
    fn downscaling_keeps_even_sides_and_ignores_row_padding() {
        let image = canvas(1001, 501, &[(PixelRect::new(0, 0, 500, 501), RED)]);
        let small = downscaled(&image, 251).unwrap();
        assert_eq!((small.width(), small.height()), (500, 250));
        assert_eq!(pixel(&small, 10, 10), RED);
        assert_eq!(pixel(&small, 490, 240), DESKTOP);
        assert_eq!(downscaled(&image, 501).unwrap().bytes().as_ptr(), image.bytes().as_ptr());

        // 行尾有填充，且最后一行没有。
        let stride = 1001 * 4 + 28;
        let mut padded = vec![255; stride * 500 + 1001 * 4];
        for y in 0..501 {
            padded[y * stride..][..1001 * 4].copy_from_slice(image.row(y as u32));
        }
        let padded = PixelImage::from_bgra(1001, 501, stride, padded).unwrap();
        assert_eq!(downscaled(&padded, 251).unwrap().bytes(), small.bytes());
    }
}
