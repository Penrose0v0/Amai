//! 合成的采集批次：由（设备代号，序号）完全决定，所以核对的一方可以独立算出应有的内容。全部虚构。
//!
//! - 每批一个只属于这台设备的窗口；每 7 批带一条假凭据，应在封装时涂掉。
//! - 每 4 批另有一个"共享"窗口：两台设备上应用、标题、文字、时间、显示器与窗口编号、画面都一样。
//!   内容块应当只存一份，而感知数据各归各的设备，图像也各自附上。
//!
//! 标识的算法与 Swift 版的验证工具相同：两个版本的 Node 可以在同一次验证里混用。

use amai_node_core::capture::{
    AccessibilityExtraction, CaptureBatch, CapturedDisplay, CapturedImage, CapturedSurface, ImageState, OcrLine,
    OcrResult, SurfaceScope, TextExtraction, TriggerKind, WindowSurface,
};
use amai_node_core::geometry::{Rect, UnitRect};
use bytes::Bytes;
use jiff::Timestamp;
use sha2::{Digest, Sha256};
use uuid::Uuid;

/// 假凭据，格式像真的。
pub const SECRET: &str = "sk-ant-api03-ProbeProbeProbeProbe0123456789abcdefghij";

#[derive(Clone, Debug)]
pub struct SyntheticCapture {
    pub tag: String,
    /// 第 0 批的时刻；第 n 批在它之后 n 秒。
    pub base: Timestamp,
    /// 每几批带画面；0 表示不带。
    pub images_every: u64,
}

pub struct Surface {
    pub id: Uuid,
    pub title: String,
    pub lines: Vec<String>,
    pub window: u32,
    pub image_seed: Option<u64>,
    /// 两台设备上都一样。
    pub shared: bool,
}

impl SyntheticCapture {
    pub fn batch_id(&self, n: u64) -> Uuid {
        identifier(&format!("{}:{n}:batch", self.tag))
    }

    pub fn wall_time(&self, n: u64) -> Timestamp {
        self.base + std::time::Duration::from_secs(n)
    }

    pub fn surfaces(&self, n: u64) -> Vec<Surface> {
        let tag = &self.tag;
        let seed = tag.bytes().map(u64::from).sum::<u64>() * 1000 + n;
        let has_picture = self.images_every > 0 && n % self.images_every == 0;
        let mut lines = vec![format!("node {tag} batch {n}"), format!("only on node {tag}: walrus {n}")];
        if n % 7 == 0 {
            lines.push(format!("export ANTHROPIC_API_KEY={SECRET}"));
        }
        let mut surfaces = vec![Surface {
            id: identifier(&format!("{tag}:{n}:own")),
            title: format!("Probe {tag} {}", n / 10),
            lines,
            window: 7,
            image_seed: has_picture.then_some(seed),
            shared: false,
        }];
        if n % 4 == 0 {
            surfaces.push(Surface {
                id: identifier(&format!("{tag}:{n}:shared")),
                title: "Shared document".into(),
                lines: vec!["the same text on both nodes".into(), format!("shared page {n}")],
                window: 9,
                image_seed: (self.images_every > 0).then_some(n),
                shared: true,
            });
        }
        surfaces
    }

    pub fn batch(&self, n: u64) -> CaptureBatch {
        let frame = Rect::new(100.0, 100.0, 400.0, 300.0);
        let mut batch =
            CaptureBatch::new(self.batch_id(n), self.wall_time(n), n * 1_000_000_000, TriggerKind::Click.into());
        batch.idle_seconds = Some(1.0);
        batch.key_idle_seconds = Some(1.0);
        batch.displays = vec![CapturedDisplay {
            display_id: 1,
            bounds: Rect::new(0.0, 0.0, 1280.0, 800.0),
            pixel_width: 2560,
            pixel_height: 1600,
        }];
        batch.surfaces = (0u32..)
            .zip(self.surfaces(n))
            .map(|(order, surface)| CapturedSurface {
                display_id: Some(1),
                window_id: Some(surface.window),
                app_name: Some("Notes".into()),
                app_id: Some("com.apple.Notes".into()),
                window_title: Some(surface.title),
                is_focused: order == 0,
                text: TextExtraction::Fresh(recognized(&surface.lines)),
                window: Some(WindowSurface {
                    pid: 42,
                    frame,
                    layer: 0,
                    z_order: order,
                    visible_region: vec![frame],
                    visible_fraction: 1.0,
                    image_state: ImageState::Changed,
                    image_coverage: Some(frame),
                }),
                accessibility: AccessibilityExtraction::Skipped("budget".into()),
                image: surface
                    .image_seed
                    .map(|seed| CapturedImage { jpeg: picture(seed), display_pixel_height: 800 }),
                ..CapturedSurface::new(surface.id, SurfaceScope::Window)
            })
            .collect();
        batch
    }
}

fn recognized(lines: &[String]) -> OcrResult {
    let line = |(row, text): (u32, &String)| OcrLine {
        text: text.clone(),
        confidence: Some(0.9),
        bounds: Some(UnitRect { x: 0.1, y: 0.06 * f64::from(row) + 0.05, width: 0.6, height: 0.05 }),
    };
    OcrResult { lines: (0u32..).zip(lines).map(line).collect() }
}

/// 由名字得出的标识（UUIDv7 的版本与变体位）。
fn identifier(name: &str) -> Uuid {
    let digest = Sha256::digest(name.as_bytes());
    let mut bytes: [u8; 16] = digest[..16].try_into().expect("a digest has 32 bytes");
    bytes[6] = bytes[6] & 0x0F | 0x70;
    bytes[8] = bytes[8] & 0x3F | 0x80;
    Uuid::from_bytes(bytes)
}

/// 24 条横带，颜色由种子决定。
fn picture(seed: u64) -> Bytes {
    const WIDTH: u16 = 800;
    const HEIGHT: u16 = 600;
    const BANDS: u16 = 24;
    let channel = |value: u64| u8::try_from(value % 255).expect("below 255");
    let pixels: Vec<u8> = (0..HEIGHT)
        .flat_map(|y| {
            let band = u64::from(y * BANDS / HEIGHT);
            let color = [channel(band * 37 + seed * 11), channel(band * 91 + seed * 7), channel(seed / 255)];
            color.repeat(usize::from(WIDTH))
        })
        .collect();
    let mut jpeg = Vec::new();
    jpeg_encoder::Encoder::new(&mut jpeg, 90)
        .encode(&pixels, WIDTH, HEIGHT, jpeg_encoder::ColorType::Rgb)
        .expect("a constant size and a buffer to match");
    jpeg.into()
}

/// 平台自己的编码还没有接上时，Windows 上合成图像的编码。
#[cfg(windows)]
pub struct JpegEncoder;

#[cfg(windows)]
impl amai_node_core::platform::ImageEncoder for JpegEncoder {
    fn format(&self) -> amai_node_core::sealed::ImageFormat {
        amai_node_core::sealed::ImageFormat::Jpeg
    }

    fn encode(&self, image: &amai_node_core::image::PixelImage) -> Result<Bytes, amai_node_core::platform::EncodeError> {
        let failed = |_| amai_node_core::platform::EncodeError("jpeg".into());
        let (width, height) = (u16::try_from(image.width()), u16::try_from(image.height()));
        let (width, height) = (width.map_err(|_| failed(()))?, height.map_err(|_| failed(()))?);
        let mut jpeg = Vec::new();
        jpeg_encoder::Encoder::new(&mut jpeg, 80)
            .encode(image.bgra(), width, height, jpeg_encoder::ColorType::Bgra)
            .map_err(|_| failed(()))?;
        Ok(jpeg.into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn capture(tag: &str) -> SyntheticCapture {
        SyntheticCapture { tag: tag.into(), base: "2026-12-25T00:00:00Z".parse().unwrap(), images_every: 5 }
    }

    /// 与 Swift 版的工具算出的相同：同一次验证里可以一台用 Swift 版、一台用这个版本。
    #[test]
    fn identifiers_match_the_swift_probe() {
        // 由 Swift 版的 `amai-node-probe expect --tag A --base 0 --through 4` 得到。
        assert_eq!(capture("A").batch_id(1).to_string(), "6403e08b-54bd-7414-8698-b68b3cb855e7");
        assert_eq!(capture("A").surfaces(4)[1].id.to_string(), "b385b97c-f5c7-7615-a679-6a34538f0451");
    }

    #[test]
    fn a_batch_is_the_same_every_time_and_follows_the_plan() {
        let capture = capture("A");
        assert_eq!(capture.batch(28), capture.batch(28));
        let batch = capture.batch(28);
        assert_eq!(batch.wall_time, "2026-12-25T00:00:28Z".parse().unwrap());
        assert_eq!(batch.surfaces.len(), 2);
        assert!(batch.surfaces[0].text.result().unwrap().text().contains(SECRET));
        assert!(batch.surfaces[0].image.is_none() && batch.surfaces[1].image.is_some());
        assert_eq!(capture.batch(5).surfaces.len(), 1);
        assert!(capture.batch(5).surfaces[0].image.is_some());
    }

    #[test]
    fn shared_windows_differ_only_in_their_identifiers() {
        let (a, b) = (capture("A").surfaces(8), capture("B").surfaces(8));
        assert_ne!(a[1].id, b[1].id);
        assert_eq!((&a[1].title, &a[1].lines, a[1].image_seed), (&b[1].title, &b[1].lines, b[1].image_seed));
        assert_ne!(a[0].lines, b[0].lines);
    }
}
