//! 原始缓冲的画面分段：把连续的画面按视频压缩，存进一种只追加的文件。
//!
//! 编码用系统自带的软件编码器（HEVC，没有装时 H.264）。几秒才有一帧，硬件编码器省下的计算，
//! 抵不过一直占着显卡驱动的内存，还会与视频会议、录屏争用数量有限的编码会话。
//! 没有媒体功能的系统（Windows N）退回逐张 JPEG。
//!
//! 一帧一条记录，写下就是完整的：进程被强制结束时已经写下的都在，按序号取一帧也不需要另外的索引。
//!
//! ```text
//! 文件头   "AMFR" · 版本 u8 · 编码 u8 · 0 u16 · 宽 u32 · 高 u32
//! 每一帧   长度 u32 · 校验 u32 · 是不是关键帧 u8 · 数据
//! ```

mod media;

use std::fs::File;
use std::io::{self, BufReader, Read, Seek, Write};
use std::path::Path;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use amai_node_core::image::PixelImage;
use amai_node_core::platform::{FrameCodec, FrameCodecError, ImageEncoder, SegmentSettings, SegmentWriter};

use self::media::{Decoder, Encoder};
use super::images::{self, JpegImages};

const MAGIC: [u8; 4] = *b"AMFR";
const VERSION: u8 = 1;
const HEADER: usize = 16;
const RECORD: usize = 9;

/// 一帧用什么编码存着。数值写在文件里，不能改。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub(super) enum Format {
    Hevc = 1,
    H264 = 2,
    Jpeg = 3,
}

impl Format {
    /// 优先的在前。
    const ALL: [Self; 3] = [Self::Hevc, Self::H264, Self::Jpeg];
}

/// 画面分段的读写。
pub struct SegmentFiles {
    formats: Vec<Format>,
    failures: Arc<Failures>,
}

impl SegmentFiles {
    pub fn new() -> Self {
        Self::with_formats(Format::ALL.to_vec())
    }

    fn with_formats(formats: Vec<Format>) -> Self {
        Self { formats, failures: Arc::default() }
    }
}

impl Default for SegmentFiles {
    fn default() -> Self {
        Self::new()
    }
}

impl FrameCodec for SegmentFiles {
    fn extension(&self) -> &'static str {
        "frames"
    }

    fn create(
        &self,
        path: &Path,
        width: u32,
        height: u32,
        settings: &SegmentSettings,
    ) -> Result<Box<dyn SegmentWriter>, FrameCodecError> {
        let mut result = Err(failure("no usable encoder"));
        for &format in &self.formats {
            if self.failures.contains(format) {
                continue;
            }
            match Packer::open(format, width, height, settings) {
                Ok(packer) => {
                    result = Ok((format, packer));
                    break;
                }
                Err(error) => {
                    tracing::debug!(?format, %error, "frame encoder is not available");
                    result = Err(error);
                }
            }
        }
        let (format, packer) = result?;
        let mut file = File::create_new(path).map_err(|error| io_failure("create", &error))?;
        file.write_all(&Header { format, width, height }.encode()).map_err(|error| io_failure("write", &error))?;
        Ok(Box::new(Segment {
            file,
            packer,
            header: Header { format, width, height },
            appended: 0,
            written: 0,
            failures: self.failures.clone(),
        }))
    }

    fn read(&self, path: &Path, index: u32) -> Result<PixelImage, FrameCodecError> {
        let mut records = Records::open(File::open(path).map_err(|error| io_failure("open", &error))?)?;
        let group = records.group(index)?;
        records.decode(&group)
    }

    fn recover(&self, path: &Path) -> Result<u32, FrameCodecError> {
        let file = File::options().read(true).write(true).open(path).map_err(|error| io_failure("open", &error))?;
        let mut records = Records::open(file)?;
        let (frames, end) = records.complete()?;
        let last = frames.checked_sub(1).ok_or_else(|| failure("no frames"))?;
        // 数得出来还要真的解得开。
        let group = records.group(last)?;
        records.decode(&group)?;
        records.truncate(end)?;
        Ok(frames)
    }
}

/// 开得起来、却编不了画面的编码器：过一阵再试，这段时间用下一种。
#[derive(Default)]
struct Failures(Mutex<Vec<(Format, Instant)>>);

impl Failures {
    const PAUSE: Duration = Duration::from_secs(600);

    fn contains(&self, format: Format) -> bool {
        let mut failures = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        failures.retain(|(_, since)| since.elapsed() < Self::PAUSE);
        failures.iter().any(|(failed, _)| *failed == format)
    }

    fn add(&self, format: Format) {
        self.0.lock().unwrap_or_else(PoisonError::into_inner).push((format, Instant::now()));
    }
}

/// 编码之后的一帧。
pub(super) struct Packet {
    pub data: Vec<u8>,
    pub is_key: bool,
}

enum Packer {
    Video(Encoder),
    Images,
}

impl Packer {
    fn open(format: Format, width: u32, height: u32, settings: &SegmentSettings) -> Result<Self, FrameCodecError> {
        match format {
            Format::Jpeg => Ok(Self::Images),
            _ => Encoder::open(format, width, height, settings).map(Self::Video),
        }
    }

    fn pack(&mut self, image: &PixelImage) -> Result<Vec<Packet>, FrameCodecError> {
        match self {
            Self::Video(encoder) => encoder.encode(image),
            Self::Images => {
                let data = JpegImages.encode(image).map_err(|_| failure("encode"))?;
                Ok(vec![Packet { data: data.into(), is_key: true }])
            }
        }
    }

    fn finish(&mut self) -> Result<Vec<Packet>, FrameCodecError> {
        match self {
            Self::Video(encoder) => encoder.finish(),
            Self::Images => Ok(Vec::new()),
        }
    }
}

struct Segment {
    file: File,
    packer: Packer,
    header: Header,
    appended: u32,
    written: u32,
    failures: Arc<Failures>,
}

impl Segment {
    fn write(&mut self, packets: Vec<Packet>) -> Result<(), FrameCodecError> {
        for Packet { data, is_key } in packets {
            let length = u32::try_from(data.len()).map_err(|_| failure("frame is too large"))?;
            let mut record = Vec::with_capacity(RECORD + data.len());
            record.extend_from_slice(&length.to_le_bytes());
            record.extend_from_slice(&checksum(&data).to_le_bytes());
            record.push(is_key.into());
            record.extend_from_slice(&data);
            self.file.write_all(&record).map_err(|error| io_failure("write", &error))?;
            self.written += 1;
        }
        Ok(())
    }
}

impl SegmentWriter for Segment {
    fn append(&mut self, image: &PixelImage) -> Result<(), FrameCodecError> {
        if (image.width(), image.height()) != (self.header.width, self.header.height) {
            return Err(failure("frame size"));
        }
        let packets = self.packer.pack(image).inspect_err(|_| self.failures.add(self.header.format))?;
        self.appended += 1;
        self.write(packets)
    }

    fn finish(mut self: Box<Self>) -> Result<(), FrameCodecError> {
        let packets = self.packer.finish()?;
        self.write(packets)?;
        if self.appended == 0 {
            return Err(failure("no frames"));
        }
        if self.written != self.appended {
            return Err(failure("frames are missing"));
        }
        self.file.sync_data().map_err(|error| io_failure("finish", &error))
    }
}

#[derive(Clone, Copy)]
struct Header {
    format: Format,
    width: u32,
    height: u32,
}

impl Header {
    fn encode(&self) -> [u8; HEADER] {
        let mut bytes = [0; HEADER];
        bytes[..4].copy_from_slice(&MAGIC);
        (bytes[4], bytes[5]) = (VERSION, self.format as u8);
        bytes[8..12].copy_from_slice(&self.width.to_le_bytes());
        bytes[12..].copy_from_slice(&self.height.to_le_bytes());
        bytes
    }

    fn decode(bytes: &[u8; HEADER]) -> Option<Self> {
        let format = Format::ALL.into_iter().find(|format| *format as u8 == bytes[5])?;
        let number = |at: usize| u32::from_le_bytes([bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3]]);
        let (width, height) = (number(8), number(12));
        let is_valid = bytes[..4] == MAGIC && bytes[4] == VERSION && (1..=65535).contains(&width.max(height));
        (is_valid && width.min(height) > 0).then_some(Self { format, width, height })
    }
}

/// 一条记录在文件里的位置。
#[derive(Clone, Copy)]
struct Record {
    offset: u64,
    length: u32,
    sum: u32,
    is_key: bool,
}

struct Records {
    file: BufReader<File>,
    header: Header,
    size: u64,
}

impl Records {
    fn open(file: File) -> Result<Self, FrameCodecError> {
        let size = file.metadata().map_err(|error| io_failure("open", &error))?.len();
        let mut file = BufReader::new(file);
        let mut header = [0; HEADER];
        file.read_exact(&mut header).map_err(|error| io_failure("header", &error))?;
        let header = Header::decode(&header).ok_or_else(|| failure("not a frame segment"))?;
        Ok(Self { file, header, size })
    }

    /// 从当前位置读下一条记录的头，停在数据的开头。文件在这里结束、或者后面没有写完整时为 `None`。
    fn next(&mut self) -> io::Result<Option<Record>> {
        let offset = self.file.stream_position()? + RECORD as u64;
        if offset > self.size {
            return Ok(None);
        }
        let mut head = [0; RECORD];
        self.file.read_exact(&mut head)?;
        let [a, b, c, d, e, f, g, h, key] = head;
        let record = Record {
            offset,
            length: u32::from_le_bytes([a, b, c, d]),
            sum: u32::from_le_bytes([e, f, g, h]),
            is_key: key == 1,
        };
        // 断电之后文件的末尾可能是一段零。
        let is_complete = record.length > 0 && key <= 1 && offset + u64::from(record.length) <= self.size;
        Ok(is_complete.then_some(record))
    }

    fn rewind(&mut self) -> io::Result<()> {
        self.file.seek(io::SeekFrom::Start(HEADER as u64)).map(drop)
    }

    fn data(&mut self, record: &Record) -> io::Result<Option<Vec<u8>>> {
        self.file.seek(io::SeekFrom::Start(record.offset))?;
        let mut data = vec![0; record.length as usize];
        self.file.read_exact(&mut data)?;
        Ok((checksum(&data) == record.sum).then_some(data))
    }

    /// 解出第 `index` 帧要用到的记录：从它前面最近的关键帧开始，到它为止。
    fn group(&mut self, index: u32) -> Result<Vec<Record>, FrameCodecError> {
        let mut group: Vec<Record> = Vec::new();
        let mut scan = || {
            self.rewind()?;
            for _ in 0..=index {
                let Some(record) = self.next()? else { return Ok(false) };
                if record.is_key {
                    group.clear();
                }
                group.push(record);
                self.file.seek_relative(record.length.into())?;
            }
            Ok(true)
        };
        match scan().map_err(|error: io::Error| io_failure("read", &error))? {
            true if group[0].is_key => Ok(group),
            true => Err(failure("no key frame")),
            // 不给出相邻的帧：宁可报错，也不把别的时刻的画面当成它。
            false => Err(failure("no such frame")),
        }
    }

    /// 依次解开 `group`，返回最后一帧。
    fn decode(&mut self, group: &[Record]) -> Result<PixelImage, FrameCodecError> {
        let mut frames = Vec::with_capacity(group.len());
        for record in group {
            let data = self.data(record).map_err(|error| io_failure("read", &error))?;
            frames.push(data.ok_or_else(|| failure("damaged"))?);
        }
        let Header { format, width, height } = self.header;
        let image = match format {
            Format::Jpeg => images::decode(&frames[frames.len() - 1]).ok_or_else(|| failure("decode"))?,
            _ => Decoder::open(format, width, height)?.last(&frames)?,
        };
        if (image.width(), image.height()) != (width, height) {
            return Err(failure("decoded size"));
        }
        Ok(image)
    }

    /// 从头数到第一条不完整或损坏的记录：完整的有多少条，到文件的哪里为止。
    fn complete(&mut self) -> Result<(u32, u64), FrameCodecError> {
        let mut scan = || {
            self.rewind()?;
            let (mut frames, mut end) = (0, HEADER as u64);
            while let Some(record) = self.next()? {
                // 关键帧之前的画面解不开，第一帧不是关键帧的文件没有用。
                if (frames == 0 && !record.is_key) || self.data(&record)?.is_none() {
                    break;
                }
                frames += 1;
                end = record.offset + u64::from(record.length);
            }
            Ok((frames, end))
        };
        scan().map_err(|error: io::Error| io_failure("read", &error))
    }

    fn truncate(&mut self, end: u64) -> Result<(), FrameCodecError> {
        if end < self.size {
            self.file.get_ref().set_len(end).map_err(|error| io_failure("truncate", &error))?;
            self.size = end;
        }
        Ok(())
    }
}

/// FNV-1a。只用来发现没有写完整的数据，不防篡改。
fn checksum(data: &[u8]) -> u32 {
    data.iter().fold(0x811c_9dc5, |sum, &byte| (sum ^ u32::from(byte)).wrapping_mul(0x0100_0193))
}

fn failure(step: &str) -> FrameCodecError {
    FrameCodecError(step.to_owned())
}

/// 只留系统的错误代码：错误的描述里可能带文件路径。
fn io_failure(step: &str, error: &io::Error) -> FrameCodecError {
    FrameCodecError(match error.raw_os_error() {
        Some(code) => format!("{step}: os error {code}"),
        None => format!("{step}: {:?}", error.kind()),
    })
}

#[cfg(test)]
mod tests {
    use std::io::BufRead;
    use std::path::PathBuf;
    use std::process::{Command, Stdio};

    use super::*;

    /// 与核心使用的参数一致。
    const SETTINGS: SegmentSettings =
        SegmentSettings { quality: 0.55, key_frame_interval: 30, fallback_bit_rate: 2_000_000 };
    /// 几帧就跨过一个关键帧。
    const SHORT: SegmentSettings = SegmentSettings { key_frame_interval: 4, ..SETTINGS };

    /// 每种编码各一个，只用这一种。HEVC 的编码器是商店里的扩展，不一定装着。
    fn codecs() -> Vec<(Format, SegmentFiles)> {
        let is_available = |format: &Format| match format {
            Format::Hevc => {
                let result = Encoder::open(*format, 256, 256, &SETTINGS).map(drop);
                result.inspect_err(|error| println!("HEVC is not tested: {error}")).is_ok()
            }
            _ => true,
        };
        let formats = Format::ALL.into_iter().filter(is_available);
        formats.map(|format| (format, SegmentFiles::with_formats(vec![format]))).collect()
    }

    struct Files(tempfile::TempDir);

    impl Files {
        fn new() -> Self {
            Self(tempfile::tempdir().unwrap())
        }

        fn path(&self, name: &str) -> PathBuf {
            self.0.path().join(name)
        }
    }

    fn image(width: u32, height: u32, pixel: impl Fn(u32, u32) -> [u8; 3]) -> PixelImage {
        let row = |y| (0..width).flat_map(move |x| [x, y]).collect::<Vec<_>>();
        let pixels = (0..height).flat_map(row).collect::<Vec<_>>();
        let pixels = pixels.as_chunks::<2>().0.iter().flat_map(|&[x, y]| {
            let [r, g, b] = pixel(x, y);
            [b, g, r, 255]
        });
        PixelImage::from_bgra(width, height, width as usize * 4, pixels.collect()).unwrap()
    }

    fn pixel(image: &PixelImage, x: u32, y: u32) -> [u8; 3] {
        let [b, g, r, _] = image.row(y).as_chunks::<4>().0[x as usize];
        [r, g, b]
    }

    fn shade(index: u32) -> [u8; 3] {
        [30 + index * 17 % 200, 30 + index * 31 % 200, 30 + index * 53 % 200].map(|value| value as u8)
    }

    /// 一眼认得出第几帧的画面：整幅的底色随帧号变化，左上角固定是红色。
    fn numbered(index: u32) -> PixelImage {
        image(256, 192, |x, y| if x < 64 && y < 48 { [220, 40, 40] } else { shade(index) })
    }

    #[track_caller]
    fn assert_is_frame(image: &PixelImage, index: u32) {
        assert_eq!((image.width(), image.height()), (256, 192));
        for (x, y, expected) in [(2, 2, [220, 40, 40]), (200, 150, shade(index)), (255, 191, shade(index))] {
            let found = pixel(image, x, y);
            let is_close = found.iter().zip(expected).all(|(found, expected)| found.abs_diff(expected) <= 6);
            assert!(is_close, "frame {index} at {x}, {y}: expected {expected:?}, found {found:?}");
        }
    }

    /// 每个通道平均差多少。
    fn mean_difference(a: &PixelImage, b: &PixelImage) -> f64 {
        assert_eq!((a.width(), a.height()), (b.width(), b.height()));
        let mut sum = 0;
        for y in 0..a.height() {
            for (a, b) in a.row(y).as_chunks::<4>().0.iter().zip(b.row(y).as_chunks::<4>().0) {
                sum += (0..3).map(|channel| u64::from(a[channel].abs_diff(b[channel]))).sum::<u64>();
            }
        }
        sum as f64 / f64::from(a.width() * a.height() * 3)
    }

    fn start(codec: &SegmentFiles, path: &Path, settings: &SegmentSettings) -> Box<dyn SegmentWriter> {
        codec.create(path, 256, 192, settings).unwrap()
    }

    fn write(codec: &SegmentFiles, path: &Path, frames: u32, settings: &SegmentSettings) {
        let mut writer = start(codec, path, settings);
        for index in 0..frames {
            writer.append(&numbered(index)).unwrap();
        }
        writer.finish().unwrap();
    }

    #[test]
    fn every_frame_comes_back_by_its_index() {
        let files = Files::new();
        for (format, codec) in codecs() {
            let path = files.path(&format!("{format:?}.frames"));
            // 跨过两个关键帧间隔。
            write(&codec, &path, 70, &SETTINGS);
            assert_eq!(std::fs::read(&path).unwrap()[5], format as u8);
            for index in [0, 1, 29, 30, 31, 45, 60, 69] {
                assert_is_frame(&codec.read(&path, index).unwrap(), index);
            }
            // 不存在的帧要报错，不能给出相邻的一帧。
            for index in [70, 71, 1000, u32::MAX] {
                assert!(codec.read(&path, index).is_err(), "{format:?} frame {index}");
            }
            assert_eq!(codec.recover(&path), Ok(70));
            println!("{format:?}: {} bytes", path.metadata().unwrap().len());
        }
    }

    #[test]
    fn details_survive_at_sizes_that_do_not_fill_whole_blocks() {
        // 一两个像素宽的笔画，加上贴着右边与下边的细线。
        let page = |width: u32, height: u32| {
            image(width, height, |x, y| match (x, y) {
                _ if x + 3 > width || y + 3 > height => [0, 90, 200],
                _ if y % 24 > 4 && y % 24 < 18 && (x / 7 + y / 24) % 5 != 0 && (x % 7 < 2 || y % 6 == 0) => {
                    [30, 30, 34]
                }
                _ => [250, 250, 252],
            })
        };
        let files = Files::new();
        for (format, codec) in codecs() {
            for (width, height) in [(642, 362), (1706, 1080), (130, 66)] {
                let path = files.path(&format!("{format:?}-{width}"));
                let original = page(width, height);
                let mut writer = codec.create(&path, width, height, &SETTINGS).unwrap();
                for _ in 0..3 {
                    writer.append(&original).unwrap();
                }
                writer.finish().unwrap();
                for index in 0..3 {
                    let decoded = codec.read(&path, index).unwrap();
                    let difference = mean_difference(&original, &decoded);
                    println!("{format:?} {width}×{height} frame {index}: {difference:.2}");
                    assert!(difference < 6.0, "{format:?} {width}×{height} frame {index}: {difference}");
                    for (x, y) in [(width - 1, 20), (20, height - 1), (width - 1, height - 1)] {
                        let [r, _, b] = pixel(&decoded, x, y);
                        assert!(r < 60 && b > 140, "{format:?} {width}×{height} at {x}, {y}: {r} {b}");
                    }
                }
            }
        }
    }

    #[test]
    fn sizes_a_video_encoder_refuses_are_stored_as_images() {
        let files = Files::new();
        let codec = SegmentFiles::new();
        for (width, height) in [(1, 1), (2, 2), (255, 255), (20_000, 20)] {
            let path = files.path(&format!("{width}x{height}"));
            let original = PixelImage::filled(width, height, [60, 160, 90]);
            let mut writer = codec.create(&path, width, height, &SETTINGS).unwrap();
            // 开得起来、却不接受这个尺寸的编码器：这一段写不成，下一段换别的。
            if writer.append(&original).is_err() {
                drop(writer);
                std::fs::remove_file(&path).unwrap();
                writer = codec.create(&path, width, height, &SETTINGS).unwrap();
                writer.append(&original).unwrap();
            }
            writer.finish().unwrap();
            println!("{width}×{height}: format {}", std::fs::read(&path).unwrap()[5]);
            assert!(mean_difference(&original, &codec.read(&path, 0).unwrap()) < 4.0);
        }
    }

    #[test]
    fn a_format_that_failed_is_left_alone_for_a_while() {
        let files = Files::new();
        let codec = SegmentFiles::with_formats(vec![Format::H264, Format::Jpeg]);
        let format = |name: &str| {
            write(&codec, &files.path(name), 1, &SETTINGS);
            std::fs::read(files.path(name)).unwrap()[5]
        };
        assert_eq!(format("before"), Format::H264 as u8);
        codec.failures.add(Format::H264);
        assert_eq!(format("after"), Format::Jpeg as u8);

        let none = SegmentFiles::with_formats(Vec::new());
        assert!(none.create(&files.path("none"), 256, 192, &SETTINGS).is_err());
        assert!(!files.path("none").exists());
    }

    #[test]
    fn the_unused_alpha_byte_and_row_padding_do_not_matter() {
        let plain = numbered(3);
        let mut padded = Vec::new();
        for y in 0..plain.height() {
            padded.extend(plain.row(y).as_chunks::<4>().0.iter().flat_map(|&[b, g, r, _]| [b, g, r, 0]));
            padded.extend_from_slice(&[0xa5; 52]);
        }
        let padded = PixelImage::from_bgra(256, 192, 256 * 4 + 52, padded).unwrap();
        let files = Files::new();
        for (format, codec) in codecs() {
            let path = files.path(&format!("{format:?}"));
            let mut writer = start(&codec, &path, &SETTINGS);
            writer.append(&padded).unwrap();
            writer.finish().unwrap();
            assert_is_frame(&codec.read(&path, 0).unwrap(), 3);
        }
    }

    /// 没有收尾的文件，可能停在任何一个字节上。
    #[test]
    fn an_interrupted_segment_keeps_every_complete_frame() {
        let files = Files::new();
        for (format, codec) in codecs() {
            let part = files.path(&format!("{format:?}.part"));
            let mut writer = start(&codec, &part, &SHORT);
            for index in 0..9 {
                writer.append(&numbered(index)).unwrap();
            }
            let bytes = std::fs::read(&part).unwrap();

            let mut best = 0;
            for step in 1..=24 {
                let copy = files.path(&format!("{format:?}-{step}.part"));
                std::fs::write(&copy, &bytes[..bytes.len() * step / 24]).unwrap();
                let Ok(frames) = codec.recover(&copy) else {
                    assert_eq!(best, 0, "{format:?}: a longer file never has fewer frames");
                    continue;
                };
                assert!(frames >= best, "{format:?}: a longer file never has fewer frames");
                best = frames;
                // 恢复只是截掉尾部，再来一次结果一样。
                assert_eq!(codec.recover(&copy), Ok(frames));
                for index in 0..frames {
                    assert_is_frame(&codec.read(&copy, index).unwrap(), index);
                }
                assert!(codec.read(&copy, frames).is_err());
            }
            // 写下的一帧都没有少。
            assert_eq!(best, 9, "{format:?}");

            // 原来的分段还能接着写完。
            writer.append(&numbered(9)).unwrap();
            writer.finish().unwrap();
            assert_eq!(codec.recover(&part), Ok(10));
        }
    }

    #[test]
    fn what_follows_a_damaged_frame_is_cut() {
        let files = Files::new();
        for (format, codec) in codecs() {
            let path = files.path(&format!("{format:?}"));
            write(&codec, &path, 9, &SHORT);
            let intact = std::fs::read(&path).unwrap();

            // 断电之后，文件末尾没有写下内容的部分是零。
            std::fs::write(&path, [&intact[..], &[0; 5000]].concat()).unwrap();
            assert_eq!(codec.recover(&path), Ok(9));
            assert_eq!(std::fs::read(&path).unwrap(), intact);

            let mut records = Records::open(File::open(&path).unwrap()).unwrap();
            let sixth = *records.group(5).unwrap().last().unwrap();
            drop(records);
            let mut damaged = intact;
            damaged[sixth.offset as usize + sixth.length as usize / 2] ^= 0x10;
            std::fs::write(&path, damaged).unwrap();
            assert!(codec.read(&path, 5).is_err(), "{format:?}");
            assert_eq!(codec.recover(&path), Ok(5));
            assert_eq!(path.metadata().unwrap().len(), sixth.offset - RECORD as u64);
            assert_is_frame(&codec.read(&path, 4).unwrap(), 4);
        }
    }

    #[test]
    fn a_dropped_writer_leaves_what_was_written() {
        let files = Files::new();
        for (format, codec) in codecs() {
            let path = files.path(&format!("{format:?}"));
            let mut writer = start(&codec, &path, &SETTINGS);
            for index in 0..5 {
                writer.append(&numbered(index)).unwrap();
            }
            drop(writer);
            assert_eq!(codec.recover(&path), Ok(5));
            assert_is_frame(&codec.read(&path, 4).unwrap(), 4);
        }
    }

    const CHILD: &str = "AMAI_TEST_SEGMENT";

    #[test]
    fn a_killed_process_leaves_what_was_written() {
        let files = Files::new();
        for (format, codec) in codecs() {
            let path = files.path(&format!("{format:?}"));
            let mut child = Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "windows::frames::tests::writes_until_killed", "--ignored", "--nocapture"])
                .env(CHILD, &path)
                .env("AMAI_TEST_FORMAT", (format as u8).to_string())
                .stdout(Stdio::piped())
                .spawn()
                .unwrap();
            let mut lines = BufReader::new(child.stdout.take().unwrap()).lines().map_while(Result::ok);
            assert!(lines.any(|line| line.contains("written 7")), "{format:?}: the child ended early");
            child.kill().unwrap();
            child.wait().unwrap();
            let frames = codec.recover(&path).unwrap();
            println!("{format:?}: {frames} frames survive");
            assert!(frames >= 7);
            assert_is_frame(&codec.read(&path, frames - 1).unwrap(), frames - 1);
        }
    }

    #[test]
    #[ignore = "started by a_killed_process_leaves_what_was_written"]
    fn writes_until_killed() {
        let Some(path) = std::env::var_os(CHILD) else { return };
        let format = std::env::var("AMAI_TEST_FORMAT").unwrap();
        let format = Format::ALL.into_iter().find(|known| (*known as u8).to_string() == format).unwrap();
        let mut writer = start(&SegmentFiles::with_formats(vec![format]), Path::new(&path), &SHORT);
        for index in 0..10_000 {
            writer.append(&numbered(index)).unwrap();
            println!("written {}", index + 1);
        }
    }

    #[test]
    fn unreadable_files_are_errors() {
        let files = Files::new();
        let codec = SegmentFiles::new();
        std::fs::write(files.path("garbage"), b"garbage that is longer than a header").unwrap();
        std::fs::write(files.path("empty"), b"").unwrap();
        let header = Header { format: Format::Jpeg, width: 256, height: 192 }.encode();
        std::fs::write(files.path("header"), header).unwrap();
        for name in ["garbage", "empty", "header", "missing"] {
            let path = files.path(name);
            for error in [codec.read(&path, 0).err(), codec.recover(&path).err()] {
                let error = error.expect("must not be readable").to_string();
                println!("{name}: {error}");
                // 错误里没有路径。
                assert!(!error.contains(name) && !error.contains('\\'), "{error}");
            }
        }
    }

    #[test]
    fn misuse_is_reported() {
        let files = Files::new();
        let codec = SegmentFiles::new();

        // 不覆盖已有的文件。
        let existing = files.path("existing");
        std::fs::write(&existing, b"keep").unwrap();
        assert!(codec.create(&existing, 256, 192, &SETTINGS).is_err());
        assert_eq!(std::fs::read(&existing).unwrap(), b"keep");
        assert!(codec.create(&files.path("missing/segment"), 256, 192, &SETTINGS).is_err());

        // 尺寸不同的帧被拒绝，分段照常可用。
        let path = files.path("size");
        let mut writer = start(&codec, &path, &SETTINGS);
        assert!(writer.append(&PixelImage::filled(128, 128, [0; 3])).is_err());
        writer.append(&numbered(0)).unwrap();
        writer.finish().unwrap();
        assert_eq!(codec.recover(&path), Ok(1));

        // 一帧都没有就收尾，不能当成一个完整的分段。
        assert!(start(&codec, &files.path("no frames"), &SETTINGS).finish().is_err());
    }

    #[test]
    fn segments_are_read_while_another_is_written() {
        let files = Files::new();
        for (format, codec) in codecs() {
            let finished = files.path(&format!("{format:?}-finished"));
            write(&codec, &finished, 9, &SHORT);
            // 写入器建在一个线程，用在另一个线程。
            let mut writer = start(&codec, &files.path(&format!("{format:?}-current")), &SHORT);
            std::thread::scope(|scope| {
                scope.spawn(move || {
                    for index in 0..30 {
                        writer.append(&numbered(index)).unwrap();
                    }
                    writer.finish().unwrap();
                });
                for offset in 0..2 {
                    let (codec, finished) = (&codec, &finished);
                    scope.spawn(move || {
                        for index in (offset..9).step_by(2) {
                            assert_is_frame(&codec.read(finished, index).unwrap(), index);
                        }
                    });
                }
            });
            assert_eq!(codec.recover(&files.path(&format!("{format:?}-current"))), Ok(30));
        }
    }
}
