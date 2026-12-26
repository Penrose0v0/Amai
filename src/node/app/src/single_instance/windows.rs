use std::path::Path;
use std::thread::sleep;
use std::time::Duration;

use windows::Win32::UI::WindowsAndMessaging::{
    AllowSetForegroundWindow, FindWindowW, GetWindowThreadProcessId, PostMessageW,
};
use windows::core::HSTRING;

use crate::lifecycle;
use crate::system_window::{CLASS, OPEN_MAIN, QUIT, title};

/// 请用这个数据目录的那一个正常退出，等它收尾做完、进程结束。没有在运行时也算成功。
///
/// 安装程序替换文件之前经 `Amai.exe --quit` 调用：直接结束进程会丢下没有收尾的 Hub。
pub fn quit_running(state_directory: &Path) -> bool {
    let title = title(state_directory);
    // SAFETY: 字符串在调用期间有效。
    let Ok(window) = (unsafe { FindWindowW(&HSTRING::from(CLASS), &title) }) else { return true };
    let mut process = 0;
    // SAFETY: 窗口属于别的进程，随时可能消失，那时各个调用只是失败。
    unsafe {
        GetWindowThreadProcessId(window, Some(&mut process));
        if let Err(error) = PostMessageW(Some(window), QUIT, Default::default(), Default::default()) {
            tracing::warn!(code = error.code().0, "the running copy could not be asked to quit");
        }
    }
    lifecycle::wait_for_exit(process);
    // SAFETY: 同上。
    unsafe { FindWindowW(&HSTRING::from(CLASS), &title) }.is_err()
}

pub(crate) fn wake_running(state_directory: &Path) {
    let title = title(state_directory);
    // 正在运行的那个可能也才刚刚启动，窗口还没有建好。
    for _ in 0..50 {
        // SAFETY: 字符串在调用期间有效。
        if let Ok(window) = unsafe { FindWindowW(&HSTRING::from(CLASS), &title) } {
            let mut process = 0;
            // SAFETY: 窗口属于别的进程，随时可能消失，那时各个调用只是失败。
            unsafe {
                GetWindowThreadProcessId(window, Some(&mut process));
                // 这个进程是用户刚打开的，有权到前台；把这个权利转给正在运行的那个，否则它的窗口只会在任务栏上闪。
                let _ = AllowSetForegroundWindow(process);
                if let Err(error) = PostMessageW(Some(window), OPEN_MAIN, Default::default(), Default::default()) {
                    tracing::warn!(code = error.code().0, "the running copy could not be brought up");
                }
            }
            return;
        }
        sleep(Duration::from_millis(100));
    }
    tracing::warn!("the running copy did not answer");
}
