//! 原始缓冲：整屏画面在这台设备上的短期留存，供事后识别取用。
//!
//! 里面的画面抹掉了被排除的窗口，但**没有脱敏**：不离开这台设备，超过时长或容量就删除。
//!
//! ```text
//! raw/
//! └── 2026-12-27/                          本地日期
//!     ├── events.jsonl                     索引，见 index.rs
//!     ├── 20261227_101500123_d1.mp4        分段：一块显示器连续的若干帧，扩展名与编码由平台决定
//!     ├── 20261227_102501456_d1.mp4.part   正在写的
//!     └── 20261226_…_d1.mp4.broken         异常退出留下、已经读不出来的
//! ```
//!
//! 目录、文件名与索引的格式沿用已有的缓冲，升级之后接着用同一个目录。
//!
//! 全部是阻塞调用。写入、清理与删除经 [`RawSpool::writer`] 串行：暂停或删除拿到它时，正在进行的写入已经做完，
//! 之后的写入由采集侧按控制代次拦下。

#[cfg(test)]
pub(crate) mod fixtures;
mod index;
#[cfg(test)]
mod tests;

use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::fmt;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::str::FromStr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, RwLock};
use std::time::{Duration, SystemTime};

use jiff::Timestamp;
use jiff::civil::Date;
use jiff::tz::TimeZone;

use self::index::IndexEntry;
pub use self::index::{FrameEvent, SpoolEvent, SpoolEventContent};
use crate::clock::Clock;
use crate::config::ScreenConfiguration;
pub use crate::config::SpoolLimits;
use crate::files::create_private_directory;
use crate::image::PixelImage;
use crate::platform::{FrameCodec, FrameCodecError, SegmentSettings, SegmentWriter};

const INDEX: &str = "events.jsonl";
const WRITING: &str = "part";
const BROKEN: &str = "broken";

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct SpoolSettings {
    pub limits: SpoolLimits,
    pub segment: SegmentSettings,
    /// 一个分段写满这么多帧、或从第一帧起过了这么久就换下一个。分段是删除的最小单位，也要写完才能读。
    pub max_segment_frames: u32,
    pub max_segment_duration: Duration,
}

impl SpoolSettings {
    /// `quality`：画面的编码质量，0–1。
    pub fn new(limits: SpoolLimits, quality: f64) -> Self {
        Self {
            limits,
            segment: SegmentSettings { quality, key_frame_interval: 30, fallback_bit_rate: 2_000_000 },
            max_segment_frames: 600,
            max_segment_duration: Duration::from_secs(600),
        }
    }
}

impl Default for SpoolSettings {
    fn default() -> Self {
        Self::new(SpoolLimits::default(), ScreenConfiguration::default().encode_quality)
    }
}

/// 一帧的位置，写作 `分段#帧号`；分段是相对缓冲根目录的路径，用 `/` 分隔。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FrameRef {
    pub segment: String,
    pub index: u32,
}

impl fmt::Display for FrameRef {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}#{}", self.segment, self.index)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
#[error("not a frame reference")]
pub struct InvalidFrameRef;

impl FromStr for FrameRef {
    type Err = InvalidFrameRef;

    fn from_str(text: &str) -> Result<Self, Self::Err> {
        let (segment, index) = text.rsplit_once('#').ok_or(InvalidFrameRef)?;
        let index = index.parse().map_err(|_| InvalidFrameRef)?;
        segment_path(Path::new(""), segment).ok_or(InvalidFrameRef)?;
        Ok(Self { segment: segment.to_owned(), index })
    }
}

/// `日期/文件名` 对应的路径。别的写法一律不认，读写因此不会越出缓冲目录。
fn segment_path(root: &Path, segment: &str) -> Option<PathBuf> {
    let (day, name) = segment.split_once('/')?;
    (is_day(day) && !is_hidden(name) && !name.contains(['/', '\\', ':'])).then(|| root.join(day).join(name))
}

/// 以点开头的不是缓冲的内容（系统的 `.DS_Store`、改写索引时的临时文件）。
fn is_hidden(name: &str) -> bool {
    name.is_empty() || name.starts_with('.')
}

fn is_day(name: &str) -> bool {
    name.len() == 10 && name.parse::<Date>().is_ok()
}

fn with_suffix(path: &Path, suffix: &str) -> PathBuf {
    let mut name = path.as_os_str().to_owned();
    name.push(".");
    name.push(suffix);
    name.into()
}

/// 去掉 `.part` 与 `.broken`：索引里记的总是写完之后的名字。
fn final_name(name: &str) -> &str {
    [WRITING, BROKEN].iter().find_map(|suffix| name.strip_suffix(suffix)?.strip_suffix('.')).unwrap_or(name)
}

#[derive(Debug, thiserror::Error)]
pub enum SpoolError {
    #[error("raw spool: {0}")]
    Io(#[from] io::Error),
    #[error(transparent)]
    Codec(#[from] FrameCodecError),
}

/// 取回一帧的结果。
#[derive(Clone, Debug)]
pub enum FrameAvailability {
    Available(PixelImage),
    /// 所在的分段还在写，过一阵再来。
    Pending,
    /// 已经清理掉，或读不出来：不会再有了。
    Expired,
}

/// 正在写的分段。
struct Segment {
    path: PathBuf,
    /// 相对根目录，写完之后的名字。
    name: String,
    writer: Box<dyn SegmentWriter>,
    width: u32,
    height: u32,
    /// 单调钟，纳秒。
    started_at: u64,
    frames: u32,
}

struct State {
    settings: SpoolSettings,
    /// 每块显示器各写各的：尺寸不同，画面也互不相关。
    segments: BTreeMap<u32, Segment>,
}

pub struct RawSpool {
    root: PathBuf,
    codec: Arc<dyn FrameCodec>,
    clock: Arc<dyn Clock>,
    zone: TimeZone,
    state: Mutex<State>,
    /// 占用的空间，不含正在写的分段。单独放着，查看它不必等写入。
    total_bytes: AtomicU64,
    /// 读一帧的期间不删文件：Windows 上打开着的文件删不掉。
    files: RwLock<()>,
}

impl RawSpool {
    /// 打开（没有就新建）缓冲目录，并收拾上次异常退出留下的、没写完的分段。
    /// 目录只有当前用户能进：画面没有脱敏，不只靠上级目录挡着；旧版留下的目录一起改过来。
    ///
    /// `zone` 决定日期目录与文件名里的时刻。
    pub fn open(
        root: PathBuf,
        settings: SpoolSettings,
        codec: Arc<dyn FrameCodec>,
        clock: Arc<dyn Clock>,
        zone: TimeZone,
    ) -> Result<Self, SpoolError> {
        create_private_directory(&root)?;
        #[cfg(unix)]
        fs::set_permissions(&root, std::os::unix::fs::PermissionsExt::from_mode(0o700))?;
        let state = Mutex::new(State { settings, segments: BTreeMap::new() });
        let spool = Self { root, codec, clock, zone, state, total_bytes: AtomicU64::new(0), files: RwLock::new(()) };
        spool.recover_interrupted()?;
        spool.measure()?;
        Ok(spool)
    }

    pub fn total_bytes(&self) -> u64 {
        self.total_bytes.load(Ordering::Relaxed)
    }

    pub fn writer(&self) -> SpoolWriter<'_> {
        SpoolWriter { spool: self, state: self.state.lock().unwrap_or_else(PoisonError::into_inner) }
    }

    /// 取回一帧。
    pub fn frame(&self, frame: &FrameRef) -> FrameAvailability {
        let Some(path) = segment_path(&self.root, &frame.segment) else { return FrameAvailability::Expired };
        let _reading = self.files.read().unwrap_or_else(PoisonError::into_inner);
        if !path.exists() {
            // 没写完的分段在打开时已经收拾过，现在还有的就是正在写的。
            let is_writing = with_suffix(&path, WRITING).exists();
            return if is_writing { FrameAvailability::Pending } else { FrameAvailability::Expired };
        }
        match self.codec.read(&path, frame.index) {
            Ok(image) => FrameAvailability::Available(image),
            Err(error) => {
                tracing::warn!(%error, "a raw frame could not be read");
                FrameAvailability::Expired
            }
        }
    }

    /// 能读的改回正式的名字接着用，读不出的标成 `.broken`，留给保留策略清理。
    fn recover_interrupted(&self) -> io::Result<()> {
        let (mut recovered, mut broken) = (0, 0);
        for file in self.payloads()?.iter().filter(|file| file.is_writing()) {
            let path = self.root.join(&file.day).join(final_name(&file.name));
            fs::rename(&file.path, &path)?;
            if self.codec.recover(&path).is_ok_and(|frames| frames > 0) {
                recovered += 1;
            } else {
                fs::rename(&path, with_suffix(&path, BROKEN))?;
                broken += 1;
            }
        }
        if recovered + broken > 0 {
            tracing::info!(recovered, broken, "interrupted frame segments");
        }
        Ok(())
    }

    fn day_name(&self, at: Timestamp) -> String {
        at.to_zoned(self.zone.clone()).date().to_string()
    }

    /// 各天的目录，从旧到新。
    fn days(&self) -> io::Result<Vec<String>> {
        let mut days = Vec::new();
        for entry in fs::read_dir(&self.root)? {
            let entry = entry?;
            let name = entry.file_name().into_string().unwrap_or_default();
            if is_day(&name) && entry.file_type()?.is_dir() {
                days.push(name);
            }
        }
        days.sort();
        Ok(days)
    }

    /// 索引以外的全部文件，从旧到新（文件名以时刻开头）。
    fn payloads(&self) -> io::Result<Vec<Payload>> {
        let mut files = Vec::new();
        for day in self.days()? {
            for entry in fs::read_dir(self.root.join(&day))? {
                let entry = entry?;
                let metadata = entry.metadata()?;
                let name = entry.file_name().into_string().unwrap_or_default();
                if metadata.is_file() && name != INDEX && !is_hidden(&name) {
                    let modified = metadata.modified()?;
                    files.push(Payload { path: entry.path(), day: day.clone(), name, bytes: metadata.len(), modified });
                }
            }
        }
        files.sort_by(|a, b| (&a.day, &a.name).cmp(&(&b.day, &b.name)));
        Ok(files)
    }

    fn measure(&self) -> io::Result<()> {
        let mut total: u64 = self.payloads()?.iter().filter(|file| !file.is_writing()).map(|file| file.bytes).sum();
        for day in self.days()? {
            total += fs::metadata(self.root.join(day).join(INDEX)).map_or(0, |index| index.len());
        }
        self.total_bytes.store(total, Ordering::Relaxed);
        Ok(())
    }
}

/// 磁盘上的一个分段（或别的内容文件）。
struct Payload {
    path: PathBuf,
    day: String,
    name: String,
    bytes: u64,
    modified: SystemTime,
}

impl Payload {
    fn is_writing(&self) -> bool {
        self.name.strip_suffix(WRITING).is_some_and(|rest| rest.ends_with('.'))
    }

    /// 索引里的写法。
    fn reference(&self) -> String {
        format!("{}/{}", self.day, final_name(&self.name))
    }
}

/// 独占的写入权。
pub struct SpoolWriter<'a> {
    spool: &'a RawSpool,
    state: MutexGuard<'a, State>,
}

impl SpoolWriter<'_> {
    // MARK: 写入

    /// 追加一帧，需要时换新的分段。宽高须是偶数。
    pub fn append_frame(&mut self, display_id: u32, image: &PixelImage, at: Timestamp) -> Result<FrameRef, SpoolError> {
        let now = self.spool.clock.monotonic_nanos();
        let settings = self.state.settings;
        let is_full = |segment: &Segment| {
            segment.frames >= settings.max_segment_frames
                || u128::from(now.saturating_sub(segment.started_at)) >= settings.max_segment_duration.as_nanos()
                || (segment.width, segment.height) != (image.width(), image.height())
        };
        if self.state.segments.get(&display_id).is_some_and(is_full) {
            self.finish_segment(display_id);
        }
        if !self.state.segments.contains_key(&display_id) {
            let segment = self.start_segment(display_id, image, at, now)?;
            self.state.segments.insert(display_id, segment);
        }
        let segment = self.state.segments.get_mut(&display_id).expect("inserted above");
        if let Err(error) = segment.writer.append(image) {
            // 编码器出错之后不再接受新的帧；已经写下的照常收尾。
            self.finish_segment(display_id);
            return Err(error.into());
        }
        let frame = FrameRef { segment: segment.name.clone(), index: segment.frames };
        segment.frames += 1;
        Ok(frame)
    }

    fn start_segment(
        &self,
        display_id: u32,
        image: &PixelImage,
        at: Timestamp,
        now: u64,
    ) -> Result<Segment, SpoolError> {
        let day = self.spool.day_name(at);
        let directory = self.spool.root.join(&day);
        fs::create_dir_all(&directory)?;
        let time = at.to_zoned(self.spool.zone.clone()).strftime("%Y%m%d_%H%M%S%3f").to_string();
        let file = format!("{time}_d{display_id}.{}", self.spool.codec.extension());
        let path = directory.join(&file);
        let writer = self.spool.codec.create(
            &with_suffix(&path, WRITING),
            image.width(),
            image.height(),
            &self.state.settings.segment,
        )?;
        let (width, height) = (image.width(), image.height());
        Ok(Segment { path, name: format!("{day}/{file}"), writer, width, height, started_at: now, frames: 0 })
    }

    pub fn append_event(&mut self, event: &SpoolEvent) -> Result<(), SpoolError> {
        let day = self.spool.root.join(self.spool.day_name(event.wall_time));
        fs::create_dir_all(&day)?;
        let line = event.to_line();
        index::append_line(&day.join(INDEX), &line)?;
        self.add_bytes(line.len() as u64);
        Ok(())
    }

    fn add_bytes(&mut self, bytes: u64) {
        let total = self.spool.total_bytes.fetch_add(bytes, Ordering::Relaxed) + bytes;
        if total > self.state.settings.limits.max_bytes {
            self.purge();
        }
    }

    // MARK: 收尾

    /// 收尾全部分段：暂停、停止、锁屏、睡眠，以及删除之前。之后它们立即可读。
    pub fn finish_segments(&mut self) {
        self.finish_other_segments(&HashSet::new());
    }

    /// 收尾不在 `present` 里的显示器的分段（断开的显示器）。
    pub fn finish_other_segments(&mut self, present: &HashSet<u32>) {
        let gone: Vec<u32> = self.state.segments.keys().filter(|id| !present.contains(id)).copied().collect();
        for display_id in gone {
            self.finish_segment(display_id);
        }
    }

    fn finish_segment(&mut self, display_id: u32) {
        let Some(Segment { path, writer, frames, .. }) = self.state.segments.remove(&display_id) else { return };
        let writing = with_suffix(&path, WRITING);
        // 没能正常收尾的，此前写下的分片多半还能读：里面可能有等着识别的画面。
        let is_readable = match writer.finish() {
            Ok(()) => true,
            Err(error) => {
                tracing::warn!(%error, "a frame segment was not finished cleanly");
                self.spool.codec.recover(&writing).is_ok_and(|frames| frames > 0)
            }
        };
        let kept = if is_readable {
            fs::rename(&writing, &path).and_then(|()| fs::metadata(&path)).map(|file| file.len())
        } else {
            fs::remove_file(&writing).map(|()| 0)
        };
        match kept {
            Ok(bytes) => {
                tracing::debug!(frames, bytes, "frame segment finished");
                self.add_bytes(bytes);
            }
            Err(error) => tracing::error!(%error, "a frame segment could not be put in place"),
        }
    }

    // MARK: 清理

    pub fn set_limits(&mut self, limits: SpoolLimits) {
        self.state.settings.limits = limits;
        self.purge();
    }

    /// 先删过期的，再从最旧的删起，直到不超过容量。正在写的分段不动。
    ///
    /// 容量不够时只删画面，索引行留到那一天整个过期。删不掉的跳过，下一次再试。
    pub fn purge(&mut self) {
        let _deleting = self.spool.files.write().unwrap_or_else(PoisonError::into_inner);
        if let Err(error) = self.purge_files() {
            tracing::warn!(%error, "the raw spool could not be cleaned up");
        }
    }

    fn purge_files(&self) -> io::Result<()> {
        let limits = self.state.settings.limits;
        let spool = self.spool;
        let mut failures = 0;
        let mut removed = 0;
        let cutoff = spool.clock.now().saturating_sub(limits.max_age).unwrap_or(Timestamp::MIN);
        let cutoff_day = spool.day_name(cutoff);
        // 跨过午夜还没写完的分段仍在前一天的目录里。
        let is_writing_in = |day: &str| self.state.segments.values().any(|segment| segment.name.starts_with(day));
        for day in spool.days()?.iter().filter(|day| **day < cutoff_day && !is_writing_in(day)) {
            if fs::remove_dir_all(spool.root.join(day)).is_ok() { removed += 1 } else { failures += 1 }
        }
        let expired_at = SystemTime::from(cutoff);
        let payloads = spool.payloads()?;
        let (expired, mut kept): (Vec<_>, Vec<_>) =
            payloads.into_iter().filter(|file| !file.is_writing()).partition(|file| file.modified < expired_at);
        for file in expired {
            if fs::remove_file(&file.path).is_ok() { removed += 1 } else { failures += 1 }
        }
        spool.measure()?;
        let mut total = spool.total_bytes();
        for file in kept.drain(..) {
            if total <= limits.max_bytes {
                break;
            }
            if fs::remove_file(&file.path).is_ok() {
                total -= file.bytes;
                removed += 1;
            } else {
                failures += 1;
            }
        }
        spool.total_bytes.store(total, Ordering::Relaxed);
        if removed + failures > 0 {
            tracing::info!(removed, failures, bytes = total, "raw spool cleaned up");
        }
        Ok(())
    }

    // MARK: 删除时间段

    /// 删除 `from` 到 `to`（含两端）之间的画面与记录，返回删掉的文件数。分段不能只删一部分：与这段时间有重叠的整个删掉。
    ///
    /// 出错时索引原样留着，再删一次就能接着做完。
    pub fn erase(&mut self, from: Timestamp, to: Timestamp) -> Result<u32, SpoolError> {
        self.finish_segments();
        let _deleting = self.spool.files.write().unwrap_or_else(PoisonError::into_inner);
        let spool = self.spool;

        let mut rewritten = Vec::new();
        let mut doomed = BTreeSet::new();
        let mut kept_references = BTreeSet::new();
        for day in spool.days()? {
            let path = spool.root.join(day).join(INDEX);
            let lines = match fs::read(&path) {
                Ok(lines) => lines,
                Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
                Err(error) => return Err(error.into()),
            };
            let mut kept = Vec::with_capacity(lines.len());
            for line in lines.split_inclusive(|byte| *byte == b'\n') {
                // 读不出时刻的行（写到一半的）不知道该不该删，留着又没有用处：一并去掉。
                let Ok(entry) = serde_json::from_slice::<IndexEntry>(line) else { continue };
                // 记录的时刻截到了整秒：实际发生在这一秒里的任何时候。
                let is_doomed = entry.wall_time <= to && entry.wall_time.as_second() >= from.as_second();
                if !is_doomed {
                    kept.extend_from_slice(line);
                }
                if let Some(reference) = entry.payload_ref {
                    if is_doomed { &mut doomed } else { &mut kept_references }.insert(reference);
                }
            }
            if kept.len() < lines.len() {
                rewritten.push((path, kept));
            }
        }

        // 索引里没有的分段（索引没写成，或那一行坏了）只能按文件的时间估计：最后一次写入往前，至多一个分段的时长。
        let span = self.state.settings.max_segment_duration;
        let may_overlap = |file: &Payload| {
            file.modified >= SystemTime::from(from)
                && file.modified.checked_sub(span).is_none_or(|start| start <= SystemTime::from(to))
        };
        let mut removed = 0;
        let mut failure = None;
        for file in spool.payloads()? {
            let reference = file.reference();
            if doomed.contains(&reference) || (!kept_references.contains(&reference) && may_overlap(&file)) {
                match fs::remove_file(&file.path) {
                    Ok(()) => removed += 1,
                    Err(error) => failure = Some(error),
                }
            }
        }
        if let Some(error) = failure {
            return Err(error.into());
        }
        for (path, lines) in rewritten {
            let temporary = path.with_file_name(format!(".{INDEX}"));
            fs::write(&temporary, lines)?;
            fs::rename(&temporary, &path)?;
        }
        spool.measure()?;
        tracing::info!(files = removed, "raw spool range erased");
        Ok(removed)
    }
}
