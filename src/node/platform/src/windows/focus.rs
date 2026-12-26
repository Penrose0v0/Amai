//! 键盘焦点在哪个窗口。

use windows::Win32::Foundation::HWND;
use windows::Win32::UI::WindowsAndMessaging::{
    GUITHREADINFO, GetForegroundWindow, GetGUIThreadInfo, GetWindowThreadProcessId,
};

/// 前台窗口，以及其中有键盘焦点的窗口。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Focus {
    pub front: HWND,
    /// 标准控件各有自己的，其他界面框架往往整个窗口只有一个。
    pub control: Option<HWND>,
}

// SAFETY: 窗口句柄只是编号，可以在任意线程上使用。
unsafe impl Send for Focus {}

impl Focus {
    /// 只读取系统记录的状态，不向窗口发消息，几微秒。正在切换窗口时没有。
    pub fn now() -> Option<Self> {
        // SAFETY: 没有前提。
        let front = unsafe { GetForegroundWindow() };
        if front.is_invalid() {
            return None;
        }
        let mut info = GUITHREADINFO { cbSize: size_of::<GUITHREADINFO>() as u32, ..GUITHREADINFO::default() };
        // SAFETY: 结构的大小已经填好。
        let read = unsafe { GetGUIThreadInfo(GetWindowThreadProcessId(front, None), &mut info) };
        let control = read.is_ok().then_some(info.hwndFocus).filter(|control| !control.is_invalid());
        Some(Self { front, control })
    }
}
