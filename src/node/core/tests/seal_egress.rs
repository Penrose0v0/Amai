//! 外发检查：助手直接交给模型的文字与截图。

mod seal_fixtures;

use std::future::pending;
use std::path::Path;

use amai_node_core::capture::{OcrLine, OcrResult};
use amai_node_core::image::PixelImage;
use amai_node_core::platform::{RecognizeError, TextRecognizer};
use amai_node_core::rules::{L4_RULES_VERSION, redact};
use amai_node_core::seal::egress::{EgressContext, EgressGate, WITHHELD_LINE, screen_image};
use bytes::Bytes;
use futures::FutureExt;
use futures::future::BoxFuture;
use seal_fixtures::{SECRET, jpeg, line};
use serde_json::Value;

const VAULT: EgressContext<'_> =
    EgressContext { app_name: Some("1Password"), app_id: Some("com.1password.1password"), window_title: None };
const NOTES: EgressContext<'_> =
    EgressContext { app_name: Some("Notes"), app_id: Some("com.apple.Notes"), window_title: None };

fn spec(name: &str) -> String {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../hub/testdata/spec/agent").join(name);
    std::fs::read_to_string(&path).unwrap_or_else(|error| panic!("{}: {error}", path.display()))
}

fn screened(text: &str) -> String {
    EgressGate::default().screened(text, &EgressContext::default())
}

// MARK: 文字

#[test]
fn the_gate_agrees_with_the_hub_on_every_vector() {
    let mut withheld = 0;
    for vector in spec("egress.jsonl").lines().map(|line| serde_json::from_str::<Value>(line).unwrap()) {
        let text = vector["in"]["text"].as_str().unwrap();
        let (screen, data) = (&vector["out"]["screen"], &vector["out"]["data"]);
        let redacted = redact(text);
        assert_eq!(redacted.text, screen["text"].as_str().unwrap(), "{text:?}");
        assert_eq!(u64::from(redacted.count), screen["redactions"].as_u64().unwrap(), "{text:?}");
        let context = EgressContext { app_id: vector["in"]["bundleId"].as_str(), ..Default::default() };
        assert_eq!(EgressGate::default().screened(text, &context), data["text"].as_str().unwrap(), "{text:?}");
        withheld += u32::from(data["withheldLines"].as_u64().unwrap() > 0);
    }
    assert!(withheld > 500, "only {withheld} vectors withhold a line");
}

/// Hub 按这一行认出哪里被拦下。
#[test]
fn the_note_is_the_one_the_hub_uses() {
    let strings: Value = serde_json::from_str(&spec("strings.json")).unwrap();
    assert_eq!(strings["withheldLine"], WITHHELD_LINE);
    assert_eq!(EgressGate::default().rules_version(), L4_RULES_VERSION);
}

#[test]
fn only_the_lines_that_may_not_leave_are_replaced() {
    let text = "Meeting at 3pm\n密码：hunter2\nverification code 482913\nBuy milk\napi_key = abc\nDone";
    let checked = screened(text);
    // 相邻被拦下的行合并成一行说明；其余的行原样、原位保留。
    assert_eq!(checked, format!("Meeting at 3pm\n{WITHHELD_LINE}\nBuy milk\n{WITHHELD_LINE}\nDone"));
    assert_eq!(screened(&checked), checked);
    assert_eq!(screened("line one\n\nline three\n"), "line one\n\nline three\n");
    assert_eq!(screened(&format!("我的 key 是 {SECRET} 吗")), "我的 key 是 [已脱敏] 吗");
}

#[test]
fn everything_from_a_password_manager_is_withheld() {
    let gate = EgressGate::default();
    assert_eq!(gate.screened("Personal vault\nGitHub\nalice@example.com", &VAULT), WITHHELD_LINE);
    assert_eq!(gate.screened("", &VAULT), "");
    assert_eq!(gate.screened("Personal vault", &NOTES), "Personal vault");
}

#[test]
fn a_context_does_not_print_the_window_title() {
    let context = EgressContext { window_title: Some("机密"), ..NOTES };
    assert!(!format!("{context:?}").contains("机密"));
}

// MARK: 截图

/// 不看图像，给出事先定好的文字。
struct Fixed(Result<OcrResult, RecognizeError>);

impl TextRecognizer for Fixed {
    fn recognize(&self, _: Bytes) -> BoxFuture<'_, Result<OcrResult, RecognizeError>> {
        async { self.0.clone() }.boxed()
    }
}

fn reads(lines: Vec<OcrLine>) -> Fixed {
    Fixed(Ok(OcrResult { lines }))
}

fn screenshot() -> Bytes {
    jpeg(&PixelImage::filled(400, 300, [128, 128, 128]))
}

/// (x, y) 处的亮度。
fn level(jpeg: &Bytes, x: usize, y: usize) -> u8 {
    let mut decoder = zune_jpeg::JpegDecoder::new(zune_jpeg::zune_core::bytestream::ZCursor::new(jpeg));
    let pixels = decoder.decode().unwrap();
    pixels[(y * 400 + x) * 3]
}

async fn screen(jpeg: Bytes, recognizer: &dyn TextRecognizer, context: &EgressContext<'_>) -> Option<Bytes> {
    fn sendable<T: Send>(future: T) -> T {
        future
    }
    sendable(screen_image(&EgressGate::default(), jpeg, recognizer, context)).await
}

#[tokio::test]
async fn credential_and_l4_lines_are_blacked_out_and_the_rest_is_kept() {
    let recognizer = reads(vec![
        line("周五的会议改到三点", 0.1),
        line("密码：hunter2", 0.3),
        line(&format!("export KEY={SECRET}"), 0.5),
        line("记得带电脑", 0.7),
    ]);
    let checked = screen(screenshot(), &recognizer, &NOTES).await.unwrap();
    assert!(level(&checked, 200, 97) < 8 && level(&checked, 200, 157) < 8);
    for (x, y) in [(200, 37), (200, 217), (380, 290)] {
        assert!(level(&checked, x, y).abs_diff(128) < 8, "({x}, {y})");
    }
}

#[tokio::test]
async fn a_clean_screenshot_is_sent_as_it_is() {
    let input = screenshot();
    assert_eq!(screen(input.clone(), &reads(vec![line("周五的会议", 0.1)]), &NOTES).await, Some(input.clone()));
    // 画面上没有文字不算失败。
    assert_eq!(screen(input.clone(), &reads(Vec::new()), &EgressContext::default()).await, Some(input));
}

#[tokio::test]
async fn whatever_cannot_be_checked_is_not_sent() {
    let nothing = reads(Vec::new());
    // 密码管理器的窗口：整张不发，不管上面有什么。
    assert_eq!(screen(screenshot(), &nothing, &VAULT).await, None);
    let broken = Fixed(Err(RecognizeError("no model".into())));
    assert_eq!(screen(screenshot(), &broken, &NOTES).await, None);
    let unlocated = reads(vec![OcrLine { bounds: None, ..line("密码：hunter2", 0.3) }]);
    assert_eq!(screen(screenshot(), &unlocated, &NOTES).await, None);
    let outside = reads(vec![line("密码：hunter2", 1.3)]);
    assert_eq!(screen(screenshot(), &outside, &NOTES).await, None);
    for bytes in [Bytes::from_static(b"not a jpeg"), screenshot().slice(..400)] {
        assert_eq!(screen(bytes, &nothing, &NOTES).await, None);
    }
}

#[tokio::test(start_paused = true)]
async fn a_recognition_that_takes_too_long_is_not_waited_for() {
    struct Stuck;
    impl TextRecognizer for Stuck {
        fn recognize(&self, _: Bytes) -> BoxFuture<'_, Result<OcrResult, RecognizeError>> {
            pending().boxed()
        }
    }
    let started = tokio::time::Instant::now();
    assert_eq!(screen(screenshot(), &Stuck, &NOTES).await, None);
    assert_eq!(started.elapsed().as_secs(), 10);
}
