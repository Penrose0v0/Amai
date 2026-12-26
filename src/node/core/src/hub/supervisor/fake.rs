//! 冒充 `amai-hub` 的就是这个测试程序自己：两个平台上都不必另外准备一个可执行文件，也不依赖 shell。

use std::fs;
use std::io::{self, Write as _};
use std::path::PathBuf;
use std::process::exit;
use std::thread::sleep;
use std::time::Duration;

use serde::{Deserialize, Serialize};

/// 带着它启动时冒充 Hub。值是 [`Script`]。
pub const VARIABLE: &str = "FAKE_AMAI_HUB";

/// 两个子命令各做些什么。
#[derive(Serialize, Deserialize)]
pub struct Script {
    /// 记录写在这里。
    pub root: PathBuf,
    pub data: PathBuf,
    pub adoption: Vec<Step>,
    pub serve: Vec<Step>,
}

/// 依次做完，没有 [`Exit`](Step::Exit) 时以 0 退出。
#[derive(Clone, Serialize, Deserialize)]
pub enum Step {
    /// 之后才能握手。
    Up,
    /// 等到有人关掉标准输入。用信号请它退出时不会往下走，系统直接结束它。
    UntilAsked,
    /// 从现在起不理会退出的请求。
    Stubborn,
    Sleep(u64),
    Print(String),
    /// 在 `calls` 里记一行。
    Record(String),
    /// 把这些环境变量记进 `environment`。
    Environment(Vec<String>),
    /// 冒充正在升级数据库：把进度写进数据目录，每步 0.2 秒。没有给出进程号时用自己的。
    Upgrade {
        steps: u32,
        process: Option<u32>,
    },
    /// 同一个子命令被调用过的次数还不到这么多时，以这个退出码退出。
    ExitBefore {
        calls: usize,
        code: i32,
    },
    Exit(i32),
}

/// 在 `main` 之前执行：测试框架不认识 `amai-hub` 的参数，会直接报错退出。
#[used]
#[expect(unsafe_code, reason = "只有放进这一段，系统才会在 main 之前调用它")]
#[cfg_attr(target_vendor = "apple", unsafe(link_section = "__DATA,__mod_init_func"))]
#[cfg_attr(windows, unsafe(link_section = ".CRT$XCU"))]
#[cfg_attr(target_os = "linux", unsafe(link_section = ".init_array"))]
static BEFORE_MAIN: extern "C" fn() = {
    extern "C" fn impersonate() {
        if let Ok(script) = std::env::var(VARIABLE) {
            exit(play(&serde_json::from_str(&script).unwrap()).unwrap());
        }
    }
    impersonate
};

fn play(script: &Script) -> io::Result<i32> {
    let arguments: Vec<_> = std::env::args().skip(1).collect();
    let command = arguments.first().map(String::as_str).unwrap_or_default();
    let calls = script.root.join("calls");
    let record = |line: &str| {
        let mut file = fs::File::options().create(true).append(true).open(&calls)?;
        file.write_all(format!("{line}\n").as_bytes())
    };
    record(&arguments.join(" "))?;
    let steps = match command {
        "adoption" => &script.adoption,
        "serve" => &script.serve,
        _ => return Ok(2),
    };
    for step in steps {
        match step {
            Step::Up => {
                let mut ups = fs::File::options().create(true).append(true).open(script.root.join("ups"))?;
                ups.write_all(b"up\n")?;
            }
            Step::UntilAsked if arguments.iter().any(|argument| argument == "--exit-with-parent") => {
                io::copy(&mut io::stdin(), &mut io::sink())?;
            }
            Step::UntilAsked => sleep(Duration::from_secs(60)),
            Step::Stubborn => ignore_requests()?,
            Step::Sleep(milliseconds) => sleep(Duration::from_millis(*milliseconds)),
            Step::Print(text) => println!("{text}"),
            Step::Record(line) => record(line)?,
            Step::Environment(names) => {
                let values = names.iter().map(|name| std::env::var(name).unwrap_or_else(|_| "unset".into()));
                fs::write(script.root.join("environment"), values.collect::<Vec<_>>().join(" "))?;
            }
            Step::Upgrade { steps, process } => {
                for step in 1..=*steps {
                    let progress = serde_json::json!({
                        "pid": process.unwrap_or_else(std::process::id), "percent": step, "updated_at": step.to_string(),
                    });
                    crate::files::replace(&script.data.join("host-startup.json"), progress.to_string().as_bytes())?;
                    sleep(Duration::from_millis(200));
                }
            }
            Step::ExitBefore { calls: wanted, code } => {
                let made = fs::read_to_string(&calls)?.lines().filter(|line| line.starts_with(command)).count();
                if made < *wanted {
                    return Ok(*code);
                }
            }
            Step::Exit(code) => return Ok(*code),
        }
    }
    Ok(0)
}

#[cfg(unix)]
fn ignore_requests() -> io::Result<()> {
    let runtime = tokio::runtime::Builder::new_current_thread().enable_io().build()?;
    let _entered = runtime.enter();
    // 装上自己的处理之后，系统不再因为这个信号结束进程；这份处理会一直留着。
    tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()).map(drop)
}

/// 不去读标准输入就是不理会。
#[cfg(not(unix))]
fn ignore_requests() -> io::Result<()> {
    Ok(())
}
