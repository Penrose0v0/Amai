//! 像素缓冲。
//!
//! 一张整屏截图常在 15–60 MB，从截图到裁剪、涂黑、识别会被多处使用：克隆只增加引用计数，
//! 需要改像素时才复制（[`PixelImage::make_mut`]）。

use std::fmt;
use std::sync::Arc;

/// 平台持有的像素内存（锁定的 `CVPixelBuffer`、映射的 D3D 纹理）。析构时由平台释放。
pub trait PixelStorage: Send + Sync {
    fn bytes(&self) -> &[u8];
}

#[derive(Clone)]
enum Storage {
    Owned(Arc<Vec<u8>>),
    Platform(Arc<dyn PixelStorage>),
}

/// BGRA8（不透明，A 不使用）、sRGB、原点左上的图像。行尾可以有对齐填充。
#[derive(Clone)]
pub struct PixelImage {
    width: u32,
    height: u32,
    stride: usize,
    storage: Storage,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
#[error("pixel buffer does not match its dimensions")]
pub struct InvalidPixels;

impl PixelImage {
    pub const BYTES_PER_PIXEL: usize = 4;

    /// 由紧密或带行填充的 BGRA 数据构造。
    pub fn from_bgra(width: u32, height: u32, stride: usize, pixels: Vec<u8>) -> Result<Self, InvalidPixels> {
        Self::check(width, height, stride, pixels.len())?;
        Ok(Self { width, height, stride, storage: Storage::Owned(Arc::new(pixels)) })
    }

    /// 直接使用平台的像素内存，不复制。
    pub fn from_platform(
        width: u32,
        height: u32,
        stride: usize,
        storage: Arc<dyn PixelStorage>,
    ) -> Result<Self, InvalidPixels> {
        Self::check(width, height, stride, storage.bytes().len())?;
        Ok(Self { width, height, stride, storage: Storage::Platform(storage) })
    }

    /// 单一颜色（B、G、R）的图像。
    pub fn filled(width: u32, height: u32, [b, g, r]: [u8; 3]) -> Self {
        let pixels = [b, g, r, 255].repeat(width as usize * height as usize);
        Self {
            width,
            height,
            stride: width as usize * Self::BYTES_PER_PIXEL,
            storage: Storage::Owned(Arc::new(pixels)),
        }
    }

    fn check(width: u32, height: u32, stride: usize, len: usize) -> Result<(), InvalidPixels> {
        let row = width as usize * Self::BYTES_PER_PIXEL;
        let needed =
            (height as usize).checked_sub(1).and_then(|rows| stride.checked_mul(rows)).map(|bytes| bytes + row);
        if width == 0 || stride < row || needed.is_none_or(|needed| len < needed) {
            return Err(InvalidPixels);
        }
        Ok(())
    }

    pub fn width(&self) -> u32 {
        self.width
    }

    pub fn height(&self) -> u32 {
        self.height
    }

    pub fn stride(&self) -> usize {
        self.stride
    }

    /// 全部字节，含行填充。
    pub fn bytes(&self) -> &[u8] {
        match &self.storage {
            Storage::Owned(pixels) => pixels,
            Storage::Platform(storage) => storage.bytes(),
        }
    }

    /// 第 `y` 行的像素，不含填充。
    pub fn row(&self, y: u32) -> &[u8] {
        let start = y as usize * self.stride;
        &self.bytes()[start..start + self.width as usize * Self::BYTES_PER_PIXEL]
    }

    /// 可写的像素（含行填充）。别处还在用同一份像素、或像素属于平台时先复制一份，别处看到的不变。
    pub fn make_mut(&mut self) -> &mut [u8] {
        if let Storage::Platform(storage) = &self.storage {
            self.storage = Storage::Owned(Arc::new(storage.bytes().to_vec()));
        }
        match &mut self.storage {
            Storage::Owned(pixels) => Arc::make_mut(pixels).as_mut_slice(),
            Storage::Platform(_) => unreachable!("platform pixels were copied above"),
        }
    }
}

/// 只有尺寸：像素是用户屏幕上的内容，不能经 `{:?}` 进日志。
impl fmt::Debug for PixelImage {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "PixelImage({}x{})", self.width, self.height)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn writing_does_not_change_other_holders() {
        let original = PixelImage::filled(4, 2, [1, 2, 3]);
        let mut copy = original.clone();
        copy.make_mut()[0] = 99;
        assert_eq!(original.row(0)[0], 1);
        assert_eq!(copy.row(0)[0], 99);
    }

    #[test]
    fn rejects_buffers_that_are_too_small() {
        assert!(PixelImage::from_bgra(4, 2, 16, vec![0; 31]).is_err());
        assert!(PixelImage::from_bgra(4, 2, 12, vec![0; 64]).is_err());
        // 最后一行可以没有填充。
        assert!(PixelImage::from_bgra(4, 2, 24, vec![0; 24 + 16]).is_ok());
    }
}
