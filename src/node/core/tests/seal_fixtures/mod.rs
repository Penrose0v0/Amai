//! 封装测试共用的合成批次与图像，内容全部虚构。
#![allow(dead_code)]

use std::sync::Arc;

use amai_node_core::capture::{
    AccessibilityExtraction, AxNode, AxSnapshot, CaptureBatch, CapturedImage, CapturedSurface, ImageState, OcrLine,
    OcrResult, SurfaceScope, TextExtraction, TriggerKind, WindowSurface,
};
use amai_node_core::geometry::{Rect, UnitRect};
use amai_node_core::image::PixelImage;
use amai_node_core::platform::{EncodeError, ImageEncoder};
use amai_node_core::rules::PrivacyRules;
use amai_node_core::seal::Sealer;
use amai_node_core::sealed::{EncodedImage, ImageFormat};
use bytes::Bytes;
use uuid::Uuid;
use zune_jpeg::JpegDecoder;
use zune_jpeg::zune_core::bytestream::ZCursor;
use zune_jpeg::zune_core::colorspace::ColorSpace;
use zune_jpeg::zune_core::options::DecoderOptions;

pub const SECRET: &str = "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789abcd";
/// 窗口的完整范围。
pub const FRAME: Rect = Rect::new(100.0, 100.0, 400.0, 300.0);

/// 不压缩的"编码"：测试能直接看到交给编码器的像素。
pub struct RawEncoder;

impl ImageEncoder for RawEncoder {
    fn format(&self) -> ImageFormat {
        ImageFormat::Png
    }

    fn encode(&self, image: &PixelImage) -> Result<Bytes, EncodeError> {
        Ok((0..image.height()).flat_map(|y| image.row(y)).copied().collect::<Vec<u8>>().into())
    }
}

/// [`RawEncoder`] 写出的图像里 (x, y) 处的 B、G、R。
pub fn pixel(image: &EncodedImage, x: u32, y: u32) -> [u8; 3] {
    let start = (y * image.describe().width + x) as usize * 4;
    image.data()[start..start + 3].try_into().unwrap()
}

pub fn sealer() -> Sealer {
    Sealer::new(PrivacyRules::default(), Arc::new(RawEncoder), "boot-1")
}

/// 一行文字，位于窗口里的 `y` 处，高 0.05。
pub fn line(text: &str, y: f64) -> OcrLine {
    OcrLine { text: text.into(), confidence: Some(0.9), bounds: Some(UnitRect::new(0.1, y, 0.8, 0.05)) }
}

/// 一行一条，自上而下排开。
pub fn recognized(text: &str) -> OcrResult {
    let lines = text.split('\n').enumerate().map(|(index, text)| line(text, 0.05 * index as f64));
    OcrResult { lines: lines.collect() }
}

pub fn node(role: &str, value: Option<&str>, y: f64) -> AxNode {
    AxNode {
        platform_role: role.into(),
        editable: None,
        title: None,
        value: value.map(Into::into),
        description: None,
        frame: Some(Rect::new(120.0, 100.0 + y, 200.0, 24.0)),
        depth: 1,
        child_count: 0,
        is_focused: false,
    }
}

pub fn snapshot(nodes: Vec<AxNode>) -> AccessibilityExtraction {
    AccessibilityExtraction::Fresh(AxSnapshot { nodes, ..Default::default() })
}

/// 一个完整可见的窗口，画面与窗口一样大。
pub fn window(text: TextExtraction) -> CapturedSurface {
    CapturedSurface {
        display_id: Some(1),
        window_id: Some(7),
        app_name: Some("Editor".into()),
        app_id: Some("com.example.editor".into()),
        window_title: Some("main.swift".into()),
        is_focused: true,
        text,
        window: Some(WindowSurface {
            pid: 42,
            frame: FRAME,
            layer: 0,
            z_order: 0,
            visible_region: vec![FRAME],
            visible_fraction: 1.0,
            image_state: ImageState::Changed,
            image_coverage: Some(FRAME),
        }),
        accessibility: snapshot(Vec::new()),
        ..CapturedSurface::new(Uuid::new_v4(), SurfaceScope::Window)
    }
}

pub fn batch(surfaces: Vec<CapturedSurface>) -> CaptureBatch {
    let time = "2026-12-27T08:30:00Z".parse().unwrap();
    CaptureBatch { surfaces, ..CaptureBatch::new(CaptureBatch::make_id(time), time, 42, TriggerKind::Click.into()) }
}

pub fn jpeg(image: &PixelImage) -> Bytes {
    let mut data = Vec::new();
    let (width, height) = (u16::try_from(image.width()).unwrap(), u16::try_from(image.height()).unwrap());
    jpeg_encoder::Encoder::new(&mut data, 95)
        .encode(image.bytes(), width, height, jpeg_encoder::ColorType::Bgra)
        .unwrap();
    data.into()
}

pub fn decoded(jpeg: &Bytes) -> PixelImage {
    let options = DecoderOptions::default().jpeg_set_out_colorspace(ColorSpace::BGRA);
    let mut decoder = JpegDecoder::new_with_options(ZCursor::new(jpeg), options);
    let pixels = decoder.decode().unwrap();
    let info = decoder.info().unwrap();
    PixelImage::from_bgra(info.width.into(), info.height.into(), usize::from(info.width) * 4, pixels).unwrap()
}

/// (x, y) 处的 B、G、R。
pub fn color(image: &PixelImage, x: u32, y: u32) -> [u8; 3] {
    image.row(y)[x as usize * 4..][..3].try_into().unwrap()
}

/// 带画面的窗口：`image` 覆盖 `coverage`。
pub fn pictured(mut surface: CapturedSurface, image: &PixelImage, coverage: Rect) -> CapturedSurface {
    surface.window.as_mut().unwrap().image_coverage = Some(coverage);
    surface.image = Some(CapturedImage { jpeg: jpeg(image), display_pixel_height: 800 });
    surface
}
