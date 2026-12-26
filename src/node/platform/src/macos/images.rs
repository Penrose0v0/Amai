//! 保存用的图像：HEIC（ImageIO）。

use amai_node_core::image::PixelImage;
use amai_node_core::platform::{EncodeError, ImageEncoder};
use amai_node_core::sealed::ImageFormat;
use bytes::Bytes;
use objc2::rc::autoreleasepool;
use objc2_core_foundation::{CFDictionary, CFMutableData, CFNumber, CFString};
use objc2_image_io::{CGImageDestination, kCGImageDestinationLossyCompressionQuality};

use super::pixels;

/// 0.3–0.5 之间解码后的可读性分不出高下（E4），取 0.5。
const QUALITY: f64 = 0.5;

/// HEIC 编码。没有状态，可以在多个线程上同时使用。
#[derive(Clone, Copy, Debug, Default)]
pub struct HeicEncoder;

impl ImageEncoder for HeicEncoder {
    fn format(&self) -> ImageFormat {
        ImageFormat::Heic
    }

    fn encode(&self, image: &PixelImage) -> Result<Bytes, EncodeError> {
        autoreleasepool(|_| heic(image)).map_err(|step| EncodeError(step.into()))
    }
}

/// 只给质量，不给任何属性：文件里只有像素、尺寸与色彩。失败时返回做到哪一步，不换别的格式。
fn heic(image: &PixelImage) -> Result<Bytes, &'static str> {
    let image = pixels::cg_image(image).ok_or("image")?;
    let data = CFMutableData::new(None, 0).ok_or("buffer")?;
    let format = CFString::from_static_str("public.heic");
    // SAFETY: 选项为空。
    let destination = unsafe { CGImageDestination::with_data(&data, &format, 1, None) }.ok_or("destination")?;
    // SAFETY: 系统的常量。
    let quality_key = unsafe { kCGImageDestinationLossyCompressionQuality };
    let options = CFDictionary::from_slices(&[quality_key], &[&*CFNumber::new_f64(QUALITY)]);
    // SAFETY: 选项的键是字符串，质量的值是数字。
    let is_finished = unsafe {
        destination.add_image(&image, Some(options.as_opaque()));
        destination.finalize()
    };
    if !is_finished || data.is_empty() {
        return Err("encoder");
    }
    Ok(data.to_vec().into())
}
