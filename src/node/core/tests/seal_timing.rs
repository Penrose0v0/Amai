//! 封装的耗时。只报告数字，不判断对错，所以平时不运行：
//!
//! `cargo test --release -p amai-node-core --test seal_timing -- --ignored --nocapture`

mod seal_fixtures;

use std::hint::black_box;
use std::sync::Arc;
use std::time::{Duration, Instant};

use amai_node_core::capture::{AxNode, OcrResult, TextExtraction};
use amai_node_core::geometry::Rect;
use amai_node_core::image::PixelImage;
use amai_node_core::platform::{EncodeError, ImageEncoder};
use amai_node_core::rules::{
    ExactSecrets, PrivacyRules, is_credential_text, lines_to_mask, recognized_lines_to_mask, redact, redact_recognized,
};
use amai_node_core::seal::egress::{EgressContext, EgressGate};
use amai_node_core::seal::{ImageSource, Sealer};
use amai_node_core::sealed::ImageFormat;
use bytes::Bytes;
use seal_fixtures::{FRAME, SECRET, batch, line, node, pictured, snapshot, window};

/// 编码由平台实现，不算在内。
struct NoEncoder;

impl ImageEncoder for NoEncoder {
    fn format(&self) -> ImageFormat {
        ImageFormat::Heic
    }

    fn encode(&self, _: &PixelImage) -> Result<Bytes, EncodeError> {
        Ok(Bytes::from_static(&[0; 100_000]))
    }
}

/// 重复 0.5 秒（至少 5 次），取中位数：机器上通常还有别的事在做。
fn time<T>(what: &str, mut work: impl FnMut() -> T) {
    black_box(work());
    let mut runs = Vec::new();
    let started = Instant::now();
    while started.elapsed() < Duration::from_millis(500) || runs.len() < 5 {
        let run = Instant::now();
        black_box(work());
        runs.push(run.elapsed());
    }
    runs.sort();
    println!("{:>10.1} µs  {what}", runs[runs.len() / 2].as_secs_f64() * 1e6);
}

/// 一屏的文字：中英混排，夹着代码与几处凭据。
fn lines(count: usize) -> Vec<String> {
    let sentences = [
        "周五上午把检索改完，下午对一遍 Benchmark 的结果",
        "let inventory = WindowInventory(snapshot: list, displays: displays)",
        "The hub rejected three batches because the tombstone was newer.",
        "https://example.com/docs/architecture?section=2.3#outbox",
        "[2026-12-27 10:15:00] INFO uploaded 12 batches in 3.4 s",
        "会议纪要：确认采样间隔 2 秒，图像保留 30 天",
        "git push origin research/cross-platform-node",
    ];
    let secrets = [format!("export API_KEY={SECRET}"), "密码：hunter2".to_owned()];
    (0..count)
        .map(|index| if index % 40 == 39 { &secrets[index / 40 % 2] } else { sentences[index % sentences.len()] })
        .map(|line| format!("{line} {}", line.len()))
        .collect()
}

/// 与窗口同高的画面上，一行一条。
fn text(count: usize) -> OcrResult {
    let step = 0.98 / count as f64;
    let mut lines: Vec<_> = lines(count).iter().enumerate().map(|(i, text)| line(text, i as f64 * step)).collect();
    lines.iter_mut().for_each(|line| line.bounds.as_mut().unwrap().height = 0.8 * step);
    OcrResult { lines }
}

/// 看起来像一页文字的画面：浅底，一行行深色的笔画。纯色的图解码、编码都快得不真实。
fn page(width: u32, height: u32) -> PixelImage {
    let mut image = PixelImage::filled(width, height, [250, 249, 248]);
    let stride = image.stride();
    let pixels = image.make_mut();
    let mut seed = 1_u32;
    let mut random = |below: u32| {
        seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
        (seed >> 16) % below
    };
    for top in (10..height - 30).step_by(28) {
        for left in (20..width - 30).step_by(14) {
            for _ in 0..4 {
                let (x, y) = (left + random(8), top + random(14));
                let (w, h) = if random(2) == 0 { (2 + random(8), 2) } else { (2, 2 + random(8)) };
                for row in y..y + h {
                    pixels[row as usize * stride + x as usize * 4..][..w as usize * 4].fill(40);
                }
            }
        }
    }
    image
}

#[test]
#[ignore = "timing only"]
fn typical_work() {
    let screenful = lines(200);
    let joined = screenful.join("\n");
    println!("{} bytes in {} lines", joined.len(), screenful.len());
    time("redact, whole text", || redact(&joined).count);
    time("redact and L4, line by line", || {
        screenful.iter().filter(|line| is_credential_text(&redact(line).text)).count()
    });
    time("lines_to_mask", || lines_to_mask(&screenful));
    time("find the secrets of a control tree", || ExactSecrets::of(&screenful));
    let exact = ExactSecrets::of(&screenful);
    time("redact_recognized, whole text", || redact_recognized(&joined, &exact).count);
    time("recognized_lines_to_mask", || recognized_lines_to_mask(&screenful, &exact));
    time("egress gate", || EgressGate::default().screened(&joined, &EgressContext::default()));

    let sealer = Sealer::new(PrivacyRules::default(), Arc::new(NoEncoder), "boot-1");
    let nodes = || lines(150).iter().map(|text| AxNode { ..node("AXStaticText", Some(text), 20.0) }).collect();
    let windows = [80, 60, 40].map(|count| {
        let mut window = window(TextExtraction::Fresh(text(count)));
        window.accessibility = snapshot(nodes());
        window
    });
    let batch = batch(windows.to_vec());
    time("seal a batch: 3 windows, 180 lines, 450 controls", || sealer.seal(&batch));

    // 1080p 之上的一块 2160 高的显示器，窗口的画面 1600×1000，保存时缩到一半。
    let picture = page(1600, 1000);
    let source = |height| {
        let mut window = pictured(window(TextExtraction::Fresh(text(50))), &picture, FRAME);
        window.image.as_mut().unwrap().display_pixel_height = height;
        window.window.as_mut().unwrap().frame = Rect::new(100.0, 100.0, 800.0, 500.0);
        window.window.as_mut().unwrap().image_coverage = Some(Rect::new(100.0, 100.0, 800.0, 500.0));
        ImageSource::of(&window).unwrap()
    };
    println!("{} KB of JPEG, 1600x1000", source(2160).byte_len() / 1024);
    let (halved, whole) = (source(2160), source(1080));
    time("seal an image, stored at 800x500, without encoding", || sealer.seal_image(&halved));
    time("seal an image, stored at 1600x1000, without encoding", || sealer.seal_image(&whole));
}
