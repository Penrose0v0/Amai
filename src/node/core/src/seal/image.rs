//! 图像的封装：解码 → 凭据所在的行与密码框涂黑 → 与窗口对齐并缩小 → 编码。
//!
//! 图像里的凭据依据两样东西定位：这张画面自己的识别结果（[`PrivacyRules::lines_to_mask`]，整行涂黑），以及控件树报告的
//! 密码框。能发现的失败一律不保存。识别把凭据读错到规则认不出时，这里发现不了——这是规则路线的上限（E5），换识别引擎后要重测。

use std::collections::BTreeSet;
use std::fmt;

use bytes::Bytes;
use sha2::{Digest, Sha256};
use uuid::Uuid;

use super::pixels::{self, PixelRect};
use crate::capture::{CapturedSurface, OcrResult, SurfaceScope, TextExtraction};
use crate::geometry::{Rect, UnitRect};
use crate::image::PixelImage;
use crate::platform::ImageEncoder;
use crate::rules::PrivacyRules;
use crate::sealed::{EncodedImage, ImageDescription, ImageRedactionState, ImageWithheldReason, SealedImage};

/// 图像永久脱敏规则的版本，随图像入库：哪些行要涂黑、密码框的来源或外扩的量变化时加一，存储据此找出要按新规则重查的图像。
pub const IMAGE_REDACTION_VERSION: u32 = 1;

/// 涂黑时四周多遮的量，相对窗口的宽、高。识别框常常贴着字的边。
const PADDING: f64 = 0.004;

/// 存储用的清晰度：整块显示器缩到这个像素高度时的比例。识别文字要用更高的分辨率，保存不需要。
const STORED_DISPLAY_HEIGHT: f64 = 1080.0;

/// 一个窗口交出的、可以保存的画面，与判断它所需的依据。都没有脱敏，只存在于内存里。
#[derive(Clone)]
pub struct ImageSource {
    surface_id: Uuid,
    jpeg: Bytes,
    display_pixel_height: u32,
    coverage: Rect,
    frame: Rect,
    text: OcrResult,
    secure_fields: SecureFields,
}

impl ImageSource {
    /// 只有这一批重新识别过文字的窗口才有：图像与文字必须出自同一张画面，涂黑才有依据。
    pub fn of(surface: &CapturedSurface) -> Option<Self> {
        let (SurfaceScope::Window, TextExtraction::Fresh(text)) = (surface.scope, &surface.text) else { return None };
        let (image, window) = (surface.image.as_ref()?, surface.window.as_ref()?);
        Some(Self {
            surface_id: surface.id,
            jpeg: image.jpeg.clone(),
            display_pixel_height: image.display_pixel_height,
            coverage: window.image_coverage?,
            frame: window.frame,
            text: text.clone(),
            secure_fields: SecureFields::of(surface),
        })
    }

    pub fn surface_id(&self) -> Uuid {
        self.surface_id
    }

    /// 占用的内存，供等待封装的队列计算上限。
    pub fn byte_len(&self) -> usize {
        self.jpeg.len()
    }

    pub(super) fn seal(&self, rules: &PrivacyRules, encoder: &dyn ImageEncoder) -> SealedImage {
        // 先看有没有遮不了的密码框，不用白白解码。
        if self.secure_fields.has_unlocated {
            return SealedImage::Withheld(ImageWithheldReason::UnlocatedSecret);
        }
        let Some(pixels) = pixels::decode_jpeg(&self.jpeg) else {
            return SealedImage::Withheld(ImageWithheldReason::EncodingFailed);
        };
        Picture {
            pixels,
            coverage: self.coverage,
            frame: self.frame,
            text: &self.text,
            secure_fields: &self.secure_fields.frames,
        }
        .seal(rules, encoder, STORED_DISPLAY_HEIGHT / f64::from(self.display_pixel_height.max(1)))
    }
}

impl fmt::Debug for ImageSource {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "ImageSource({}, {} bytes)", self.surface_id, self.jpeg.len())
    }
}

/// 控件树里读到的密码框。没读到树、没读完树时只有已经找到的那些（可能一个也没有）：图像仍按识别出的凭据行遮挡，
/// "没有确认过密码框"记在 `SealedSurface::secure_fields_checked` 里。密码框在画面上本来只显示圆点，这是额外的一层。
#[derive(Clone)]
struct SecureFields {
    frames: Vec<Rect>,
    /// 有密码框不知道在哪里。
    has_unlocated: bool,
}

impl SecureFields {
    fn of(surface: &CapturedSurface) -> Self {
        let snapshot = surface.accessibility.snapshot();
        Self {
            frames: snapshot.map(|snapshot| snapshot.secure_field_frames.clone()).unwrap_or_default(),
            has_unlocated: snapshot.is_some_and(|snapshot| snapshot.has_unlocated_secure_field),
        }
    }
}

/// 一张没有脱敏的画面，与遮挡它所需的依据。坐标除 `text` 外都是全局坐标。
pub(super) struct Picture<'a> {
    pub pixels: PixelImage,
    /// 画面覆盖的范围。
    pub coverage: Rect,
    /// 窗口的完整范围。
    pub frame: Rect,
    /// 从这张画面识别出的文字，坐标相对 `frame`。
    pub text: &'a OcrResult,
    pub secure_fields: &'a [Rect],
}

impl Picture<'_> {
    /// 永久脱敏并编码，缩小到 `scale` 倍。
    pub fn seal(mut self, rules: &PrivacyRules, encoder: &dyn ImageEncoder, scale: f64) -> SealedImage {
        match self.encoded(rules, encoder, scale) {
            Ok(image) => SealedImage::Encoded(image),
            Err(reason) => SealedImage::Withheld(reason),
        }
    }

    fn encoded(
        &mut self,
        rules: &PrivacyRules,
        encoder: &dyn ImageEncoder,
        scale: f64,
    ) -> Result<EncodedImage, ImageWithheldReason> {
        let lines: Vec<&str> = self.text.lines.iter().map(|line| line.text.as_str()).collect();
        let secrets = rules.lines_to_mask(&lines).ok_or(ImageWithheldReason::MaskingFailed)?;
        // 在原来的分辨率上涂黑，之后再缩小：缩小会把相邻的像素混在一起，反过来做，边缘会留下一点原来的内容。
        let regions = self.black_out(&secrets)?;
        let image = pixels::on_window_canvas(&self.pixels, &self.coverage, &self.frame, scale)
            .ok_or(ImageWithheldReason::MaskingFailed)?;
        let data = encoder.encode(&image).map_err(|error| {
            tracing::warn!(target: "seal.image", %error, "a window image could not be encoded and was not kept");
            ImageWithheldReason::EncodingFailed
        })?;
        let redaction_state = if regions > 0 { ImageRedactionState::Masked } else { ImageRedactionState::NoneNeeded };
        let sha256 = hex::encode(Sha256::digest(&data));
        Ok(EncodedImage::already_redacted(
            data,
            ImageDescription {
                format: encoder.format(),
                width: image.width(),
                height: image.height(),
                sha256,
                pixel_digest: pixels::pixel_digest(&image).to_vec(),
                redaction_state,
                redaction_version: IMAGE_REDACTION_VERSION,
                redaction_regions: regions,
            },
        ))
    }

    /// 把密码框与 `lines` 这些行涂黑，返回涂了几处。有一处说不清在哪里就整张作废。
    pub fn black_out(&mut self, lines: &BTreeSet<usize>) -> Result<u32, ImageWithheldReason> {
        if ![self.frame, self.coverage].iter().all(|rect| is_finite(rect) && !rect.is_empty()) {
            return Err(ImageWithheldReason::MaskingFailed);
        }
        let mut regions = Vec::new();
        for field in self.secure_fields {
            // 只有露出来的密码框才会被记下。它不在窗口里，说明控件树与画面对不上，不知道该遮哪里。
            if !is_finite(field) || !field.intersects(&self.frame) {
                return Err(ImageWithheldReason::UnlocatedSecret);
            }
            // 窗口跨两块显示器时，画面可能不含它所在的那一半。
            if field.intersects(&self.coverage) {
                regions.push(*field);
            }
        }
        for &index in lines {
            let bounds = self.text.lines[index].bounds.map(|bounds| bounds.in_space(&self.frame));
            let line = bounds
                .filter(|line| is_finite(line) && !line.is_empty())
                .ok_or(ImageWithheldReason::UnlocatedSecret)?;
            // 从这张画面识别出的行一定在画面里。不在，说明坐标系弄错了：什么都没遮的"已遮挡"图像比没有图像更危险。
            if !line.intersects(&self.coverage) {
                return Err(ImageWithheldReason::MaskingFailed);
            }
            regions.push(line);
        }
        let size = Rect::new(0.0, 0.0, self.pixels.width().into(), self.pixels.height().into());
        for region in &regions {
            let padded = region.outset(PADDING * self.frame.width, PADDING * self.frame.height);
            // 取整到整像素之外再多遮一个像素。
            let rect = UnitRect::of(&padded, &self.coverage)
                .map(|rect| rect.in_space(&size).outset(1.0, 1.0))
                .and_then(|rect| PixelRect::covering(&rect, &self.pixels))
                .ok_or(ImageWithheldReason::MaskingFailed)?;
            pixels::black_out(&mut self.pixels, rect);
        }
        Ok(u32::try_from(regions.len()).unwrap_or(u32::MAX))
    }
}

fn is_finite(rect: &Rect) -> bool {
    [rect.x, rect.y, rect.width, rect.height].iter().all(|value| value.is_finite())
}
