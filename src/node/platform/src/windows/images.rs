//! 保存用的图像编码：JPEG。
//!
//! 系统的 HEIC 编码器是商店里的扩展，不一定装着；JPEG 不依赖系统。

use amai_node_core::image::PixelImage;
use amai_node_core::platform::{EncodeError, ImageEncoder};
use amai_node_core::sealed::ImageFormat;
use bytes::Bytes;
use jpeg_encoder::{Encoder, ImageBuffer, JpegColorType, SamplingFactor, rgb_to_ycbcr};
use zune_jpeg::JpegDecoder;
use zune_jpeg::zune_core::bytestream::ZCursor;
use zune_jpeg::zune_core::colorspace::ColorSpace;
use zune_jpeg::zune_core::options::DecoderOptions;

pub struct JpegImages;

impl JpegImages {
    /// 小字的可读性与 macOS 版的 HEIC（质量 0.5）相当，再低就开始读错；大小约为它的 1.6 倍。
    const QUALITY: u8 = 85;
}

impl ImageEncoder for JpegImages {
    fn format(&self) -> ImageFormat {
        ImageFormat::Jpeg
    }

    fn encode(&self, image: &PixelImage) -> Result<Bytes, EncodeError> {
        let side = |side: u32| u16::try_from(side).map_err(|_| EncodeError("image is too large for JPEG".into()));
        let rows = Rows { image, width: side(image.width())?, height: side(image.height())? };
        // 屏幕内容通常不到每像素 1.5 比特。
        let mut jpeg = Vec::with_capacity(image.width() as usize * image.height() as usize / 5);
        let mut encoder = Encoder::new(&mut jpeg, Self::QUALITY);
        encoder.set_sampling_factor(SamplingFactor::F_2_2);
        // 多扫一遍，换来小 8%。
        encoder.set_optimized_huffman_tables(true);
        encoder.encode_image(rows).map_err(|error| EncodeError(error.to_string()))?;
        Ok(jpeg.into())
    }
}

/// 解开自己编码的一张；读不出来时为 `None`。
pub(super) fn decode(jpeg: &[u8]) -> Option<PixelImage> {
    let options = DecoderOptions::default().jpeg_set_out_colorspace(ColorSpace::BGRA);
    let mut decoder = JpegDecoder::new_with_options(ZCursor::new(jpeg), options);
    let pixels = decoder.decode().ok()?;
    let (width, height) = decoder.dimensions()?;
    PixelImage::from_bgra(width as u32, height as u32, width * 4, pixels).ok()
}

/// 逐行换成 YCbCr。编码器降低色度的分辨率时每 2×2 只取左上一个像素，彩色文字的边缘会出现杂色：这里先换成四个的平均。
struct Rows<'a> {
    image: &'a PixelImage,
    width: u16,
    height: u16,
}

impl Rows<'_> {
    fn pixels(&self, y: u32) -> &[[u8; 4]] {
        self.image.row(y).as_chunks().0
    }
}

impl ImageBuffer for Rows<'_> {
    fn get_jpeg_color_type(&self) -> JpegColorType {
        JpegColorType::Ycbcr
    }

    fn width(&self) -> u16 {
        self.width
    }

    fn height(&self) -> u16 {
        self.height
    }

    fn fill_buffers(&self, y: u16, [luma, blue, red, _]: &mut [Vec<u8>; 4]) {
        let y = u32::from(y);
        let row = self.pixels(y);
        luma.extend(row.iter().map(|&[b, g, r, _]| rgb_to_ycbcr(r, g, b).0));

        let last = self.image.height() - 1;
        if y % 2 == 1 && y != last {
            // 编码器只读偶数行的色度；最后一行会被重复用来补满边上的块，所以要有。
            blue.resize(blue.len() + row.len(), 128);
            red.resize(red.len() + row.len(), 128);
            return;
        }
        let top = y - y % 2;
        let (upper, lower) = (self.pixels(top), self.pixels((top + 1).min(last)));
        for (upper, lower) in upper.chunks(2).zip(lower.chunks(2)) {
            let four = [upper[0], upper[upper.len() - 1], lower[0], lower[lower.len() - 1]];
            let mean = |channel: usize| (four.iter().map(|pixel| u32::from(pixel[channel])).sum::<u32>() + 2) / 4;
            let (_, cb, cr) = rgb_to_ycbcr(mean(2) as u8, mean(1) as u8, mean(0) as u8);
            blue.resize(blue.len() + upper.len(), cb);
            red.resize(red.len() + upper.len(), cr);
        }
    }
}

#[cfg(test)]
mod tests {
    use zune_jpeg::JpegDecoder;
    use zune_jpeg::zune_core::bytestream::ZCursor;
    use zune_jpeg::zune_core::colorspace::ColorSpace;
    use zune_jpeg::zune_core::options::DecoderOptions;

    use super::*;

    /// 行尾带填充：编码时不能把它当成像素。
    fn image(width: u32, height: u32, pixel: impl Fn(u32, u32) -> [u8; 3]) -> PixelImage {
        let stride = width as usize * 4 + 12;
        let mut data = vec![0xee; stride * height as usize];
        for y in 0..height {
            for x in 0..width {
                let [r, g, b] = pixel(x, y);
                let at = y as usize * stride + x as usize * 4;
                data[at..at + 4].copy_from_slice(&[b, g, r, 0xff]);
            }
        }
        PixelImage::from_bgra(width, height, stride, data).unwrap()
    }

    fn encode(image: &PixelImage) -> Bytes {
        JpegImages.encode(image).unwrap()
    }

    /// 解码后的 RGB，每像素 3 字节，没有填充。
    fn decode(jpeg: &[u8]) -> (usize, usize, Vec<u8>) {
        let options = DecoderOptions::default().jpeg_set_out_colorspace(ColorSpace::RGB);
        let mut decoder = JpegDecoder::new_with_options(ZCursor::new(jpeg), options);
        let pixels = decoder.decode().unwrap();
        let info = decoder.info().unwrap();
        (info.width.into(), info.height.into(), pixels)
    }

    #[test]
    fn every_size_keeps_its_pixels() {
        for (width, height) in [(1, 1), (2, 2), (17, 9), (16, 16), (31, 34), (64, 47)] {
            for color in [[255, 255, 255], [0, 0, 0], [200, 30, 40], [20, 120, 220]] {
                let (w, h, pixels) = decode(&encode(&image(width, height, |_, _| color)));
                assert_eq!((w, h), (width as usize, height as usize));
                let far = pixels.iter().enumerate().any(|(i, &value)| value.abs_diff(color[i % 3]) > 3);
                assert!(!far, "{width}×{height} {color:?}");
            }
            let gradient = |x: u32, y: u32| [(x * 3) as u8, (y * 4) as u8, 128];
            let (w, _, pixels) = decode(&encode(&image(width, height, gradient)));
            for (i, pixel) in pixels.chunks(3).enumerate() {
                let expected = gradient((i % w) as u32, (i / w) as u32);
                let off = pixel.iter().zip(expected).map(|(&a, b)| a.abs_diff(b)).max();
                assert!(off <= Some(8), "{width}×{height} at {i}: {pixel:?} {expected:?}");
            }
        }
    }

    #[test]
    fn thin_coloured_strokes_do_not_shift_the_hue() {
        // 一像素宽的红蓝相间：只取左上角的编码器会得到全红。
        let stripes = image(64, 64, |x, _| if x % 2 == 0 { [255, 0, 0] } else { [0, 0, 255] });
        let (_, _, pixels) = decode(&encode(&stripes));
        let mean = |channel: usize| pixels.iter().skip(channel).step_by(3).map(|&v| f64::from(v)).sum::<f64>() / 4096.0;
        assert!((mean(0) - mean(2)).abs() < 12.0, "red {} blue {}", mean(0), mean(2));
    }

    #[test]
    fn the_file_carries_nothing_but_the_picture() {
        let jpeg = encode(&image(40, 30, |x, y| [x as u8, y as u8, 0]));
        let mut markers = Vec::new();
        let mut at = 2;
        loop {
            assert_eq!(jpeg[at], 0xff);
            let marker = jpeg[at + 1];
            markers.push(marker);
            if marker == 0xda {
                break;
            }
            at += 2 + usize::from(u16::from_be_bytes([jpeg[at + 2], jpeg[at + 3]]));
        }
        // JFIF 头、量化表、帧头、霍夫曼表、扫描头：没有 EXIF、XMP、ICC 与注释。
        assert!(markers.iter().all(|marker| [0xe0, 0xdb, 0xc0, 0xc4, 0xda].contains(marker)), "{markers:x?}");
        assert_eq!(markers.iter().filter(|&&marker| marker == 0xe0).count(), 1);
    }

    #[test]
    fn sizes_jpeg_cannot_describe_are_errors() {
        assert!(JpegImages.encode(&image(70_000, 1, |_, _| [0; 3])).is_err());
    }
}
