//! 原始缓冲的画面分段：分片写入的 HEVC / MP4（AVFoundation）。
//!
//! 第 N 帧放在第 N 秒：时间轴只当帧号用，真实时间由核心另记。相邻的画面大多相似，由编码器压缩，
//! 磁盘占用约为逐张 JPEG 的三分之一。
//!
//! AVFoundation 的对象在状态不对时抛 Objective-C 异常，而异常会中止进程，所以每一步之前都先核对状态。

use std::path::Path;
use std::ptr::NonNull;
use std::sync::mpsc;
use std::time::{Duration, Instant};

use amai_node_core::image::PixelImage;
use amai_node_core::platform::{FrameCodec, FrameCodecError, SegmentSettings, SegmentWriter};
use block2::RcBlock;
use objc2::rc::{Retained, autoreleasepool};
use objc2::runtime::AnyObject;
use objc2_av_foundation::{
    AVAssetReader, AVAssetReaderStatus, AVAssetReaderTrackOutput, AVAssetTrack, AVAssetWriter, AVAssetWriterInput,
    AVAssetWriterInputPixelBufferAdaptor, AVAssetWriterStatus, AVFileType, AVFileTypeMPEG4, AVMediaType,
    AVMediaTypeVideo, AVURLAsset, AVURLAssetOverrideMIMETypeKey, AVVideoAllowFrameReorderingKey,
    AVVideoAverageBitRateKey, AVVideoCodecKey, AVVideoCodecTypeHEVC, AVVideoColorPrimaries_ITU_R_709_2,
    AVVideoColorPrimariesKey, AVVideoColorPropertiesKey, AVVideoCompressionPropertiesKey,
    AVVideoExpectedSourceFrameRateKey, AVVideoHeightKey, AVVideoMaxKeyFrameIntervalKey, AVVideoQualityKey,
    AVVideoTransferFunction_ITU_R_709_2, AVVideoTransferFunctionKey, AVVideoWidthKey, AVVideoYCbCrMatrix_ITU_R_709_2,
    AVVideoYCbCrMatrixKey,
};
use objc2_core_foundation::CFRetained;
use objc2_core_media::{CMTime, CMTimeRange};
use objc2_core_video::{
    CVPixelBuffer, CVPixelBufferPool, kCVPixelBufferHeightKey, kCVPixelBufferPixelFormatTypeKey,
    kCVPixelBufferWidthKey, kCVPixelFormatType_32BGRA, kCVReturnSuccess,
};
use objc2_foundation::{NSArray, NSDictionary, NSError, NSNumber, NSString, NSURL};

use super::pixels;

/// 等编码器腾出位置的上限。两帧之间隔着几秒，平时不用等。
const READY_LIMIT: Duration = Duration::from_secs(1);
/// 等系统读入文件索引的上限。
const OPEN_LIMIT: Duration = Duration::from_secs(10);
/// 等文件收尾的上限。平时几十毫秒，等不到说明系统的编码服务卡住了。
const FINISH_LIMIT: Duration = Duration::from_secs(10);

/// HEVC 分段。没有状态。
#[derive(Clone, Copy, Debug, Default)]
pub struct HevcFrameCodec;

impl FrameCodec for HevcFrameCodec {
    fn extension(&self) -> &'static str {
        "mp4"
    }

    fn create(
        &self,
        path: &Path,
        width: u32,
        height: u32,
        settings: &SegmentSettings,
    ) -> Result<Box<dyn SegmentWriter>, FrameCodecError> {
        let writer = autoreleasepool(|_| HevcSegmentWriter::start(path, width, height, settings))?;
        Ok(Box::new(writer))
    }

    fn read(&self, path: &Path, index: u32) -> Result<PixelImage, FrameCodecError> {
        autoreleasepool(|_| Segment::open(path)?.frame(index))
    }

    fn recover(&self, path: &Path) -> Result<u32, FrameCodecError> {
        autoreleasepool(|_| {
            let segment = Segment::open(path)?;
            let frames = segment.count_frames()?;
            // 数得出来还要真的解得开。没写完的分片系统自己会忽略，文件不用改。
            segment.frame(frames.checked_sub(1).ok_or_else(|| failure("no frames", None))?)?;
            Ok(frames)
        })
    }
}

type Settings = Retained<NSDictionary<NSString, AnyObject>>;

struct HevcSegmentWriter {
    writer: Retained<AVAssetWriter>,
    input: Retained<AVAssetWriterInput>,
    adaptor: Retained<AVAssetWriterInputPixelBufferAdaptor>,
    width: u32,
    height: u32,
    frames: u32,
}

// SAFETY: 这几个对象可以在任意线程上使用，只是不能并发；它们只经 `&mut self` 或 `self` 访问。
unsafe impl Send for HevcSegmentWriter {}

impl HevcSegmentWriter {
    fn start(path: &Path, width: u32, height: u32, settings: &SegmentSettings) -> Result<Self, FrameCodecError> {
        let url = file_url(path)?;
        // SAFETY: 系统声明过的文件类型。文件已经存在时后面的 `startWriting` 会失败，不会覆盖。
        let writer = unsafe { AVAssetWriter::assetWriterWithURL_fileType_error(&url, mp4()) }
            .map_err(|error| failure("create", Some(&error)))?;
        let quality = output_settings(width, height, settings, true);
        // SAFETY: 设置里的键与值的类型都符合系统的要求（下同）。
        let video_settings = if unsafe { writer.canApplyOutputSettings_forMediaType(Some(&quality), video()) } {
            quality
        } else {
            output_settings(width, height, settings, false)
        };
        if !unsafe { writer.canApplyOutputSettings_forMediaType(Some(&video_settings), video()) } {
            return Err(failure("unsupported settings", None));
        }
        // SAFETY: 设置刚核对过；输入只加给这一个写入器；全部属性都在开始写入之前设置。
        let (input, adaptor) = unsafe {
            // 分片写入：进程被强制结束时，已经写下的分片仍然可读。
            writer.setMovieFragmentInterval(CMTime::new(settings.key_frame_interval.into(), 1));
            let input =
                AVAssetWriterInput::assetWriterInputWithMediaType_outputSettings(video(), Some(&video_settings));
            input.setExpectsMediaDataInRealTime(false);
            let adaptor = AVAssetWriterInputPixelBufferAdaptor::assetWriterInputPixelBufferAdaptorWithAssetWriterInput_sourcePixelBufferAttributes(
                &input,
                Some(&pixel_attributes(width, height)),
            );
            (input, adaptor)
        };
        // SAFETY: 同一个输入，先问能不能加；开始会话在开始写入成功之后。
        unsafe {
            if !writer.canAddInput(&input) {
                return Err(failure("input", None));
            }
            writer.addInput(&input);
            if !writer.startWriting() {
                return Err(failure("start", writer.error().as_deref()));
            }
            writer.startSessionAtSourceTime(CMTime::new(0, 1));
        }
        Ok(Self { writer, input, adaptor, width, height, frames: 0 })
    }

    fn append_frame(&mut self, image: &PixelImage) -> Result<(), FrameCodecError> {
        if (image.width(), image.height()) != (self.width, self.height) {
            return Err(failure("frame size", None));
        }
        self.wait_until_ready()?;
        // SAFETY: 写入已经开始，缓冲池的属性齐全。
        let pool = unsafe { self.adaptor.pixelBufferPool() }.ok_or_else(|| failure("pixel buffer pool", None))?;
        let buffer = pixel_buffer(&pool).ok_or_else(|| failure("pixel buffer", None))?;
        pixels::copy_into_buffer(image, &buffer).map_err(|reason| failure(reason, None))?;
        // SAFETY: 会话已经开始，输入刚核对过可以接收；交出去之后不再改这个缓冲。
        let is_appended =
            unsafe { self.adaptor.appendPixelBuffer_withPresentationTime(&buffer, CMTime::new(self.frames.into(), 1)) };
        if !is_appended {
            return Err(self.failure("append"));
        }
        self.frames += 1;
        Ok(())
    }

    fn wait_until_ready(&self) -> Result<(), FrameCodecError> {
        let deadline = Instant::now() + READY_LIMIT;
        loop {
            // SAFETY: 只读属性。
            if !self.is_writing() {
                return Err(self.failure("append"));
            }
            if unsafe { self.input.isReadyForMoreMediaData() } {
                return Ok(());
            }
            if Instant::now() >= deadline {
                return Err(failure("encoder busy", None));
            }
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    fn finish_file(&self) -> Result<(), FrameCodecError> {
        // 磁盘写满等原因会让写入器在后台失败；这时再收尾会抛异常。
        if !self.is_writing() {
            return Err(self.failure("finish"));
        }
        if self.frames == 0 {
            return Err(failure("no frames", None));
        }
        let (reply, finished) = mpsc::sync_channel(1);
        let completion = RcBlock::new(move || {
            // 等的一方可能已经超时离开。
            let _ = reply.try_send(());
        });
        // SAFETY: 正在写入；没有别的线程在追加。
        unsafe { self.writer.finishWritingWithCompletionHandler(&completion) };
        finished.recv_timeout(FINISH_LIMIT).map_err(|_| failure("finish: timeout", None))?;
        // SAFETY: 只读属性。
        if unsafe { self.writer.status() } != AVAssetWriterStatus::Completed {
            return Err(self.failure("finish"));
        }
        Ok(())
    }

    fn is_writing(&self) -> bool {
        // SAFETY: 只读属性。
        unsafe { self.writer.status() == AVAssetWriterStatus::Writing }
    }

    fn failure(&self, step: &str) -> FrameCodecError {
        // SAFETY: 只读属性。
        failure(step, unsafe { self.writer.error() }.as_deref())
    }
}

impl SegmentWriter for HevcSegmentWriter {
    fn append(&mut self, image: &PixelImage) -> Result<(), FrameCodecError> {
        autoreleasepool(|_| self.append_frame(image))
    }

    fn finish(self: Box<Self>) -> Result<(), FrameCodecError> {
        autoreleasepool(|_| self.finish_file())
    }
}

/// 打开来读的分段。
struct Segment {
    asset: Retained<AVURLAsset>,
    track: Retained<AVAssetTrack>,
}

impl Segment {
    fn open(path: &Path) -> Result<Self, FrameCodecError> {
        let url = file_url(path)?;
        // 写入中与待恢复的分段另有扩展名，系统按扩展名认不出格式，直接告诉它。
        // SAFETY: 系统的常量；这个键的值是字符串。
        let options = unsafe {
            NSDictionary::from_slices(
                &[AVURLAssetOverrideMIMETypeKey],
                &[&*NSString::from_str("video/mp4") as &AnyObject],
            )
        };
        let (reply, loaded) = mpsc::sync_channel(1);
        let completion = RcBlock::new(move |tracks: *mut NSArray<AVAssetTrack>, error: *mut NSError| {
            // SAFETY: 系统交来的指针为空或在回调期间有效。
            let (tracks, error) = unsafe { (tracks.as_ref(), error.as_ref()) };
            let track = tracks.and_then(|tracks| tracks.firstObject());
            let _ = reply.try_send(track.ok_or_else(|| failure("unreadable", error)));
        });
        // SAFETY: 选项的键与值类型相符；轨道对象可以在任意线程上使用，从回调带回这里没有问题。
        let asset = unsafe {
            let asset = AVURLAsset::URLAssetWithURL_options(&url, Some(&options));
            asset.loadTracksWithMediaType_completionHandler(video(), &completion);
            asset
        };
        let track = loaded.recv_timeout(OPEN_LIMIT).map_err(|_| failure("open: timeout", None))??;
        Ok(Self { asset, track })
    }

    fn frame(&self, index: u32) -> Result<PixelImage, FrameCodecError> {
        // SAFETY: 系统的常量；时间都是有效的整秒。
        let (format, time, duration) =
            unsafe { (kCVPixelBufferPixelFormatTypeKey, CMTime::new(index.into(), 1), CMTime::new(1, 1)) };
        let settings = dictionary(&[(Some(format.as_ref()), &NSNumber::new_u32(kCVPixelFormatType_32BGRA))]);
        let range = CMTimeRange { start: time, duration };
        let (reader, output) = self.start_reading(Some(&settings), Some(range))?;
        // SAFETY: 已经开始读取。
        let Some(sample) = (unsafe { output.copyNextSampleBuffer() }) else {
            return Err(failure("no such frame", unsafe { reader.error() }.as_deref()));
        };
        // SAFETY: 都是只读的查询。
        let (shown_at, buffer) = unsafe { (sample.presentation_time_stamp(), sample.image_buffer()) };
        // 要的那一帧不存在时，系统可能给出相邻的一帧。宁可报错，也不把别的时刻的画面当成它。
        if unsafe { shown_at.compare(time) } != 0 {
            return Err(failure("no such frame", None));
        }
        let buffer = buffer.ok_or_else(|| failure("no image", None))?;
        pixels::image_from_buffer(buffer).map_err(|reason| failure(reason, None))
    }

    /// 只数样本，不解码。
    fn count_frames(&self) -> Result<u32, FrameCodecError> {
        let (reader, output) = self.start_reading(None, None)?;
        let mut frames = 0;
        // SAFETY: 已经开始读取。
        while let Some(sample) = unsafe { output.copyNextSampleBuffer() } {
            // SAFETY: 都是只读的查询。
            unsafe {
                if sample.num_samples() == 0 {
                    // 只带标记、没有画面的缓冲。
                    continue;
                }
                if sample.presentation_time_stamp().compare(CMTime::new(frames.into(), 1)) != 0 {
                    return Err(failure("frames are not continuous", None));
                }
            }
            frames += 1;
        }
        // SAFETY: 只读属性。
        if unsafe { reader.status() } != AVAssetReaderStatus::Completed {
            return Err(failure("read", unsafe { reader.error() }.as_deref()));
        }
        Ok(frames)
    }

    fn start_reading(
        &self,
        settings: Option<&NSDictionary<NSString, AnyObject>>,
        range: Option<CMTimeRange>,
    ) -> Result<(Retained<AVAssetReader>, Retained<AVAssetReaderTrackOutput>), FrameCodecError> {
        // SAFETY: 设置为空或是有效的像素格式；全部属性都在开始读取之前设置；轨道属于这个文件。
        unsafe {
            let reader = AVAssetReader::assetReaderWithAsset_error(&self.asset)
                .map_err(|error| failure("open", Some(&error)))?;
            let output =
                AVAssetReaderTrackOutput::assetReaderTrackOutputWithTrack_outputSettings(&self.track, settings);
            // 不要求系统另外复制一份：我们只读。
            output.setAlwaysCopiesSampleData(false);
            if !reader.canAddOutput(&output) {
                return Err(failure("output", None));
            }
            reader.addOutput(&output);
            if let Some(range) = range {
                reader.setTimeRange(range);
            }
            if !reader.startReading() {
                return Err(failure("read", reader.error().as_deref()));
            }
            Ok((reader, output))
        }
    }
}

fn output_settings(width: u32, height: u32, settings: &SegmentSettings, uses_quality: bool) -> Settings {
    let (quality, bit_rate) = (NSNumber::new_f64(settings.quality), NSNumber::new_u32(settings.fallback_bit_rate));
    // SAFETY: 系统的常量，在支持的系统上都存在。
    unsafe {
        let rate: (_, &AnyObject) =
            if uses_quality { (AVVideoQualityKey, &quality) } else { (AVVideoAverageBitRateKey, &bit_rate) };
        let compression = dictionary(&[
            (AVVideoMaxKeyFrameIntervalKey, &NSNumber::new_u32(settings.key_frame_interval)),
            (AVVideoExpectedSourceFrameRateKey, &NSNumber::new_i32(1)),
            (AVVideoAllowFrameReorderingKey, &NSNumber::new_bool(false)),
            rate,
        ]);
        // 不写明时，编码与解码各自按画面大小猜用哪个色彩矩阵，小画面会猜得不一样，颜色就偏了。
        let color = dictionary(&[
            (AVVideoColorPrimariesKey, text(AVVideoColorPrimaries_ITU_R_709_2)),
            (AVVideoTransferFunctionKey, text(AVVideoTransferFunction_ITU_R_709_2)),
            (AVVideoYCbCrMatrixKey, text(AVVideoYCbCrMatrix_ITU_R_709_2)),
        ]);
        dictionary(&[
            (AVVideoCodecKey, text(AVVideoCodecTypeHEVC)),
            (AVVideoWidthKey, &NSNumber::new_u32(width)),
            (AVVideoHeightKey, &NSNumber::new_u32(height)),
            (AVVideoColorPropertiesKey, &color),
            (AVVideoCompressionPropertiesKey, &compression),
        ])
    }
}

fn pixel_attributes(width: u32, height: u32) -> Settings {
    // SAFETY: 系统的常量。
    let (format_key, width_key, height_key) =
        unsafe { (kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferWidthKey, kCVPixelBufferHeightKey) };
    dictionary(&[
        (Some(format_key.as_ref()), &NSNumber::new_u32(kCVPixelFormatType_32BGRA)),
        (Some(width_key.as_ref()), &NSNumber::new_u32(width)),
        (Some(height_key.as_ref()), &NSNumber::new_u32(height)),
    ])
}

fn dictionary(entries: &[(Option<&'static NSString>, &AnyObject)]) -> Settings {
    let (keys, values): (Vec<_>, Vec<_>) = entries.iter().map(|(key, value)| (text(*key), *value)).unzip();
    NSDictionary::from_slices(&keys, &values)
}

fn mp4() -> &'static AVFileType {
    // SAFETY: 系统的常量。
    text(unsafe { AVFileTypeMPEG4 })
}

fn video() -> &'static AVMediaType {
    // SAFETY: 系统的常量。
    text(unsafe { AVMediaTypeVideo })
}

/// 系统的字符串常量按弱链接声明，最低支持的系统上都存在。
fn text(constant: Option<&'static NSString>) -> &'static NSString {
    constant.expect("available on every supported system")
}

fn pixel_buffer(pool: &CVPixelBufferPool) -> Option<CFRetained<CVPixelBuffer>> {
    let mut buffer = std::ptr::null_mut();
    // SAFETY: `buffer` 可写；成功时交出一个加过引用的缓冲。
    unsafe {
        if CVPixelBufferPool::create_pixel_buffer(None, pool, NonNull::from(&mut buffer)) != kCVReturnSuccess {
            return None;
        }
        Some(CFRetained::from_raw(NonNull::new(buffer)?))
    }
}

fn file_url(path: &Path) -> Result<Retained<NSURL>, FrameCodecError> {
    NSURL::from_file_path(path).ok_or_else(|| failure("path", None))
}

/// 错误只留做到哪一步与系统的代码：系统的描述里可能带文件路径。
fn failure(step: &str, error: Option<&NSError>) -> FrameCodecError {
    FrameCodecError(match error {
        Some(error) => format!("{step}: {}#{}", error.domain(), error.code()),
        None => step.to_owned(),
    })
}
