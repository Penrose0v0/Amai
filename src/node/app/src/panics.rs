//! 出错时只说在哪里，不说是什么。
//!
//! 缺省的 panic 处理把说明打到标准错误，[`tokio::task::JoinError`] 的文字里也带着它；说明里可能有正在处理的屏幕文字。所以这两样
//! 从不打印，只留下位置、线程与任务的名字。

use std::panic::PanicHookInfo;

/// 从现在起，任何线程 panic 时只记位置与线程名。在 `main` 的最前面调用；[`crate::run`] 也会调用。
pub fn record_only_where() {
    std::panic::set_hook(Box::new(record));
}

fn record(panic: &PanicHookInfo) {
    let location = panic.location().map(ToString::to_string).unwrap_or_default();
    let thread = std::thread::current();
    tracing::error!(location, thread = thread.name().unwrap_or_default(), "a thread panicked");
}

/// 等一个后台任务（它的 `JoinHandle`）。它没有正常结束时记下任务的名字，返回 `None`。
pub(crate) async fn finished<T, E>(name: &'static str, task: impl Future<Output = Result<T, E>>) -> Option<T> {
    let result = task.await.ok();
    if result.is_none() {
        tracing::error!(task = name, "a background task ended abnormally");
    }
    result
}

#[cfg(test)]
mod tests {
    use std::process::Command;

    use super::*;

    const CHILD: &str = "AMAI_PANIC_TEST";
    const SECRET: &str = "text from the screen";

    /// panic 的处理对整个进程有效，标准错误也只能从外面看：在另一个进程里试。
    #[test]
    fn a_panic_leaves_its_place_but_not_its_message() {
        if std::env::var_os(CHILD).is_some() {
            return panic_in_every_way();
        }
        let child = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "--nocapture", "panics::tests::a_panic_leaves_its_place_but_not_its_message"])
            .env(CHILD, "1")
            .output()
            .unwrap();
        let output = format!("{}{}", String::from_utf8_lossy(&child.stdout), String::from_utf8_lossy(&child.stderr));
        assert!(child.status.success(), "{output}");
        assert!(!output.contains(SECRET), "{output}");
        // 位置里有文件、行与列。日志里的反斜杠是转义过的。
        let places = output.matches(&format!("location=\"{}:", file!().escape_debug())).count();
        assert_eq!(places, 2, "{output}");
        assert!(output.contains("thread=\"reader\""), "{output}");
        assert!(output.contains("task=\"recognition\""), "{output}");
    }

    fn panic_in_every_way() {
        let output = tracing_subscriber::fmt().with_ansi(false).with_writer(std::io::stderr).finish();
        tracing::subscriber::set_global_default(output).unwrap();
        record_only_where();
        let thread = std::thread::Builder::new().name("reader".into()).spawn(|| panic!("could not parse: {SECRET}"));
        assert!(thread.unwrap().join().is_err());

        let result = tauri::async_runtime::block_on(async {
            let task = tauri::async_runtime::spawn_blocking(|| std::panic::panic_any(format!("owned: {SECRET}")));
            finished::<(), _>("recognition", task).await
        });
        assert_eq!(result, None);
    }
}
