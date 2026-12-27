//! 封装（ADR-0020）：采集批次（未脱敏，只在内存里）→ 已封装的批次，可以落盘、可以离开这台设备。
//!
//! 每段文字依次经过：凭据脱敏 → 在脱敏后的文字上判定 L4 → 存储上限。图像另行处理：凭据所在的行与密码框涂黑，再编码。
//!
//! 做不成的部分不保存，其余照常：标题没有了，文字记为 `Failed`，图像记为 `Withheld` 加原因。没有"失败后退回原文"的路径。
//! 不依赖任何模型，也不依赖存储。

pub mod deferred;
pub mod egress;
mod image;
pub(crate) mod pixels;
mod text;

use std::sync::Arc;

use jiff::Timestamp;
use jiff::tz::TimeZone;
use uuid::Uuid;

use image::Picture;
pub use image::{IMAGE_REDACTION_VERSION, ImageSource};

use crate::capture::{AccessibilityExtraction, CaptureBatch, CapturedSurface, OcrResult, TextExtraction};
use crate::platform::ImageEncoder;
use crate::rules::{ExactSecrets, PrivacyRules, REDACTION_VERSION, guarded};
use crate::sealed::{
    ImageWithheldReason, LocalOnly, RecognitionCompletion, SealedAccessibility, SealedAccessibilityState, SealedBatch,
    SealedImage, SealedSurface, SealedText, SealedTextState, SealedWindowGeometry,
};

const MASKING_FAILED: SealedImage = SealedImage::Withheld(ImageWithheldReason::MaskingFailed);

/// 封装一台设备采到的内容。克隆很便宜，可以交给几个任务。
#[derive(Clone)]
pub struct Sealer {
    rules: PrivacyRules,
    encoder: Arc<dyn ImageEncoder>,
    boot_id: Arc<str>,
}

/// 封装好的批次。各个面的 `image` 还是空的，见 [`Sealer::seal_image`]。
#[derive(Clone, Debug, PartialEq)]
pub struct Sealed {
    pub batch: SealedBatch,
    pub report: SealReport,
}

/// 封装过程的计数，供状态与日志使用。只有数量。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SealReport {
    /// 换掉的凭据（标题、识别文字、控件文字）。
    pub redactions: u32,
    /// 因为脱敏没有做成而没有保存的文字段数。
    pub withheld_texts: u32,
    /// 不完整的控件树内容的份数：超出存储上限，或读取时就没读完。
    pub truncated_accessibility: u32,
    /// 留待事后识别的面数。
    pub deferred_surfaces: u32,
}

impl Sealer {
    /// `boot_id` 标明单调钟在什么范围内可以比较：时钟重新起算（重启进程）之后要换一个。
    pub fn new(rules: PrivacyRules, encoder: Arc<dyn ImageEncoder>, boot_id: &str) -> Self {
        Self { rules, encoder, boot_id: boot_id.into() }
    }

    /// 封装一批的文字与几何。
    ///
    /// 图像每张要几十毫秒，不挡着文字：有图像的面用 [`ImageSource::of`] 取出来，另用 [`Self::seal_image`] 封装，再填进批次。
    pub fn seal(&self, batch: &CaptureBatch) -> Sealed {
        let mut report = SealReport::default();
        let surfaces = batch.surfaces.iter().map(|surface| self.seal_surface(surface, &mut report)).collect();
        let (time_zone, utc_offset_seconds) = local_time(&TimeZone::system(), batch.wall_time);
        let batch = SealedBatch {
            id: batch.id,
            wall_time: batch.wall_time,
            mono_time: batch.mono_time,
            time_zone,
            utc_offset_seconds,
            boot_id: self.boot_id.to_string(),
            trigger: batch.trigger.clone(),
            idle_seconds: batch.idle_seconds,
            key_idle_seconds: batch.key_idle_seconds,
            skip_reason: batch.skip_reason.clone(),
            surfaces,
            displays: batch.displays.clone(),
            excluded_window_count: batch.excluded_window_count,
            redaction_version: REDACTION_VERSION,
            l4_rules_version: Some(self.rules.l4_version().to_owned()),
        };
        Sealed { batch, report }
    }

    /// 封装一整批，`stores_images` 时连同图像。每张图像占用 CPU 几十毫秒，在阻塞线程上调用。
    pub fn seal_all(&self, batch: &CaptureBatch, stores_images: bool) -> Sealed {
        let mut sealed = self.seal(batch);
        if stores_images {
            for (captured, surface) in batch.surfaces.iter().zip(&mut sealed.batch.surfaces) {
                surface.image = ImageSource::of(captured).map(|source| self.seal_image(&source));
            }
        }
        sealed
    }

    /// 封装一张窗口画面。占用 CPU 几十毫秒，在阻塞线程上调用。
    pub fn seal_image(&self, source: &ImageSource) -> SealedImage {
        guarded(|| source.seal(&self.rules, self.encoder.as_ref())).unwrap_or(MASKING_FAILED)
    }

    fn seal_picture(&self, picture: Picture<'_>, scale: f64) -> SealedImage {
        guarded(|| picture.seal(&self.rules, self.encoder.as_ref(), scale)).unwrap_or(MASKING_FAILED)
    }

    /// 封装事后识别出的文字，与正常批次走同一条路径，只是没有了当时的控件树。坐标须已换成相对窗口完整范围；`app_id`
    /// 是那个面所属的应用。
    pub fn seal_recognition(
        &self,
        surface_id: Uuid,
        app_id: Option<&str>,
        result: &OcrResult,
    ) -> RecognitionCompletion {
        let exact = ExactSecrets::default();
        self.completion(surface_id, text::seal_text(&self.rules, app_id, SealedTextState::Fresh, result, &exact))
    }

    fn completion(&self, surface_id: Uuid, text: SealedText) -> RecognitionCompletion {
        RecognitionCompletion {
            surface_id,
            text,
            image: None,
            l4_rules_version: Some(self.rules.l4_version().to_owned()),
            redaction_version: Some(REDACTION_VERSION),
        }
    }

    fn seal_surface(&self, surface: &CapturedSurface, report: &mut SealReport) -> SealedSurface {
        let rules = &self.rules;
        // 整屏的面带着前台应用：前台是密码管理器时，整屏的内容都按 L4，宁可多挡。
        let app_id = surface.app_id.as_deref();
        let window_title = surface.window_title.as_deref().and_then(|title| {
            let redacted = rules.redact(title);
            report.redactions += redacted.as_ref().map_or(0, |title| title.count);
            report.withheld_texts += u32::from(redacted.is_none());
            redacted.map(|title| title.text.into_owned())
        });

        let mut deferral = None;
        let exact = text::exact_secrets(surface);
        let seal_text = |state, result| match &exact {
            Some(exact) => text::seal_text(rules, app_id, state, result, exact),
            None => text::withheld_text(),
        };
        let text = match &surface.text {
            TextExtraction::Fresh(result) => seal_text(SealedTextState::Fresh, result),
            TextExtraction::Reused(result) => seal_text(SealedTextState::Reused, result),
            TextExtraction::Skipped(reason) => SealedText::new(SealedTextState::Skipped, reason),
            TextExtraction::Failed => SealedText::new(SealedTextState::Failed, ""),
            TextExtraction::Deferred(pending) => {
                deferral = Some(pending.clone());
                report.deferred_surfaces += 1;
                SealedText::new(SealedTextState::Deferred, &pending.reason)
            }
        };
        report.redactions += text.redaction_count;
        report.withheld_texts += u32::from(text.withheld);

        let window = surface.window.as_ref();
        let accessibility = |state, snapshot| {
            text::seal_accessibility(rules, app_id, state, snapshot, window.map(|window| &window.frame))
        };
        let accessibility = match &surface.accessibility {
            AccessibilityExtraction::Fresh(snapshot) => accessibility(SealedAccessibilityState::Fresh, snapshot),
            AccessibilityExtraction::Reused(snapshot) => accessibility(SealedAccessibilityState::Reused, snapshot),
            AccessibilityExtraction::Skipped(reason) => {
                SealedAccessibility::new(SealedAccessibilityState::Skipped, reason)
            }
            AccessibilityExtraction::Unavailable(reason) => {
                SealedAccessibility::new(SealedAccessibilityState::Unavailable, reason.as_str())
            }
        };
        report.redactions += accessibility.redaction_count;
        report.withheld_texts += u32::from(accessibility.state == SealedAccessibilityState::Failed);
        report.truncated_accessibility += u32::from(accessibility.truncated);

        SealedSurface {
            id: surface.id,
            scope: surface.scope,
            display_id: surface.display_id,
            window_id: surface.window_id,
            app_name: surface.app_name.clone(),
            app_id: surface.app_id.clone(),
            title_l4: window_title.as_deref().is_some_and(|title| rules.is_prohibited(title, app_id)),
            window_title,
            is_focused: surface.is_focused,
            text,
            accessibility,
            window: window.map(|window| SealedWindowGeometry {
                frame: window.frame,
                layer: window.layer,
                z_order: window.z_order,
                visible_fraction: window.visible_fraction,
                image_state: window.image_state,
            }),
            image: None,
            secure_fields_checked: window.is_some_and(|window| window.image_coverage.is_some())
                && surface.secure_field_frames().is_some(),
            local: LocalOnly { raw_ref: surface.raw_ref.clone(), deferral },
        }
    }
}

/// 采集时的 IANA 时区名与 UTC 偏移（秒）。系统的时区认不出来时名字为空，偏移按 UTC。
fn local_time(zone: &TimeZone, at: Timestamp) -> (String, i32) {
    (zone.iana_name().unwrap_or_default().to_owned(), zone.to_offset(at).seconds())
}

#[cfg(test)]
mod tests;
