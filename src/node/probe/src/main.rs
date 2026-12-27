//! 没有界面的 Node：用正式的封装、发件箱、上传、认证与 TLS，只有界面不在。
//!
//! 合成采集的一组命令与 Swift 版的验证工具（`src/node/macos/Sources/AmaiNodeProbe`）相同，
//! `eval/experiments/E23-remote-node` 的脚本对两个版本都能用，也能一台用一个版本：
//!
//! ```text
//! amai-hub pair --roles sensor --json | amai-node-probe pair --dir D [--address 主机:端口] [--name 名称]
//! amai-node-probe run    --dir D --tag A --base <unix 秒> --through N [--images-every 5] [--interval-ms 20]
//!                        [--no-wait] [--call-timeout 30] [--timeout 300]
//! amai-node-probe erase  --dir D --from <unix 秒> --to <unix 秒>
//! amai-node-probe status --dir D
//! amai-node-probe expect --tag A --base <unix 秒> --through N [--images-every 5]
//! ```
//!
//! `hub-check` 只检查到 Hub 的连接（[`hub_check`]）：
//!
//! ```text
//! amai-node-probe hub-check --hub-bin <amai-hub 程序> [--json]
//! amai-hub pair --json | amai-node-probe hub-check --hub <主机:端口> [--json]
//! amai-node-probe hub-check --hub <socket 路径> --data-dir <Hub 的数据目录> [--json]
//! ```
//!
//! `bench-node` 由评测程序逐步驱动（[`bench`]）。
//!
//! `serve` 是没有外壳的完整 Node（[`headless`]），界面在浏览器里打开输出的 `url`，或接在 Vite 的开发服务上
//! （`src/node/ui/README.md`）：
//!
//! ```text
//! amai-node-probe serve --dir D --hub-bin <amai-hub 程序> [--hub-arguments "…"] [--record] [--name 设备名]
//!                       [--language zh-Hans] [--region GB] [--time-format HH:mm] [--assets <界面的 dist>]
//!                       [--origin <来源>[,…]] [--port 0] [--jpeg] [--real secure-input,system] [--pace <毫秒>]
//!                       [--seconds N] [--agent-home <Agent 的数据目录>] [--mcp-command "<amai-mcp> …"]
//! ```
//!
//! `--real` 点名的问真正的系统：密码框有没有焦点，锁没锁屏。画面仍是合成的。`--pace` 是合成的桌面多久写下一行。
//! `--agent-home` 是使用者自己启动的 Amai Agent（`amai-agent --home D serve`），助手经它回答；`--mcp-command` 是它读个人记忆所用的。
//!
//! 开发工具，不随应用打包。

mod bench;
mod capture;
mod desktop;
mod headless;
mod hub_check;
mod node;
mod options;
mod serve;
mod synthetic;

use std::io::{Read, Write};
use std::process::ExitCode;
use std::time::Duration;

use jiff::Timestamp;
use serde_json::{Value, json};
use tracing_subscriber::EnvFilter;

use crate::node::Node;
use crate::options::Options;
use crate::synthetic::SyntheticCapture;

/// 与主程序相同：评测与长跑量到的内存才是产品的。
#[cfg(target_os = "macos")]
#[global_allocator]
static ALLOCATOR: amai_node_platform::macos::LargeBlocks = amai_node_platform::macos::LargeBlocks;

#[derive(Debug, thiserror::Error)]
#[error("{0}")]
pub struct ProbeError(String);

impl ProbeError {
    pub fn new(message: impl Into<String>) -> Self {
        Self(message.into())
    }
}

type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;

const USAGE: &str = "usage: amai-node-probe pair | run | erase | status | expect | hub-check | serve | bench-node …";

fn main() -> ExitCode {
    let mut arguments = std::env::args().skip(1);
    let command = arguments.next();
    // 它有自己的运行时（拨动场景时钟）与日志。
    if command.as_deref() == Some("bench-node") {
        return bench::run(arguments);
    }
    // 日志只写标准错误，缺省只有错误；要看过程时设置 RUST_LOG。
    tracing_subscriber::fmt().with_env_filter(EnvFilter::from_default_env()).with_writer(std::io::stderr).init();
    match block_on(run(command, arguments.collect())) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("amai-node-probe: {error}");
            ExitCode::FAILURE
        }
    }
}

fn block_on(command: impl Future<Output = Result<()>> + Send) -> Result<()> {
    let runtime = tokio::runtime::Runtime::new()?;
    // 锁屏与睡眠的通知只经主线程的 run loop 送达。
    #[cfg(target_os = "macos")]
    {
        amai_node_platform::macos::main_loop::block_on(&runtime, command)
    }
    #[cfg(not(target_os = "macos"))]
    runtime.block_on(command)
}

async fn run(command: Option<String>, arguments: Vec<String>) -> Result<()> {
    let options = Options::parse(arguments, &["no-wait", "json", "jpeg", "record"])?;
    match command.as_deref() {
        Some("pair") => pair(&options).await,
        Some("run") => capture::run(&options).await,
        Some("erase") => capture::erase(&options).await,
        Some("status") => capture::status(&options).await,
        Some("expect") => expect(&options),
        Some("hub-check") => hub_check::run(&options).await,
        Some("serve") => headless::serve(&options).await,
        Some(unknown) => Err(ProbeError::new(format!("unknown command {unknown}")).into()),
        None => Err(ProbeError::new(USAGE).into()),
    }
}

async fn pair(options: &Options) -> Result<()> {
    let node = Node::open(options.path("dir")?)?;
    let mut invitation = Vec::new();
    std::io::stdin().read_to_end(&mut invitation)?;
    let name = options.text("name").unwrap_or("probe");
    emit(&node.pair(&invitation, options.text("address"), name, call_timeout(options)?).await?)
}

fn call_timeout(options: &Options) -> Result<Duration> {
    Ok(Duration::try_from_secs_f64(options.number_or("call-timeout", 30.0)?)?)
}

/// 每批一行，供核对的一方独立算出 Hub 上应有的内容。
fn expect(options: &Options) -> Result<()> {
    let capture = synthetic_capture(options)?;
    for n in 1..=options.number("through")? {
        let surfaces: Vec<Value> = capture
            .surfaces(n)
            .into_iter()
            .map(|surface| {
                json!({
                    "id": upper(surface.id), "title": surface.title, "lines": surface.lines,
                    "image": surface.image_seed.is_some(), "shared": surface.shared,
                })
            })
            .collect();
        emit(&json!({
            "batch": upper(capture.batch_id(n)), "wall_time": unix_seconds(capture.wall_time(n)), "surfaces": surfaces,
        }))?;
    }
    Ok(())
}

fn synthetic_capture(options: &Options) -> Result<SyntheticCapture> {
    let base: f64 = options.number("base")?;
    Ok(SyntheticCapture {
        tag: options.required("tag")?.to_owned(),
        base: timestamp(base)?,
        images_every: options.number_or("images-every", 5)?,
    })
}

fn timestamp(unix_seconds: f64) -> Result<Timestamp> {
    #[expect(clippy::cast_possible_truncation, reason = "超出范围的在下一步被拒绝")]
    Ok(Timestamp::from_microsecond((unix_seconds * 1e6).round() as i64)?)
}

#[expect(clippy::cast_precision_loss, reason = "微秒数在 2^53 以内")]
fn unix_seconds(at: Timestamp) -> f64 {
    at.as_microsecond() as f64 / 1e6
}

/// Swift 的 `uuidString` 是大写；核对脚本按它比对。
fn upper(id: uuid::Uuid) -> String {
    id.hyphenated().encode_upper(&mut uuid::Uuid::encode_buffer()).to_owned()
}

fn emit(object: &Value) -> Result<()> {
    let mut out = std::io::stdout().lock();
    writeln!(out, "{object}")?;
    out.flush()?;
    Ok(())
}
