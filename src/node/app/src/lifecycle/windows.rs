//! 退出时先收尾，再结束事件循环。注销与关机时系统只等几秒，由 [`crate::system_window`] 接到通知后在这里收尾。

use std::ffi::OsString;
use std::io;
use std::os::windows::ffi::OsStringExt as _;
use std::path::PathBuf;
use std::process::Command;
use std::time::Duration;

use tauri::{AppHandle, Manager};
use windows::Win32::Foundation::{CloseHandle, HANDLE, HWND};
use windows::Win32::System::Diagnostics::Debug::{SEM_FAILCRITICALERRORS, SEM_NOGPFAULTERRORBOX, SetErrorMode};
use windows::Win32::System::Shutdown::{ShutdownBlockReasonCreate, ShutdownBlockReasonDestroy};
use windows::Win32::System::Threading::{
    OpenProcess, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION, PROCESS_SYNCHRONIZE,
    QueryFullProcessImageNameW, WaitForSingleObject,
};
use windows::Win32::UI::WindowsAndMessaging::EndMenu;
use windows::core::{HSTRING, PWSTR};

use super::Lifecycle;
use crate::app::{AFTER, IN_BACKGROUND, Parts};

/// 注销时给核心的时间：系统等 5 秒就会结束没有答复的应用，留一点余量。
const SESSION_END_LIMIT: Duration = Duration::from_millis(4500);

pub(crate) fn install(_: &AppHandle) {
    // 崩溃时不交给系统的错误报告：它会把内存的转储发给微软，里面可能有屏幕上的内容。
    // SAFETY: 没有调用条件。
    unsafe { SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX) };
}

pub(super) fn quit(app: &AppHandle) {
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        super::finish(&app).await;
        exit(&app);
    });
}

/// 收尾之后退出。
pub(crate) fn exit(app: &AppHandle) {
    // 托盘的菜单可能还开着（升级时安装程序会请应用退出）。事件循环停在它里面，不关掉就要等用户来关。
    // SAFETY: 没有调用条件；没有菜单开着时什么也不做。
    let closed = app.run_on_main_thread(|| _ = unsafe { EndMenu() });
    if let Err(error) = closed {
        tracing::warn!(%error, "an open menu could not be closed");
    }
    app.exit(0);
}

/// 新的进程等这个进程结束之后再起来：两个同时在，后来的会以为应用已经在运行。
pub(super) fn open_after_exit() -> io::Result<()> {
    let id = std::process::id().to_string();
    Command::new(std::env::current_exe()?).args([AFTER, &id, IN_BACKGROUND]).spawn()?;
    Ok(())
}

/// 等这个应用的一个进程结束。已经结束的立即返回；等了很久还在的不再等。
pub(crate) fn wait_for_exit(process: u32) {
    // 比它收尾的时限长一点。
    let limit = Lifecycle::LIMIT + Duration::from_secs(5);
    // SAFETY: 句柄只在这里用，用完关闭。
    unsafe {
        let access = PROCESS_SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION;
        let Ok(process) = OpenProcess(access, false, process) else { return };
        // 升级之后，安装程序照原来的参数重新打开应用：里面的编号早就过去了，可能已经给了别的程序。
        if !is_another_program(process) {
            WaitForSingleObject(process, limit.as_millis() as u32);
        }
        let _ = CloseHandle(process);
    }
}

/// 读不出名字的不算：正在结束的进程在最后一小段时间里就读不出来（拒绝访问），它却还占着数据目录的锁，正是要等的那一个。
fn is_another_program(process: HANDLE) -> bool {
    /// 路径最长这么多个字符。
    const LONGEST: usize = 32_768;
    let mut path = vec![0; LONGEST];
    let mut length = LONGEST as u32;
    // SAFETY: 句柄有效，缓冲区与给出的长度一致。
    let read =
        unsafe { QueryFullProcessImageNameW(process, PROCESS_NAME_WIN32, PWSTR(path.as_mut_ptr()), &mut length) };
    if read.is_err() {
        return false;
    }
    let path = PathBuf::from(OsString::from_wide(&path[..length as usize]));
    // 安装程序换掉了文件，所以只看名字，不看是不是同一个文件。
    let is_same_name = |program: PathBuf| {
        program.file_name().zip(path.file_name()).is_some_and(|(own, other)| own.eq_ignore_ascii_case(other))
    };
    !std::env::current_exe().is_ok_and(is_same_name)
}

/// 用户注销或关机：在主线程上等收尾做完，已经收尾的立即返回。返回之后，系统随时会结束这个进程。
///
/// `window` 用来在关机的画面上说明在等什么；说明只能挂在这个线程自己的窗口上。
pub(crate) fn session_is_ending(app: &AppHandle, window: Option<HWND>) {
    let Some(parts) = app.try_state::<Parts>().filter(|parts| !parts.lifecycle.is_finished()) else { return };
    let reason = HSTRING::from(&parts.strings().shutdown_reason);
    // SAFETY: 窗口由本线程创建，字符串在调用期间有效。
    let explained = window.filter(|window| unsafe { ShutdownBlockReasonCreate(*window, &reason) }.is_ok());
    tauri::async_runtime::block_on(parts.lifecycle.finish_within(SESSION_END_LIMIT, &*parts.node));
    if let Some(window) = explained {
        // SAFETY: 同上。
        let _ = unsafe { ShutdownBlockReasonDestroy(window) };
    }
}

#[cfg(test)]
mod tests {
    use std::os::windows::io::AsRawHandle as _;
    use std::process::Stdio;

    use windows::Win32::Foundation::WAIT_OBJECT_0;

    use super::*;

    /// 一个进程从启动到系统报告它已经结束，一直认得出来：中间漏掉一刻，重新打开的应用就会以为前一个还在运行而退出。
    #[test]
    fn a_process_is_waited_for_until_its_very_end() {
        for _ in 0..50 {
            let mut same = Command::new(std::env::current_exe().unwrap());
            let mut same = same.arg("--list").stdout(Stdio::null()).stderr(Stdio::null()).spawn().unwrap();
            let handle = HANDLE(same.as_raw_handle());
            // SAFETY: 句柄属于 `same`，在它被丢掉之前一直有效。
            while unsafe { WaitForSingleObject(handle, 0) } != WAIT_OBJECT_0 {
                assert!(!is_another_program(handle));
            }
            same.wait().unwrap();
        }
    }

    #[test]
    fn another_program_with_an_old_number_is_not_waited_for() {
        let mut other = Command::new("ping.exe").args(["-n", "30", "127.0.0.1"]).stdout(Stdio::null()).spawn().unwrap();
        let started = std::time::Instant::now();
        wait_for_exit(other.id());
        assert!(started.elapsed() < Duration::from_secs(5));
        other.kill().unwrap();
        other.wait().unwrap();
    }
}
