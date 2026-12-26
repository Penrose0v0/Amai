//! 发件箱的测试。内容都是合成的。

mod hub;
mod pipeline;
mod set_aside;
mod store;
mod uploader;

use std::ops::RangeInclusive;
use std::sync::Arc;

use amai_contract::hub::Tombstone;

use bytes::Bytes;
use jiff::Timestamp;
use sha2::{Digest, Sha256};
use tokio::time::Instant;
use uuid::Uuid;

use super::TimeRange;
use crate::capture::{CaptureTrigger, DeferredRecognition, SurfaceScope, TriggerKind};
use crate::clock::{Clock, ManualClock};
use crate::geometry::{Rect, UnitRect};
use crate::sealed::{
    EncodedImage, ImageDescription, ImageFormat, ImageRedactionState, LocalOnly, RecognitionCompletion,
    SealedAccessibility, SealedAccessibilityState, SealedBatch, SealedImage, SealedSurface, SealedText,
    SealedTextBlock, SealedTextState,
};
use crate::wire;

/// 合成的一天从这里开始。
const BASE: i64 = 1_792_378_800;

fn at(seconds: i64) -> Timestamp {
    Timestamp::from_second(BASE + seconds).unwrap()
}

/// 现在是合成的那一天之后一小时。
fn clock() -> Arc<ManualClock> {
    Arc::new(ManualClock::new(at(3600)))
}

/// 跟着 tokio 的时间走：测试里暂停时，记录的重试时刻与上传器的等待用的是同一个时间。
struct TokioClock(Instant);

impl TokioClock {
    fn new() -> Self {
        Self(Instant::now())
    }
}

impl Clock for TokioClock {
    fn now(&self) -> Timestamp {
        at(3600) + self.0.elapsed()
    }

    fn monotonic_nanos(&self) -> u64 {
        u64::try_from(self.0.elapsed().as_nanos()).unwrap()
    }
}

fn range(start: i64, end: i64) -> TimeRange {
    TimeRange::new(at(start), at(end))
}

fn uid(n: u32) -> Uuid {
    format!("00000000-0000-7000-8000-{n:012}").parse().unwrap()
}

/// 第 `n` 批里第 `k` 个面的标识。
fn surface_id(n: u32, k: u32) -> Uuid {
    uid(n * 100 + k)
}

fn text(lines: &[&str]) -> SealedText {
    let block = |line: &&str| SealedTextBlock {
        text: (*line).to_owned(),
        bounds: Some(UnitRect::new(0.1, 0.1, 0.6, 0.05)),
        confidence: Some(90),
        l4: false,
    };
    SealedText { blocks: lines.iter().map(block).collect(), ..SealedText::new(SealedTextState::Fresh, "") }
}

fn surface(id: Uuid, text: SealedText) -> SealedSurface {
    SealedSurface {
        id,
        scope: SurfaceScope::Window,
        display_id: Some(1),
        window_id: Some(7),
        app_name: Some("Notes".into()),
        app_id: Some("com.apple.Notes".into()),
        window_title: Some("Notes".into()),
        title_l4: false,
        is_focused: true,
        text,
        accessibility: SealedAccessibility::new(SealedAccessibilityState::Skipped, "budget"),
        window: None,
        image: None,
        secure_fields_checked: false,
        local: LocalOnly::default(),
    }
}

fn batch_of(n: u32, seconds: i64, surfaces: Vec<SealedSurface>) -> SealedBatch {
    SealedBatch {
        id: uid(n),
        wall_time: at(seconds),
        mono_time: 7,
        time_zone: "Asia/Tokyo".into(),
        utc_offset_seconds: 32_400,
        boot_id: "boot".into(),
        trigger: CaptureTrigger::from(TriggerKind::Click),
        idle_seconds: Some(2.5),
        key_idle_seconds: Some(1.25),
        skip_reason: None,
        surfaces,
        displays: Vec::new(),
        excluded_window_count: 0,
        redaction_version: 2,
        l4_rules_version: Some("rules-2".into()),
    }
}

/// 第 `n` 批：一个窗口，几行文字。
fn batch(n: u32, seconds: i64) -> SealedBatch {
    let lines = [format!("line one of batch {n}"), format!("second line {n} walrus")];
    batch_of(n, seconds, vec![surface(surface_id(n, 1), text(&[&lines[0], &lines[1]]))])
}

/// 同上，另带一张图像；`seed` 决定图像的字节。
fn batch_with_image(n: u32, seconds: i64, seed: u8) -> SealedBatch {
    let mut batch = batch(n, seconds);
    batch.surfaces[0].image = Some(image(seed));
    batch
}

fn image(seed: u8) -> SealedImage {
    encoded(vec![seed; 4000].into())
}

fn encoded(data: Bytes) -> SealedImage {
    let about = ImageDescription {
        format: ImageFormat::Jpeg,
        width: 40,
        height: 30,
        sha256: hex::encode(Sha256::digest(&data)),
        pixel_digest: vec![data[0]; 32],
        redaction_state: ImageRedactionState::NoneNeeded,
        redaction_version: 2,
        redaction_regions: 0,
    };
    SealedImage::Encoded(EncodedImage::already_redacted(data, about))
}

/// 等着事后识别的一个面。
fn deferred_surface(id: Uuid, same_as: Option<Uuid>) -> SealedSurface {
    let mut surface = surface(id, SealedText::new(SealedTextState::Deferred, "deferred"));
    surface.local.deferral = Some(DeferredRecognition {
        reason: "deferred".into(),
        raw_ref: "seg.mp4#4".into(),
        region: UnitRect::new(0.5, 0.25, 0.25, 0.5),
        visible_parts: Vec::new(),
        coverage: Rect::new(700.0, 100.0, 500.0, 400.0),
        same_as,
    });
    surface
}

fn completion(id: Uuid, line: &str) -> RecognitionCompletion {
    RecognitionCompletion {
        surface_id: id,
        text: text(&[line]),
        image: None,
        l4_rules_version: Some("rules-2".into()),
        redaction_version: Some(2),
    }
}

/// 这些批次在契约里的标识。
fn ids(range: RangeInclusive<u32>) -> Vec<String> {
    range.map(|n| wire::id_text(uid(n))).collect()
}

/// [`image`] 的标识。
fn sha256(seed: u8) -> String {
    let SealedImage::Encoded(image) = image(seed) else { unreachable!() };
    image.sha256().to_owned()
}

fn tombstone(seq: i64, range: TimeRange) -> Tombstone {
    let time = |time| Some(wire::timestamp(time)).into();
    Tombstone { seq, start_time: time(range.start()), end_time: time(range.end()), ..Default::default() }
}
