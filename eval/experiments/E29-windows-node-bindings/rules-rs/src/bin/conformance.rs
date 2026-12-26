//! 用法：conformance <redaction.jsonl>。逐条比对脱敏文字、替换次数与 L4 判定（不比对 mask），再测一屏文字的耗时。
use std::time::Instant;
fn main() {
    let path = std::env::args().nth(1).unwrap();
    let data = std::fs::read_to_string(path).unwrap();
    let (mut n, mut bad) = (0, 0);
    let mut inputs = vec![];
    for line in data.lines() {
        let v: serde_json::Value = serde_json::from_str(line).unwrap();
        let input = v["in"].as_str().unwrap().to_string();
        let o = &v["out"];
        let (text, count) = rules_rs::redact(&input);
        let l4 = rules_rs::is_credential_text(o["text"].as_str().unwrap());
        n += 1;
        if text != o["text"].as_str().unwrap() || count as u64 != o["count"].as_u64().unwrap() || l4 != o["l4"].as_bool().unwrap() {
            bad += 1;
            if bad <= 5 { println!("DIFF in={input:?}\n want={o}\n got={text:?} {count} {l4}"); }
        }
        inputs.push(input);
    }
    println!("vectors={n} bad={bad}");
    let screen: String = inputs.iter().filter(|s| s.len() < 200).take(400).cloned().collect::<Vec<_>>().join("\n");
    let t = Instant::now();
    for _ in 0..50 { std::hint::black_box(rules_rs::redact(&screen)); }
    println!("screen_bytes={} redact_ms={:.3}", screen.len(), t.elapsed().as_secs_f64() * 1000.0 / 50.0);
}
