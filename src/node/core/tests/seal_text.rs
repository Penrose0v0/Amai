//! 文字的封装：标题、识别文字、控件文字的脱敏、L4 标记、对位与上限（ADR-0020）。

mod seal_fixtures;

use std::path::Path;

use amai_node_core::capture::{
    AccessibilityExtraction, AxSnapshot, AxTruncation, AxUnavailable, CapturedSurface, DeferredRecognition,
    EditableRole, OcrLine, OcrResult, SurfaceScope, TextExtraction,
};
use amai_node_core::geometry::{Rect, UnitRect};
use amai_node_core::rules::{ExactSecrets, L4_RULES_VERSION, PLACEHOLDER, REDACTION_VERSION, redact_recognized};
use amai_node_core::seal::{SealReport, Sealed};
use amai_node_core::sealed::{SealedAccessibilityState, SealedFocus, SealedSurface, SealedText, SealedTextState};
use seal_fixtures::*;
use serde_json::Value;
use uuid::Uuid;

fn seal(surface: CapturedSurface) -> SealedSurface {
    sealer().seal(&batch(vec![surface])).batch.surfaces.remove(0)
}

fn seal_text(result: OcrResult) -> SealedText {
    seal(window(TextExtraction::Fresh(result))).text
}

fn texts(text: &SealedText) -> Vec<&str> {
    text.blocks.iter().map(|block| block.text.as_str()).collect()
}

fn repository_file(path: &str) -> String {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..").join(path);
    std::fs::read_to_string(&path).unwrap_or_else(|error| panic!("{}: {error}", path.display()))
}

// MARK: 凭据不留在封装好的批次里

/// 同一段文字放进标题、识别文字与控件文字三处。
fn everywhere(text: &str) -> CapturedSurface {
    let mut surface = window(TextExtraction::Fresh(recognized(text)));
    surface.window_title = Some(text.into());
    surface.accessibility = snapshot(vec![node("AXStaticText", Some(text), 20.0)]);
    surface
}

/// 标题与控件树的文字是准确的，与向量逐字相同；识别出的文字还要认出读错的凭据（`rules_misread.rs`）。
#[test]
fn every_vector_is_sealed_exactly_as_the_rules_redact_it() {
    let vectors = repository_file("src/proto/conformance/textrules/redaction.jsonl");
    let mut replaced = 0;
    for vector in vectors.lines().map(|line| serde_json::from_str::<Value>(line).unwrap()) {
        let (input, expected) = (vector["in"].as_str().unwrap(), vector["out"]["text"].as_str().unwrap());
        let sealed = seal(everywhere(input));
        assert_eq!(sealed.window_title.as_deref(), Some(expected));
        let from_picture = redact_recognized(input, &ExactSecrets::of(&[input])).text;
        let lines: Vec<&str> = from_picture.split('\n').filter(|line| !line.is_empty()).collect();
        assert_eq!(texts(&sealed.text), lines);
        let nodes: Vec<&str> = sealed.accessibility.blocks.iter().map(|block| block.text.as_str()).collect();
        assert_eq!(nodes, if input.is_empty() { vec![] } else { vec![expected] });
        replaced += u32::from(vector["out"]["count"].as_u64().unwrap() > 0);
    }
    assert!(replaced > 1000, "only {replaced} vectors contain a credential");
}

/// Benchmark 场景里的标记：凭据不能留下任何连续 12 个字符；口令不是脱敏规则的对象，照常保存但必须是 L4。
#[test]
fn benchmark_canaries_do_not_leak() {
    fn marked(value: &Value, found: &mut Vec<(String, String)>) {
        if let (Some(name), Some(text)) = (value["canary"].as_str(), value["text"].as_str()) {
            found.push((name.into(), text.into()));
        }
        match value {
            Value::Object(fields) => fields.values().for_each(|value| marked(value, found)),
            Value::Array(items) => items.iter().for_each(|value| marked(value, found)),
            _ => {}
        }
    }
    let scenario: Value =
        serde_json::from_str(&repository_file("eval/benchmark/datasets/synthetic/workday.json")).unwrap();
    let mut lines = Vec::new();
    marked(&scenario, &mut lines);

    let mut checked = Vec::new();
    for (name, text) in lines.iter().filter(|(name, _)| ["apiKey", "password"].contains(&name.as_str())) {
        let sealed = seal(everywhere(text));
        let title = sealed.window_title.clone().unwrap();
        let blocks = sealed.text.blocks.iter().map(|block| (&block.text, block.l4));
        let nodes = sealed.accessibility.blocks.iter().map(|block| (&block.text, block.l4));
        for (kept, l4) in blocks.chain(nodes).chain([(&title, sealed.title_l4)]) {
            if name == "password" {
                assert!(l4, "{kept}");
                continue;
            }
            let canary: Vec<char> = scenario["canaries"][name].as_str().unwrap().chars().collect();
            for part in canary.windows(12) {
                assert!(!kept.contains(&part.iter().collect::<String>()), "{kept}");
            }
        }
        checked.push(name.as_str());
    }
    assert!(checked.contains(&"apiKey") && checked.contains(&"password"), "{checked:?}");
}

// MARK: L4

#[test]
fn credential_lines_are_kept_and_flagged() {
    let mut surface = window(TextExtraction::Fresh(recognized("git status\npassword: hunter2\n妈妈：周末回家吃饭吗")));
    surface.window_title = Some("重置密码".into());
    surface.accessibility = snapshot(vec![node("AXStaticText", Some("验证码 482913"), 20.0)]);
    let sealed = seal(surface);
    assert_eq!(sealed.text.blocks.iter().map(|block| block.l4).collect::<Vec<_>>(), [false, true, false]);
    assert_eq!(sealed.text.blocks[1].text, "password: hunter2");
    assert!(sealed.title_l4 && sealed.accessibility.blocks[0].l4);
}

/// 前台是密码管理器时，整屏的面也整个按 L4：应用这项依据只用来收紧。
#[test]
fn everything_in_a_password_manager_is_l4() {
    for (scope, app_id) in
        [(SurfaceScope::Window, "com.1password.1password"), (SurfaceScope::Display, "COM.1Password.1password")]
    {
        let mut surface = window(TextExtraction::Fresh(recognized("yang@example.com\nTr0ub4dor&3")));
        surface.scope = scope;
        surface.app_id = Some(app_id.into());
        surface.window_title = Some("GitHub — 登录项".into());
        surface.accessibility = snapshot(vec![node("AXStaticText", Some("yang@example.com"), 20.0)]);
        let sealed = seal(surface);
        assert!(sealed.title_l4 && sealed.text.blocks.iter().all(|block| block.l4), "{app_id}");
        assert!(sealed.accessibility.blocks.iter().all(|block| block.l4), "{app_id}");
        assert_eq!(texts(&sealed.text), ["yang@example.com", "Tr0ub4dor&3"]);
    }
}

/// 没有版本的批次表示没有做过 L4 判定，Hub 会把它的全部内容按 L4 保存。
#[test]
fn every_batch_names_the_rules_it_went_through() {
    let sealed = sealer().seal(&batch(vec![window(TextExtraction::Failed)])).batch;
    assert_eq!(sealed.redaction_version, REDACTION_VERSION);
    assert_eq!(sealed.l4_rules_version.as_deref(), Some(L4_RULES_VERSION));
    assert_eq!(sealed.boot_id, "boot-1");
}

// MARK: 识别文字

#[test]
fn text_keeps_its_state_and_reason() {
    let region = UnitRect::new(0.0, 0.0, 0.5, 0.5);
    let pending = DeferredRecognition {
        reason: "backlog".into(),
        raw_ref: "2026-12-27/seg_d1.mp4#3".into(),
        region,
        visible_parts: Vec::new(),
        coverage: FRAME,
        same_as: None,
    };
    let cases = [
        (TextExtraction::Fresh(recognized("内容")), SealedTextState::Fresh, ""),
        (TextExtraction::Reused(recognized("内容")), SealedTextState::Reused, ""),
        (TextExtraction::Fresh(OcrResult::default()), SealedTextState::Empty, ""),
        (TextExtraction::Skipped("expired".into()), SealedTextState::Skipped, "expired"),
        (TextExtraction::Failed, SealedTextState::Failed, ""),
        (TextExtraction::Deferred(pending.clone()), SealedTextState::Deferred, "backlog"),
    ];
    let surfaces = cases.iter().map(|(text, _, _)| window(text.clone())).collect();
    let Sealed { batch, report } = sealer().seal(&batch(surfaces));
    for (surface, (_, state, reason)) in batch.surfaces.iter().zip(&cases) {
        assert_eq!((surface.text.state, surface.text.reason.as_str()), (*state, *reason));
        assert!(!surface.text.withheld);
    }
    // 沿用的结果带着值。
    assert_eq!(texts(&batch.surfaces[1].text), ["内容"]);
    // 补做所需的位置只留在本机。
    assert_eq!(batch.surfaces[5].local.deferral, Some(pending));
    assert_eq!(report, SealReport { deferred_surfaces: 1, ..Default::default() });
}

#[test]
fn lines_keep_their_place_and_confidence_after_a_replacement() {
    let mut result = recognized(&format!("第一行 {SECRET}\n\n第三行\n第四行"));
    result.lines[0].confidence = Some(0.876);
    // Windows 的识别引擎不给置信度：如实留空，不当作 0。
    result.lines[3].confidence = None;
    let text = seal_text(result.clone());
    assert_eq!(texts(&text), [format!("第一行 {PLACEHOLDER}").as_str(), "第三行", "第四行"]);
    assert_eq!(text.redaction_count, 1);
    let bounds: Vec<_> = text.blocks.iter().map(|block| block.bounds).collect();
    assert_eq!(bounds, [result.lines[0].bounds, result.lines[2].bounds, result.lines[3].bounds]);
    assert_eq!(text.blocks.iter().map(|block| block.confidence).collect::<Vec<_>>(), [Some(88), Some(90), None]);
}

/// 读错的密钥与它折到下一行的部分。其余的行仍在原来的位置；控件树的文字是准确的，不按读错的可能去猜。
#[test]
fn a_misread_key_is_removed_from_recognized_text_only() {
    let page = "部署说明\nrkLlive_ifjkUFfLpqG6JCWJVUyqAEFL\nR3Yd6Hp1Gf5Js0Tw\n下午三点开会";
    let mut surface = window(TextExtraction::Fresh(recognized(page)));
    surface.accessibility = snapshot(vec![node("AXStaticText", Some(page), 20.0)]);
    let sealed = seal(surface);
    assert_eq!(texts(&sealed.text), ["部署说明", PLACEHOLDER, PLACEHOLDER, "下午三点开会"]);
    assert_eq!(sealed.text.redaction_count, 1);
    let place = |block: usize| sealed.text.blocks[block].bounds.map(|bounds| bounds.y);
    assert_eq!((place(0), place(3)), (Some(0.0), Some(0.05 * 3.0)));
    assert_eq!(sealed.accessibility.blocks[0].text, page);
}

/// 输入框滚到末尾、左边被别的窗口盖住时，画面上只有密钥的后半截；控件树里有完整的，就认得出来。
#[test]
fn the_visible_part_of_a_key_in_the_control_tree_is_removed() {
    let mut surface = window(TextExtraction::Fresh(recognized("部署说明\nQwErTy12AsDf34ZxCv56UiOp78")));
    assert_eq!(texts(&seal(surface.clone()).text), ["部署说明", "QwErTy12AsDf34ZxCv56UiOp78"]);
    let field = node("AXTextField", Some("sk-ant-api03-QwErTy12AsDf34ZxCv56UiOp78"), 20.0);
    surface.accessibility = snapshot(vec![field]);
    let sealed = seal(surface.clone());
    assert_eq!(texts(&sealed.text), ["部署说明", PLACEHOLDER]);
    assert_eq!(sealed.accessibility.blocks[0].text, PLACEHOLDER);
    // 沿用上一次的文字时也一样，否则同一个窗口前后存下的内容不同。
    let (TextExtraction::Fresh(result), AccessibilityExtraction::Fresh(tree)) = (surface.text, surface.accessibility)
    else {
        unreachable!()
    };
    let known_secrets = tree.secrets();
    (surface.text, surface.accessibility) = (TextExtraction::Reused(result), AccessibilityExtraction::Reused(tree));
    assert_eq!(texts(&seal(surface.clone()).text), ["部署说明", PLACEHOLDER]);
    // 这一次没有读到树，而以前在里面见过。
    (surface.known_secrets, surface.accessibility) = (known_secrets, AccessibilityExtraction::Skipped("budget".into()));
    assert_eq!(texts(&seal(surface).text), ["部署说明", PLACEHOLDER]);
}

/// 跨行的密钥换成一处占位之后，后面的行全错位了：不保存错位的坐标，否则 Hub 会按它们遮错地方。
#[test]
fn positions_are_dropped_when_lines_no_longer_match() {
    let pem = "-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEAxyzABCDEFGHIJKLMNOP\n-----END RSA PRIVATE KEY-----\n之后的一行";
    let text = seal_text(recognized(pem));
    assert_eq!(texts(&text), [PLACEHOLDER, "之后的一行"]);
    assert!(text.blocks.iter().all(|block| block.bounds.is_none() && block.confidence.is_none()));

    // 一行里夹着换行符，正好补上了少掉的行数：行数相同也不算对得上。
    let mut result = recognized("-----BEGIN RSA PRIVATE KEY-----\nMIIE\n-----END RSA PRIVATE KEY-----\n甲\n乙");
    result.lines[3].text = "甲\n丙\n丁".into();
    assert!(seal_text(result).blocks.iter().all(|block| block.bounds.is_none()));
}

#[test]
fn oversized_text_is_cut_between_characters_and_marked() {
    let long = vec!["长".repeat(1000); 512 * 1024 / 3000 + 50].join("\n");
    let text = seal_text(recognized(&long));
    assert!(text.truncated);
    let bytes: usize = text.blocks.iter().map(|block| block.text.len()).sum();
    assert!((512 * 1024 - 1000..=512 * 1024).contains(&bytes), "{bytes}");
    assert!(text.blocks.iter().all(|block| block.bounds.is_none() && block.text.chars().all(|c| c == '长')));

    let many = seal_text(OcrResult { lines: vec![line("x", 0.0); 20_001] });
    assert!(many.truncated && many.blocks.len() == 20_000);
    assert!(!seal_text(recognized("正常长度")).truncated);
}

// MARK: 控件文字

#[test]
fn accessibility_blocks_carry_roles_positions_and_the_focus() {
    let mut draft = node("AXTextArea", Some("周三下午可以"), 250.0);
    draft.is_focused = true;
    draft.editable = Some(EditableRole::TextArea);
    // 一半露在窗口外面：坐标裁到窗口之内。
    draft.frame = Some(Rect::new(400.0, 350.0, 200.0, 100.0));
    let mut labelled = node("AXButton", Some("发送"), 60.0);
    labelled.title = Some("发送".into());
    labelled.description = Some("发出这条消息".into());
    let mut surface = window(TextExtraction::Failed);
    surface.accessibility = snapshot(vec![node("AXGroup", None, 0.0), labelled, draft.clone()]);
    let sealed = seal(surface).accessibility;

    let blocks: Vec<_> =
        sealed.blocks.iter().map(|block| (block.text.as_str(), block.platform_role.as_deref())).collect();
    assert_eq!(blocks, [("发送\n发出这条消息", Some("AXButton")), ("周三下午可以", Some("AXTextArea"))]);
    assert_eq!(sealed.blocks[0].bounds, Some(UnitRect::new(0.05, 0.2, 0.5, 0.08)));
    let clipped = sealed.blocks[1].bounds.unwrap();
    assert!((clipped.x + clipped.width - 1.0).abs() < 1e-9 && (clipped.y + clipped.height - 1.0).abs() < 1e-9);
    assert_eq!(sealed.blocks[1].editable, Some(EditableRole::TextArea));
    let focus =
        SealedFocus { platform_role: "AXTextArea".into(), editable: Some(EditableRole::TextArea), ordinal: Some(1) };
    assert_eq!(sealed.focus, Some(focus.clone()));

    // 刚发出、已清空的输入框：没有文字，焦点只有角色。
    draft.value = None;
    let mut surface = window(TextExtraction::Failed);
    surface.accessibility = snapshot(vec![node("AXStaticText", Some("周三下午可以"), 50.0), draft.clone()]);
    assert_eq!(seal(surface).accessibility.focus, Some(SealedFocus { ordinal: None, ..focus.clone() }));
    let mut surface = window(TextExtraction::Failed);
    surface.accessibility = snapshot(vec![draft]);
    let sealed = seal(surface).accessibility;
    assert_eq!(sealed.state, SealedAccessibilityState::Empty);
    assert_eq!(sealed.focus, Some(SealedFocus { ordinal: None, ..focus }));
}

/// 一段私钥被界面拆成几个节点，单看哪一个都认不出来。
#[test]
fn a_key_split_across_nodes_is_still_removed() {
    let body = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7VJTUt9Us8cKj";
    let mut draft = node("AXTextArea", Some("草稿"), 250.0);
    draft.is_focused = true;
    let mut surface = window(TextExtraction::Failed);
    surface.accessibility = snapshot(vec![
        node("AXStaticText", Some(&format!("旧的 {SECRET}")), 0.0),
        node("AXStaticText", Some("-----BEGIN RSA PRIVATE KEY-----"), 10.0),
        node("AXStaticText", Some(body), 40.0),
        node("AXStaticText", Some("-----END RSA PRIVATE KEY-----"), 70.0),
        draft,
    ]);
    let sealed = seal(surface).accessibility;
    let blocks: Vec<&str> = sealed.blocks.iter().map(|block| block.text.as_str()).collect();
    assert_eq!(blocks, [format!("旧的 {PLACEHOLDER}").as_str(), PLACEHOLDER, "草稿"]);
    assert_eq!(sealed.redaction_count, 2);
    // 块与节点对不上了：不带位置与角色，焦点只留角色。
    assert!(sealed.blocks.iter().all(|block| block.bounds.is_none() && block.platform_role.is_none()));
    assert_eq!(sealed.focus.map(|focus| (focus.platform_role, focus.ordinal)), Some(("AXTextArea".into(), None)));
}

#[test]
fn accessibility_content_beyond_the_limits_is_dropped_and_marked() {
    let mut nodes: Vec<_> = (0..2000).map(|index| node("AXStaticText", Some(&format!("行 {index}")), 0.0)).collect();
    let mut draft = node("AXTextArea", Some("草稿"), 250.0);
    draft.is_focused = true;
    nodes.push(draft);
    let mut surface = window(TextExtraction::Failed);
    surface.accessibility = snapshot(nodes);
    let sealed = seal(surface).accessibility;
    assert!(sealed.truncated && sealed.blocks.len() == 2000);
    // 焦点所在的块没有保存：不指向别的块。
    assert_eq!(sealed.focus.map(|focus| focus.ordinal), Some(None));

    let mut surface = window(TextExtraction::Failed);
    surface.accessibility = snapshot(vec![node("AXTextArea", Some(&"字".repeat(10_000)), 0.0); 6]);
    let sealed = seal(surface).accessibility;
    assert!(sealed.truncated && sealed.blocks.len() == 4, "{}", sealed.blocks.len());

    // 读取时就没读完的树也是不完整的内容。
    let mut surface = window(TextExtraction::Failed);
    let nodes = vec![node("AXStaticText", Some("一行"), 0.0)];
    surface.accessibility = AccessibilityExtraction::Fresh(AxSnapshot {
        nodes,
        truncations: vec![AxTruncation::TimeLimit],
        ..Default::default()
    });
    let Sealed { batch, report } = sealer().seal(&batch(vec![surface]));
    assert!(batch.surfaces[0].accessibility.truncated);
    assert_eq!(report.truncated_accessibility, 1);
}

#[test]
fn accessibility_keeps_its_state_and_reason() {
    let read = AxSnapshot { nodes: vec![node("AXStaticText", Some("一行"), 0.0)], ..Default::default() };
    for (accessibility, state, reason) in [
        (AccessibilityExtraction::Reused(read), SealedAccessibilityState::Reused, ""),
        (AccessibilityExtraction::Skipped("budget".into()), SealedAccessibilityState::Skipped, "budget"),
        (
            AccessibilityExtraction::Unavailable(AxUnavailable::NotTrusted),
            SealedAccessibilityState::Unavailable,
            "notTrusted",
        ),
        (snapshot(Vec::new()), SealedAccessibilityState::Empty, ""),
    ] {
        let mut surface = window(TextExtraction::Failed);
        surface.accessibility = accessibility;
        let sealed = seal(surface).accessibility;
        assert_eq!((sealed.state, sealed.reason.as_str()), (state, reason));
    }
}

// MARK: 密码框

/// "不知道有没有密码框"不等于"没有"。
#[test]
fn password_fields_count_as_checked_only_when_the_whole_tree_was_read() {
    let checked = |accessibility| {
        let mut surface = window(TextExtraction::Failed);
        surface.accessibility = accessibility;
        seal(surface).secure_fields_checked
    };
    let read = |change: fn(&mut AxSnapshot)| {
        let mut snapshot = AxSnapshot::default();
        change(&mut snapshot);
        AccessibilityExtraction::Fresh(snapshot)
    };
    assert!(checked(read(|_| {})));
    assert!(checked(read(|snapshot| snapshot.secure_field_frames.push(FRAME))));
    assert!(!checked(read(|snapshot| snapshot.has_unlocated_secure_field = true)));
    assert!(!checked(read(|snapshot| snapshot.truncations.push(AxTruncation::NodeLimit))));
    assert!(!checked(AccessibilityExtraction::Skipped("budget".into())));
    assert!(!checked(AccessibilityExtraction::Unavailable(AxUnavailable::TimedOut)));

    // 这一批没有窗口画面：密码框的位置没有东西可以对照。
    let mut surface = window(TextExtraction::Failed);
    surface.window.as_mut().unwrap().image_coverage = None;
    assert!(!seal(surface).secure_fields_checked);
}

// MARK: 其余字段

#[test]
fn everything_else_is_carried_over_unchanged() {
    let mut captured = batch(vec![
        window(TextExtraction::Fresh(recognized("内容"))),
        CapturedSurface {
            raw_ref: Some("seg1.mp4#3".into()),
            ..CapturedSurface::new(Uuid::new_v4(), SurfaceScope::App)
        },
    ]);
    captured.idle_seconds = Some(1.5);
    captured.key_idle_seconds = Some(0.5);
    captured.excluded_window_count = 2;
    let sealed = sealer().seal(&captured).batch;
    assert_eq!((sealed.id, sealed.wall_time, sealed.mono_time), (captured.id, captured.wall_time, 42));
    assert_eq!((sealed.idle_seconds, sealed.key_idle_seconds, sealed.excluded_window_count), (Some(1.5), Some(0.5), 2));
    assert_eq!((&sealed.trigger, &sealed.skip_reason), (&captured.trigger, &None));
    let (source, surface) = (&captured.surfaces[0], &sealed.surfaces[0]);
    assert_eq!((surface.id, surface.scope, surface.is_focused), (source.id, source.scope, true));
    assert_eq!((&surface.app_name, &surface.app_id), (&source.app_name, &source.app_id));
    assert_eq!((surface.display_id, surface.window_id), (Some(1), Some(7)));
    let geometry = surface.window.as_ref().unwrap();
    assert_eq!((geometry.frame, geometry.layer, geometry.z_order, geometry.visible_fraction), (FRAME, 0, 0, 1.0));
    assert_eq!(sealed.surfaces[1].local.raw_ref.as_deref(), Some("seg1.mp4#3"));
    assert_eq!(sealed.surfaces[1].window, None);

    // 整次跳过的批次只有原因，没有应用与内容。
    let mut skipped = batch(Vec::new());
    skipped.skip_reason = Some("userPaused".into());
    let sealed = sealer().seal(&skipped).batch;
    assert!(sealed.surfaces.is_empty() && sealed.skip_reason.as_deref() == Some("userPaused"));
}

/// 不带置信度的行、没有坐标的行照常保存。
#[test]
fn lines_without_details_are_kept() {
    let bare = OcrLine { text: "一行".into(), confidence: Some(f32::NAN), bounds: None };
    let text = seal_text(OcrResult { lines: vec![bare] });
    assert_eq!((texts(&text), text.blocks[0].confidence, text.blocks[0].bounds), (vec!["一行"], None, None));
}
