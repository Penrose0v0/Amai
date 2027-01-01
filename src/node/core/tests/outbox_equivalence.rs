//! 对照：一份合成的采集流经封装、发件箱与真实的 Hub，写进主数据库的每一行都与 Swift 版的相同。没有设置 `AMAI_HUB_BIN` 时跳过。
//!
//! 参照（`fixtures/ingest-equivalence.json.gz`）与 Swift 版自己的对照用的是同一份：主数据库按表投影成与自增主键无关的行，
//! 冻结在 Swift 版还在一个进程里直接入库的时候。允许的差异只有：
//!
//! - 图像的像素与编码：两边的 JPEG 解码器不同，像素不会逐位相同。尺寸、遮挡了几处、哪些面共用一张仍然比较。有一张多遮
//!   一处：控件树里含凭据的那个元素另外按它自己的位置遮；
//! - `capture.origin`（Hub 统一记自己的来源）、`observation.raw_ref`（原始缓冲的位置只留在设备上）；
//! - 只识别出空行的面记为没有文字（`empty`），不是 `fresh`；
//! - 几个面共用一次事后识别时，文字记在最早的那个面的时刻：补写从早到晚发，Swift 版最后才发最早的；
//! - L4 规则与图像脱敏的版本号：参照录制之后升过，对这份内容的结论不变。
//!
//! 参照里还有没有判定过 L4 的与脱敏失败的两批（第 6、7 批），这里的封装写不出那样的内容，只比较其余各批用到的行。

mod outbox_support;
mod seal_fixtures;

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs::File;
use std::io::BufReader;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use amai_node_core::capture::{
    AccessibilityExtraction, AxNode, AxSnapshot, AxTruncation, AxUnavailable, CaptureBatch, CaptureTrigger,
    CapturedDisplay, CapturedImage, CapturedSurface, DeferredRecognition, EditableRole, ImageState, OcrLine, OcrResult,
    SurfaceScope, TextExtraction, TriggerKind, WindowSurface,
};
use amai_node_core::clock::SystemClock;
use amai_node_core::geometry::{Rect, UnitRect};
use amai_node_core::image::PixelImage;
use amai_node_core::outbox::TimeRange;
use amai_node_core::perception::spool::{FrameAvailability, FrameRef};
use amai_node_core::platform::{RecognizeError, TextRecognizer};
use amai_node_core::rules::PrivacyRules;
use amai_node_core::seal::deferred::{DeferredDependencies, DeferredRecognizer, RawFrames};
use bytes::Bytes;
use flate2::read::GzDecoder;
use futures::FutureExt;
use futures::future::BoxFuture;
use outbox_support::*;
use rusqlite::Connection;
use rusqlite::types::ValueRef;
use seal_fixtures::{FRAME, SECRET, jpeg};
use tokio_util::task::AbortOnDropHandle;
use uuid::Uuid;

// MARK: 合成的采集流

const DISPLAY: Rect = Rect::new(0.0, 0.0, 1280.0, 800.0);
const READER: Rect = Rect::new(700.0, 100.0, 500.0, 400.0);
const PEM: [&str; 3] = [
    "-----BEGIN PRIVATE KEY-----",
    "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7",
    "-----END PRIVATE KEY-----",
];

fn uid(n: u32) -> Uuid {
    format!("00000000-0000-7000-8000-{n:012}").parse().unwrap()
}

fn batch(n: u32, seconds: u32, trigger: CaptureTrigger, surfaces: Vec<CapturedSurface>) -> CaptureBatch {
    let mono_time = u64::from(seconds) * 1_000_000_000 + 7;
    CaptureBatch {
        idle_seconds: Some(2.5),
        key_idle_seconds: Some(1.25),
        surfaces,
        displays: vec![CapturedDisplay { display_id: 1, bounds: DISPLAY, pixel_width: 2560, pixel_height: 1600 }],
        ..CaptureBatch::new(uid(n), at(seconds.into()), mono_time, trigger)
    }
}

/// 一个在前台的终端窗口，文字与控件里都有凭据。
fn terminal(id: u32, window_id: u32) -> CapturedSurface {
    CapturedSurface {
        display_id: Some(1),
        window_id: Some(window_id),
        app_name: Some("Terminal".into()),
        app_id: Some("com.apple.Terminal".into()),
        window_title: Some(format!("zsh — {SECRET}")),
        is_focused: true,
        text: TextExtraction::Fresh(window_text()),
        accessibility: AccessibilityExtraction::Fresh(window_controls()),
        window: placed(FRAME, FRAME, 0),
        ..CapturedSurface::new(uid(id), SurfaceScope::Window)
    }
}

/// 不在前台的窗口。
fn behind(id: u32, window_id: u32, z_order: u32, title: &str) -> CapturedSurface {
    CapturedSurface {
        window_title: Some(title.into()),
        is_focused: false,
        window: placed(FRAME, FRAME, z_order),
        ..terminal(id, window_id)
    }
}

fn app(name: &str, id: &str, surface: CapturedSurface) -> CapturedSurface {
    CapturedSurface { app_name: Some(name.into()), app_id: Some(id.into()), ..surface }
}

fn placed(frame: Rect, coverage: Rect, z_order: u32) -> Option<WindowSurface> {
    Some(WindowSurface {
        pid: 42,
        frame,
        layer: 0,
        z_order,
        visible_region: vec![coverage],
        visible_fraction: 1.0,
        image_state: ImageState::Changed,
        image_coverage: Some(coverage),
    })
}

/// 横条，颜色由 `seed` 决定。
fn picture(width: u32, height: u32, seed: u32) -> PixelImage {
    let color = |y: u32| {
        let row = y * 16 / height;
        [128, (row * 91 + seed * 7) % 255, (row * 37 + seed * 11) % 255, 255].map(|part| u8::try_from(part).unwrap())
    };
    let pixels = (0..height).flat_map(|y| std::iter::repeat_n(color(y), width as usize)).flatten().collect();
    PixelImage::from_bgra(width, height, width as usize * 4, pixels).unwrap()
}

fn captured(width: u32, height: u32, seed: u32, display_pixel_height: u32) -> Option<CapturedImage> {
    Some(CapturedImage { jpeg: jpeg(&picture(width, height, seed)), display_pixel_height })
}

fn read(lines: &[(&str, f32, [f64; 4])]) -> OcrResult {
    let line = |(text, confidence, [x, y, width, height]): &(&str, f32, [f64; 4])| OcrLine {
        text: (*text).into(),
        confidence: Some(*confidence),
        bounds: Some(UnitRect::new(*x, *y, *width, *height)),
    };
    OcrResult { lines: lines.iter().map(line).collect() }
}

/// 识别时没有给出位置的行。
fn unplaced(lines: impl IntoIterator<Item = String>) -> TextExtraction {
    let lines = lines.into_iter().map(|text| OcrLine { text, confidence: Some(0.9), bounds: None });
    TextExtraction::Fresh(OcrResult { lines: lines.collect() })
}

fn window_text() -> OcrResult {
    read(&[
        ("main.swift — Deploy checklist walrus", 0.91, [0.1, 0.05, 0.6, 0.05]),
        (&format!("export ANTHROPIC_API_KEY={SECRET}"), 0.876, [0.1, 0.2, 0.8, 0.05]),
        ("password: hunter2", 0.5, [0.1, 0.3, 0.4, 0.05]),
        ("工资条 2026-10 实发 12000", 0.333, [0.1, 0.4, 0.5, 0.05]),
        ("普通的一行", 1.0, [0.1, 0.5, 0.3, 0.05]),
    ])
}

fn control(role: &str, value: Option<&str>, frame: Option<Rect>) -> AxNode {
    AxNode {
        platform_role: role.into(),
        editable: None,
        title: None,
        value: value.map(Into::into),
        description: None,
        frame,
        depth: 1,
        child_count: 0,
        is_focused: false,
    }
}

fn label(text: &str, frame: Option<Rect>) -> AxNode {
    control("AXStaticText", Some(text), frame)
}

fn controls(nodes: Vec<AxNode>) -> AccessibilityExtraction {
    AccessibilityExtraction::Fresh(AxSnapshot { nodes, ..Default::default() })
}

fn window_controls() -> AxSnapshot {
    let token = "token=ghp_Zq8Lm2Nx4Bv6Cr0Tw9Ye1Uf3Ig5Ho7Jp2Ka4";
    AxSnapshot {
        nodes: vec![
            AxNode { depth: 0, child_count: 4, ..control("AXWindow", None, None) },
            label("Sidebar outline symbols", Some(Rect::new(110.0, 120.0, 200.0, 20.0))),
            AxNode {
                editable: Some(EditableRole::TextField),
                is_focused: true,
                ..control("AXTextField", Some(token), Some(Rect::new(110.0, 200.0, 300.0, 24.0)))
            },
            AxNode {
                title: Some("Deploy".into()),
                description: Some("Deploy".into()),
                ..control("AXButton", None, None)
            },
            label("密码：hunter2", Some(Rect::new(110.0, 260.0, 200.0, 20.0))),
        ],
        secure_field_frames: vec![Rect::new(120.0, 350.0, 200.0, 20.0)],
        ..Default::default()
    }
}

fn skipped() -> AccessibilityExtraction {
    AccessibilityExtraction::Skipped("budget".into())
}

/// 带画面与密码框的窗口、整屏的私钥、只有应用、没有读的与识别失败的窗口。
fn first() -> CaptureBatch {
    let key = ["$ cat key.pem"].into_iter().chain(PEM).chain(["done"]).zip([0.0, 0.05, 0.1, 0.15, 0.2]);
    let screen: Vec<_> = key.map(|(text, y)| (text, 0.9, [0.0, y, 0.5, 0.04])).collect();
    let trigger = CaptureTrigger { detail: Some("pointer".into()), ..TriggerKind::Click.into() };
    let surfaces = vec![
        CapturedSurface { image: captured(400, 300, 1, 800), ..terminal(101, 7) },
        CapturedSurface {
            display_id: Some(1),
            text: TextExtraction::Fresh(read(&screen)),
            raw_ref: Some("2026-12-17/seg1.mp4#0".into()),
            ..app("Terminal", "com.apple.Terminal", CapturedSurface::new(uid(102), SurfaceScope::Display))
        },
        app("Finder", "com.apple.finder", CapturedSurface::new(uid(103), SurfaceScope::App)),
        CapturedSurface {
            text: TextExtraction::Skipped("budget".into()),
            accessibility: AccessibilityExtraction::Unavailable(AxUnavailable::NotTrusted),
            ..behind(104, 11, 1, "Budget")
        },
        CapturedSurface {
            window_title: None,
            text: TextExtraction::Failed,
            accessibility: skipped(),
            ..behind(105, 12, 2, "")
        },
    ];
    batch(1, 0, trigger, surfaces)
}

/// `READER` 这个窗口上部的画面里要事后识别的部分。
fn reading_list() -> DeferredRecognition {
    let coverage = Rect::new(700.0, 100.0, 500.0, 300.0);
    let visible = [Rect::new(700.0, 100.0, 500.0, 150.0), Rect::new(700.0, 250.0, 200.0, 150.0)];
    DeferredRecognition::locate("deferred", "2026-12-17/seg2.mp4#4", coverage, &visible, &DISPLAY, None).unwrap()
}

/// 同样的画面、待事后识别、密码框没有位置、凭据没有位置、只看得见一半而且缩小存储。
fn second() -> CaptureBatch {
    let browser = |surface| app("Safari", "com.apple.Safari", surface);
    let (page, upper) = (Rect::new(0.0, 0.0, 800.0, 600.0), Rect::new(0.0, 0.0, 800.0, 300.0));
    let unlocated =
        AxSnapshot { nodes: vec![label("Sign in", None)], has_unlocated_secure_field: true, ..Default::default() };
    let truncated = AxSnapshot {
        nodes: vec![label("Notes", None)],
        truncations: vec![AxTruncation::NodeLimit],
        ..Default::default()
    };
    let secure = AxSnapshot { secure_field_frames: vec![Rect::new(10.0, 100.0, 300.0, 30.0)], ..Default::default() };
    let surfaces = vec![
        CapturedSurface { image: captured(400, 300, 1, 800), ..terminal(201, 7) },
        CapturedSurface {
            text: TextExtraction::Deferred(reading_list()),
            accessibility: controls(vec![label("Reading list", Some(Rect::new(710.0, 110.0, 100.0, 20.0)))]),
            window: placed(READER, reading_list().coverage, 1),
            ..browser(behind(202, 8, 1, "Reading list"))
        },
        CapturedSurface {
            accessibility: AccessibilityExtraction::Fresh(unlocated),
            window: placed(page, Rect::new(0.0, 0.0, 400.0, 600.0), 2),
            image: captured(800, 1200, 3, 2160),
            ..browser(behind(203, 9, 2, "Login"))
        },
        CapturedSurface {
            text: unplaced([format!("token={SECRET}")]),
            accessibility: AccessibilityExtraction::Fresh(truncated),
            image: captured(400, 300, 4, 800),
            ..app("Notes", "com.apple.Notes", behind(204, 10, 3, "Notes"))
        },
        CapturedSurface {
            accessibility: AccessibilityExtraction::Fresh(secure),
            window: placed(page, upper, 4),
            image: captured(1600, 600, 5, 2160),
            ..app("Console", "com.apple.Console", behind(205, 13, 4, "Console"))
        },
    ];
    batch(2, 10, TriggerKind::Click.into(), surfaces)
}

/// 沿用上一次的结果、跨节点的私钥、空的搜索框、超长的内容；三个待事后识别的：画面与第二批相同、帧已过期、应用后来被排除。
fn third() -> CaptureBatch {
    let key = PEM.into_iter().zip([120.0, 140.0, 160.0]);
    let key = key.map(|(line, y)| label(line, Some(Rect::new(110.0, y, 300.0, 18.0))));
    let notes = control("AXTextArea", Some("notes"), None);
    let notes = AxNode { editable: Some(EditableRole::TextArea), ..notes };
    let search =
        AxNode { editable: Some(EditableRole::SearchField), is_focused: true, ..control("AXSearchField", None, None) };
    let log = (0..130).map(|n| format!("line {n} {}", "lorem ipsum ".repeat(350)));
    let long = (0..3).map(|n| label(&format!("{n} {}", "长文本 ".repeat(60 * 1024 / 10)), None));
    let whole = |raw_ref: &str, reason: &str| {
        TextExtraction::Deferred(DeferredRecognition {
            reason: reason.into(),
            raw_ref: raw_ref.into(),
            region: UnitRect::new(0.5, 0.1, 0.4, 0.5),
            visible_parts: Vec::new(),
            coverage: READER,
            same_as: None,
        })
    };
    let surfaces = vec![
        CapturedSurface {
            text: TextExtraction::Reused(window_text()),
            accessibility: AccessibilityExtraction::Reused(window_controls()),
            ..terminal(301, 7)
        },
        CapturedSurface {
            text: TextExtraction::Fresh(OcrResult::default()),
            accessibility: controls(std::iter::once(notes).chain(key).collect()),
            ..behind(302, 14, 1, "Keychain notes")
        },
        CapturedSurface {
            text: unplaced([String::new()]),
            accessibility: controls(vec![search]),
            ..behind(303, 15, 2, "Search")
        },
        CapturedSurface { text: unplaced(log), accessibility: controls(long.collect()), ..behind(304, 16, 3, "Log") },
        CapturedSurface {
            text: TextExtraction::Deferred(DeferredRecognition {
                raw_ref: "2026-12-17/seg2.mp4#5".into(),
                same_as: Some(uid(202)),
                ..reading_list()
            }),
            accessibility: skipped(),
            window: placed(READER, reading_list().coverage, 4),
            ..app("Safari", "com.apple.Safari", behind(305, 8, 4, "Reading list"))
        },
        CapturedSurface {
            text: whole("2026-12-17/seg-expired.mp4#1", "backlog"),
            accessibility: skipped(),
            window: placed(READER, READER, 5),
            ..app("Preview", "com.apple.Preview", behind(306, 17, 5, "Old"))
        },
        CapturedSurface {
            text: whole("2026-12-17/seg2.mp4#6", "deferred"),
            accessibility: skipped(),
            window: placed(READER, READER, 6),
            ..app("Secrets", "com.example.secrets", behind(307, 18, 6, "Vault"))
        },
    ];
    batch(3, 20, TriggerKind::Timer.into(), surfaces)
}

struct Frames;

impl RawFrames for Frames {
    fn frame(&self, frame: &FrameRef) -> FrameAvailability {
        if frame.segment.contains("expired") {
            FrameAvailability::Expired
        } else {
            FrameAvailability::Available(picture(1280, 800, frame.index))
        }
    }
}

struct Recognizer;

impl TextRecognizer for Recognizer {
    fn recognize(&self, _: Bytes) -> BoxFuture<'_, Result<OcrResult, RecognizeError>> {
        let text = read(&[
            ("Reading list", 0.8, [0.05, 0.1, 0.5, 0.1]),
            (&format!("api_key = {SECRET}"), 0.7, [0.05, 0.3, 0.9, 0.1]),
            ("量子计算入门 password: hunter2", 0.6, [0.05, 0.5, 0.6, 0.1]),
        ]);
        async { Ok(text) }.boxed()
    }
}

/// 每一步之后都发完：两边的先后因此相同（重复的批次在原来的之后到）。
async fn play(node: &Node) {
    let repeated = batch(1, 0, TriggerKind::Click.into(), vec![terminal(901, 7)]);
    for batch in [first(), second(), third(), repeated] {
        node.capture([seal_captured(&batch)]).await;
        node.upload().await;
    }
    node.erase(TimeRange::new(at(100), at(200))).await.unwrap();
    let erased = batch(4, 150, TriggerKind::Click.into(), vec![terminal(401, 7)]);
    let locked = batch(5, 30, TriggerKind::Timer.into(), Vec::new());
    let locked = CaptureBatch { skip_reason: Some("secureInput".into()), ..locked };
    node.capture([seal_captured(&erased), seal_captured(&locked)]).await;

    let recognizer = DeferredRecognizer::new(DeferredDependencies {
        queue: node.pipeline.clone(),
        frames: Arc::new(Frames),
        recognizer: Arc::new(Recognizer),
        sealer: sealer(),
        clock: Arc::new(SystemClock),
        is_allowed: Box::new(|| true),
        is_excluded: Arc::new(|target| target.app_id.as_deref() == Some("com.example.secrets")),
        stores_images: Box::new(|| true),
        duty_cycle: 1.0,
    });
    let _recognizing = AbortOnDropHandle::new(tokio::spawn(recognizer.run()));
    soon("recognizing what was postponed", async {
        while node.pipeline.status().await.unwrap().awaiting_recognition > 0 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await;
    node.is_drained().await;
}

// MARK: 主数据库里的行

/// 名字与查询。列名用在说明与允许的差异里。
const TABLES: [(&str, &str); 8] = [
    (
        "capture",
        "SELECT id, wall_time, mono_time, trigger_kind, trigger_detail, idle_seconds, key_idle_seconds, skip_reason, origin
         FROM capture ORDER BY id",
    ),
    (
        "context",
        "SELECT hex(hash) AS hash, app_name, bundle_id, window_title, app_level, app_basis, title_level, title_basis,
                cloud_check
         FROM context ORDER BY hex(hash)",
    ),
    (
        "block",
        "SELECT hex(c.hash) AS context, b.kind, hex(b.hash) AS hash, b.text, b.x, b.y, b.w, b.h, b.confidence,
                b.privacy_level, b.privacy_basis, b.cloud_check, b.role
         FROM block b JOIN context c ON c.id = b.context_id ORDER BY hex(c.hash), hex(b.hash), b.kind",
    ),
    (
        "content",
        "SELECT hex(x.hash) AS context, c.kind, hex(c.hash) AS hash, c.block_count, c.bytes, c.layout_complete, c.truncated,
                c.redaction_count, c.first_seen,
                (SELECT group_concat(h, ',') FROM (
                     SELECT hex(b.hash) AS h FROM content_block cb JOIN block b ON b.id = cb.block_id
                     WHERE cb.content_id = c.id ORDER BY cb.ordinal)) AS blocks
         FROM content c JOIN context x ON x.id = c.context_id ORDER BY hex(x.hash), c.kind, hex(c.hash)",
    ),
    (
        "observation",
        "SELECT o.id, o.capture_id, o.wall_time, o.scope, hex(x.hash) AS context, o.display_id, o.window_id, o.x, o.y, o.w,
                o.h, o.z_order, o.layer, o.visible_fraction, o.is_focused, t.kind || ':' || hex(t.hash) AS text_content,
                o.ocr_state, a.kind || ':' || hex(a.hash) AS ax_content, o.ax_state, o.ax_focus_role, o.ax_focus_ordinal,
                o.image_state, o.raw_ref, o.redaction_version, hex(bl.hash) AS image, o.image_withheld_reason
         FROM observation o JOIN context x ON x.id = o.context_id
         LEFT JOIN content t ON t.id = o.text_content_id LEFT JOIN content a ON a.id = o.ax_content_id
         LEFT JOIN blob bl ON bl.id = o.image_blob_id
         ORDER BY o.id",
    ),
    (
        "blob",
        "SELECT hex(hash) AS hash, width, height, format, redaction_state, redaction_version, redaction_regions, first_seen,
                (SELECT COUNT(*) FROM observation o WHERE o.image_blob_id = blob.id) AS \"references\"
         FROM blob ORDER BY hex(hash)",
    ),
    ("deferred_ocr", "SELECT observation_id, reason FROM deferred_ocr ORDER BY observation_id"),
    ("tombstone", "SELECT start_time, end_time FROM tombstone ORDER BY start_time"),
];

type Row = Vec<String>;

struct Table {
    columns: Vec<String>,
    rows: Vec<Row>,
}

/// 一行里的一列。
struct Column(usize);

impl Table {
    fn column(&self, name: &str) -> Column {
        Column(self.columns.iter().position(|column| column == name).expect("a known column"))
    }
}

impl Column {
    fn of<'a>(&self, row: &'a Row) -> &'a str {
        &row[self.0]
    }
}

type Tables = BTreeMap<&'static str, Table>;

/// Hub 停下之后读它的数据库。值写成参照里的样子：前缀是类型，浮点数（多半是时刻）取三位小数。
fn stored(directory: &Path) -> Tables {
    let connection = Connection::open(directory.join("amai.sqlite")).unwrap();
    let text = |value: ValueRef<'_>| match value {
        ValueRef::Null => "null".to_owned(),
        ValueRef::Integer(value) => format!("i:{value}"),
        ValueRef::Real(value) => format!("r:{value:.3}"),
        ValueRef::Text(value) => format!("t:{}", std::str::from_utf8(value).unwrap()),
        ValueRef::Blob(_) => panic!("not in the projection"),
    };
    let read = |(name, sql): (&'static str, &str)| {
        let mut statement = connection.prepare(sql).unwrap();
        let columns: Vec<String> = statement.column_names().into_iter().map(Into::into).collect();
        let rows =
            statement.query_map([], |row| (0..columns.len()).map(|index| Ok(text(row.get_ref(index)?))).collect());
        let rows = rows.unwrap().collect::<rusqlite::Result<_>>().unwrap();
        (name, Table { columns, rows })
    };
    TABLES.into_iter().map(read).collect()
}

/// 参照录制时合成流的起点。
const RECORDED_BASE: f64 = 1_797_469_200.0;

/// 参照里前五批的行，时刻换到这一次的起点，规则的版本换成现在的。列与 `like` 相同。
fn reference(like: &Tables) -> Tables {
    let file = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/ingest-equivalence.json.gz");
    let recorded = GzDecoder::new(File::open(file).unwrap());
    let mut recorded: HashMap<String, Vec<Row>> = serde_json::from_reader(BufReader::new(recorded)).unwrap();
    #[expect(clippy::cast_precision_loss, reason = "秒数远小于 2^53")]
    let shift = at(0).as_second() as f64 - RECORDED_BASE;
    let rules = PrivacyRules::default().l4_version();
    let current = |value: String| {
        let time = value.strip_prefix("r:").and_then(|value| value.parse::<f64>().ok());
        match time.filter(|time| (time - RECORDED_BASE).abs() < 7.0 * 86400.0) {
            Some(time) => format!("r:{:.3}", time + shift),
            None if value == "t:rules-2" || value == "t:auto:l4-rules-2" => value.replace("rules-2", rules),
            None => value,
        }
    };
    let tables = like.iter().map(|(name, table)| {
        let rows = recorded.remove(*name).unwrap();
        let rows = rows.into_iter().map(|row| row.into_iter().map(current).collect()).collect();
        (*name, Table { columns: table.columns.clone(), rows })
    });
    let mut tables: Tables = tables.collect();
    keep_captures(&mut tables, &[1, 2, 3, 5]);
    tables
}

/// 只留下这几批，以及它们的面用到的上下文、内容与文字块。
fn keep_captures(tables: &mut Tables, numbers: &[u32]) {
    let ids: HashSet<String> = numbers.iter().map(|n| format!("t:{}", uid(*n))).collect();
    let id = tables["capture"].column("id");
    tables.get_mut("capture").unwrap().rows.retain(|row| ids.contains(id.of(row)));
    let capture = tables["observation"].column("capture_id");
    tables.get_mut("observation").unwrap().rows.retain(|row| ids.contains(capture.of(row)));

    let observations = &tables["observation"];
    let [context, text, controls] = ["context", "text_content", "ax_content"].map(|name| observations.column(name));
    let mut contexts = HashSet::new();
    let mut contents = HashSet::new();
    for row in &observations.rows {
        contexts.insert(context.of(row).to_owned());
        for content in [&text, &controls].map(|column| column.of(row)).into_iter().filter(|content| *content != "null")
        {
            contents.insert((context.of(row).to_owned(), content.to_owned()));
        }
    }
    let hash = tables["context"].column("hash");
    tables.get_mut("context").unwrap().rows.retain(|row| contexts.contains(hash.of(row)));

    let content = tables.get_mut("content").unwrap();
    let [context, kind, hash, listed] = ["context", "kind", "hash", "blocks"].map(|name| content.column(name));
    let name = |row: &Row| format!("{}:{}", kind.of(row), hash.of(row).trim_start_matches("t:"));
    content.rows.retain(|row| contents.contains(&(context.of(row).to_owned(), name(row))));
    let blocks = content.rows.iter().flat_map(|row| {
        let hashes = listed.of(row).trim_start_matches("t:").split(',');
        hashes.map(|hash| (context.of(row).to_owned(), format!("t:{hash}"))).collect::<Vec<_>>()
    });
    let blocks: HashSet<_> = blocks.collect();
    let block = tables.get_mut("block").unwrap();
    let [context, hash] = ["context", "hash"].map(|name| block.column(name));
    block.rows.retain(|row| blocks.contains(&(context.of(row).to_owned(), hash.of(row).to_owned())));
}

/// 图像改以第一个引用它的面命名：像素不逐位相同时，哪些面共用一张图仍然可以比较。
fn name_images(tables: &mut Tables) {
    let mut names = HashMap::new();
    let observations = tables.get_mut("observation").unwrap();
    let (Column(id), Column(image)) = (observations.column("id"), observations.column("image"));
    for row in observations.rows.iter_mut().filter(|row| row[image] != "t:") {
        let name = names.entry(row[image].clone()).or_insert_with(|| format!("the image of {}", row[id]));
        row[image] = name.clone();
    }
    let images = tables.get_mut("blob").unwrap();
    let Column(hash) = images.column("hash");
    for row in &mut images.rows {
        row[hash] = names.get(&row[hash]).expect("an image that a surface uses").clone();
    }
    images.rows.sort();
}

/// 见文件开头。
fn is_expected(table: &str, column: &str, recorded: &str, stored: &str) -> bool {
    let time = |seconds| format!("r:{}.000", at(seconds).as_second());
    match (table, column) {
        ("capture", "origin") => true,
        ("observation", "raw_ref") => stored == "null",
        ("observation", "ocr_state") => (recorded, stored) == ("t:fresh", "t:empty"),
        ("content", "first_seen") => (recorded, stored) == (&time(20), &time(10)),
        ("blob", "format") => (recorded, stored) == ("t:heic", "t:jpeg"),
        ("blob", "redaction_version") => (recorded, stored) == ("i:1", "i:2"),
        ("blob", "redaction_regions") => (recorded, stored) == ("i:2", "i:3"),
        _ => false,
    }
}

#[tokio::test]
async fn a_synthetic_day_is_stored_row_by_row_like_from_the_swift_node() {
    let Some(mut hub) = launch().await else { return };
    let root = tempfile::tempdir().unwrap();
    // 与 Swift 版的对照一样，由用户的设备删除一个时间段：在 Hub 上留下墓碑。
    let node = Node::open(root.path(), &Device::local(&hub), options(100)).await;
    play(&node).await;
    let status = node.pipeline.status().await.unwrap();
    assert_eq!((status.records(), status.dead_letters, node.pipeline.statistics().erased), (0, 0, 1));
    node.pipeline.stop().await;
    hub.kill();

    let mut stored = stored(&hub.data_directory());
    let mut recorded = reference(&stored);
    name_images(&mut stored);
    name_images(&mut recorded);
    let mut differences = Vec::new();
    for (name, recorded) in &recorded {
        let stored = &stored[name];
        if recorded.rows.len() != stored.rows.len() {
            differences.push(format!("{name}: {} rows recorded, {} stored", recorded.rows.len(), stored.rows.len()));
        }
        for (row, found) in recorded.rows.iter().zip(&stored.rows) {
            for ((column, expected), found) in recorded.columns.iter().zip(row).zip(found) {
                if expected != found && !is_expected(name, column, expected, found) {
                    differences.push(format!("{name}[{}].{column}: {expected} recorded, {found} stored", row[0]));
                }
            }
        }
    }
    assert!(differences.is_empty(), "{} differences:\n{}", differences.len(), differences.join("\n"));
    // 参照没有读漏、筛空。
    let rows = |name| recorded[name].rows.len();
    let counts = ["capture", "context", "block", "content", "observation", "blob", "tombstone"].map(rows);
    assert_eq!(counts, [4, 13, 158, 13, 17, 3, 1]);
}
