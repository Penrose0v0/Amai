//! 原始缓冲的画面分段：把连续的画面按视频压缩，存进一种只追加的文件。
//!
//! 编码器打开着就占一百多 MB，画面却几秒才来一张。所以来的画面先攒着（[`Group`]），攒满一个关键帧间隔才打开编码器
//! 一次压完、写进文件。异常退出时丢掉的是还没有写下的这一组。
//!
//! 编码用系统自带的 H.264 软件编码器。硬件编码器省下的那点计算，抵不过每次建立它的时间与驱动占用的内存，
//! 还会与视频会议、录屏争用数量有限的编码会话。没有媒体功能的系统（Windows N）逐张存成 JPEG。
//!
//! 一帧一条记录，写下就是完整的，按序号取一帧也不需要另外的索引。
//!
//! ```text
//! 文件头   "AMFR" · 版本 u8 · 0 0 0 · 宽 u32 · 高 u32
//! 每一帧   长度 u32 · 校验 u32 · 种类 u8 · 数据
//! ```

mod group;
mod media;

use std::fs::File;
use std::io::{self, BufReader, Read, Seek, Write};
use std::path::Path;

use amai_node_core::image::PixelImage;
use amai_node_core::platform::{FrameCodec, FrameCodecError, ImageEncoder, SegmentSettings, SegmentWriter};
use bytes::Bytes;

use self::group::Group;
use self::media::{Decoder, Encoder};
use super::images::{self, JpegImages};

const MAGIC: [u8; 4] = *b"AMFR";
const VERSION: u8 = 1;
const HEADER: usize = 16;
const RECORD: usize = 9;

/// 一条记录里是什么。数值写在文件里，不能改。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
enum Kind {
    /// 单独的一张 JPEG。
    Image = 1,
    /// H.264 的关键帧。
    Key = 2,
    /// H.264 里要从最近的关键帧解起的一帧。
    Delta = 3,
    /// 与前一帧相同，没有数据。
    Repeat = 4,
}

impl Kind {
    fn decode(value: u8) -> Option<Self> {
        [Self::Image, Self::Key, Self::Delta, Self::Repeat].into_iter().find(|kind| *kind as u8 == value)
    }

    /// 不依靠前面的记录就解得开。
    fn is_start(self) -> bool {
        matches!(self, Self::Image | Self::Key)
    }
}

/// 编码之后的一帧。
struct Packet {
    kind: Kind,
    data: Bytes,
}

/// 画面分段的读写。
pub struct SegmentFiles {
    uses_video: bool,
}

impl SegmentFiles {
    pub fn new() -> Self {
        Self { uses_video: true }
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
        // 色度每 2×2 一个，奇数的宽高会丢掉最后一行或一列。
        if width == 0 || height == 0 || !(width | height).is_multiple_of(2) {
            return Err(failure("frame size"));
        }
        let header = Header { width, height };
        let mut file = File::create_new(path).map_err(|error| io_failure("create", &error))?;
        file.write_all(&header.encode()).map_err(|error| io_failure("write", &error))?;
        let (settings, uses_video) = (*settings, self.uses_video);
        Ok(Box::new(Segment { file, header, settings, uses_video, group: None, appended: 0, written: 0 }))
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

struct Segment {
    file: File,
    header: Header,
    settings: SegmentSettings,
    uses_video: bool,
    /// 还没有写进文件的一组。
    group: Option<Group>,
    appended: u32,
    written: u32,
}

impl SegmentWriter for Segment {
    fn append(&mut self, image: &PixelImage) -> Result<(), FrameCodecError> {
        if (image.width(), image.height()) != (self.header.width, self.header.height) {
            return Err(failure("frame size"));
        }
        let group = match &mut self.group {
            Some(group) => {
                group.push(image);
                group
            }
            none => none.insert(Group::new(image)),
        };
        self.appended += 1;
        if group.len() >= self.settings.key_frame_interval as usize || group.is_full() {
            return self.flush();
        }
        Ok(())
    }

    fn finish(mut self: Box<Self>) -> Result<(), FrameCodecError> {
        self.flush()?;
        if self.appended == 0 {
            return Err(failure("no frames"));
        }
        if self.written != self.appended {
            return Err(failure("frames are missing"));
        }
        self.file.sync_data().map_err(|error| io_failure("finish", &error))
    }
}

impl Segment {
    /// 把等着的一组写进文件。
    fn flush(&mut self) -> Result<(), FrameCodecError> {
        let Some(group) = self.group.take() else { return Ok(()) };
        let video = if self.uses_video { self.video(&group) } else { Err(failure("video is turned off")) };
        let packets = video.or_else(|error| {
            tracing::warn!(%error, "frames are stored as single images");
            self.images(&group)
        })?;
        let mut packets = packets.into_iter();
        for is_repeat in group.repeats() {
            let packet =
                if is_repeat { Some(Packet { kind: Kind::Repeat, data: Bytes::new() }) } else { packets.next() };
            self.write(packet.ok_or_else(|| failure("frames are missing"))?)?;
        }
        drop(group);
        media::return_free_memory();
        Ok(())
    }

    /// 压成视频。交不出恰好这么多帧、或者开头不是关键帧的，不能用。
    fn video(&self, group: &Group) -> Result<Vec<Packet>, FrameCodecError> {
        let mut encoder = Encoder::open(self.header.width, self.header.height, &self.settings)?;
        let (mut packets, mut frames) = (Vec::new(), 0);
        group.replay(|frame| {
            frames += 1;
            packets.extend(encoder.encode(frame)?);
            Ok(())
        })?;
        packets.extend(encoder.finish()?);
        let is_whole = packets.len() == frames && packets[0].kind == Kind::Key;
        if is_whole { Ok(packets) } else { Err(failure("the encoder lost frames")) }
    }

    fn images(&self, group: &Group) -> Result<Vec<Packet>, FrameCodecError> {
        let Header { width, height } = self.header;
        let mut packets = Vec::new();
        group.replay(|frame| {
            let image = media::from_nv12(frame, media::Layout::tight(width, height), width, height);
            let image = image.ok_or_else(|| failure("frame size"))?;
            let data = JpegImages.encode(&image).map_err(|_| failure("encode"))?;
            packets.push(Packet { kind: Kind::Image, data });
            Ok(())
        })?;
        Ok(packets)
    }

    fn write(&mut self, Packet { kind, data }: Packet) -> Result<(), FrameCodecError> {
        let length = u32::try_from(data.len()).map_err(|_| failure("frame is too large"))?;
        let mut record = Vec::with_capacity(RECORD + data.len());
        record.extend_from_slice(&length.to_le_bytes());
        record.extend_from_slice(&checksum(&data).to_le_bytes());
        record.push(kind as u8);
        record.extend_from_slice(&data);
        self.file.write_all(&record).map_err(|error| io_failure("write", &error))?;
        self.written += 1;
        Ok(())
    }
}

#[derive(Clone, Copy)]
struct Header {
    width: u32,
    height: u32,
}

impl Header {
    fn encode(&self) -> [u8; HEADER] {
        let mut bytes = [0; HEADER];
        bytes[..4].copy_from_slice(&MAGIC);
        bytes[4] = VERSION;
        bytes[8..12].copy_from_slice(&self.width.to_le_bytes());
        bytes[12..].copy_from_slice(&self.height.to_le_bytes());
        bytes
    }

    fn decode(bytes: &[u8; HEADER]) -> Option<Self> {
        let side = |at: usize| u32::from_le_bytes([bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3]]);
        let (width, height) = (side(8), side(12));
        let is_valid = bytes[..4] == MAGIC && bytes[4] == VERSION && width > 0 && height > 0;
        is_valid.then_some(Self { width, height })
    }
}

/// 一条记录在文件里的位置。
#[derive(Clone, Copy)]
struct Record {
    offset: u64,
    length: u32,
    sum: u32,
    kind: Kind,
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
        let [a, b, c, d, e, f, g, h, kind] = head;
        // 断电之后文件的末尾可能是一段零，不是任何一种记录。
        let Some(kind) = Kind::decode(kind) else { return Ok(None) };
        let (length, sum) = (u32::from_le_bytes([a, b, c, d]), u32::from_le_bytes([e, f, g, h]));
        let is_complete = offset + u64::from(length) <= self.size;
        Ok(is_complete.then_some(Record { offset, length, sum, kind }))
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

    /// 解出第 `index` 帧要用到的记录：从它前面最近的一条独立的开始，到它为止。
    fn group(&mut self, index: u32) -> Result<Vec<Record>, FrameCodecError> {
        let mut group: Vec<Record> = Vec::new();
        let mut scan = || {
            self.rewind()?;
            for _ in 0..=index {
                let Some(record) = self.next()? else { return Ok(false) };
                if record.kind.is_start() {
                    group.clear();
                }
                if record.kind != Kind::Repeat {
                    group.push(record);
                }
                self.file.seek_relative(record.length.into())?;
            }
            Ok(true)
        };
        match scan().map_err(|error: io::Error| io_failure("read", &error))? {
            true => Ok(group),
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
        let Header { width, height } = self.header;
        let image = match group {
            [Record { kind: Kind::Image, .. }] => images::decode(&frames[0]).ok_or_else(|| failure("decode"))?,
            [Record { kind: Kind::Key, .. }, ..] => Decoder::open(width, height)?.last(&frames)?,
            _ => return Err(failure("no key frame")),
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
                if (frames == 0 && !record.kind.is_start()) || self.data(&record)?.is_none() {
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
    /// 几帧就写下一组。
    const SHORT: SegmentSettings = SegmentSettings { key_frame_interval: 4, ..SETTINGS };

    /// 压成视频的，与没有媒体功能时逐张存图的。
    const CODECS: [(&str, SegmentFiles); 2] =
        [("video", SegmentFiles { uses_video: true }), ("images", SegmentFiles { uses_video: false })];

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

    /// 文件里依次是哪些记录。
    fn kinds(path: &Path) -> Vec<Kind> {
        let mut records = Records::open(File::open(path).unwrap()).unwrap();
        let mut kinds = Vec::new();
        while let Some(record) = records.next().unwrap() {
            kinds.push(record.kind);
            records.file.seek_relative(record.length.into()).unwrap();
        }
        kinds
    }

    #[test]
    fn every_frame_comes_back_by_its_index() {
        let files = Files::new();
        for (name, codec) in CODECS {
            let path = files.path(name);
            // 跨过两个关键帧间隔。
            write(&codec, &path, 70, &SETTINGS);
            for index in [0, 1, 29, 30, 31, 45, 60, 69] {
                assert_is_frame(&codec.read(&path, index).unwrap(), index);
            }
            // 不存在的帧要报错，不能给出相邻的一帧。
            for index in [70, 71, 1000, u32::MAX] {
                assert!(codec.read(&path, index).is_err(), "{name}: frame {index}");
            }
            assert_eq!(codec.recover(&path), Ok(70));
            let kinds = kinds(&path);
            let expected = |index: usize| match (codec.uses_video, index % 30) {
                (false, _) => Kind::Image,
                (true, 0) => Kind::Key,
                (true, _) => Kind::Delta,
            };
            assert!(kinds.iter().enumerate().all(|(index, kind)| *kind == expected(index)), "{name}: {kinds:?}");
            println!("{name}: {} bytes", path.metadata().unwrap().len());
        }
    }

    #[test]
    fn frames_that_did_not_change_take_no_space() {
        let files = Files::new();
        for (name, codec) in CODECS {
            let path = files.path(name);
            let mut writer = start(&codec, &path, &SHORT);
            for index in [5, 5, 5, 6, 6, 5, 7] {
                writer.append(&numbered(index)).unwrap();
            }
            writer.finish().unwrap();
            let repeats: Vec<bool> = kinds(&path).iter().map(|kind| *kind == Kind::Repeat).collect();
            // 每一组从完整的一帧开始，与上一组的最后一帧相同也一样。
            assert_eq!(repeats, [false, true, true, false, false, false, false], "{name}");
            for (index, shown) in [5, 5, 5, 6, 6, 5, 7].into_iter().enumerate() {
                assert_is_frame(&codec.read(&path, index as u32).unwrap(), shown);
            }
            assert_eq!(codec.recover(&path), Ok(7));
        }
    }

    #[test]
    fn a_group_that_changes_everywhere_is_written_early() {
        let mut state = 1u32;
        let mut noise = || {
            let pixels = (0..1024 * 768 * 4).map(|_| {
                state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                (state >> 24) as u8
            });
            PixelImage::from_bgra(1024, 768, 4096, pixels.collect()).unwrap()
        };
        let files = Files::new();
        let path = files.path("noise");
        let settings = SegmentSettings { quality: 0.1, ..SETTINGS };
        let mut writer = SegmentFiles::new().create(&path, 1024, 768, &settings).unwrap();
        for _ in 0..24 {
            writer.append(&noise()).unwrap();
        }
        // 一张 1.1 MB，二十多张就到了上限。
        assert_eq!(kinds(&path).len(), 23);
        writer.finish().unwrap();
        assert_eq!(SegmentFiles::new().recover(&path), Ok(24));
    }

    #[test]
    fn details_survive_at_sizes_that_do_not_fill_whole_blocks() {
        // 一两个像素宽的笔画，加上贴着右边与下边的细线。
        let page = |width: u32, height: u32, index: u32| {
            image(width, height, |x, y| match (x, y) {
                _ if x + 3 > width || y + 3 > height => [0, 90, 200],
                _ if y / 24 == index + 1 => [200, 230, 200],
                _ if y % 24 > 4 && y % 24 < 18 && (x / 7 + y / 24) % 5 != 0 && (x % 7 < 2 || y % 6 == 0) => {
                    [30, 30, 34]
                }
                _ => [250, 250, 252],
            })
        };
        let files = Files::new();
        for (name, codec) in CODECS {
            for (width, height) in [(642, 362), (1706, 1080), (130, 66)] {
                let path = files.path(&format!("{name}-{width}"));
                let pages = [0, 1, 0].map(|index| page(width, height, index));
                let mut writer = codec.create(&path, width, height, &SETTINGS).unwrap();
                for page in &pages {
                    writer.append(page).unwrap();
                }
                writer.finish().unwrap();
                for (index, page) in pages.iter().enumerate() {
                    let decoded = codec.read(&path, index as u32).unwrap();
                    let difference = mean_difference(page, &decoded);
                    println!("{name} {width}×{height} frame {index}: {difference:.2}");
                    assert!(difference < 6.0, "{name} {width}×{height} frame {index}: {difference}");
                    for (x, y) in [(width - 1, 20), (20, height - 1), (width - 1, height - 1)] {
                        let [r, _, b] = pixel(&decoded, x, y);
                        assert!(r < 60 && b > 140, "{name} {width}×{height} at {x}, {y}: {r} {b}");
                    }
                }
            }
        }
    }

    #[test]
    fn sizes_the_video_encoder_refuses_are_stored_as_images() {
        let files = Files::new();
        let codec = SegmentFiles::new();
        for (width, height) in [(2, 2), (20_000, 20)] {
            let path = files.path(&format!("{width}x{height}"));
            let original = PixelImage::filled(width, height, [60, 160, 90]);
            let mut writer = codec.create(&path, width, height, &SETTINGS).unwrap();
            writer.append(&original).unwrap();
            writer.finish().unwrap();
            assert_eq!(kinds(&path), [Kind::Image], "{width}×{height}");
            assert!(mean_difference(&original, &codec.read(&path, 0).unwrap()) < 4.0);
        }
        for (width, height) in [(255, 256), (256, 255), (0, 2), (2, 0)] {
            let path = files.path("odd");
            assert!(codec.create(&path, width, height, &SETTINGS).is_err());
            assert!(!path.exists());
        }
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
        for (name, codec) in CODECS {
            let path = files.path(name);
            let mut writer = start(&codec, &path, &SETTINGS);
            writer.append(&padded).unwrap();
            writer.append(&plain).unwrap();
            writer.finish().unwrap();
            assert_is_frame(&codec.read(&path, 0).unwrap(), 3);
            assert_eq!(kinds(&path)[1], Kind::Repeat);
        }
    }

    /// 没有收尾的文件，可能停在任何一个字节上。
    #[test]
    fn an_interrupted_segment_keeps_every_group_that_was_written() {
        let files = Files::new();
        for (name, codec) in CODECS {
            let part = files.path(&format!("{name}.part"));
            let mut writer = start(&codec, &part, &SHORT);
            for index in 0..9 {
                writer.append(&numbered(index)).unwrap();
            }
            let bytes = std::fs::read(&part).unwrap();

            let mut best = 0;
            for step in 1..=24 {
                let copy = files.path(&format!("{name}-{step}.part"));
                std::fs::write(&copy, &bytes[..bytes.len() * step / 24]).unwrap();
                let Ok(frames) = codec.recover(&copy) else {
                    assert_eq!(best, 0, "{name}: a longer file never has fewer frames");
                    continue;
                };
                assert!(frames >= best, "{name}: a longer file never has fewer frames");
                best = frames;
                // 恢复只是截掉尾部，再来一次结果一样。
                assert_eq!(codec.recover(&copy), Ok(frames));
                for index in 0..frames {
                    assert_is_frame(&codec.read(&copy, index).unwrap(), index);
                }
                assert!(codec.read(&copy, frames).is_err());
            }
            // 两组写下的一帧都没有少，还在等着的一帧没有了。
            assert_eq!(best, 8, "{name}");

            // 原来的分段还能接着写完。
            writer.append(&numbered(9)).unwrap();
            writer.finish().unwrap();
            assert_eq!(codec.recover(&part), Ok(10));
        }
    }

    #[test]
    fn what_follows_a_damaged_frame_is_cut() {
        let files = Files::new();
        for (name, codec) in CODECS {
            let path = files.path(name);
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
            assert!(codec.read(&path, 5).is_err(), "{name}");
            assert_eq!(codec.recover(&path), Ok(5));
            assert_eq!(path.metadata().unwrap().len(), sixth.offset - RECORD as u64);
            assert_is_frame(&codec.read(&path, 4).unwrap(), 4);
        }
    }

    const CHILD: &str = "AMAI_TEST_SEGMENT";

    #[test]
    fn a_killed_process_leaves_what_was_written() {
        let files = Files::new();
        let path = files.path("killed");
        let mut child = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "windows::frames::tests::writes_until_killed", "--ignored", "--nocapture"])
            .env(CHILD, &path)
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let mut lines = BufReader::new(child.stdout.take().unwrap()).lines().map_while(Result::ok);
        assert!(lines.any(|line| line.contains("written 8")), "the child ended early");
        child.kill().unwrap();
        child.wait().unwrap();
        let codec = SegmentFiles::new();
        let frames = codec.recover(&path).unwrap();
        println!("{frames} frames survive");
        assert!(frames >= 8);
        assert_is_frame(&codec.read(&path, frames - 1).unwrap(), frames - 1);
    }

    #[test]
    #[ignore = "started by a_killed_process_leaves_what_was_written"]
    fn writes_until_killed() {
        let Some(path) = std::env::var_os(CHILD) else { return };
        let mut writer = start(&SegmentFiles::new(), Path::new(&path), &SHORT);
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
        let header = Header { width: 256, height: 192 }.encode();
        std::fs::write(files.path("header"), header).unwrap();
        // 关键帧丢了的：后面的一帧解不开。
        write(&codec, &files.path("whole"), 2, &SETTINGS);
        let whole = std::fs::read(files.path("whole")).unwrap();
        let mut records = Records::open(File::open(files.path("whole")).unwrap()).unwrap();
        let second = records.group(1).unwrap()[1].offset as usize - RECORD;
        std::fs::write(files.path("keyless"), [&whole[..HEADER], &whole[second..]].concat()).unwrap();
        for name in ["garbage", "empty", "header", "keyless", "missing"] {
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
        let codec = SegmentFiles::new();
        let (finished, current) = (files.path("finished"), files.path("current"));
        write(&codec, &finished, 9, &SHORT);
        // 写入器建在一个线程，用在另一个线程。
        let mut writer = start(&codec, &current, &SHORT);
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
        assert_eq!(codec.recover(&current), Ok(30));
    }
}
