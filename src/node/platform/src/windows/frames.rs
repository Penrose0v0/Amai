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
