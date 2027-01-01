//! 已封装的数据与契约消息的互转：与录下的参照逐字节相同，每个契约字段都有着落，怪异的元数据不会让 Hub 拒收整批。

use std::collections::{BTreeMap, BTreeSet};

use amai_contract::hub;
use amai_node_core::capture::{CaptureTrigger, CapturedDisplay, DeferredRecognition, EditableRole, ImageState};
use amai_node_core::capture::{SurfaceScope, TriggerKind};
use amai_node_core::geometry::{Rect, UnitRect};
use amai_node_core::sealed::*;
use amai_node_core::wire::{self, Images};
use buffa::Message;
use buffa_descriptor::generated::descriptor::{DescriptorProto, FileDescriptorSet, field_descriptor_proto};
use bytes::Bytes;
use sha2::{Digest, Sha256};
use uuid::Uuid;

fn id(n: u32) -> Uuid {
    format!("00000000-0000-7000-8000-{n:012}").parse().unwrap()
}

fn fake_image(text: &str, state: ImageRedactionState, regions: u32) -> EncodedImage {
    EncodedImage::already_redacted(
        Bytes::copy_from_slice(text.as_bytes()),
        ImageDescription {
            format: ImageFormat::Heic,
            width: 400,
            height: 300,
            sha256: hex::encode(Sha256::digest(text)),
            pixel_digest: Sha256::digest(format!("pixels {text}")).to_vec(),
            redaction_state: state,
            redaction_version: 1,
            redaction_regions: regions,
        },
    )
}

fn surface(n: u32, scope: SurfaceScope, text: SealedText, accessibility: SealedAccessibility) -> SealedSurface {
    SealedSurface {
        id: id(n),
        scope,
        display_id: None,
        window_id: None,
        app_name: None,
        app_id: None,
        window_title: None,
        title_l4: false,
        is_focused: false,
        text,
        accessibility,
        window: None,
        image: None,
        secure_fields_checked: false,
        local: LocalOnly::default(),
    }
}

fn block(text: &str, bounds: Option<UnitRect>, confidence: Option<u8>, l4: bool) -> SealedTextBlock {
    SealedTextBlock { text: text.into(), bounds, confidence, l4 }
}

/// 参照（`fixtures/*.binpb`）里的内容：每个字段都有非默认值，图像是假字节。
fn sample_batch() -> SealedBatch {
    use SealedAccessibilityState as Ax;
    use SealedTextState as Text;
    let none = || SealedAccessibility::new(Ax::Skipped, "none");
    SealedBatch {
        id: id(1),
        wall_time: "2026-10-19T03:00:00.25Z".parse().unwrap(),
        mono_time: 123_456_789_012,
        time_zone: "America/St_Johns".into(),
        utc_offset_seconds: -12_600,
        boot_id: "boot-7".into(),
        trigger: CaptureTrigger { kind: TriggerKind::Click, detail: Some("pointer".into()) },
        idle_seconds: Some(2.5),
        key_idle_seconds: Some(0.0),
        skip_reason: None,
        surfaces: vec![
            SealedSurface {
                display_id: Some(1),
                window_id: Some(u32::MAX),
                app_name: Some("Terminal".into()),
                app_id: Some("com.apple.Terminal".into()),
                window_title: Some("zsh — [已脱敏]".into()),
                title_l4: true,
                is_focused: true,
                window: Some(SealedWindowGeometry {
                    frame: Rect::new(-1440.0, 100.5, 400.0, 300.0),
                    layer: 3,
                    z_order: 2,
                    visible_fraction: 0.75,
                    image_state: ImageState::Unchanged,
                }),
                image: Some(SealedImage::Encoded(fake_image("window", ImageRedactionState::Masked, 2))),
                secure_fields_checked: true,
                ..surface(
                    101,
                    SurfaceScope::Window,
                    SealedText {
                        blocks: vec![
                            block("export KEY=[已脱敏]", Some(UnitRect::new(0.1, 0.2, 0.8, 0.05)), Some(88), true),
                            block("普通的一行", Some(UnitRect::new(0.0, 0.0, 1.0, 1.0)), Some(0), false),
                            block("没有位置", None, None, false),
                        ],
                        redaction_count: 2,
                        truncated: true,
                        ..SealedText::new(Text::Fresh, "")
                    },
                    SealedAccessibility {
                        blocks: vec![
                            SealedAccessibilityBlock {
                                text: "Sidebar".into(),
                                bounds: Some(UnitRect::new(0.25, 0.5, 0.125, 0.0625)),
                                platform_role: Some("AXStaticText".into()),
                                editable: None,
                                l4: false,
                            },
                            SealedAccessibilityBlock {
                                text: "token=[已脱敏]".into(),
                                bounds: None,
                                platform_role: None,
                                editable: None,
                                l4: true,
                            },
                        ],
                        redaction_count: 1,
                        truncated: true,
                        focus: Some(SealedFocus {
                            platform_role: "AXTextField".into(),
                            editable: Some(EditableRole::TextField),
                            ordinal: Some(0),
                        }),
                        ..SealedAccessibility::new(Ax::Reused, "")
                    },
                )
            },
            SealedSurface {
                display_id: Some(0),
                app_id: Some("com.apple.finder".into()),
                image: Some(SealedImage::Withheld(ImageWithheldReason::UnlocatedSecret)),
                ..surface(102, SurfaceScope::Display, SealedText::new(Text::Skipped, "budget"), none())
            },
            SealedSurface {
                app_name: Some("Finder".into()),
                window_title: Some(String::new()),
                ..surface(
                    103,
                    SurfaceScope::App,
                    SealedText::new(Text::Deferred, "backlog"),
                    SealedAccessibility::new(Ax::Unavailable, "notTrusted"),
                )
            },
            SealedSurface {
                window_id: Some(9),
                ..surface(
                    104,
                    SurfaceScope::Window,
                    SealedText::new(Text::Failed, ""),
                    SealedAccessibility {
                        focus: Some(SealedFocus {
                            platform_role: "AXSearchField".into(),
                            editable: Some(EditableRole::SearchField),
                            ordinal: None,
                        }),
                        ..SealedAccessibility::new(Ax::Empty, "")
                    },
                )
            },
            surface(
                105,
                SurfaceScope::Window,
                SealedText::new(Text::Empty, ""),
                SealedAccessibility::new(Ax::Failed, ""),
            ),
            surface(
                106,
                SurfaceScope::Window,
                SealedText { blocks: vec![block("x", None, None, false)], ..SealedText::new(Text::Reused, "") },
                none(),
            ),
        ],
        displays: vec![
            CapturedDisplay {
                display_id: 1,
                bounds: Rect::new(0.0, 0.0, 1512.0, 982.0),
                pixel_width: 3024,
                pixel_height: 1964,
            },
            CapturedDisplay {
                display_id: 0,
                bounds: Rect::new(-1440.0, -900.0, 1440.0, 900.0),
                pixel_width: 1440,
                pixel_height: 900,
            },
        ],
        excluded_window_count: 3,
        redaction_version: 2,
        l4_rules_version: Some("rules-2".into()),
    }
}

fn sample_completion() -> RecognitionCompletion {
    RecognitionCompletion {
        surface_id: id(103),
        text: SealedText {
            blocks: vec![block("Reading list", Some(UnitRect::new(0.05, 0.1, 0.5, 0.1)), Some(80), false)],
            ..SealedText::new(SealedTextState::Fresh, "")
        },
        image: Some(SealedImage::Encoded(fake_image("deferred", ImageRedactionState::NoneNeeded, 0))),
        l4_rules_version: Some("rules-2".into()),
        redaction_version: Some(2),
    }
}

fn images(batch: &SealedBatch) -> Images {
    wire::images(batch).map(|image| (image.sha256().to_owned(), image.data().clone())).collect()
}

/// 参照由 Swift 版写出、与 Go 的生成代码核对过。
#[test]
fn encoding_matches_the_recorded_reference_byte_for_byte() {
    let batch = sample_batch();
    let recorded = include_bytes!("fixtures/sealed-batch.binpb");
    assert_eq!(wire::encode_batch(&batch, "macos").encode_to_vec(), recorded);
    let decoded = hub::SealedBatch::decode_from_slice(recorded).unwrap();
    assert_eq!(wire::decode_batch(decoded, &images(&batch)), Ok(batch));

    let completion = sample_completion();
    let recorded = include_bytes!("fixtures/recognition-completion.binpb");
    assert_eq!(wire::encode_completion(&completion).encode_to_vec(), recorded);
    let picture = fake_image("deferred", ImageRedactionState::NoneNeeded, 0);
    let blobs = Images::from([(picture.sha256().to_owned(), picture.data().clone())]);
    let decoded = hub::RecognitionCompletion::decode_from_slice(recorded).unwrap();
    assert_eq!(wire::decode_completion(decoded, &blobs), Ok(completion));
}

#[test]
fn local_details_never_reach_the_wire() {
    let mut batch = sample_batch();
    let plain = wire::encode_batch(&batch, "macos");
    batch.surfaces[0].text.withheld = true;
    batch.surfaces[2].local = LocalOnly {
        raw_ref: Some("segment-canary#4".into()),
        deferral: Some(DeferredRecognition {
            reason: "backlog".into(),
            raw_ref: "segment-canary#4".into(),
            region: UnitRect::new(0.0, 0.0, 1.0, 1.0),
            visible_parts: Vec::new(),
            coverage: Rect::new(0.0, 0.0, 10.0, 10.0),
            same_as: None,
        }),
    };
    let encoded = wire::encode_batch(&batch, "macos");
    assert_eq!(encoded, plain);
    assert!(!String::from_utf8_lossy(&encoded.encode_to_vec()).contains("canary"));
}

#[test]
fn windows_applications_carry_their_own_platform() {
    let message = wire::encode_batch(&sample_batch(), "windows");
    let platforms: Vec<&str> =
        message.surfaces.iter().filter_map(|s| s.app.as_option()).map(|app| app.platform.as_str()).collect();
    assert_eq!(platforms, ["windows"; 3]);
    // 没有应用信息的面不带空壳。
    assert!(message.surfaces[3].app.is_unset());
}

/// Hub 据此认出"可以编辑的文字"（没发出的草稿）。macOS 的标准角色名自己就说明了，不重复填。
#[test]
fn editable_controls_are_recognisable_on_every_platform() {
    let mut batch = windows_like_batch();
    batch.surfaces[0].accessibility.blocks[1].platform_role = Some("AXTextField".into());
    batch.surfaces[0].accessibility.blocks[1].editable = Some(EditableRole::TextField);
    let message = wire::encode_batch(&batch, "windows");
    let accessibility = message.surfaces[0].accessibility.as_option().unwrap();
    let roles: Vec<_> =
        accessibility.blocks[..2].iter().map(|block| (block.platform_role.as_str(), block.role.as_str())).collect();
    assert_eq!(roles, [("UIA.Document", "text_area"), ("AXTextField", "")]);
    assert_eq!(accessibility.focus_role.as_deref(), Some("UIA.Edit"));
    assert_eq!(accessibility.focus_editable_role, "text_field");
    assert_eq!(wire::decode_batch(message, &images(&batch)), Ok(batch));
}

fn windows_like_batch() -> SealedBatch {
    let mut batch = sample_batch();
    let accessibility = &mut batch.surfaces[0].accessibility;
    accessibility.blocks[0].platform_role = Some("UIA.Document".into());
    accessibility.blocks[0].editable = Some(EditableRole::TextArea);
    accessibility.focus = Some(SealedFocus {
        platform_role: "UIA.Edit".into(),
        editable: Some(EditableRole::TextField),
        ordinal: Some(0),
    });
    batch
}

/// 时区名、角色、标题这些取值来自系统与各个应用，任何一个不合 Hub 的格式都会让整批被永久拒绝。
#[test]
fn odd_metadata_is_dropped_instead_of_costing_the_batch() {
    let mut batch = sample_batch();
    batch.time_zone = "China Standard Time".into();
    batch.idle_seconds = Some(-1.0);
    batch.key_idle_seconds = Some(f64::INFINITY);
    batch.trigger.detail = Some("界".repeat(4000));
    let first = &mut batch.surfaces[0];
    first.window_title = Some("题".repeat(5000));
    first.app_name = Some("n".repeat(5000));
    let window = first.window.as_mut().unwrap();
    window.frame.x = f64::NAN;
    window.visible_fraction = f64::NAN;
    first.text.blocks[0].bounds = Some(UnitRect::new(f64::NAN, 0.0, 1.0, 1.0));
    first.text.blocks[1].bounds = Some(UnitRect::new(0.0, 0.0, 9.0, 1.0));
    first.text.blocks[1].confidence = Some(200);
    first.accessibility.blocks[0].platform_role = Some("编辑 box".into());
    first.accessibility.focus = Some(SealedFocus { platform_role: String::new(), editable: None, ordinal: Some(3) });
    batch.surfaces[2].accessibility.reason = "not trusted".into();
    let message = wire::encode_batch(&batch, "windows");

    assert_eq!(message.time.as_option().unwrap().time_zone, "");
    assert_eq!((message.idle_seconds, message.key_idle_seconds), (None, None));
    assert_eq!(message.trigger.as_option().unwrap().detail.len(), 4095);
    let first = &message.surfaces[0];
    assert_eq!(first.window_title.as_ref().unwrap().len(), 8190);
    assert_eq!(first.app.as_option().unwrap().name.len(), 1024);
    let window = first.window.as_option().unwrap();
    assert!(window.frame.is_unset() && window.visible_fraction == 0.0);
    let text = first.text.as_option().unwrap();
    assert!(text.blocks.iter().all(|block| block.r#box.is_unset()) && !text.layout_complete);
    assert_eq!(text.blocks[1].confidence, Some(100));
    let accessibility = first.accessibility.as_option().unwrap();
    assert_eq!(accessibility.blocks[0].platform_role, "___box");
    assert_eq!((&accessibility.focus_role, accessibility.focus_ordinal), (&None, None));
    assert_eq!(message.surfaces[2].accessibility.as_option().unwrap().reason, "not_trusted");
}

#[test]
fn times_before_1970_keep_non_negative_nanos() {
    let mut batch = sample_batch();
    batch.wall_time = "1969-12-31T23:59:59.25Z".parse().unwrap();
    let message = wire::encode_batch(&batch, "macos");
    let time = message.time.as_option().unwrap().wall_time.as_option().unwrap();
    assert_eq!((time.seconds, time.nanos), (-1, 250_000_000));
    assert_eq!(wire::decode_batch(message, &images(&batch)).unwrap().wall_time, batch.wall_time);
}

#[test]
fn malformed_messages_are_rejected() {
    let blobs = images(&sample_batch());
    let decode = |change: &dyn Fn(&mut hub::SealedBatch)| {
        let mut message = wire::encode_batch(&sample_batch(), "macos");
        change(&mut message);
        wire::decode_batch(message, &blobs)
    };
    assert!(decode(&|_| {}).is_ok());
    assert!(decode(&|m| m.batch_id = "not-an-id".into()).is_err());
    assert!(decode(&|m| m.time.take().map_or((), drop)).is_err());
    assert!(decode(&|m| m.trigger.get_or_insert_default().kind = "teleport".into()).is_err());
    assert!(decode(&|m| m.surfaces[0].scope = 9.into()).is_err());
    assert!(decode(&|m| m.surfaces[0].text.get_or_insert_default().state = 0.into()).is_err());
    assert!(decode(&|m| m.surfaces[0].accessibility.get_or_insert_default().state = "maybe".into()).is_err());
    assert!(decode(&|m| m.surfaces[0].image.get_or_insert_default().redaction_state = "unknown".into()).is_err());
    assert!(decode(&|m| m.modality = 7.into()).is_err());
    // 引用的图像没有交给解码器：不当作没有图像。
    let message = wire::encode_batch(&sample_batch(), "macos");
    assert_eq!(wire::decode_batch(message, &Images::new()), Err(wire::InvalidMessage("image bytes")));

    // 将来的 Hub 新增的字段不影响解码；截断的输入不接受。
    let recorded = include_bytes!("fixtures/sealed-batch.binpb");
    let mut extended = recorded.to_vec();
    extended.extend([0x9a, 0x06, 0x02, b'h', b'i']);
    let message = hub::SealedBatch::decode_from_slice(&extended).unwrap();
    assert_eq!(wire::decode_batch(message, &blobs), Ok(sample_batch()));
    assert!(hub::SealedBatch::decode_from_slice(&recorded[..recorded.len() - 3]).is_err());
}

// MARK: 契约的每个字段

/// 有意不填的字段。沿用上一次的内容也总是内联：发件箱里的记录可能晚几天才到，那时 Hub 未必还有它引用的内容。
const UNFILLED: [(&str, &str); 2] =
    [("amai.v1.TextContent", "content_hash"), ("amai.v1.AccessibilityContent", "content_hash")];

/// 契约新增字段时失败：在 `wire` 里填上它（并让这里的批次带上非默认值），或在 `UNFILLED` 里写明为什么不填。
#[test]
fn every_contract_field_is_accounted_for() {
    let set = FileDescriptorSet::decode_from_slice(include_bytes!("../../contract/contract.binpb")).unwrap();
    let mut types = BTreeMap::new();
    for file in &set.file {
        collect(file.package.as_deref().unwrap_or_default(), &file.message_type, &mut types);
    }
    let mut filled: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    let mut batch = windows_like_batch();
    batch.skip_reason = Some("privacy".into());
    let encoded = wire::encode_batch(&batch, "windows").encode_to_vec();
    record_fields("amai.v1.SealedBatch", &encoded, &types, &mut filled);
    let encoded = wire::encode_completion(&sample_completion()).encode_to_vec();
    record_fields("amai.v1.RecognitionCompletion", &encoded, &types, &mut filled);
    assert!(filled.len() >= 14, "the walk stopped early: {:?}", filled.keys());

    let mut unaccounted = Vec::new();
    for (name, seen) in &filled {
        for field in types[name].field.iter().filter_map(|field| field.name.as_deref()) {
            let is_excused = UNFILLED.contains(&(name.as_str(), field));
            if seen.contains(field) == is_excused {
                unaccounted.push(format!("{name}.{field}"));
            }
        }
    }
    assert!(unaccounted.is_empty(), "fields the wire format does not account for: {unaccounted:?}");
}

fn collect<'a>(prefix: &str, messages: &'a [DescriptorProto], types: &mut BTreeMap<String, &'a DescriptorProto>) {
    for message in messages {
        let name = format!("{prefix}.{}", message.name.as_deref().unwrap_or_default());
        collect(&name, &message.nested_type, types);
        types.insert(name, message);
    }
}

/// 按描述符走一遍编码后的字节，记下每个消息类型出现过哪些字段。
fn record_fields(
    name: &str,
    mut bytes: &[u8],
    types: &BTreeMap<String, &DescriptorProto>,
    filled: &mut BTreeMap<String, BTreeSet<String>>,
) {
    let seen = filled.entry(name.to_owned()).or_default();
    let mut nested = Vec::new();
    while !bytes.is_empty() {
        let tag = varint(&mut bytes);
        let field = types[name].field.iter().find(|field| field.number.map(i64::from) == i64::try_from(tag >> 3).ok());
        let field = field.unwrap_or_else(|| panic!("{name} has no field {}", tag >> 3));
        seen.insert(field.name.clone().unwrap());
        let length = match tag & 7 {
            0 => {
                varint(&mut bytes);
                0
            }
            1 => 8,
            5 => 4,
            2 => usize::try_from(varint(&mut bytes)).unwrap(),
            other => panic!("unexpected wire type {other}"),
        };
        let (payload, rest) = bytes.split_at(length);
        bytes = rest;
        if field.r#type == Some(field_descriptor_proto::Type::TYPE_MESSAGE) {
            nested.push((field.type_name.as_deref().unwrap().trim_start_matches('.').to_owned(), payload));
        }
    }
    for (name, payload) in nested {
        record_fields(&name, payload, types, filled);
    }
}

fn varint(bytes: &mut &[u8]) -> u64 {
    let mut value = 0;
    for shift in (0..).step_by(7) {
        let byte = bytes[0];
        *bytes = &bytes[1..];
        value |= u64::from(byte & 0x7f) << shift;
        if byte & 0x80 == 0 {
            break;
        }
    }
    value
}
