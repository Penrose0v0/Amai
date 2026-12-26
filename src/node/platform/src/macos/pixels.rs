//! 系统像素内存与 [`PixelImage`] 之间的转换，尽量不复制。

use std::ffi::c_void;
use std::ptr::NonNull;
use std::sync::Arc;

use amai_node_core::image::{PixelImage, PixelStorage};
use objc2_core_foundation::CFRetained;
use objc2_core_graphics::{
    CGBitmapInfo, CGColorRenderingIntent, CGColorSpace, CGDataProvider, CGImage, CGImageAlphaInfo,
    CGImageByteOrderInfo, kCGColorSpaceSRGB,
};
use objc2_core_video::{
    CVPixelBuffer, CVPixelBufferGetBaseAddress, CVPixelBufferGetBytesPerRow, CVPixelBufferGetHeight,
    CVPixelBufferGetPixelFormatType, CVPixelBufferGetWidth, CVPixelBufferIsPlanar, CVPixelBufferLockBaseAddress,
    CVPixelBufferLockFlags, CVPixelBufferUnlockBaseAddress, kCVPixelFormatType_32BGRA, kCVReturnSuccess,
};

/// 只读锁定的 BGRA 像素缓冲，析构时解锁并放回给系统。
struct LockedPixels {
    buffer: CFRetained<CVPixelBuffer>,
    base: NonNull<u8>,
    len: usize,
}

// SAFETY: CVPixelBuffer 的引用计数是原子的，锁定与解锁可以在不同线程上；锁定期间基址不变。
// 这里只读，而且只包装已经写完的缓冲（截图的结果、解码的结果），产生它的一方不会再写。
unsafe impl Send for LockedPixels {}
// SAFETY: 同上，`bytes` 只给出共享的只读切片。
unsafe impl Sync for LockedPixels {}

impl PixelStorage for LockedPixels {
    fn bytes(&self) -> &[u8] {
        // SAFETY: `base` 起的 `len` 字节在锁定期间一直有效，锁在析构时才放开。
        unsafe { std::slice::from_raw_parts(self.base.as_ptr(), self.len) }
    }
}

impl Drop for LockedPixels {
    fn drop(&mut self) {
        // SAFETY: 与构造时的锁定成对，标志相同。
        unsafe { CVPixelBufferUnlockBaseAddress(&self.buffer, CVPixelBufferLockFlags::ReadOnly) };
    }
}

/// 把系统交来的 BGRA 缓冲当作图像使用，不复制。格式不对或锁不住时返回原因（固定的短语，不含内容）。
///
/// `buffer` 必须已经写完：之后不会再有人改它的像素。
pub(super) fn image_from_buffer(buffer: CFRetained<CVPixelBuffer>) -> Result<PixelImage, &'static str> {
    if CVPixelBufferGetPixelFormatType(&buffer) != kCVPixelFormatType_32BGRA || CVPixelBufferIsPlanar(&buffer) {
        return Err("unexpected pixel format");
    }
    // SAFETY: 缓冲有效；与 `LockedPixels::drop` 里的解锁成对，中途返回的分支自己解锁。
    if unsafe { CVPixelBufferLockBaseAddress(&buffer, CVPixelBufferLockFlags::ReadOnly) } != kCVReturnSuccess {
        return Err("pixel buffer lock");
    }
    let (width, height) = (CVPixelBufferGetWidth(&buffer), CVPixelBufferGetHeight(&buffer));
    let stride = CVPixelBufferGetBytesPerRow(&buffer);
    let Some(base) = NonNull::new(CVPixelBufferGetBaseAddress(&buffer).cast::<u8>()) else {
        // SAFETY: 上面刚锁定成功。
        unsafe { CVPixelBufferUnlockBaseAddress(&buffer, CVPixelBufferLockFlags::ReadOnly) };
        return Err("pixel buffer address");
    };
    let pixels = LockedPixels { buffer, base, len: stride * height };
    let (Ok(width), Ok(height)) = (u32::try_from(width), u32::try_from(height)) else {
        return Err("pixel buffer size");
    };
    PixelImage::from_platform(width, height, stride, Arc::new(pixels)).map_err(|_| "pixel buffer size")
}

/// 把图像逐行写进一个同样大小的 BGRA 缓冲（两边的行宽可以不同）。失败时返回原因。
pub(super) fn copy_into_buffer(image: &PixelImage, buffer: &CVPixelBuffer) -> Result<(), &'static str> {
    let (width, height) = (image.width() as usize, image.height() as usize);
    if CVPixelBufferGetPixelFormatType(buffer) != kCVPixelFormatType_32BGRA
        || (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer)) != (width, height)
    {
        return Err("unexpected pixel buffer");
    }
    // SAFETY: 缓冲有效，解锁与锁定成对，标志相同。
    if unsafe { CVPixelBufferLockBaseAddress(buffer, CVPixelBufferLockFlags(0)) } != kCVReturnSuccess {
        return Err("pixel buffer lock");
    }
    let (base, stride) = (CVPixelBufferGetBaseAddress(buffer), CVPixelBufferGetBytesPerRow(buffer));
    let row = width * PixelImage::BYTES_PER_PIXEL;
    let is_writable = !base.is_null() && stride >= row;
    if is_writable {
        for y in 0..height {
            let source = image.row(y as u32);
            // SAFETY: 锁定期间 `base` 起有 `height` 行、每行 `stride` 字节可写；`source` 恰好是一行的长度，两边不重叠。
            unsafe { std::ptr::copy_nonoverlapping(source.as_ptr(), base.cast::<u8>().add(y * stride), row) };
        }
    }
    // SAFETY: 与上面的锁定成对。
    unsafe { CVPixelBufferUnlockBaseAddress(buffer, CVPixelBufferLockFlags(0)) };
    if is_writable { Ok(()) } else { Err("pixel buffer address") }
}

/// 把图像交给 CoreGraphics，不复制：`CGImage` 活着的时候一直引用着同一份像素。
pub(super) fn cg_image(image: &PixelImage) -> Option<CFRetained<CGImage>> {
    // SAFETY: 传入的是系统的常量。
    let space = unsafe { CGColorSpace::with_name(Some(kCGColorSpaceSRGB)) }?;
    let owner = Box::into_raw(Box::new(image.clone()));
    // SAFETY: `owner` 刚由 `Box::into_raw` 得到，在 `release` 里收回；它持有像素的引用，字节在那之前一直有效。
    let provider = unsafe {
        let bytes = (*owner).bytes();
        CGDataProvider::with_data(owner.cast(), bytes.as_ptr().cast(), bytes.len(), Some(release_image))
    };
    let Some(provider) = provider else {
        // SAFETY: 没有建成的提供者不会调用 `release_image`。
        drop(unsafe { Box::from_raw(owner) });
        return None;
    };
    // BGRA、A 不使用：按小端 32 位看是 xRGB。
    let layout = CGBitmapInfo(CGImageAlphaInfo::NoneSkipFirst.0 | CGImageByteOrderInfo::Order32Little.0);
    // SAFETY: 尺寸、行宽与提供者的字节数由 `PixelImage` 的构造保证相符；`decode` 为空表示不变换。
    unsafe {
        CGImage::new(
            image.width() as usize,
            image.height() as usize,
            8,
            32,
            image.stride(),
            Some(&space),
            layout,
            Some(&provider),
            std::ptr::null(),
            false,
            CGColorRenderingIntent::RenderingIntentDefault,
        )
    }
}

unsafe extern "C-unwind" fn release_image(info: *mut c_void, _data: NonNull<c_void>, _size: usize) {
    // SAFETY: `info` 是 `cg_image` 里 `Box::into_raw` 的结果，系统只调用一次。
    drop(unsafe { Box::from_raw(info.cast::<PixelImage>()) });
}

#[cfg(test)]
mod tests {
    use objc2_core_video::{CVPixelBufferCreate, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange};

    use super::*;

    const WIDTH: usize = 13;
    const HEIGHT: usize = 5;

    fn buffer(format: u32) -> CFRetained<CVPixelBuffer> {
        let mut buffer = std::ptr::null_mut();
        // SAFETY: `buffer` 可写；成功时交出一个加过引用的缓冲。
        unsafe {
            let status = CVPixelBufferCreate(None, WIDTH, HEIGHT, format, None, NonNull::from(&mut buffer));
            assert_eq!(status, kCVReturnSuccess);
            CFRetained::from_raw(NonNull::new(buffer).expect("a buffer"))
        }
    }

    /// 每个像素都不同，行尾有 8 字节填充。
    fn pattern() -> PixelImage {
        let stride = WIDTH * 4 + 8;
        let mut pixels = vec![0xEE; stride * HEIGHT];
        for y in 0..HEIGHT {
            for x in 0..WIDTH {
                pixels[y * stride + x * 4..][..4].copy_from_slice(&[x as u8, y as u8, (x * y) as u8, 255]);
            }
        }
        PixelImage::from_bgra(WIDTH as u32, HEIGHT as u32, stride, pixels).expect("valid pixels")
    }

    fn rows(image: &PixelImage) -> Vec<&[u8]> {
        (0..image.height()).map(|y| image.row(y)).collect()
    }

    #[test]
    fn a_system_buffer_is_used_in_place_and_given_back() {
        let source = pattern();
        let buffer = buffer(kCVPixelFormatType_32BGRA);
        copy_into_buffer(&source, &buffer).expect("same size and format");
        // 两边的行宽不同：整块复制会错位。
        assert_ne!(CVPixelBufferGetBytesPerRow(&buffer), source.stride());

        let holders = buffer.retain_count();
        let image = image_from_buffer(buffer.clone()).expect("a BGRA buffer");
        assert!(rows(&image) == rows(&source));
        assert_eq!(image.bytes().as_ptr(), CVPixelBufferGetBaseAddress(&buffer).cast_const().cast());

        // 改像素时先复制，不写系统的内存。
        let mut changed = image.clone();
        changed.make_mut()[0] = 200;
        assert!(rows(&image) == rows(&source));

        drop(image);
        assert_eq!(buffer.retain_count(), holders);
    }

    #[test]
    fn a_buffer_of_another_kind_is_refused() {
        let planar = buffer(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
        assert!(copy_into_buffer(&pattern(), &planar).is_err());
        assert!(image_from_buffer(planar).is_err());
        let narrower = PixelImage::filled(WIDTH as u32 - 1, HEIGHT as u32, [0, 0, 0]);
        assert!(copy_into_buffer(&narrower, &buffer(kCVPixelFormatType_32BGRA)).is_err());
    }

    #[test]
    fn a_system_image_keeps_the_pixels_alive_and_then_releases_them() {
        struct Pixels(Vec<u8>);
        impl PixelStorage for Pixels {
            fn bytes(&self) -> &[u8] {
                &self.0
            }
        }
        let pixels = Arc::new(Pixels(vec![7; 8 * 4 * 2]));
        let released = Arc::downgrade(&pixels);
        let image = PixelImage::from_platform(8, 2, 32, pixels).expect("valid pixels");
        let shared = cg_image(&image).expect("an image");
        drop(image);
        assert_eq!(released.strong_count(), 1, "the system image still needs the pixels");
        drop(shared);
        assert_eq!(released.strong_count(), 0, "nothing else holds them");
    }
}
