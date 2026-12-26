//! `amai-hub` 子进程：怎样启动、怎样请它退出、日志写到哪里。

use std::fs::{self, File};
use std::io;
use std::path::Path;
use std::process::{ExitStatus, Stdio};
use std::sync::Mutex;
use std::time::Duration;

#[cfg(unix)]
pub(super) use rustix::process::Signal;
use tokio::process::{Child, ChildStdin, Command};

use crate::files;

/// 不为控制台程序打开一个窗口。
#[cfg(windows)]
pub(super) const CREATE_NO_WINDOW: u32 = 0x0800_0000;

/// 日志超过这么大时，下一次启动前把它改名为 `.1`，只留一份。
const MAX_LOG_BYTES: u64 = 5 << 20;

/// 怎样请自己启动的 Hub 优雅退出。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StopMethod {
    /// SIGTERM。应用崩溃之后 Hub 继续运行，外部的 Agent 照常可以读取，下次启动时再请它退出。
    #[cfg(unix)]
    Signal,
    /// 关掉它的标准输入。应用崩溃时由系统替它关掉，Hub 不会留下。
    CloseInput,
}

impl Default for StopMethod {
    /// Windows 上没有 SIGTERM。
    fn default() -> Self {
        #[cfg(unix)]
        return Self::Signal;
        #[cfg(not(unix))]
        return Self::CloseInput;
    }
}

/// 正在运行（或者刚刚退出）的 Hub。
pub(super) struct RunningHub {
    pub id: u32,
    method: StopMethod,
    /// 回收进程与发信号用同一把锁：回收之后，这个进程号可能马上给了别的进程。
    child: Mutex<Child>,
    /// 开着就表示还要它运行。
    input: Mutex<Option<ChildStdin>>,
}

impl RunningHub {
    pub fn start(mut command: Command, method: StopMethod) -> io::Result<Self> {
        if method == StopMethod::CloseInput {
            command.arg("--exit-with-parent").stdin(Stdio::piped());
        }
        let mut child = command.spawn()?;
        let input = child.stdin.take();
        Ok(Self { id: child.id().unwrap_or_default(), method, child: Mutex::new(child), input: Mutex::new(input) })
    }

    /// 等它退出。可以放弃等待，也可以再等一次。
    pub async fn wait(&self) -> io::Result<ExitStatus> {
        std::future::poll_fn(|context| {
            // 等待随时可以中断再继续，所以每次询问都另起一个，锁只在询问的那一刻持有。
            std::pin::pin!(self.child.lock().unwrap().wait()).poll(context)
        })
        .await
    }

    /// 请它退出，不等结果。
    pub fn request_stop(&self) {
        match self.method {
            #[cfg(unix)]
            StopMethod::Signal => {
                let child = self.child.lock().unwrap();
                if let Some(id) = child.id() {
                    signal(id, Signal::TERM);
                }
            }
            StopMethod::CloseInput => drop(self.input.lock().unwrap().take()),
        }
    }

    /// 请它退出并等到它退出；超过 `grace` 就强行结束。
    pub async fn stop(&self, grace: Duration) -> io::Result<ExitStatus> {
        self.request_stop();
        if let Ok(status) = tokio::time::timeout(grace, self.wait()).await {
            return status;
        }
        tracing::warn!(target: "hub.process", "the hub did not quit in time and was killed");
        // 失败只说明它恰好在这时退出了。
        let _ = self.child.lock().unwrap().start_kill();
        self.wait().await
    }
}

/// 日志接在已有的后面。打不开时照常启动，只是没有日志。
pub(super) fn log_output(path: &Path) -> Stdio {
    open_log(path).map_or_else(
        |error| {
            tracing::warn!(target: "hub.process", kind = ?error.kind(), "cannot open the hub's log");
            Stdio::null()
        },
        Stdio::from,
    )
}

fn open_log(path: &Path) -> io::Result<File> {
    if fs::metadata(path).is_ok_and(|log| log.len() > MAX_LOG_BYTES) {
        let mut old = path.as_os_str().to_owned();
        old.push(".1");
        fs::rename(path, old)?;
    }
    files::open_or_create().append(true).open(path)
}

/// 给一个进程发信号。它已经不在时什么都不发生。
#[cfg(unix)]
pub(super) fn signal(process: u32, signal: Signal) {
    use rustix::process::{Pid, kill_process};
    // 0 与负数指的是一组进程，1 是系统的第一个进程：都不是 Hub。
    let Some(id) = i32::try_from(process).ok().filter(|id| *id > 1).and_then(Pid::from_raw) else { return };
    if let Err(error) = kill_process(id, signal) {
        tracing::debug!(target: "hub.process", process, %error, "could not signal the hub");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_large_log_is_set_aside_once() {
        let directory = tempfile::tempdir().unwrap();
        let log = directory.path().join("host.log");
        let old = directory.path().join("host.log.1");
        let append = |text: &str| io::Write::write_all(&mut open_log(&log).unwrap(), text.as_bytes()).unwrap();

        append("first\n");
        append("second\n");
        assert_eq!(fs::read_to_string(&log).unwrap(), "first\nsecond\n");
        assert!(!old.exists());

        fs::write(&old, "older").unwrap();
        File::options().write(true).open(&log).unwrap().set_len(MAX_LOG_BYTES + 1).unwrap();
        append("third\n");
        assert_eq!(fs::read_to_string(&log).unwrap(), "third\n");
        assert_eq!(fs::metadata(&old).unwrap().len(), MAX_LOG_BYTES + 1);
        #[cfg(unix)]
        assert_eq!(std::os::unix::fs::PermissionsExt::mode(&fs::metadata(&log).unwrap().permissions()) & 0o777, 0o600);
    }
}
