//! Windows：一个看不见的顶层窗口，接收系统的广播（注销、设置变化、任务栏重建）与后来的副本发来的消息。

use std::cell::RefCell;
use std::path::Path;

use tauri::{AppHandle, Manager};
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::UI::WindowsAndMessaging::{
    ENDSESSION_CLOSEAPP, RegisterWindowMessageW, WM_APP, WM_DISPLAYCHANGE, WM_ENDSESSION, WM_QUERYENDSESSION,
    WM_SETTINGCHANGE,
};
use windows::core::{HSTRING, w};

use crate::app::Parts;
use crate::lifecycle;
use crate::win32::{Kind, MessageWindow};

pub(crate) const CLASS: &str = "AmaiNode";
/// 后来的副本发来：打开主窗口。
pub(crate) const OPEN_MAIN: u32 = WM_APP + 1;
/// 安装程序经后来的副本发来：退出，要替换文件了。
pub(crate) const QUIT: u32 = WM_APP + 2;

/// 窗口的标题是数据目录：后来的副本靠它找到同一个数据目录的那一个。
pub(crate) fn title(state_directory: &Path) -> HSTRING {
    state_directory.as_os_str().into()
}

thread_local! {
    static WINDOW: RefCell<Option<MessageWindow>> = const { RefCell::new(None) };
}

/// 在主线程上调用一次。
pub(crate) fn install(app: &AppHandle, state_directory: &Path) -> windows::core::Result<()> {
    // SAFETY: 没有调用条件；失败时为 0，不会与别的消息相同。
    let taskbar_created = unsafe { RegisterWindowMessageW(w!("TaskbarCreated")) };
    let app = app.clone();
    let window =
        MessageWindow::new(CLASS, &title(state_directory), Kind::TopLevel, move |window, message, wparam, lparam| {
            match message {
                WM_QUERYENDSESSION => return Some(LRESULT(1)),
                WM_ENDSESSION => end_session(&app, window, wparam, lparam),
                OPEN_MAIN => crate::app::open_main(&app),
                QUIT => lifecycle::quit(&app),
                WM_SETTINGCHANGE | WM_DISPLAYCHANGE => redraw_tray(&app),
                _ if message == taskbar_created && message != 0 => redraw_tray(&app),
                _ => return None,
            }
            Some(LRESULT(0))
        })?;
    WINDOW.set(Some(window));
    Ok(())
}

fn end_session(app: &AppHandle, window: HWND, is_ending: WPARAM, reason: LPARAM) {
    // 别的应用不同意时，注销取消，应用继续运行。
    if is_ending.0 == 0 {
        return;
    }
    lifecycle::session_is_ending(app, Some(window));
    // 安装程序要替换正在使用的文件：不是注销，进程不会被系统结束，要自己退出。
    if reason.0 as u32 & ENDSESSION_CLOSEAPP != 0 {
        lifecycle::exit(app);
    }
}

fn redraw_tray(app: &AppHandle) {
    if let Some(parts) = app.try_state::<Parts>() {
        parts.redraw.notify_one();
    }
}
