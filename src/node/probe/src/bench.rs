//! `bench-node`：由评测（amai-bench）逐步驱动的 Node（docs/benchmark.md §7.13）。
//!
//! 场景里的系统——时钟、画面、窗口清单、输入计数、控件树——由评测进程给出，这里装配正式的触发循环、采集器、文字识别与
//! 封装，把每一批的结果交回去，由评测存进真实的 Hub。模拟的只有系统那一侧。
//!
//! 标准输入输出是与评测之间的管道（[`protocol`]），日志只能写标准错误。

mod fake;
mod link;
mod product;
mod protocol;
mod session;
mod system;
mod time;

use std::process::ExitCode;

use self::link::Link;
use self::protocol::ToBench;
use self::session::Implementation;

const PANICKED: i32 = 101;

pub fn run(arguments: impl Iterator<Item = String>) -> ExitCode {
    let arguments: Vec<String> = arguments.collect();
    let implementation: Box<dyn Implementation> = match arguments.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        [] => Box::new(product::Product::new(None)),
        ["--spool", directory] => Box::new(product::Product::new(Some(directory.into()))),
        ["--fake"] => Box::new(fake::Fake),
        _ => {
            eprintln!("usage: amai-node-probe bench-node [--spool <directory> | --fake]");
            return ExitCode::from(2);
        }
    };
    // 任务里的 panic 只会让那个任务消失，评测照常得到一份看上去正常、其实缺了一截的结果。
    let report = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |panic| {
        report(panic);
        std::process::exit(PANICKED);
    }));
    let filter = tracing_subscriber::EnvFilter::try_from_default_env().unwrap_or_else(|_| "warn".into());
    tracing_subscriber::fmt().with_env_filter(filter).with_writer(std::io::stderr).init();

    let (link, commands) = Link::open(std::io::stdin(), std::io::stdout());
    let runtime = match time::runtime() {
        Ok(runtime) => runtime,
        Err(error) => {
            eprintln!("the runtime did not start: {error}");
            return ExitCode::FAILURE;
        }
    };
    let result = runtime.block_on(session::serve(link.clone(), commands, &*implementation));
    // 不等还没有做完的阻塞任务：控件树的读取可能正等着一个不会来的回答。
    runtime.shutdown_background();
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("bench-node: {message}");
            let _ = link.send(&ToBench::Failed { message }, &[]);
            ExitCode::FAILURE
        }
    }
}
