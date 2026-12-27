//! 文字的封装：识别出的文字，与控件树里的文字。

use crate::capture::{AxNode, AxSnapshot, CapturedSurface, OcrLine, OcrResult};
use crate::geometry::{Rect, UnitRect};
use crate::rules::{ExactSecrets, PrivacyRules, guarded};
use crate::sealed::{
    SealedAccessibility, SealedAccessibilityBlock, SealedAccessibilityState, SealedFocus, SealedText, SealedTextBlock,
    SealedTextState,
};

/// 存储上限，与 Hub 接受的上限相同（超过的整批会被永久拒绝）。只为防止个别异常内容撑大数据库，超出时如实标记截断。
const MAX_TEXT_BYTES: usize = 512 * 1024;
const MAX_TEXT_BLOCKS: usize = 20_000;
/// 控件树给出的文字明显多于屏幕上看得到的（E3：1.2–3.7 倍），而块是数据库里行数最多的表，所以上限低得多。
const MAX_AX_TEXT_BYTES: usize = 128 * 1024;
const MAX_AX_BLOCKS: usize = 2_000;

/// 这个窗口的控件树里有的、以前有过的凭据，用来认出识别文字里它们残缺的部分；元素的次序与这一次的控件树相同。`None`：
/// 没有找成，识别出的内容不能保存。
pub(super) fn exact_secrets(surface: &CapturedSurface) -> Option<ExactSecrets> {
    let mut exact = match surface.accessibility.snapshot() {
        Some(tree) => guarded(|| tree.secrets())?,
        None => ExactSecrets::default(),
    };
    exact.include(&surface.known_secrets);
    Some(exact)
}

/// 识别出的文字：一行一个块。`app_id` 是内容所属的应用，`exact` 是同一个窗口的控件树里的凭据。
pub(super) fn seal_text(
    rules: &PrivacyRules,
    app_id: Option<&str>,
    state: SealedTextState,
    result: &OcrResult,
    exact: &ExactSecrets,
) -> SealedText {
    // 整段一起脱敏：跨行的密钥（PEM 私钥）只有连起来才认得出。
    let whole = result.text();
    let Some(redacted) = rules.redact_recognized(&whole, exact) else { return withheld_text() };
    let kept = clip(&redacted.text, MAX_TEXT_BYTES);
    let mut truncated = kept.len() < redacted.text.len();
    // 跨行的密钥换成一处占位之后，行就对不上原来的了。不猜哪一行对哪一行，整段都不带位置。
    let line_count = |text: &str| text.split('\n').count();
    let aligned = line_count(kept) == result.lines.len() && line_count(&whole) == result.lines.len();

    let mut blocks = Vec::with_capacity(result.lines.len().min(MAX_TEXT_BLOCKS));
    for (index, line) in kept.split('\n').enumerate().filter(|(_, line)| !line.is_empty()) {
        if blocks.len() == MAX_TEXT_BLOCKS {
            truncated = true;
            break;
        }
        let source = if aligned { result.lines.get(index) } else { None };
        blocks.push(SealedTextBlock {
            text: line.to_owned(),
            bounds: source.and_then(|line| line.bounds),
            confidence: source.and_then(percentage),
            l4: rules.is_prohibited(line, app_id),
        });
    }
    let state = if blocks.is_empty() { SealedTextState::Empty } else { state };
    SealedText { blocks, redaction_count: redacted.count, truncated, ..SealedText::new(state, "") }
}

/// 检查没有做成，不能保存的文字。
pub(super) fn withheld_text() -> SealedText {
    SealedText { withheld: true, ..SealedText::new(SealedTextState::Failed, "") }
}

fn percentage(line: &OcrLine) -> Option<u8> {
    let confidence = line.confidence.filter(|value| value.is_finite())?;
    Some((confidence * 100.0).round().clamp(0.0, 100.0) as u8)
}

/// 控件树里的文字：每个带文字的节点一个块，坐标相对窗口的完整范围。密码框没有文字，不产生块。
pub(super) fn seal_accessibility(
    rules: &PrivacyRules,
    app_id: Option<&str>,
    state: SealedAccessibilityState,
    snapshot: &AxSnapshot,
    window: Option<&Rect>,
) -> SealedAccessibility {
    let entries: Vec<(&AxNode, String)> = snapshot
        .nodes
        .iter()
        .map(|node| (node, node.texts().join("\n")))
        .filter(|(_, text)| !text.is_empty())
        .collect();
    let mut focus = snapshot.nodes.iter().find(|node| node.is_focused).map(|focused| SealedFocus {
        platform_role: focused.platform_role.clone(),
        editable: focused.editable,
        ordinal: entries
            .iter()
            .position(|(node, _)| node.is_focused && node.platform_role == focused.platform_role)
            .and_then(|index| u32::try_from(index).ok()),
    });
    if entries.is_empty() {
        // 空的输入框没有文字，但仍然有焦点。
        return SealedAccessibility { focus, ..SealedAccessibility::new(SealedAccessibilityState::Empty, "") };
    }
    let Some(RedactedNodes { mut blocks, redaction_count, aligned }) = redact_nodes(rules, &entries, window) else {
        return SealedAccessibility::new(SealedAccessibilityState::Failed, "");
    };
    for block in &mut blocks {
        block.l4 = rules.is_prohibited(&block.text, app_id);
    }
    let overflowed = keep_what_fits(&mut blocks);
    if let Some(focus) = &mut focus {
        focus.ordinal = focus.ordinal.filter(|&ordinal| aligned && (ordinal as usize) < blocks.len());
    }
    // 读取时就没读完的树，同样是不完整的内容。
    let truncated = overflowed || snapshot.is_truncated();
    SealedAccessibility { blocks, redaction_count, truncated, focus, ..SealedAccessibility::new(state, "") }
}

struct RedactedNodes {
    blocks: Vec<SealedAccessibilityBlock>,
    redaction_count: u32,
    /// 块与 `entries` 一一对应。
    aligned: bool,
}

/// 逐个节点脱敏，再对整段做一遍：一段密钥被界面拆进几个节点时，只有连起来才认得出。
///
/// 两遍的结果不同就以整段的为准，这时块与节点对不上，不带位置与角色。任何一步没做成都没有结果。
fn redact_nodes(rules: &PrivacyRules, entries: &[(&AxNode, String)], window: Option<&Rect>) -> Option<RedactedNodes> {
    let separate = entries.iter().map(|(_, text)| rules.redact(text)).collect::<Option<Vec<_>>>()?;
    let whole = entries.iter().map(|(_, text)| text.as_str()).collect::<Vec<_>>().join("\n");
    let whole = rules.redact(&whole)?;
    let separate_count = separate.iter().map(|node| node.count).sum();

    if separate.iter().map(|node| node.text.as_ref()).collect::<Vec<_>>().join("\n") == whole.text {
        let blocks = entries.iter().zip(separate).map(|((node, _), redacted)| SealedAccessibilityBlock {
            text: redacted.text.into_owned(),
            bounds: node
                .frame
                .zip(window)
                .and_then(|(frame, window)| UnitRect::of(&frame, window))
                .map(|bounds| bounds.clamped()),
            platform_role: Some(node.platform_role.clone()),
            editable: node.editable,
            l4: false,
        });
        return Some(RedactedNodes { blocks: blocks.collect(), redaction_count: separate_count, aligned: true });
    }

    let mut blocks = Vec::new();
    for line in whole.text.split('\n').filter(|line| !line.is_empty()) {
        // 整段里认不出、单独一行才认得出的也要换掉：两种做法取并集。
        let text = rules.redact(line)?.text.into_owned();
        blocks.push(SealedAccessibilityBlock { text, bounds: None, platform_role: None, editable: None, l4: false });
    }
    Some(RedactedNodes { blocks, redaction_count: whole.count.max(separate_count), aligned: false })
}

/// 按文档顺序保留上限之内的部分。返回有没有放不下的。
fn keep_what_fits(blocks: &mut Vec<SealedAccessibilityBlock>) -> bool {
    let mut bytes = 0;
    let fitting = blocks.iter().take(MAX_AX_BLOCKS).take_while(|block| {
        bytes += block.text.len();
        bytes <= MAX_AX_TEXT_BYTES
    });
    let kept = fitting.count();
    let overflowed = kept < blocks.len();
    blocks.truncate(kept);
    overflowed
}

/// 截到不超过 `max` 字节，不切开一个字符。
fn clip(text: &str, max: usize) -> &str {
    if text.len() <= max {
        return text;
    }
    let end = (0..=max).rev().find(|&at| text.is_char_boundary(at)).unwrap_or(0);
    &text[..end]
}
