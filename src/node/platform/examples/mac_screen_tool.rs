//! 画面类适配的命令行工具：与别的实现逐项对照（同一批合成图片）。
//!
//! ```text
//! mac_screen_tool ocr <jpeg>…                 识别，每张一行 JSON
//! mac_screen_tool pages <目录> <张数> <倍数>    合成页面写成 PNG
//! mac_screen_tool heic <图片> <输出>
//! mac_screen_tool segment <输出.mp4> <图片>…   每张图片一帧
//! mac_screen_tool read <mp4> <帧号> <输出.bgra>
//! mac_screen_tool timing <mp4> <帧数>          逐帧读取的耗时与 CPU
//! ```

#[cfg(not(target_os = "macos"))]
fn main() {}

#[cfg(target_os = "macos")]
#[path = "../tests/mac_screen_support/mod.rs"]
mod mac_screen_support;

#[cfg(target_os = "macos")]
#[tokio::main]
async fn main() {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let arguments: Vec<&str> = arguments.iter().map(String::as_str).collect();
    match arguments[..] {
        ["ocr", ref files @ ..] => tool::ocr(files).await,
        ["pages", directory, count, scale] => {
            tool::pages(directory, count.parse().expect("count"), scale.parse().expect("scale"))
        }
        ["heic", image, output] => tool::heic(image, output),
        ["segment", output, ref images @ ..] => tool::segment(output, images),
        ["read", segment, index, output] => tool::read(segment, index.parse().expect("index"), output),
        ["timing", segment, frames] => tool::timing(segment, frames.parse().expect("frames")),
        _ => panic!("unknown command"),
    }
}

#[cfg(target_os = "macos")]
mod tool {
    use std::path::Path;
    use std::time::Instant;

    use amai_node_core::image::PixelImage;
    use amai_node_core::platform::{FrameCodec, ImageEncoder, SegmentSettings, TextRecognizer};
    use amai_node_platform::macos::{HeicEncoder, HevcFrameCodec, VisionTextRecognizer};
    use serde_json::json;

    use super::mac_screen_support::{images, metrics, page};

    /// 与核心使用的参数一致。
    const SETTINGS: SegmentSettings =
        SegmentSettings { quality: 0.55, key_frame_interval: 30, fallback_bit_rate: 2_000_000 };

    pub async fn ocr(files: &[&str]) {
        let recognizer = VisionTextRecognizer::new();
        for file in files {
            let jpeg = std::fs::read(file).expect("image file");
            let start = Instant::now();
            let result = recognizer.recognize(jpeg.into()).await.expect("recognize");
            let elapsed = start.elapsed().as_secs_f64() * 1000.0;
            let lines: Vec<_> = result
                .lines
                .iter()
                .map(|line| {
                    let bounds = line.bounds.unwrap_or_default();
                    json!({
                        "text": line.text,
                        "confidence": line.confidence,
                        "box": [bounds.x, bounds.y, bounds.width, bounds.height],
                    })
                })
                .collect();
            let name = Path::new(file).file_name().and_then(|name| name.to_str());
            println!("{}", json!({ "file": name, "ms": elapsed, "lines": lines }));
        }
    }

    pub fn pages(directory: &str, count: usize, scale: f64) {
        for index in 0..count {
            let path = Path::new(directory).join(format!("page-{index:03}.png"));
            std::fs::write(path, images::png(&page::render(index, scale))).expect("write");
        }
    }

    pub fn heic(image: &str, output: &str) {
        let encoded = HeicEncoder.encode(&load(image)).expect("encode");
        std::fs::write(output, &encoded).expect("write");
        println!("{}", encoded.len());
    }

    pub fn segment(output: &str, images: &[&str]) {
        let mut writer = None;
        for image in images {
            let image = load(image);
            writer
                .get_or_insert_with(|| {
                    HevcFrameCodec
                        .create(Path::new(output), image.width(), image.height(), &SETTINGS)
                        .expect("create segment")
                })
                .append(&image)
                .expect("append");
        }
        writer.expect("at least one image").finish().expect("finish");
        println!("{}", std::fs::metadata(output).expect("segment").len());
    }

    pub fn read(segment: &str, index: u32, output: &str) {
        let image = HevcFrameCodec.read(Path::new(segment), index).expect("read");
        let rows: Vec<u8> = (0..image.height()).flat_map(|y| image.row(y).to_vec()).collect();
        std::fs::write(output, rows).expect("write");
        println!("{} {}", image.width(), image.height());
    }

    pub fn timing(segment: &str, frames: u32) {
        let start = metrics::cpu();
        let mut times: Vec<f64> = (0..frames)
            .map(|index| {
                let start = Instant::now();
                HevcFrameCodec.read(Path::new(segment), index).expect("read");
                start.elapsed().as_secs_f64() * 1000.0
            })
            .collect();
        let cpu = (metrics::cpu() - start).as_secs_f64() * 1000.0 / f64::from(frames);
        times.sort_by(f64::total_cmp);
        println!("p50 {:.1} ms, p95 {:.1} ms, cpu {cpu:.1} ms", times[times.len() / 2], times[times.len() * 95 / 100]);
    }

    fn load(path: &str) -> PixelImage {
        images::decode(&std::fs::read(path).expect("image file"))
    }
}
