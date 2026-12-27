use std::path::PathBuf;

use tokio::sync::oneshot::Sender;
use windows::Win32::Foundation::{HWND, LPARAM, S_OK, WPARAM};
use windows::Win32::System::Com::{CLSCTX_INPROC_SERVER, CoCreateInstance, CoTaskMemFree};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Threading::GetCurrentProcessId;
use windows::Win32::UI::Controls::{
    TASKDIALOG_BUTTON, TASKDIALOG_NOTIFICATIONS, TASKDIALOGCONFIG, TDF_ALLOW_DIALOG_CANCELLATION,
    TDF_POSITION_RELATIVE_TO_WINDOW, TDF_SIZE_TO_CONTENT, TDN_DIALOG_CONSTRUCTED, TaskDialogIndirect,
};
use windows::Win32::UI::HiDpi::{DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext};
use windows::Win32::UI::Shell::{
    FOS_FORCEFILESYSTEM, FOS_PICKFOLDERS, FileOpenDialog, IFileOpenDialog, SIGDN_FILESYSPATH,
};
use windows::Win32::UI::WindowsAndMessaging::{
    GetForegroundWindow, GetWindowThreadProcessId, ICON_BIG, ICON_SMALL, IDCANCEL, IDI_APPLICATION, LoadIconW,
    MB_ICONERROR, MB_SETFOREGROUND, MessageBoxW, SendMessageW, WM_SETICON,
};
use windows::core::{HRESULT, HSTRING, PCWSTR, Result, w};

use super::Question;
use crate::win32::in_apartment;

pub(super) fn confirm(question: Question, reply: Sender<bool>) {
    in_apartment(move || {
        let _ = reply.send(ask(&question));
    });
}

pub(super) fn report(title: String, detail: String) {
    in_apartment(move || _ = show(&title, &detail, &[]));
}

/// 用最简单的那一种：窗口库与它的样式这时可能都还没有起来。
pub(super) fn tell(title: &str, detail: &str) {
    // SAFETY: 字符串在调用期间有效，关掉之后才返回。放大率已经定过时第一个调用只是失败，不影响显示。
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        MessageBoxW(None, &HSTRING::from(detail), &HSTRING::from(title), MB_ICONERROR | MB_SETFOREGROUND);
    }
}

pub(super) fn choose_folder(reply: Sender<Option<PathBuf>>) {
    in_apartment(move || {
        // 用户取消也以错误码返回。
        let _ = reply.send(pick_folder().ok());
    });
}

fn ask(question: &Question) -> bool {
    /// 与系统自己的按钮编号不冲突的任意值。
    const ACCEPT: i32 = 100;
    let [accept, cancel] = [&question.accept, &question.cancel].map(HSTRING::from);
    let button = |id, text: &HSTRING| TASKDIALOG_BUTTON { nButtonID: id, pszButtonText: PCWSTR(text.as_ptr()) };
    let buttons = [button(ACCEPT, &accept), button(IDCANCEL.0, &cancel)];
    show(&question.title, &question.detail, &buttons) == Some(ACCEPT)
}

/// 显示一个对话框，返回按了哪个按钮。`buttons` 里第一个是缺省的，一个都没有时由系统给出"确定"。
fn show(title: &str, detail: &str, buttons: &[TASKDIALOG_BUTTON]) -> Option<i32> {
    let [title, detail] = [title, detail].map(HSTRING::from);
    let config = TASKDIALOGCONFIG {
        cbSize: size_of::<TASKDIALOGCONFIG>() as u32,
        hwndParent: front_window().unwrap_or_default(),
        dwFlags: TDF_ALLOW_DIALOG_CANCELLATION | TDF_POSITION_RELATIVE_TO_WINDOW | TDF_SIZE_TO_CONTENT,
        pszWindowTitle: w!("Amai"),
        pszMainInstruction: PCWSTR(title.as_ptr()),
        pszContent: PCWSTR(detail.as_ptr()),
        cButtons: buttons.len() as u32,
        pButtons: buttons.as_ptr(),
        pfCallback: Some(show_icon),
        ..Default::default()
    };
    let mut pressed = 0;
    // SAFETY: 结构体里的字符串与按钮在调用期间有效，对话框关掉之后才返回。
    match unsafe { TaskDialogIndirect(&config, Some(&mut pressed), None, None) } {
        Ok(()) => Some(pressed),
        Err(error) => {
            tracing::error!(code = error.code().0, "the dialog could not be shown");
            None
        }
    }
}

/// 标题栏与任务栏上用应用的图标：缺省的那一个与应用无关。
unsafe extern "system" fn show_icon(
    dialog: HWND,
    notification: TASKDIALOG_NOTIFICATIONS,
    _: WPARAM,
    _: LPARAM,
    _: isize,
) -> HRESULT {
    if notification == TDN_DIALOG_CONSTRUCTED {
        // SAFETY: 对话框正在建立，句柄有效。应用的图标编进程序时用的编号就是这个；它是共享的，不需要释放。
        unsafe {
            let icon = GetModuleHandleW(None).and_then(|module| LoadIconW(Some(module.into()), IDI_APPLICATION));
            if let Ok(icon) = icon {
                for size in [ICON_SMALL, ICON_BIG] {
                    SendMessageW(dialog, WM_SETICON, Some(WPARAM(size as usize)), Some(LPARAM(icon.0 as isize)));
                }
            }
        }
    }
    S_OK
}

fn pick_folder() -> Result<PathBuf> {
    // SAFETY: 在单线程的 COM 环境里；返回的字符串由这里释放。
    unsafe {
        let dialog: IFileOpenDialog = CoCreateInstance(&FileOpenDialog, None, CLSCTX_INPROC_SERVER)?;
        dialog.SetOptions(dialog.GetOptions()? | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM)?;
        dialog.Show(front_window())?;
        let path = dialog.GetResult()?.GetDisplayName(SIGDN_FILESYSPATH)?;
        let folder = path.to_string().map(PathBuf::from);
        CoTaskMemFree(Some(path.0.cast()));
        folder.map_err(|_| windows::Win32::Foundation::E_INVALIDARG.into())
    }
}

/// 正在用的窗口，是这个应用的才算：对话框归它，出现在它上面。
fn front_window() -> Option<HWND> {
    let mut process = 0;
    // SAFETY: 没有调用条件；`process` 可写。
    unsafe {
        let window = GetForegroundWindow();
        GetWindowThreadProcessId(window, Some(&mut process));
        (!window.is_invalid() && process == GetCurrentProcessId()).then_some(window)
    }
}
