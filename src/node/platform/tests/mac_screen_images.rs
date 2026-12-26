//! HEIC 编码与文字识别，用离屏画出的合成页面。不需要任何权限。

#![cfg(target_os = "macos")]

mod mac_screen_support;

use amai_node_core::capture::OcrResult;
use amai_node_core::image::PixelImage;
use amai_node_core::platform::{ImageEncoder, TextRecognizer};
use amai_node_core::sealed::ImageFormat;
use amai_node_platform::macos::{HeicEncoder, VisionTextRecognizer};
use mac_screen_support::{images, page};
use objc2_core_foundation::{CFDictionary, CFString, CFType};

#[test]
fn heic_keeps_the_picture() {
    let encoder = HeicEncoder;
    assert_eq!(encoder.format(), ImageFormat::Heic);
    let page = page::render(0, 2.0);
    let encoded = encoder.encode(&page).expect("encode");
    assert_eq!(&encoded[4..12], b"ftypheic");
    let decoded = images::decode(&encoded);
    let difference = images::mean_difference(&page, &decoded);
    println!("heic {} bytes, mean difference {difference:.2?}", encoded.len());
    assert!(difference.iter().all(|channel| *channel < 1.5), "{difference:?}");
    for ([x, y, width, height], color) in page::BLOCKS {
        let found = images::pixel(&decoded, (x + width / 2.0) * 2.0, (y + height / 2.0) * 2.0);
        assert!(color.iter().zip(found).all(|(a, b)| a.abs_diff(b) <= 4), "expected {color:?}, found {found:?}");
    }
}

#[test]
fn heic_ignores_row_padding() {
    let page = page::render(1, 1.0);
    let row = page.width() as usize * 4;
    let mut padded = Vec::new();
    for y in 0..page.height() {
        padded.extend_from_slice(page.row(y));
        // 填充里的内容不应当影响结果。
        padded.extend_from_slice(&[0xA5; 64]);
    }
    let padded = PixelImage::from_bgra(page.width(), page.height(), row + 64, padded).expect("padded");
    let decode = |image| images::decode(&HeicEncoder.encode(image).expect("encode"));
    assert_eq!(images::mean_difference(&decode(&page), &decode(&padded)), [0.0; 3]);
}

#[test]
fn heic_carries_no_metadata() {
    let encoded = HeicEncoder.encode(&page::render(0, 1.0)).expect("encode");
    // SAFETY: 没有选项。
    let properties = unsafe { images::source(&encoded).properties_at_index(0, None) }.expect("properties");
    // 都是描述像素本身的字段：没有时间、设备、软件、位置，也没有 Exif、IPTC、GPS 等字典。
    const ALLOWED: [&str; 14] = [
        "PixelWidth",
        "PixelHeight",
        "ColorModel",
        "Depth",
        "ProfileName",
        "Orientation",
        "PrimaryImage",
        "ContentLightLevelInfo",
        "ContentLightLevelInfo.MaxContentLightLevel",
        "ContentLightLevelInfo.MaxPicAverageLightLevel",
        "{TIFF}",
        "{TIFF}.Orientation",
        "{TIFF}.TileWidth",
        "{TIFF}.TileLength",
    ];
    for key in keys(&properties, "") {
        assert!(ALLOWED.contains(&key.as_str()), "unexpected property {key}");
    }
}

/// 图像属性里的全部键，嵌套的写成 `外层.内层`。
fn keys(properties: &CFDictionary, prefix: &str) -> Vec<String> {
    // SAFETY: 图像属性字典的键都是字符串。
    let properties: &CFDictionary<CFString, CFType> = unsafe { properties.cast_unchecked() };
    let (names, values) = properties.to_vecs();
    let mut keys = Vec::new();
    for (name, value) in names.iter().zip(&values) {
        let name = format!("{prefix}{name}");
        if let Some(nested) = value.downcast_ref::<CFDictionary>() {
            keys.extend(self::keys(nested, &format!("{name}.")));
        }
        keys.push(name);
    }
    keys
}

fn text(result: &OcrResult) -> String {
    result.lines.iter().map(|line| line.text.as_str()).collect::<Vec<_>>().join("\n")
}

#[tokio::test]
async fn recognizes_chinese_english_and_japanese() {
    let recognizer = VisionTextRecognizer::new();
    let page = page::render(0, 2.0);
    let result = recognizer.recognize(images::jpeg(&page, 0.9).into()).await.expect("recognize");
    println!("{}", text(&result));
    for expected in page::lines(0) {
        let line = result
            .lines
            .iter()
            .max_by(|a, b| similarity(&a.text, &expected.text).total_cmp(&similarity(&b.text, &expected.text)))
            .expect("some text");
        let score = similarity(&line.text, &expected.text);
        assert!(score > 0.85, "{:?} was read as {:?} ({score:.2})", expected.text, line.text);

        // 位置：左上原点的归一化坐标，框住画上去的那一行。
        let bounds = line.bounds.expect("Vision gives bounds");
        let (x, middle) = (bounds.x * page::WIDTH, (bounds.y + bounds.height / 2.0) * page::HEIGHT);
        assert!((x - expected.x).abs() < 6.0, "{:?} starts at {x}", expected.text);
        assert!(
            (middle - (expected.y + expected.size * 0.6)).abs() < 8.0,
            "{:?} is centred at {middle}",
            expected.text
        );
        let confidence = line.confidence.expect("Vision gives a confidence");
        assert!((0.0..=1.0).contains(&confidence));
    }
}

#[tokio::test]
async fn an_empty_page_has_no_text_and_garbage_is_an_error() {
    let recognizer = VisionTextRecognizer::new();
    let blank = PixelImage::filled(400, 300, [255, 255, 255]);
    assert_eq!(recognizer.recognize(images::jpeg(&blank, 0.9).into()).await.expect("recognize").lines.len(), 0);

    let error = recognizer.recognize(b"not an image: secret-token".as_slice().into()).await.expect_err("garbage");
    println!("{error}");
    // 错误里只有域名与代码。
    assert!(error.0.contains('#') && !error.0.contains("secret"), "{error}");
    assert!(recognizer.recognize(bytes::Bytes::new()).await.is_err());
}

#[tokio::test]
async fn more_requests_than_slots_all_finish_and_abandoned_ones_release_theirs() {
    let recognizer = VisionTextRecognizer::new();
    let jpegs: Vec<bytes::Bytes> = (0..5).map(|index| images::jpeg(&page::render(index, 1.0), 0.9).into()).collect();
    // 丢掉正在进行的识别。
    for jpeg in &jpegs {
        let abandoned = recognizer.recognize(jpeg.clone());
        let _ = tokio::time::timeout(std::time::Duration::from_millis(5), abandoned).await;
    }
    let results = futures::future::join_all(jpegs.iter().map(|jpeg| recognizer.recognize(jpeg.clone()))).await;
    for (index, result) in results.into_iter().enumerate() {
        // 每张图得到的是自己的文字。
        let result = result.expect("recognize");
        assert!(similarity(&result.lines[0].text, &page::lines(index)[0].text) > 0.85, "page {index}");
    }
}

/// 1 − 编辑距离 / 较长的长度，忽略空白。
fn similarity(a: &str, b: &str) -> f64 {
    let (a, b): (Vec<char>, Vec<char>) =
        (a.chars().filter(|c| !c.is_whitespace()).collect(), b.chars().filter(|c| !c.is_whitespace()).collect());
    let mut row: Vec<usize> = (0..=b.len()).collect();
    for (i, x) in a.iter().enumerate() {
        let mut diagonal = row[0];
        row[0] = i + 1;
        for (j, y) in b.iter().enumerate() {
            let replaced = diagonal + usize::from(x != y);
            diagonal = row[j + 1];
            row[j + 1] = replaced.min(diagonal + 1).min(row[j] + 1);
        }
    }
    1.0 - row[b.len()] as f64 / a.len().max(b.len()).max(1) as f64
}
