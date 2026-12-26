//! 没有界面的 Node：对真实的 Hub 做端到端的验证。

mod hub_check;

use std::process::ExitCode;

use tracing_subscriber::EnvFilter;

#[tokio::main]
async fn main() -> ExitCode {
    // 日志只写标准错误，缺省只有错误；要看过程时设置 RUST_LOG。
    tracing_subscriber::fmt().with_env_filter(EnvFilter::from_default_env()).with_writer(std::io::stderr).init();
    let mut arguments = std::env::args().skip(1);
    match arguments.next().as_deref() {
        Some("hub-check") => hub_check::run(arguments).await,
        _ => {
            eprintln!("{}", hub_check::USAGE);
            ExitCode::from(2)
        }
    }
}
