//! 脱敏与 L4 规则的一致性向量：Swift、Go、Rust 读同一份文件。

use std::path::PathBuf;

use amai_node_core::rules::{PLACEHOLDER, is_credential_text, lines_to_mask, redact};
use serde::Deserialize;

#[derive(Deserialize)]
struct Vector {
    #[serde(rename = "in")]
    input: String,
    out: Expected,
}

#[derive(Deserialize)]
struct Expected {
    text: String,
    count: u32,
    /// 对脱敏之后的文字做的 L4 判定。
    l4: bool,
    /// 按 `\n` 拆行之后，图像上要涂黑的行。
    mask: Vec<usize>,
}

fn vectors() -> Vec<Vector> {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../proto/conformance/textrules/redaction.jsonl");
    let file = std::fs::read_to_string(&path).unwrap_or_else(|error| panic!("{}: {error}", path.display()));
    file.lines().map(|line| serde_json::from_str(line).unwrap()).collect()
}

#[test]
fn every_vector_matches() {
    let vectors = vectors();
    assert!(vectors.len() > 20_000, "only {} vectors", vectors.len());
    let mut differences = Vec::new();
    for (index, Vector { input, out }) in vectors.iter().enumerate() {
        let actual = redact(input);
        if actual.text != out.text || actual.count != out.count {
            differences.push(format!(
                "line {}: redact {input:?}\n  expected {:?} ×{}\n  actual   {:?} ×{}",
                index + 1,
                out.text,
                out.count,
                actual.text,
                actual.count
            ));
        }
        if is_credential_text(&actual.text) != out.l4 {
            differences.push(format!("line {}: l4 {:?}, expected {}", index + 1, actual.text, out.l4));
        }
        let lines: Vec<&str> = input.split('\n').collect();
        let mask: Vec<usize> = lines_to_mask(&lines).into_iter().collect();
        if mask != out.mask {
            differences.push(format!(
                "line {}: mask {input:?}\n  expected {:?}\n  actual   {mask:?}",
                index + 1,
                out.mask
            ));
        }
    }
    let shown = differences.iter().take(20).map(String::as_str).collect::<Vec<_>>().join("\n");
    assert!(differences.is_empty(), "{} differences\n{shown}", differences.len());
}

/// 封装按整段脱敏、再拆成行；Hub 收到的是行，拼起来复检一遍。脱敏过的文字再脱敏一次不能再变，否则 Hub 会当成设备漏了脱敏。
#[test]
fn redacting_twice_changes_nothing() {
    for (index, Vector { input, .. }) in vectors().iter().enumerate() {
        let once = redact(input).text.into_owned();
        assert_eq!(redact(&once).text, once, "line {}", index + 1);
    }
}

#[test]
fn unchanged_text_is_borrowed() {
    let text = "周三下午和设计组对齐了首页改版的时间，预算 1200 元。";
    let result = redact(text);
    assert!(matches!(result.text, std::borrow::Cow::Borrowed(_)));
    assert_eq!(result.count, 0);
    assert_eq!(redact(&format!("{text}\nghp_abcdefghijklmnopqrstuvwxyz012345")).text, format!("{text}\n{PLACEHOLDER}"));
}
