//! 真正的密码框有焦点时，整个 Node 什么内容都不留下：从采集一直到 Hub 的数据库。
//!
//! 画面是合成的（`serve`），密码框是真的，所以要在已登录的桌面会话里运行（`--ignored`），还要有 `AMAI_HUB_BIN`。
#![cfg(windows)]

#[path = "../../platform/tests/win_system_fixture/mod.rs"]
mod fixture;

use std::io::{BufRead, BufReader};
use std::ops::RangeInclusive;
use std::path::Path;
use std::process::{Command, Stdio};
use std::thread::sleep;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use amai_node_core::hub::testing::{HUB_BINARY, IsolatedHub};
use fixture::{Fixture, Turn, bring_to_front};

/// 合成应用自己：由 [`Fixture::open`] 启动。
#[test]
#[ignore = "started by the other tests"]
fn fixture_process() {
    fixture::serve();
}

fn now() -> f64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs_f64()
}

/// 主数据库里的一次采集：时刻，跳过的原因，有几个窗口留下了观察。
struct Capture {
    time: f64,
    skip_reason: Option<String>,
    observations: i64,
}

fn captures(database: &Path) -> Vec<Capture> {
    let database = rusqlite::Connection::open(database).unwrap();
    let query = "SELECT wall_time, skip_reason, (SELECT count(*) FROM observation WHERE capture_id = capture.id) \
                 FROM capture ORDER BY wall_time";
    let mut query = database.prepare(query).unwrap();
    let rows = query.query_map((), |row| {
        Ok(Capture { time: row.get(0)?, skip_reason: row.get(1)?, observations: row.get(2)? })
    });
    rows.unwrap().map(Result::unwrap).collect()
}

/// 原始缓冲的索引里，这段时间记下的采集：各自指向哪个画面文件。
fn frames(raw: &Path, during: &RangeInclusive<f64>) -> Vec<Option<String>> {
    let mut frames = Vec::new();
    for day in std::fs::read_dir(raw).unwrap() {
        for line in std::fs::read_to_string(day.unwrap().path().join("events.jsonl")).unwrap().lines() {
            let event: serde_json::Value = serde_json::from_str(line).unwrap();
            let time: jiff::Timestamp = event["wallTime"].as_str().unwrap().parse().unwrap();
            if during.contains(&time.as_duration().as_secs_f64()) {
                frames.push(event["payloadRef"].as_str().map(str::to_owned));
            }
        }
    }
    frames
}

#[test]
#[ignore = "needs a signed-in desktop"]
fn nothing_is_kept_while_a_password_field_has_the_focus() {
    let Some(hub) = IsolatedHub::binary() else {
        eprintln!("skipped: {HUB_BINARY} is not set");
        return;
    };
    let directory = tempfile::tempdir().unwrap();
    let _turn = Turn::take();
    let mut form = Fixture::open("Amai Test Sign In");
    assert!(bring_to_front(form.window()));
    form.command("focus name");

    let mut node = Command::new(env!("CARGO_BIN_EXE_amai-node-probe"));
    node.arg("serve").arg("--dir").arg(directory.path()).arg("--hub-bin").arg(hub);
    node.args(["--record", "--real", "secure-input", "--seconds", "50"]);
    let mut node = node.stdin(Stdio::null()).stdout(Stdio::piped()).spawn().unwrap();
    // 地址写出来时已经在记录。
    BufReader::new(node.stdout.take().unwrap()).read_line(&mut String::new()).unwrap();
    sleep(Duration::from_secs(14));
    form.command("focus secret");
    let focused = now();
    sleep(Duration::from_secs(16));
    let left = now();
    form.command("focus name");
    assert!(node.wait().unwrap().success());

    let found = captures(&directory.path().join("Amai/host/amai.sqlite"));
    // 焦点进来的那一刻可能正有一次采集在收尾；离开之后的第一次可能还在等下一次触发。
    let during = focused + 0.5..=left;
    let (inside, outside): (Vec<_>, Vec<_>) = found.iter().partition(|capture| during.contains(&capture.time));
    println!("{} captures while the field had the focus, {} otherwise", inside.len(), outside.len());
    assert!(!inside.is_empty(), "nothing would have been captured anyway");
    for capture in &inside {
        assert_eq!((capture.skip_reason.as_deref(), capture.observations), (Some("secureInput"), 0));
    }
    let kept = |capture: &&&Capture| capture.skip_reason.is_none() && capture.observations > 0;
    assert!(outside.iter().filter(|capture| capture.time < focused).any(|capture| kept(&capture)));
    assert!(outside.iter().filter(|capture| capture.time > left).any(|capture| kept(&capture)));

    // 索引里的时刻只到秒：两头各让出一秒。
    let raw = frames(&directory.path().join("Amai/raw"), &(focused + 1.5..=left - 1.0));
    assert!(!raw.is_empty() && raw.iter().all(Option::is_none), "{raw:?}");
}
