//! 测试用的分段编码：逐帧原样写下，读得回每一个像素，也能模拟写到一半退出与编码器出错。

use std::fs::File;
use std::io::Write;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use crate::image::PixelImage;
use crate::platform::{FrameCodec, FrameCodecError, SegmentSettings, SegmentWriter};

#[derive(Default)]
pub(crate) struct PlainCodec {
    pub(crate) fails_to_append: Arc<AtomicBool>,
    pub(crate) fails_to_finish: Arc<AtomicBool>,
}

struct PlainWriter {
    file: File,
    fails_to_append: Arc<AtomicBool>,
    fails_to_finish: Arc<AtomicBool>,
}

fn failure(step: &str) -> FrameCodecError {
    FrameCodecError(step.to_owned())
}

/// 完整的各帧。写到一半的那一帧不算。
fn frames(bytes: &[u8]) -> Vec<PixelImage> {
    let mut frames = Vec::new();
    let mut rest = bytes;
    while let Some((header, tail)) = rest.split_first_chunk::<8>() {
        let (width, height) = (u32::from_le_bytes([header[0], header[1], header[2], header[3]]), header[4]);
        let height = u32::from_le_bytes([height, header[5], header[6], header[7]]);
        let Some(length) = (width as usize * 4).checked_mul(height as usize) else { break };
        let Some((pixels, tail)) = tail.split_at_checked(length) else { break };
        let Ok(image) = PixelImage::from_bgra(width, height, width as usize * 4, pixels.to_vec()) else { break };
        frames.push(image);
        rest = tail;
    }
    frames
}

impl FrameCodec for PlainCodec {
    fn extension(&self) -> &'static str {
        "mp4"
    }

    fn create(
        &self,
        path: &Path,
        _width: u32,
        _height: u32,
        _settings: &SegmentSettings,
    ) -> Result<Box<dyn SegmentWriter>, FrameCodecError> {
        let file = File::create_new(path).map_err(|_| failure("create"))?;
        let (fails_to_append, fails_to_finish) = (self.fails_to_append.clone(), self.fails_to_finish.clone());
        Ok(Box::new(PlainWriter { file, fails_to_append, fails_to_finish }))
    }

    fn read(&self, path: &Path, index: u32) -> Result<PixelImage, FrameCodecError> {
        let bytes = std::fs::read(path).map_err(|_| failure("open"))?;
        frames(&bytes).into_iter().nth(index as usize).ok_or_else(|| failure("no such frame"))
    }

    fn recover(&self, path: &Path) -> Result<u32, FrameCodecError> {
        let bytes = std::fs::read(path).map_err(|_| failure("open"))?;
        u32::try_from(frames(&bytes).len()).map_err(|_| failure("too many frames"))
    }
}

impl SegmentWriter for PlainWriter {
    fn append(&mut self, image: &PixelImage) -> Result<(), FrameCodecError> {
        if self.fails_to_append.load(Ordering::SeqCst) {
            return Err(failure("append"));
        }
        let mut frame = [image.width().to_le_bytes(), image.height().to_le_bytes()].concat();
        for y in 0..image.height() {
            frame.extend_from_slice(image.row(y));
        }
        self.file.write_all(&frame).map_err(|_| failure("append"))
    }

    fn finish(self: Box<Self>) -> Result<(), FrameCodecError> {
        if self.fails_to_finish.load(Ordering::SeqCst) { Err(failure("finish")) } else { Ok(()) }
    }
}
