//! 文字识别：Windows.Media.Ocr。
//!
//! 系统的引擎每个只认一种语言，装了语言包的才能用，没有置信度。这里最多用三个：一种拉丁文字的语言、中文、日文，
//! 由 [`merge`] 合成一份；只装了其中一两种时用装了的。

mod merge;

use std::sync::mpsc;
use std::time::{Duration, Instant};

use amai_node_core::capture::{OcrLine, OcrResult};
use amai_node_core::geometry::UnitRect;
use amai_node_core::platform::{RecognizeError, TextRecognizer};
use bytes::Bytes;
use fast_image_resize as fir;
use futures::future::BoxFuture;
use windows::Globalization::Language;
use windows::Graphics::Imaging::{BitmapPixelFormat, SoftwareBitmap};
use windows::Media::Ocr::OcrEngine;
use windows::Storage::Streams::DataWriter;
use windows::System::UserProfile::GlobalizationPreferences;
use windows::core::HSTRING;
use zune_jpeg::JpegDecoder;
use zune_jpeg::zune_core::bytestream::ZCursor;
use zune_jpeg::zune_core::colorspace::ColorSpace;
use zune_jpeg::zune_core::options::DecoderOptions;

use self::merge::{Readings, Word};
use super::worker::Worker;

/// 从图像中识别文字。
pub struct MediaOcr {
    worker: Worker<Reader>,
}

impl MediaOcr {
    pub const fn new() -> Self {
        Self { worker: Worker::new("amai-ocr", Reader::default) }
    }
}

impl Default for MediaOcr {
    fn default() -> Self {
        Self::new()
    }
}

impl TextRecognizer for MediaOcr {
    fn recognize(&self, jpeg: Bytes) -> BoxFuture<'_, Result<OcrResult, RecognizeError>> {
        let result = self.worker.run(move |reader| reader.read(&jpeg));
        Box::pin(async move { result.await.map_err(|error| RecognizeError(error.to_string()))? })
    }
}

#[derive(Default)]
struct Reader {
    engines: Option<(Engines, Instant)>,
}

impl Reader {
    /// 语言包可以随时安装或卸载：隔一阵重新看一次装了哪些。
    const REFRESH: Duration = Duration::from_secs(600);

    fn read(&mut self, jpeg: &[u8]) -> Result<OcrResult, RecognizeError> {
        let page = Page::decode(jpeg)?;
        let engines = match self.engines.take() {
            Some((engines, since)) if since.elapsed() < Self::REFRESH => (engines, since),
            _ => (Engines::installed()?, Instant::now()),
        };
        // 出错之后引擎不再使用，下一次重新创建。
        let lines = engines.0.read(&page)?;
        self.engines = Some(engines);
        Ok(page.result(lines))
    }
}

struct Engines {
    latin: Option<OcrEngine>,
    chinese: Option<OcrEngine>,
    japanese: Option<OcrEngine>,
}

impl Engines {
    /// 一张整屏图每种语言约 0.3 秒；远超这个时间说明系统的识别服务卡住了。
    const TIMEOUT: Duration = Duration::from_secs(20);

    fn installed() -> Result<Self, RecognizeError> {
        let installed: Vec<String> = OcrEngine::AvailableRecognizerLanguages()
            .and_then(|languages| {
                languages.into_iter().map(|language| Ok(language.LanguageTag()?.to_string_lossy())).collect()
            })
            .map_err(failed)?;
        // 只影响几种语言都能用时的次序。
        let preferred: Vec<String> = GlobalizationPreferences::Languages()
            .map(|tags| tags.into_iter().map(|tag| tag.to_string_lossy()).collect())
            .unwrap_or_default();
        let engine = |accepts: fn(&str) -> bool| {
            choose(&installed, &preferred, accepts).map(|tag| create(tag)).transpose().map_err(failed)
        };
        let engines = Self {
            latin: engine(|language| !matches!(language, "zh" | "ja"))?,
            chinese: engine(|language| language == "zh")?,
            japanese: engine(|language| language == "ja")?,
        };
        if engines.latin.is_none() && engines.chinese.is_none() && engines.japanese.is_none() {
            return Err(RecognizeError("no recognizer language is installed".into()));
        }
        Ok(engines)
    }

    fn read(&self, page: &Page) -> Result<Vec<merge::Line>, RecognizeError> {
        let bitmap = page.bitmap().map_err(failed)?;
        let read = |engine: &Option<OcrEngine>| engine.as_ref().map_or(Ok(Vec::new()), |engine| run(engine, &bitmap));
        let latin = read(&self.latin)?;
        let chinese = read(&self.chinese)?;
        let japanese = match self.chinese.is_none() || chinese.iter().any(|line| merge::looks_japanese(line)) {
            true => read(&self.japanese)?,
            false => Vec::new(),
        };
        Ok(merge::merge(Readings { latin, chinese, japanese }))
    }
}

fn create(tag: &str) -> windows::core::Result<OcrEngine> {
    OcrEngine::TryCreateFromLanguage(&Language::CreateLanguage(&HSTRING::from(tag))?)
}

/// 识别一遍，返回逐行的词。
fn run(engine: &OcrEngine, bitmap: &SoftwareBitmap) -> Result<Vec<Vec<Word>>, RecognizeError> {
    let (done, finished) = mpsc::sync_channel(1);
    let operation = engine.RecognizeAsync(bitmap).map_err(failed)?;
    operation
        .when(move |result| {
            let _ = done.send(result);
        })
        .map_err(failed)?;
    let result = finished.recv_timeout(Engines::TIMEOUT).map_err(|_| {
        let _ = operation.Cancel();
        RecognizeError("the system recognizer did not answer".into())
    })?;
    let read = |result: windows::Media::Ocr::OcrResult| -> windows::core::Result<Vec<Vec<Word>>> {
        let words = |line: windows::Media::Ocr::OcrLine| -> windows::core::Result<Vec<Word>> {
            let word = |word: windows::Media::Ocr::OcrWord| -> windows::core::Result<Word> {
                let area = word.BoundingRect()?;
                Ok(Word {
                    text: word.Text()?.to_string_lossy(),
                    left: area.X,
                    top: area.Y,
                    right: area.X + area.Width,
                    bottom: area.Y + area.Height,
                })
            };
            line.Words()?.into_iter().map(word).collect()
        };
        result.Lines()?.into_iter().map(words).collect()
    };
    result.and_then(read).map_err(failed)
}

/// 在装好的语言里选一种 `accepts` 接受的：用户在系统里排在前面的优先，其次是英语。
fn choose<'a>(installed: &'a [String], preferred: &[String], accepts: fn(&str) -> bool) -> Option<&'a String> {
    installed.iter().filter(|tag| accepts(&language(tag).0)).min_by_key(|tag| {
        let rank = preferred.iter().position(|preferred| language(preferred) == language(tag));
        (rank.unwrap_or(usize::MAX), language(tag).0 != "en")
    })
}

/// 语言标签里决定用哪个引擎的部分：语言，中文再加上是不是繁体。
fn language(tag: &str) -> (String, bool) {
    let tag = tag.to_ascii_lowercase();
    let mut parts = tag.split('-');
    let primary = parts.next().unwrap_or_default().to_owned();
    let traditional = primary == "zh" && parts.any(|part| matches!(part, "hant" | "tw" | "hk" | "mo"));
    (primary, traditional)
}

fn failed(error: windows::core::Error) -> RecognizeError {
    RecognizeError(format!("system error {:#010x}", error.code().0))
}

/// 解码并放大之后的灰度图：引擎不看颜色。
struct Page {
    pixels: Vec<u8>,
    width: u32,
    height: u32,
    /// 原图四周加宽了多少（左右、上下各这么多）。
    margin: (u32, u32),
}

impl Page {
    /// 截图里的界面文字常只有十几个像素高，放大之后识别错误少一半；再大没有改进。耗时主要取决于有多少字，不取决于放大多少。
    const ENLARGE: f64 = 2.0;
    /// 放大之后的像素上限（一屏 4K）：更大的图来自高分屏，文字本来就大，放大只增加计算。
    const MAX_PIXELS: f64 = 3840.0 * 2160.0;
    /// 引擎对任一边不到 40 像素的图没有输出：只有一行字的小窗口加宽到这个尺寸。
    const MIN_SIDE: u32 = 64;
    /// 防止异常的数据要求巨大的内存。
    const MAX_SIDE: usize = 16384;

    fn decode(jpeg: &[u8]) -> Result<Self, RecognizeError> {
        let options = DecoderOptions::default()
            .jpeg_set_out_colorspace(ColorSpace::Luma)
            .set_max_width(Self::MAX_SIDE)
            .set_max_height(Self::MAX_SIDE);
        let mut decoder = JpegDecoder::new_with_options(ZCursor::new(jpeg), options);
        let unreadable = || RecognizeError("unreadable image".into());
        let pixels = decoder.decode().map_err(|_| unreadable())?;
        let (width, height) = decoder.dimensions().ok_or_else(unreadable)?;
        let page = Self { pixels, width: width as u32, height: height as u32, margin: (0, 0) };
        let page = page.scaled(OcrEngine::MaxImageDimension().map_err(failed)?).ok_or_else(unreadable)?;
        Ok(page.padded())
    }

    fn scaled(self, longest: u32) -> Option<Self> {
        let (width, height) = (f64::from(self.width), f64::from(self.height));
        let enlarged = Self::ENLARGE.min((Self::MAX_PIXELS / (width * height)).sqrt()).max(1.0);
        let scale = enlarged.min(f64::from(longest) / width.max(height));
        // 差别很小时不值得重采样。
        if (0.9..1.1).contains(&scale) && width.max(height) <= f64::from(longest) {
            return Some(self);
        }
        let size = |side: f64| ((side * scale) as u32).clamp(1, longest);
        let (width, height) = (size(width), size(height));
        let source = fir::images::ImageRef::new(self.width, self.height, &self.pixels, fir::PixelType::U8).ok()?;
        let mut target = fir::images::Image::new(width, height, fir::PixelType::U8);
        let options = fir::ResizeOptions::new().resize_alg(fir::ResizeAlg::Convolution(fir::FilterType::Lanczos3));
        fir::Resizer::new().resize(&source, &mut target, &options).ok()?;
        Some(Self { pixels: target.into_vec(), width, height, margin: (0, 0) })
    }

    fn padded(self) -> Self {
        let margin = |side: u32| Self::MIN_SIDE.saturating_sub(side).div_ceil(2);
        let (x, y) = (margin(self.width), margin(self.height));
        if (x, y) == (0, 0) {
            return self;
        }
        let (width, height) = (self.width + 2 * x, self.height + 2 * y);
        let background = self.pixels.first().copied().unwrap_or(255);
        let mut pixels = vec![background; width as usize * height as usize];
        let rows = pixels.chunks_exact_mut(width as usize).skip(y as usize);
        for (target, source) in rows.zip(self.pixels.chunks_exact(self.width as usize)) {
            target[x as usize..][..source.len()].copy_from_slice(source);
        }
        Self { pixels, width, height, margin: (x, y) }
    }

    fn bitmap(&self) -> windows::core::Result<SoftwareBitmap> {
        let writer = DataWriter::new()?;
        writer.WriteBytes(&self.pixels)?;
        SoftwareBitmap::CreateCopyFromBuffer(
            &writer.DetachBuffer()?,
            BitmapPixelFormat::Gray8,
            self.width as i32,
            self.height as i32,
        )
    }

    fn result(&self, lines: Vec<merge::Line>) -> OcrResult {
        let (x, y) = self.margin;
        let across = |value: f32| (f64::from(value) - f64::from(x)) / f64::from(self.width - 2 * x);
        let down = |value: f32| (f64::from(value) - f64::from(y)) / f64::from(self.height - 2 * y);
        let line = |line: merge::Line| {
            let (left, top, right, bottom) = (across(line.left), down(line.top), across(line.right), down(line.bottom));
            let bounds = UnitRect::new(left, top, right - left, bottom - top).clamped();
            OcrLine { text: line.text, confidence: None, bounds: Some(bounds) }
        };
        OcrResult { lines: lines.into_iter().map(line).collect() }
    }
}

#[cfg(test)]
mod tests {
    use windows::Win32::Foundation::{COLORREF, RECT};
    use windows::Win32::Graphics::Gdi::*;
    use windows::core::w;

    use super::*;

    fn page(width: u32, height: u32) -> Page {
        Page { pixels: vec![7; width as usize * height as usize], width, height, margin: (0, 0) }
    }

    fn scaled(width: u32, height: u32) -> (u32, u32) {
        let page = page(width, height).scaled(10000).unwrap();
        assert_eq!(page.pixels.len(), page.width as usize * page.height as usize);
        (page.width, page.height)
    }

    #[test]
    fn small_text_is_enlarged_within_the_limits() {
        assert_eq!(scaled(1200, 800), (2400, 1600));
        assert_eq!(scaled(2560, 1440), (3840, 2160));
        assert_eq!(scaled(3840, 2160), (3840, 2160));
        assert_eq!(scaled(2880, 1800), (3642, 2276));
        assert_eq!(scaled(12000, 600), (10000, 500));
    }

    #[test]
    fn narrow_images_get_a_margin_that_does_not_move_the_result() {
        let page = page(300, 24).padded();
        assert_eq!((page.width, page.height, page.margin), (300, 64, (0, 20)));
        assert_eq!(page.pixels.len(), 300 * 64);
        let line = merge::Line { text: "x".into(), left: 30.0, top: 26.0, right: 60.0, bottom: 38.0 };
        let bounds = page.result(vec![line]).lines[0].bounds.unwrap();
        assert_eq!((bounds.x, bounds.y, bounds.width, bounds.height), (0.1, 0.25, 0.1, 0.5));
    }

    #[test]
    fn the_language_order_of_the_user_decides_between_installed_ones() {
        let tags = |tags: &[&str]| tags.iter().map(|tag| tag.to_string()).collect::<Vec<_>>();
        let installed = tags(&["de-DE", "en-US", "ja", "zh-Hans-CN", "zh-Hant-TW"]);
        let latin = |language: &str| !matches!(language, "zh" | "ja");
        let choose = |preferred: &[&str], accepts| choose(&installed, &tags(preferred), accepts).cloned().unwrap();
        assert_eq!(choose(&["zh-Hans-CN"], latin), "en-US");
        assert_eq!(choose(&["de-AT", "en-US"], latin), "de-DE");
        assert_eq!(choose(&["zh-HK"], |language| language == "zh"), "zh-Hant-TW");
        assert_eq!(choose(&["en-US"], |language| language == "zh"), "zh-Hans-CN");
    }

    #[test]
    fn damaged_images_are_an_error() {
        assert!(Page::decode(b"not a jpeg").is_err());
    }

    /// 白底黑字，文字左上角在 (40, `top`)。
    fn rendered(width: i32, height: i32, top: i32, text: &str) -> Bytes {
        // SAFETY: 全部是本函数里创建的 GDI 对象；像素在位图释放之前读取。
        unsafe {
            let context = CreateCompatibleDC(None);
            let header = BITMAPINFOHEADER {
                biSize: size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: width,
                biHeight: -height,
                biPlanes: 1,
                biBitCount: 32,
                ..Default::default()
            };
            let info = BITMAPINFO { bmiHeader: header, ..Default::default() };
            let mut pixels = std::ptr::null_mut();
            let bitmap = CreateDIBSection(Some(context), &info, DIB_RGB_COLORS, &mut pixels, None, 0).unwrap();
            let font = CreateFontW(
                -20,
                0,
                0,
                0,
                400,
                0,
                0,
                0,
                DEFAULT_CHARSET,
                OUT_DEFAULT_PRECIS,
                CLIP_DEFAULT_PRECIS,
                CLEARTYPE_QUALITY,
                0,
                w!("Segoe UI"),
            );
            SelectObject(context, bitmap.into());
            SelectObject(context, font.into());
            FillRect(
                context,
                &RECT { left: 0, top: 0, right: width, bottom: height },
                HBRUSH(GetStockObject(WHITE_BRUSH).0),
            );
            SetTextColor(context, COLORREF(0));
            assert!(TextOutW(context, 40, top, &text.encode_utf16().collect::<Vec<_>>()).as_bool());
            let _ = GdiFlush();
            let pixels = std::slice::from_raw_parts(pixels as *const u8, (width * height * 4) as usize);
            let mut jpeg = Vec::new();
            jpeg_encoder::Encoder::new(&mut jpeg, 85)
                .encode(pixels, width as u16, height as u16, jpeg_encoder::ColorType::Bgra)
                .unwrap();
            let _ = (DeleteDC(context), DeleteObject(bitmap.into()), DeleteObject(font.into()));
            jpeg.into()
        }
    }

    #[tokio::test]
    #[ignore = "needs an installed recognizer language"]
    async fn rendered_text_is_read_with_its_position() {
        let recognizer = MediaOcr::new();
        let text = "Quarterly report 2026";
        for (height, top) in [(200, 60), (30, 2)] {
            let result = recognizer.recognize(rendered(600, height, top, text)).await.unwrap();
            assert_eq!(result.lines.iter().map(|line| line.text.as_str()).collect::<Vec<_>>(), [text]);
            let bounds = result.lines[0].bounds.unwrap();
            let (left, middle) = (bounds.x * 600.0, (bounds.y + bounds.height / 2.0) * f64::from(height));
            assert!((left - 42.0).abs() < 4.0, "left {left}");
            assert!((middle - f64::from(top) - 15.0).abs() < 4.0, "middle {middle}");
        }
    }
}
