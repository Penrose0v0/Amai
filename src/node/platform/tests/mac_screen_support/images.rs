//! 测试用的图像编解码与比较。用系统的 ImageIO，不经被测代码。

use amai_node_core::image::PixelImage;
use objc2_core_foundation::{
    CFData, CFDictionary, CFMutableData, CFNumber, CFRetained, CFString, CGPoint, CGRect, CGSize,
};
use objc2_core_graphics::{
    CGBitmapContextCreate, CGBitmapContextCreateImage, CGColorSpace, CGContext, CGImage, CGImageAlphaInfo,
    CGImageByteOrderInfo, kCGColorSpaceSRGB,
};
use objc2_image_io::{CGImageDestination, CGImageSource, kCGImageDestinationLossyCompressionQuality};

const BGRX: u32 = CGImageAlphaInfo::NoneSkipFirst.0 | CGImageByteOrderInfo::Order32Little.0;

/// 解码成 sRGB 的 BGRA。
pub fn decode(data: &[u8]) -> PixelImage {
    let source = source(data);
    // SAFETY: 没有选项。
    to_pixels(&unsafe { source.image_at_index(0, None) }.expect("decodable image"))
}

pub fn source(data: &[u8]) -> CFRetained<CGImageSource> {
    // SAFETY: 没有选项。
    unsafe { CGImageSource::with_data(&CFData::from_bytes(data), None) }.expect("image source")
}

pub fn to_pixels(image: &CGImage) -> PixelImage {
    let (width, height) = (CGImage::width(Some(image)), CGImage::height(Some(image)));
    let mut pixels = vec![0u8; width * 4 * height];
    with_context(&mut pixels, width, height, width * 4, |context| {
        let bounds = CGRect { origin: CGPoint::ZERO, size: CGSize { width: width as f64, height: height as f64 } };
        CGContext::draw_image(Some(context), bounds, Some(image));
    });
    PixelImage::from_bgra(width as u32, height as u32, width * 4, pixels).expect("matching size")
}

/// 识别器的输入。
pub fn jpeg(image: &PixelImage, quality: f64) -> Vec<u8> {
    let quality = CFNumber::new_f64(quality);
    // SAFETY: 系统的常量。
    let key = unsafe { kCGImageDestinationLossyCompressionQuality };
    encode(image, "public.jpeg", Some(&CFDictionary::from_slices(&[key], &[&*quality])))
}

/// 无损。
pub fn png(image: &PixelImage) -> Vec<u8> {
    encode(image, "public.png", None)
}

fn encode(image: &PixelImage, format: &'static str, options: Option<&CFDictionary<CFString, CFNumber>>) -> Vec<u8> {
    let (width, height) = (image.width() as usize, image.height() as usize);
    let mut pixels = image.bytes().to_vec();
    let image = with_context(&mut pixels, width, height, image.stride(), |context| {
        CGBitmapContextCreateImage(Some(context)).expect("image")
    });
    let data = CFMutableData::new(None, 0).expect("data");
    // SAFETY: 选项的键是字符串，质量的值是数字。
    unsafe {
        let destination = CGImageDestination::with_data(&data, &CFString::from_static_str(format), 1, None)
            .expect("image destination");
        destination.add_image(&image, options.map(|options| options.as_opaque()));
        assert!(destination.finalize());
    }
    data.to_vec()
}

fn with_context<T>(
    pixels: &mut [u8],
    width: usize,
    height: usize,
    stride: usize,
    body: impl FnOnce(&CGContext) -> T,
) -> T {
    // SAFETY: 系统的常量。
    let space = CGColorSpace::with_name(Some(unsafe { kCGColorSpaceSRGB })).expect("sRGB");
    // SAFETY: `pixels` 比上下文活得长；尺寸与行宽由调用方保证相符。
    let context =
        unsafe { CGBitmapContextCreate(pixels.as_mut_ptr().cast(), width, height, 8, stride, Some(&space), BGRX) }
            .expect("bitmap context");
    body(&context)
}

/// 逐通道（R、G、B）的平均绝对误差。
pub fn mean_difference(a: &PixelImage, b: &PixelImage) -> [f64; 3] {
    let mut sums = [0u64; 3];
    let mut count = 0u64;
    for (a, b) in pairs(a, b) {
        for channel in 0..3 {
            sums[channel] += u64::from(a[channel].abs_diff(b[channel]));
        }
        count += 1;
    }
    sums.map(|sum| sum as f64 / count as f64)
}

/// 有通道相差超过 `tolerance` 的像素所占的比例。
pub fn different_pixels(a: &PixelImage, b: &PixelImage, tolerance: u8) -> f64 {
    let is_close = |(a, b): &([u8; 3], [u8; 3])| is_close(*a, *b, tolerance);
    let total = f64::from(a.width()) * f64::from(a.height());
    1.0 - pairs(a, b).filter(is_close).count() as f64 / total
}

fn pairs(a: &PixelImage, b: &PixelImage) -> impl Iterator<Item = ([u8; 3], [u8; 3])> {
    assert_eq!((a.width(), a.height()), (b.width(), b.height()));
    pixels(a).zip(pixels(b))
}

/// 全部像素的 R、G、B，逐行。
pub fn pixels(image: &PixelImage) -> impl Iterator<Item = [u8; 3]> {
    (0..image.height()).flat_map(|y| image.row(y).as_chunks::<4>().0.iter().map(|[b, g, r, _]| [*r, *g, *b]))
}

/// 一个像素的 R、G、B。
pub fn pixel(image: &PixelImage, x: f64, y: f64) -> [u8; 3] {
    let [b, g, r, _] = image.row(y as u32).as_chunks::<4>().0[x as usize];
    [r, g, b]
}

pub fn is_close(a: [u8; 3], b: [u8; 3], tolerance: u8) -> bool {
    a.iter().zip(b).all(|(a, b)| a.abs_diff(b) <= tolerance)
}
