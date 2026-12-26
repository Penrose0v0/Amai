use std::path::PathBuf;

use tokio::sync::oneshot::Sender;
use windows::Win32::Foundation::HWND;
use windows::Win32::System::Com::{CLSCTX_INPROC_SERVER, CoCreateInstance, CoTaskMemFree};
use windows::Win32::System::Threading::GetCurrentProcessId;
use windows::Win32::UI::Controls::{
    TASKDIALOG_BUTTON, TASKDIALOGCONFIG, TDF_ALLOW_DIALOG_CANCELLATION, TDF_POSITION_RELATIVE_TO_WINDOW,
    TDF_SIZE_TO_CONTENT, TaskDialogIndirect,
};
use windows::Win32::UI::Shell::{
    FOS_FORCEFILESYSTEM, FOS_PICKFOLDERS, FileOpenDialog, IFileOpenDialog, SIGDN_FILESYSPATH,
};
use windows::Win32::UI::WindowsAndMessaging::{GetForegroundWindow, GetWindowThreadProcessId, IDCANCEL};
use windows::core::{HSTRING, PCWSTR, Result, w};

use super::Question;
use crate::win32::in_apartment;

pub(super) fn confirm(question: Question, reply: Sender<bool>) {
    in_apartment(move || {
        let answer = ask(&question).unwrap_or_else(|error| {
            tracing::error!(code = error.code().0, "the dialog could not be shown");
            false
        });
        let _ = reply.send(answer);
    });
}

pub(super) fn choose_folder(reply: Sender<Option<PathBuf>>) {
    in_apartment(move || {
        // 用户取消也以错误码返回。
        let _ = reply.send(pick_folder().ok());
    });
}

fn ask(question: &Question) -> Result<bool> {
    /// 与系统自己的按钮编号不冲突的任意值。
    const ACCEPT: i32 = 100;
    let [title, detail, accept, cancel] =
        [&question.title, &question.detail, &question.accept, &question.cancel].map(HSTRING::from);
    let button = |id, text: &HSTRING| TASKDIALOG_BUTTON { nButtonID: id, pszButtonText: PCWSTR(text.as_ptr()) };
    let buttons = [button(ACCEPT, &accept), button(IDCANCEL.0, &cancel)];
    let config = TASKDIALOGCONFIG {
        cbSize: size_of::<TASKDIALOGCONFIG>() as u32,
        hwndParent: front_window().unwrap_or_default(),
        dwFlags: TDF_ALLOW_DIALOG_CANCELLATION | TDF_POSITION_RELATIVE_TO_WINDOW | TDF_SIZE_TO_CONTENT,
        pszWindowTitle: w!("Amai"),
        pszMainInstruction: PCWSTR(title.as_ptr()),
        pszContent: PCWSTR(detail.as_ptr()),
        cButtons: buttons.len() as u32,
        pButtons: buttons.as_ptr(),
        nDefaultButton: ACCEPT,
        ..Default::default()
    };
    let mut pressed = 0;
    // SAFETY: 结构体里的字符串与按钮在调用期间有效，对话框关掉之后才返回。
    unsafe { TaskDialogIndirect(&config, Some(&mut pressed), None, None) }?;
    Ok(pressed == ACCEPT)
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
