//! 没有界面的 Node。

use std::process::ExitCode;

mod bench;
mod serve;

fn main() -> ExitCode {
    let mut arguments = std::env::args().skip(1);
    match arguments.next().as_deref() {
        Some("bench-node") => bench::run(arguments),
        _ => {
            eprintln!("usage: amai-node-probe bench-node");
            ExitCode::from(2)
        }
    }
}
