//! Media Foundation 的软件编码器与解码器。
//!
//! 只用编码器与解码器这两种组件，文件由 [`super`] 自己读写。
//! `mfplat.dll` 在没有媒体功能的系统（Windows N）上不存在，所以运行时才加载：写进导入表的话，整个程序都启动不了。

use std::ffi::c_void;
use std::mem::{ManuallyDrop, transmute};
use std::sync::OnceLock;

use amai_node_core::image::PixelImage;
use amai_node_core::platform::{FrameCodecError, SegmentSettings};
use windows::Win32::Media::MediaFoundation::*;
use windows::Win32::System::Com::CoTaskMemFree;
use windows::Win32::System::LibraryLoader::{GetProcAddress, LOAD_LIBRARY_SEARCH_SYSTEM32, LoadLibraryExW};
use windows::Win32::System::Variant::VARIANT;
use windows::core::{GUID, HRESULT, Interface, PCSTR, s, w};

use super::super::apartment;
use super::{Format, Packet, failure};

/// 一帧的长度，单位 100 纳秒：时间轴只当帧号用，第 N 帧放在第 N 秒。
const SECOND: i64 = 10_000_000;

type Procedure = unsafe extern "system" fn() -> isize;
type Start = unsafe extern "system" fn(u32, u32) -> HRESULT;
type Stop = unsafe extern "system" fn() -> HRESULT;
type Create = unsafe extern "system" fn(*mut *mut c_void) -> HRESULT;
type CreateBuffer = unsafe extern "system" fn(u32, *mut *mut c_void) -> HRESULT;
type Enumerate = unsafe extern "system" fn(
    GUID,
    MFT_ENUM_FLAG,
    *const MFT_REGISTER_TYPE_INFO,
    *const MFT_REGISTER_TYPE_INFO,
    *mut *mut Option<IMFActivate>,
    *mut u32,
) -> HRESULT;

/// `mfplat.dll` 里用到的函数。
struct Library {
    start: Start,
    stop: Stop,
    create_type: Create,
    create_sample: Create,
    create_buffer: CreateBuffer,
    enumerate: Enumerate,
}

impl Library {
    fn get() -> Option<&'static Self> {
        static LIBRARY: OnceLock<Option<Library>> = OnceLock::new();
        LIBRARY.get_or_init(Self::load).as_ref()
    }

    fn load() -> Option<Self> {
        // SAFETY: 只从系统目录加载，加载之后不再卸载，函数地址一直有效；各函数的签名与系统的头文件一致。
        unsafe {
            let library = LoadLibraryExW(w!("mfplat.dll"), None, LOAD_LIBRARY_SEARCH_SYSTEM32).ok()?;
            let find = |name: PCSTR| GetProcAddress(library, name);
            Some(Self {
                start: transmute::<Procedure, Start>(find(s!("MFStartup"))?),
                stop: transmute::<Procedure, Stop>(find(s!("MFShutdown"))?),
                create_type: transmute::<Procedure, Create>(find(s!("MFCreateMediaType"))?),
                create_sample: transmute::<Procedure, Create>(find(s!("MFCreateSample"))?),
                create_buffer: transmute::<Procedure, CreateBuffer>(find(s!("MFCreateMemoryBuffer"))?),
                enumerate: transmute::<Procedure, Enumerate>(find(s!("MFTEnumEx"))?),
            })
        }
    }
}

/// 启动着的 Media Foundation。它的对象都要在这之前释放。
struct Platform(&'static Library);

impl Platform {
    fn start() -> Result<Self, FrameCodecError> {
        apartment::join_multithreaded();
        let library = Library::get().ok_or_else(|| failure("no media components"))?;
        // SAFETY: 与 `stop` 成对。
        unsafe { (library.start)(MF_VERSION, MFSTARTUP_LITE) }.ok().map_err(system("start"))?;
        Ok(Self(library))
    }

    fn media_type(
        &self,
        attributes: impl FnOnce(&IMFMediaType) -> windows::core::Result<()>,
    ) -> windows::core::Result<IMFMediaType> {
        let media_type: IMFMediaType = created(self.0.create_type)?;
        attributes(&media_type)?;
        Ok(media_type)
    }

    /// 带一块空缓冲的样本，能放 `capacity` 字节。
    fn sample(&self, capacity: usize) -> windows::core::Result<(IMFSample, IMFMediaBuffer)> {
        let sample: IMFSample = created(self.0.create_sample)?;
        let mut buffer = std::ptr::null_mut();
        // SAFETY: 成功时 `buffer` 是一个加过引用的对象。
        unsafe {
            (self.0.create_buffer)(u32::try_from(capacity)?, &mut buffer).ok()?;
            let buffer = IMFMediaBuffer::from_raw(buffer);
            sample.AddBuffer(&buffer)?;
            Ok((sample, buffer))
        }
    }

    /// 第一个能用的软件编码器或解码器。
    fn component(&self, category: GUID, format: Format) -> windows::core::Result<Option<IMFTransform>> {
        let info = MFT_REGISTER_TYPE_INFO { guidMajorType: MFMediaType_Video, guidSubtype: subtype(format) };
        let (input, output) = match category == MFT_CATEGORY_VIDEO_ENCODER {
            true => (std::ptr::null(), &raw const info),
            false => (&raw const info, std::ptr::null()),
        };
        // 同步的都是软件实现，硬件的编码器一律是异步的。
        let flags = MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER;
        let (mut list, mut count) = (std::ptr::null_mut(), 0);
        // SAFETY: 传入的指针都指向本函数里的变量；成功时 `list` 是 `count` 个对象的数组，取出之后数组本身由我们释放。
        let found: Vec<IMFActivate> = unsafe {
            (self.0.enumerate)(category, flags, input, output, &mut list, &mut count).ok()?;
            let found = (0..count as usize).filter_map(|i| (*list.add(i)).take()).collect();
            CoTaskMemFree(Some(list as *const c_void));
            found
        };
        // SAFETY: 没有前提。
        Ok(found.iter().find_map(|activate| unsafe { activate.ActivateObject().ok() }))
    }
}

impl Drop for Platform {
    fn drop(&mut self) {
        // SAFETY: 与 `start` 成对；使用者都先释放自己的对象。
        let _ = unsafe { (self.0.stop)() };
    }
}

fn created<T: Interface>(create: Create) -> windows::core::Result<T> {
    let mut object = std::ptr::null_mut();
    // SAFETY: 成功时 `object` 是一个加过引用的 `T`。
    unsafe {
        create(&mut object).ok()?;
        Ok(T::from_raw(object))
    }
}

/// 一个编码器或解码器：送进一帧，取出零到几帧。
struct Component {
    transform: IMFTransform,
    platform: Platform,
}

// SAFETY: 这些组件可以在多线程套间的任意线程上使用，只是不能并发；只经 `&mut self` 或独占的所有者访问。
unsafe impl Send for Component {}

impl Component {
    fn open(category: GUID, format: Format) -> Result<Self, FrameCodecError> {
        let platform = Platform::start()?;
        let transform = platform.component(category, format).map_err(system("enumerate"))?;
        Ok(Self { transform: transform.ok_or_else(|| failure("no such component"))?, platform })
    }

    fn begin(&self) -> windows::core::Result<()> {
        // SAFETY: 两边的类型都已经设好。
        unsafe {
            self.transform.ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)?;
            self.transform.ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)
        }
    }

    /// 送进第 `index` 帧，`size` 字节的内容由 `fill` 写入。
    fn put(&mut self, index: u32, size: usize, fill: impl FnOnce(&mut [u8])) -> windows::core::Result<()> {
        let (sample, buffer) = self.platform.sample(size)?;
        // SAFETY: 缓冲是新建的，锁住期间指针指向至少 `size` 字节，先清零再交给 `fill`；样本交出去之后不再使用。
        unsafe {
            let mut bytes = std::ptr::null_mut();
            buffer.Lock(&mut bytes, None, None)?;
            bytes.write_bytes(0, size);
            fill(std::slice::from_raw_parts_mut(bytes, size));
            buffer.Unlock()?;
            buffer.SetCurrentLength(size as u32)?;
            sample.SetSampleTime(i64::from(index) * SECOND)?;
            sample.SetSampleDuration(SECOND)?;
            self.transform.ProcessInput(0, &sample, 0)
        }
    }

    /// 不再有输入，把里面留着的都交出来。
    fn drain(&mut self) -> windows::core::Result<()> {
        // SAFETY: 没有前提。
        unsafe {
            self.transform.ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0)?;
            self.transform.ProcessMessage(MFT_MESSAGE_COMMAND_DRAIN, 0)
        }
    }

    /// 取出一帧。还要更多输入时为 `None`。
    fn take(&mut self) -> windows::core::Result<Option<IMFSample>> {
        // SAFETY: 输出缓冲按组件的要求准备；调用之后两个 `ManuallyDrop` 都由我们释放一次。
        unsafe {
            let info = self.transform.GetOutputStreamInfo(0)?;
            let provides_samples = info.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES.0 as u32 != 0;
            let sample = match provides_samples {
                true => None,
                false => Some(self.platform.sample(info.cbSize as usize)?.0),
            };
            let mut output = [MFT_OUTPUT_DATA_BUFFER { pSample: ManuallyDrop::new(sample), ..Default::default() }];
            let result = self.transform.ProcessOutput(0, &mut output, &mut 0);
            let [MFT_OUTPUT_DATA_BUFFER { pSample, pEvents, .. }] = output;
            let (sample, _) = (ManuallyDrop::into_inner(pSample), ManuallyDrop::into_inner(pEvents));
            match result {
                Ok(()) => Ok(sample),
                Err(error) if error.code() == MF_E_TRANSFORM_NEED_MORE_INPUT => Ok(None),
                Err(error) => Err(error),
            }
        }
    }
}

/// 样本里的数据交给 `read`。
fn with_bytes<T>(sample: &IMFSample, read: impl FnOnce(&[u8]) -> T) -> windows::core::Result<T> {
    // SAFETY: 锁住期间指针指向 `length` 字节，不再有人写入。
    unsafe {
        let buffer = sample.ConvertToContiguousBuffer()?;
        let (mut bytes, mut length) = (std::ptr::null_mut(), 0);
        buffer.Lock(&mut bytes, None, Some(&mut length))?;
        let result = read(std::slice::from_raw_parts(bytes, length as usize));
        buffer.Unlock()?;
        Ok(result)
    }
}

fn subtype(format: Format) -> GUID {
    match format {
        Format::Hevc => MFVideoFormat_HEVC,
        _ => MFVideoFormat_H264,
    }
}

/// 两个数合成一个属性：宽与高、分子与分母。
fn pair(first: u32, second: u32) -> u64 {
    u64::from(first) << 32 | u64::from(second)
}

/// 系统的错误只留代码。
fn system(step: &'static str) -> impl Fn(windows::core::Error) -> FrameCodecError {
    move |error| failure(&format!("{step}: {:#010x}", error.code().0))
}

pub(super) struct Encoder {
    component: Component,
    frames: u32,
}

impl Encoder {
    /// 核心的质量以 macOS 的编码器为准（0–1）；乘上它，这里的编码器（0–100）给出的画面误差与那边相当。
    const QUALITY_SCALE: f64 = 90.0;
    /// 0 最快、100 最省空间。取中间时体积比最快小三分之一；再往上慢好几倍，体积几乎不变。
    const EFFORT: u32 = 50;
    const THREADS: u32 = 2;

    pub fn open(format: Format, width: u32, height: u32, settings: &SegmentSettings) -> Result<Self, FrameCodecError> {
        // 色度每 2×2 一个，奇数的宽高会丢掉最后一行或一列。
        if !(width | height).is_multiple_of(2) {
            return Err(failure("odd size"));
        }
        let component = Component::open(MFT_CATEGORY_VIDEO_ENCODER, format)?;
        Self::configure(&component, format, width, height, settings).map_err(system("configure"))?;
        component.begin().map_err(system("begin"))?;
        Ok(Self { component, frames: 0 })
    }

    fn configure(
        component: &Component,
        format: Format,
        width: u32,
        height: u32,
        settings: &SegmentSettings,
    ) -> windows::core::Result<()> {
        let Component { transform, platform } = component;
        // SAFETY: 属性的值都是系统规定的类型；先设编码参数，再设输出、输入的类型，是编码器要求的次序。
        unsafe {
            let codec: ICodecAPI = transform.cast()?;
            let set = |property: GUID, value: VARIANT| codec.SetValue(&property, &value);
            let quality = (settings.quality * Self::QUALITY_SCALE).round().clamp(1.0, 100.0) as u32;
            set(CODECAPI_AVEncCommonRateControlMode, (eAVEncCommonRateControlMode_Quality.0 as u32).into())?;
            set(CODECAPI_AVEncCommonQuality, quality.into())?;
            set(CODECAPI_AVEncMPVGOPSize, settings.key_frame_interval.into())?;
            // 不支持的只影响体积、速度与延迟。
            let _ = set(CODECAPI_AVEncCommonQualityVsSpeed, Self::EFFORT.into());
            let _ = set(CODECAPI_AVEncMPVDefaultBPictureCount, 0u32.into());
            let _ = set(CODECAPI_AVLowLatencyMode, true.into());
            let _ = set(CODECAPI_AVEncNumWorkerThreads, Self::THREADS.into());

            let common = |media_type: &IMFMediaType, subtype: GUID| {
                media_type.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
                media_type.SetGUID(&MF_MT_SUBTYPE, &subtype)?;
                media_type.SetUINT64(&MF_MT_FRAME_SIZE, pair(width, height))?;
                media_type.SetUINT64(&MF_MT_FRAME_RATE, pair(1, 1))?;
                media_type.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, pair(1, 1))?;
                media_type.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)
            };
            let output = platform.media_type(|output| {
                common(output, subtype(format))?;
                output.SetUINT32(&MF_MT_AVG_BITRATE, settings.fallback_bit_rate)?;
                let profile = match format {
                    Format::Hevc => eAVEncH265VProfile_Main_420_8.0,
                    _ => eAVEncH264VProfile_High.0,
                };
                output.SetUINT32(&MF_MT_MPEG2_PROFILE, profile as u32)
            })?;
            transform.SetOutputType(0, &output, 0)?;
            transform.SetInputType(0, &platform.media_type(|input| common(input, MFVideoFormat_NV12))?, 0)
        }
    }

    pub fn encode(&mut self, image: &PixelImage) -> Result<Vec<Packet>, FrameCodecError> {
        let size = image.width() as usize * image.height() as usize * 3 / 2;
        self.component.put(self.frames, size, |target| to_nv12(image, target)).map_err(system("encode"))?;
        self.frames += 1;
        self.packets()
    }

    pub fn finish(&mut self) -> Result<Vec<Packet>, FrameCodecError> {
        self.component.drain().map_err(system("finish"))?;
        self.packets()
    }

    fn packets(&mut self) -> Result<Vec<Packet>, FrameCodecError> {
        let mut packets = Vec::new();
        while let Some(sample) = self.component.take().map_err(system("encode"))? {
            // SAFETY: 只读属性。
            let is_key = unsafe { sample.GetUINT32(&MFSampleExtension_CleanPoint) }.is_ok_and(|value| value != 0);
            let data = with_bytes(&sample, <[u8]>::to_vec).map_err(system("encode"))?;
            packets.push(Packet { data, is_key });
        }
        Ok(packets)
    }
}

pub(super) struct Decoder {
    component: Component,
    width: u32,
    height: u32,
}

/// 解码器给出的画面在内存里怎么放：每行多少字节、亮度有多少行（按编码块对齐，可能比画面高）。
#[derive(Clone, Copy)]
struct Layout {
    stride: usize,
    rows: usize,
}

impl Decoder {
    pub fn open(format: Format, width: u32, height: u32) -> Result<Self, FrameCodecError> {
        let component = Component::open(MFT_CATEGORY_VIDEO_DECODER, format)?;
        let configure = || {
            let Component { transform, platform } = &component;
            let input = platform.media_type(|input| {
                // SAFETY: 属性的值都是系统规定的类型。
                unsafe {
                    input.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
                    input.SetGUID(&MF_MT_SUBTYPE, &subtype(format))?;
                    input.SetUINT64(&MF_MT_FRAME_SIZE, pair(width, height))
                }
            })?;
            // SAFETY: 输入的类型在输出之前设，是解码器要求的次序。
            unsafe { transform.SetInputType(0, &input, 0) }
        };
        configure().map_err(system("configure"))?;
        let decoder = Self { component, width, height };
        decoder.choose_output().map_err(system("configure"))?;
        decoder.component.begin().map_err(system("begin"))?;
        Ok(decoder)
    }

    /// 从解码器给出的类型里选。都不合适时，列到末尾的那次查询会报错。
    fn choose_output(&self) -> windows::core::Result<()> {
        let transform = &self.component.transform;
        let mut index = 0;
        loop {
            // SAFETY: 只读的查询，与设置解码器自己给出的类型。
            unsafe {
                let output = transform.GetOutputAvailableType(0, index)?;
                if output.GetGUID(&MF_MT_SUBTYPE)? == MFVideoFormat_NV12 {
                    return transform.SetOutputType(0, &output, 0);
                }
            }
            index += 1;
        }
    }

    /// 依次解开 `frames`，返回最后一帧。
    pub fn last(mut self, frames: &[Vec<u8>]) -> Result<PixelImage, FrameCodecError> {
        let mut latest = None;
        for (index, frame) in frames.iter().enumerate() {
            let put = self.component.put(index as u32, frame.len(), |target| target.copy_from_slice(frame));
            put.map_err(system("decoder input"))?;
            self.pull(&mut latest).map_err(system("decoder output"))?;
        }
        self.component.drain().map_err(system("decoder drain"))?;
        self.pull(&mut latest).map_err(system("decoder output"))?;

        let (sample, layout) = latest.ok_or_else(|| failure("no image"))?;
        // SAFETY: 只读属性。
        let time = unsafe { sample.GetSampleTime() }.map_err(system("decode"))?;
        if time != (frames.len() as i64 - 1) * SECOND {
            return Err(failure("no such frame"));
        }
        let image = with_bytes(&sample, |bytes| from_nv12(bytes, layout, self.width, self.height));
        image.map_err(system("decode"))?.ok_or_else(|| failure("decoded size"))
    }

    fn pull(&mut self, latest: &mut Option<(IMFSample, Layout)>) -> windows::core::Result<()> {
        loop {
            match self.component.take() {
                Ok(Some(sample)) => {
                    let layout = self.layout()?;
                    *latest = Some((sample, layout));
                }
                Ok(None) => return Ok(()),
                // 读到画面的参数之后才知道真正的尺寸，要重新选一次。
                Err(error) if error.code() == MF_E_TRANSFORM_STREAM_CHANGE => self.choose_output()?,
                Err(error) => return Err(error),
            }
        }
    }

    fn layout(&self) -> windows::core::Result<Layout> {
        // SAFETY: 只读属性。
        unsafe {
            let output = self.component.transform.GetOutputCurrentType(0)?;
            let size = output.GetUINT64(&MF_MT_FRAME_SIZE)?;
            let stride =
                output.GetUINT32(&MF_MT_DEFAULT_STRIDE).map_or((size >> 32) as usize, |stride| stride as usize);
            Ok(Layout { stride, rows: size as u32 as usize })
        }
    }
}

/// BT.709，亮度与色度都用满 0–255：编码器不关心，两头都由这里换算。色度取 2×2 的平均。
fn to_nv12(image: &PixelImage, target: &mut [u8]) {
    let (width, height) = (image.width() as usize, image.height() as usize);
    let (luma, chroma) = target.split_at_mut(width * height);
    let pixels = |y: usize| image.row(y as u32).as_chunks::<4>().0;
    for (y, target) in luma.chunks_exact_mut(width).enumerate() {
        for (target, &[b, g, r, _]) in target.iter_mut().zip(pixels(y)) {
            *target = ((4732 * u32::from(b) + 46871 * u32::from(g) + 13933 * u32::from(r) + 0x8000) >> 16) as u8;
        }
    }
    for (y, target) in chroma.chunks_exact_mut(width).enumerate() {
        let (upper, lower) = (pixels(2 * y).as_chunks::<2>().0, pixels(2 * y + 1).as_chunks::<2>().0);
        for ((target, upper), lower) in target.as_chunks_mut::<2>().0.iter_mut().zip(upper).zip(lower) {
            let sum = |channel: usize| {
                let [a, b, c, d] = [upper[0], upper[1], lower[0], lower[1]].map(|pixel| i32::from(pixel[channel]));
                a + b + c + d
            };
            let (b, g, r) = (sum(0), sum(1), sum(2));
            let value = |weighted: i32| ((weighted + (128 << 18) + (1 << 17)) >> 18).clamp(0, 255) as u8;
            *target = [value(32768 * b - 25259 * g - 7509 * r), value(-3005 * b - 29763 * g + 32768 * r)];
        }
    }
}

fn from_nv12(bytes: &[u8], layout: Layout, width: u32, height: u32) -> Option<PixelImage> {
    let (columns, rows) = (width as usize, height as usize);
    let (luma, chroma) = bytes.split_at_checked(layout.stride * layout.rows)?;
    if layout.stride < columns || layout.rows < rows || chroma.len() < layout.stride * rows.div_ceil(2) {
        return None;
    }
    let mut pixels = vec![0; columns * rows * 4];
    for (y, target) in pixels.chunks_exact_mut(columns * 4).enumerate() {
        let luma = luma[y * layout.stride..][..columns].as_chunks::<2>().0;
        let chroma = chroma[y / 2 * layout.stride..][..columns].as_chunks::<2>().0;
        for ((target, luma), &[blue, red]) in target.as_chunks_mut::<8>().0.iter_mut().zip(luma).zip(chroma) {
            let (blue, red) = (i32::from(blue) - 128, i32::from(red) - 128);
            let offsets = [121_609 * blue, -12_276 * blue - 30_679 * red, 103_206 * red];
            let pixel =
                |y: u8| offsets.map(|offset| ((i32::from(y) * 65_536 + offset + 0x8000) >> 16).clamp(0, 255) as u8);
            let ([b0, g0, r0], [b1, g1, r1]) = (pixel(luma[0]), pixel(luma[1]));
            *target = [b0, g0, r0, 255, b1, g1, r1, 255];
        }
    }
    PixelImage::from_bgra(width, height, columns * 4, pixels).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn colours_survive_the_conversion() {
        // 解码器给出的画面常比要的大，行尾与末尾都有多出来的部分。
        let layout = Layout { stride: 6, rows: 4 };
        for color in 0..18 * 18 * 18 {
            let [b, g, r] = [color % 18, color / 18 % 18, color / 324].map(|step| (step * 15) as u8);
            let mut tight = [0; 6];
            to_nv12(&PixelImage::filled(2, 2, [b, g, r]), &mut tight);
            let mut bytes = vec![0xee; 6 * 4 + 6 * 2];
            for (row, values) in [(0, &tight[..2]), (1, &tight[2..4]), (4, &tight[4..])] {
                bytes[row * layout.stride..][..2].copy_from_slice(values);
            }
            let image = from_nv12(&bytes, layout, 2, 2).unwrap();
            for y in 0..2 {
                for pixel in image.row(y).as_chunks::<4>().0 {
                    let is_close =
                        pixel.iter().zip([b, g, r, 255]).all(|(found, expected)| found.abs_diff(expected) <= 2);
                    assert!(is_close, "{:?} became {pixel:?}", [b, g, r]);
                }
            }
        }
        assert!(from_nv12(&[0; 35], layout, 2, 6).is_none());
        assert!(from_nv12(&[0; 24], layout, 2, 2).is_none());
    }
}
