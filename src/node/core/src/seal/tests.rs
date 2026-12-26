//! 出错的路径（真实的规则触发不了，由注入的缺陷代替），与不公开的几何、摘要、时区。

use std::sync::Arc;

use bytes::Bytes;
use jiff::Timestamp;
use jiff::tz::{Offset, TimeZone};
use uuid::Uuid;

use super::*;
use crate::capture::{AxNode, AxSnapshot, OcrLine, SurfaceScope, TriggerKind};
use crate::image::PixelImage;
use crate::platform::EncodeError;
use crate::rules::{Redaction, redact};
use crate::sealed::ImageFormat;

struct NoEncoder;

impl ImageEncoder for NoEncoder {
    fn format(&self) -> ImageFormat {
        ImageFormat::Heic
    }

    fn encode(&self, _: &PixelImage) -> Result<Bytes, EncodeError> {
        Err(EncodeError("no encoder".into()))
    }
}

/// 遇到带这个词的内容就出错的规则。
fn defective(text: &str) -> Redaction<'_> {
    assert!(!text.contains("POISON"), "injected");
    redact(text)
}

fn surface(title: &str, text: &str, node: &str) -> CapturedSurface {
    let node = AxNode {
        platform_role: "AXTextArea".into(),
        editable: None,
        title: None,
        value: Some(node.into()),
        description: None,
        frame: None,
        depth: 1,
        child_count: 0,
        is_focused: true,
    };
    CapturedSurface {
        window_title: Some(title.into()),
        text: TextExtraction::Fresh(OcrResult {
            lines: vec![OcrLine { text: text.into(), confidence: None, bounds: None }],
        }),
        accessibility: AccessibilityExtraction::Fresh(AxSnapshot { nodes: vec![node], ..Default::default() }),
        ..CapturedSurface::new(Uuid::new_v4(), SurfaceScope::Window)
    }
}

/// 脱敏没有做成时不退回原文：那一段不保存，其余照常。
#[test]
fn a_failed_redaction_withholds_only_what_it_was_about() {
    let sealer = Sealer::new(PrivacyRules::with_redactor(defective), Arc::new(NoEncoder), "");
    let time: Timestamp = "2026-12-27T08:30:00Z".parse().unwrap();
    let mut batch = CaptureBatch::new(Uuid::nil(), time, 0, TriggerKind::Timer.into());
    batch.surfaces = vec![
        surface("标题 POISON", "正常的文字", "正常的控件"),
        surface("正常的标题", "含有 POISON 的文字", "正常的控件"),
        surface("正常的标题", "正常的文字", "含有 POISON 的控件"),
    ];
    let Sealed { batch, report } = sealer.seal(&batch);

    let titles: Vec<_> = batch.surfaces.iter().map(|surface| surface.window_title.as_deref()).collect();
    assert_eq!(titles, [None, Some("正常的标题"), Some("正常的标题")]);
    let text = &batch.surfaces[1].text;
    assert!(text.state == SealedTextState::Failed && text.withheld && text.blocks.is_empty());
    let accessibility = &batch.surfaces[2].accessibility;
    assert!(accessibility.state == SealedAccessibilityState::Failed && accessibility.blocks.is_empty());
    assert_eq!(batch.surfaces.iter().filter(|surface| surface.text.state == SealedTextState::Fresh).count(), 2);
    assert_eq!(report.withheld_texts, 3);
    assert!(!format!("{batch:?}").contains("POISON"));

    let result = OcrResult { lines: vec![OcrLine { text: "POISON".into(), confidence: None, bounds: None }] };
    let completion = sealer.seal_recognition(Uuid::nil(), None, &result);
    assert_eq!(completion.text.state, SealedTextState::Failed);
}

/// 外发检查做不成时，整段换成说明，不交出原文。
#[test]
fn a_failed_check_never_lets_the_text_out() {
    let gate = egress::EgressGate::new(PrivacyRules::with_redactor(defective));
    let context = egress::EgressContext::default();
    assert_eq!(gate.screened("一行\n含有 POISON 的一行", &context), egress::WITHHELD_LINE);
    assert_eq!(gate.screened("一行", &context), "一行");
}

#[test]
fn the_time_zone_is_an_iana_name_or_empty() {
    let winter: Timestamp = "2026-12-27T00:00:00Z".parse().unwrap();
    let summer: Timestamp = "2026-07-01T00:00:00Z".parse().unwrap();
    let new_york = TimeZone::get("America/New_York").unwrap();
    assert_eq!(local_time(&new_york, winter), ("America/New_York".into(), -18_000));
    assert_eq!(local_time(&new_york, summer), ("America/New_York".into(), -14_400));
    // 只知道偏移、不知道名字。
    assert_eq!(local_time(&TimeZone::fixed(Offset::constant(8)), winter), (String::new(), 28_800));
    assert_eq!(local_time(&TimeZone::unknown(), winter), (String::new(), 0));
}

/// 摘要的算法是固定的：同一台设备升级之后，仍要认得出之前存过的同一幅画面。
#[test]
fn the_pixel_digest_covers_the_size_and_the_colors_only() {
    let expected = "3fd2a10f5ec95d5a6688377db44fc8006e1aa58c55d1df37b950396f451cfc88";
    let packed = PixelImage::from_bgra(2, 1, 8, vec![1, 2, 3, 0, 4, 5, 6, 77]).unwrap();
    assert_eq!(hex::encode(pixels::pixel_digest(&packed)), expected);
    let padded = PixelImage::from_bgra(2, 1, 12, vec![1, 2, 3, 255, 4, 5, 6, 255, 9, 9, 9, 9]).unwrap();
    assert_eq!(hex::encode(pixels::pixel_digest(&padded)), expected);
    let turned = PixelImage::from_bgra(1, 2, 4, packed.bytes().to_vec()).unwrap();
    assert_ne!(pixels::pixel_digest(&turned), pixels::pixel_digest(&packed));
}
