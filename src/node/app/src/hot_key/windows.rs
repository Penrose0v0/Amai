//! `RegisterHotKey`。按下时系统把 `WM_HOTKEY` 发给登记时给出的窗口。

use windows::Win32::Foundation::{ERROR_HOTKEY_ALREADY_REGISTERED, HWND, LRESULT};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    HOT_KEY_MODIFIERS, MOD_ALT, MOD_CONTROL, MOD_NOREPEAT, MOD_SHIFT, MOD_WIN, RegisterHotKey, UnregisterHotKey,
};
use windows::Win32::UI::WindowsAndMessaging::WM_HOTKEY;
use windows::core::HSTRING;

use super::{Combination, HotKeyError, Modifiers};
use crate::win32::{Kind, MessageWindow};

/// 登记到系统里的快捷键，至多一个。释放时取消登记。只在创建它的线程（主线程）上使用。
pub struct HotKeys {
    window: MessageWindow,
    is_registered: bool,
}

/// 一个窗口只登记一个，编号固定。
const ID: i32 = 1;

impl HotKeys {
    /// `on_press` 在主线程的消息循环里调用。
    pub fn new(on_press: impl Fn() + 'static) -> Result<Self, HotKeyError> {
        let window = MessageWindow::new("AmaiHotKey", &HSTRING::new(), Kind::MessageOnly, move |_, message, _, _| {
            (message == WM_HOTKEY).then(|| {
                on_press();
                LRESULT(0)
            })
        })
        .map_err(|error| HotKeyError::Refused(error.code().0))?;
        Ok(Self { window, is_registered: false })
    }

    /// 换成另一个组合；`None` 时只取消登记。失败之后一个都没有登记。
    pub fn set(&mut self, combination: Option<Combination>) -> Result<(), HotKeyError> {
        self.unregister();
        let Some(Combination { modifiers, key }) = combination else { return Ok(()) };
        // SAFETY: 窗口由本线程创建，活到 `HotKeys` 释放。
        let registered = unsafe { RegisterHotKey(Some(self.hwnd()), ID, system_modifiers(modifiers), key) };
        registered.map_err(|error| {
            let is_taken = error.code() == ERROR_HOTKEY_ALREADY_REGISTERED.to_hresult();
            if is_taken { HotKeyError::Taken } else { HotKeyError::Refused(error.code().0) }
        })?;
        self.is_registered = true;
        Ok(())
    }

    /// 检查用它扮演占着快捷键的应用：在 Windows 上登记本来就是独占的。
    #[cfg(feature = "demo")]
    pub fn hold(&mut self, combination: Combination) -> Result<(), HotKeyError> {
        self.set(Some(combination))
    }

    fn hwnd(&self) -> HWND {
        self.window.hwnd()
    }

    fn unregister(&mut self) {
        if std::mem::take(&mut self.is_registered) {
            // SAFETY: 登记时用的就是这个窗口与编号。
            if let Err(error) = unsafe { UnregisterHotKey(Some(self.hwnd()), ID) } {
                tracing::warn!(code = error.code().0, "the hot key could not be released");
            }
        }
    }
}

impl Drop for HotKeys {
    fn drop(&mut self) {
        self.unregister();
    }
}

fn system_modifiers(modifiers: Modifiers) -> HOT_KEY_MODIFIERS {
    [
        (modifiers.command, MOD_WIN),
        (modifiers.control, MOD_CONTROL),
        (modifiers.option, MOD_ALT),
        (modifiers.shift, MOD_SHIFT),
    ]
    .into_iter()
    .filter(|(held, _)| *held)
    // 按住不放时只算一次，否则面板会反复开关。
    .fold(MOD_NOREPEAT, |bits, (_, bit)| bits | bit)
}
