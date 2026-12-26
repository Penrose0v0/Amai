//! 文字识别：Windows.Media.Ocr。
//!
//! 系统的引擎每个只认一种语言，装了语言包的才能用，没有置信度。这里最多用三个：一种拉丁文字的语言、中文、日文，
//! 由 [`merge`] 合成一份；只装了其中一两种时用装了的。
//!
//! 引擎只用 CPU，一整页字要几百毫秒，所以只识别与上次不同的地方（[`recent`]）。

mod merge;
mod page;
mod recent;

use std::sync::mpsc;
use std::time::{Duration, Instant};

use amai_node_core::capture::{OcrLine, OcrResult};
use amai_node_core::geometry::UnitRect;
use amai_node_core::platform::{RecognizeError, TextRecognizer};
use bytes::Bytes;
use futures::future::BoxFuture;
use windows::Globalization::Language;
use windows::Graphics::Imaging::SoftwareBitmap;
use windows::Media::Ocr::OcrEngine;
use windows::System::UserProfile::GlobalizationPreferences;
use windows::core::HSTRING;

use self::merge::{Readings, Word};
use self::page::{Area, Page};
use self::recent::Recent;
use super::worker::Worker;

/// 从图像中识别文字。
pub struct MediaOcr {
    worker: Worker<Reader>,
}

impl MediaOcr {
    /// 引擎与最近几张图（未脱敏）在内存里最多留这么久：采集停下之后不能一直留着。
    const IDLE_LIMIT: Duration = Duration::from_secs(60);

    pub const fn new() -> Self {
        Self { worker: Worker::new("amai-ocr", Reader::default).released_after(Self::IDLE_LIMIT) }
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
    recent: Recent,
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
        let mut plan = self.recent.plan(&page);
        for area in &plan.areas {
            // 出错之后引擎与上次的读数都不再使用，下一次重新创建、整张识别。
            engines.0.read(&page, area, &mut plan.readings)?;
        }
        self.engines = Some(engines);
        let result = result(merge::merge(plan.readings.clone()), &page);
        self.recent.remember(page, plan);
        Ok(result)
    }
}

/// 位置换成占画面的比例。
fn result(lines: Vec<merge::Line>, page: &Page) -> OcrResult {
    let (across, down) =
        (|x: f32| f64::from(x) / f64::from(page.width), |y: f32| f64::from(y) / f64::from(page.height));
    let line = |line: merge::Line| {
        let (left, top, right, bottom) = (across(line.left), down(line.top), across(line.right), down(line.bottom));
        let bounds = UnitRect::new(left, top, right - left, bottom - top).clamped();
        OcrLine { text: line.text, confidence: None, bounds: Some(bounds) }
    };
    OcrResult { lines: lines.into_iter().map(line).collect() }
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

    /// 识别画面里的一块，读数加进 `readings`。
    fn read(&self, page: &Page, area: &Area, readings: &mut Readings) -> Result<(), RecognizeError> {
        let picture = page.picture(area, OcrEngine::MaxImageDimension().map_err(failed)?);
        let picture = picture.ok_or_else(|| RecognizeError("unsupported image size".into()))?;
        let bitmap = picture.bitmap().map_err(failed)?;
        let read = |engine: &Option<OcrEngine>| -> Result<Vec<Vec<Word>>, RecognizeError> {
            let Some(engine) = engine else { return Ok(Vec::new()) };
            let lines = run(engine, &bitmap)?.into_iter();
            let place = |line: Vec<Word>| line.into_iter().map(|word| picture.place(word)).collect();
            Ok(lines.flat_map(|line| merge::levels(place(line))).collect())
        };
        readings.latin.extend(read(&self.latin)?);
        let chinese = read(&self.chinese)?;
        // 几个字看不出是不是日文。块很小时多读一遍也不费什么；画面别处已经有日文时也读。
        let is_small = area.pixels() * 8 <= page.pixels.len();
        let may_be_japanese = self.chinese.is_none()
            || !readings.japanese.is_empty()
            || chinese.iter().any(|line| merge::looks_japanese(line) || (is_small && merge::has_east_asian(line)));
        readings.chinese.extend(chinese);
        if may_be_japanese {
            readings.japanese.extend(read(&self.japanese)?);
        }
        Ok(())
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

#[cfg(test)]
mod tests {
    use windows::Win32::Foundation::{COLORREF, RECT};
    use windows::Win32::Graphics::Gdi::*;
    use windows::core::w;

    use super::*;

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

    /// 白底黑字，每行文字左上角在 (40, `top`)。
    fn rendered(width: i32, height: i32, lines: &[(i32, &str)]) -> Bytes {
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
            for (top, text) in lines {
                assert!(TextOutW(context, 40, *top, &text.encode_utf16().collect::<Vec<_>>()).as_bool());
            }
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
            let result = recognizer.recognize(rendered(600, height, &[(top, text)])).await.unwrap();
            assert_eq!(result.lines.iter().map(|line| line.text.as_str()).collect::<Vec<_>>(), [text]);
            let bounds = result.lines[0].bounds.unwrap();
            let (left, middle) = (bounds.x * 600.0, (bounds.y + bounds.height / 2.0) * f64::from(height));
            assert!((left - 42.0).abs() < 4.0, "left {left}");
            assert!((middle - f64::from(top) - 15.0).abs() < 4.0, "middle {middle}");
        }
    }

    #[tokio::test]
    #[ignore = "needs an installed recognizer language"]
    async fn a_page_that_changed_a_little_is_read_like_a_new_one() {
        let mut lines = vec![(20, "Meeting notes"), (60, "The budget was approved"), (100, "Send the draft to Alice")];
        let recognizer = MediaOcr::new();
        for changed in [(140, "Next call on Friday at 10:30"), (180, "Order 24 chairs for the new room")] {
            lines.push(changed);
            let page = rendered(600, 320, &lines);
            let continued = recognizer.recognize(page.clone()).await.unwrap();
            assert_eq!(continued.lines.iter().map(|line| line.text.as_str()).collect::<Vec<_>>(), {
                lines.iter().map(|(_, text)| *text).collect::<Vec<_>>()
            });
            let new = MediaOcr::new().recognize(page).await.unwrap();
            for (a, b) in continued.lines.iter().zip(&new.lines) {
                let (a, b) = (a.bounds.unwrap(), b.bounds.unwrap());
                assert!((a.x - b.x).abs() * 600.0 < 2.0 && (a.y - b.y).abs() * 320.0 < 2.0);
            }
        }
    }
}
