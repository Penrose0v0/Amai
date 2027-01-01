//! Windows.Media.Ocr。没有置信度；行没有自己的框，要由各词的框合并。
use crate::imaging::Frame;
use windows::Globalization::Language;
use windows::Graphics::Imaging::{BitmapPixelFormat, SoftwareBitmap};
use windows::Media::Ocr::OcrEngine;
use windows::Storage::Streams::DataWriter;
use windows::Win32::Foundation::E_INVALIDARG;
use windows::core::*;

pub struct Recognized {
    pub text: String,
    pub lines: usize,
    pub words: usize,
}

pub fn languages() -> Result<Vec<String>> {
    OcrEngine::AvailableRecognizerLanguages()?.into_iter().map(|l| Ok(l.LanguageTag()?.to_string_lossy())).collect()
}

pub fn max_dimension() -> Result<u32> {
    OcrEngine::MaxImageDimension()
}

pub fn recognize(f: &Frame, language: &str) -> Result<Recognized> {
    let language = Language::CreateLanguage(&HSTRING::from(language))?;
    if !OcrEngine::IsLanguageSupported(&language)? {
        return Err(Error::new(E_INVALIDARG, "language pack not installed"));
    }
    let engine = OcrEngine::TryCreateFromLanguage(&language)?;
    let writer = DataWriter::new()?;
    writer.WriteBytes(&f.pixels)?;
    let bitmap = SoftwareBitmap::CreateCopyFromBuffer(&writer.DetachBuffer()?, BitmapPixelFormat::Bgra8, f.width as i32, f.height as i32)?;
    let result = engine.RecognizeAsync(&bitmap)?.join()?;
    let (mut lines, mut words, mut text) = (0, 0, String::new());
    for line in result.Lines()? {
        lines += 1;
        for word in line.Words()? {
            let _box = word.BoundingRect()?;
            words += 1;
        }
        text += &line.Text()?.to_string_lossy();
        text.push('\n');
    }
    Ok(Recognized { text, lines, words })
}
