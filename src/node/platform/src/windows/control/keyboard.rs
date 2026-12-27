//! 键码、键盘布局与输入法。

use amai_node_core::control::keys::{Key, KeyStroke, NamedKey};
use windows::Win32::Foundation::{HWND, LPARAM, WPARAM};
use windows::Win32::UI::Input::Ime::ImmGetDefaultIMEWnd;
use windows::Win32::UI::Input::KeyboardAndMouse::{
    GetKeyboardLayout, HKL, KEYBD_EVENT_FLAGS, KEYEVENTF_EXTENDEDKEY, MAPVK_VK_TO_VSC, MapVirtualKeyExW, VIRTUAL_KEY,
    VK_BACK, VK_CONTROL, VK_DELETE, VK_DOWN, VK_END, VK_ESCAPE, VK_F1, VK_HOME, VK_LEFT, VK_LWIN, VK_MENU, VK_NEXT,
    VK_PRIOR, VK_RETURN, VK_RIGHT, VK_SHIFT, VK_SPACE, VK_TAB, VK_UP, VkKeyScanExW,
};
use windows::Win32::UI::WindowsAndMessaging::{
    GetWindowThreadProcessId, SMTO_ABORTIFHUNG, SMTO_BLOCK, SendMessageTimeoutW, WM_IME_CONTROL,
};

use crate::windows::focus::Focus;

/// 一个要按的键。扫描码给直接读键盘的程序用。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct KeyPress {
    pub key: VIRTUAL_KEY,
    pub scan: u16,
}

impl KeyPress {
    fn new(key: VIRTUAL_KEY, layout: HKL) -> Self {
        // SAFETY: 没有前提；没有对应的扫描码时是 0。
        let scan = unsafe { MapVirtualKeyExW(key.0.into(), MAPVK_VK_TO_VSC, Some(layout)) };
        Self { key, scan: scan as u16 }
    }

    /// 与小键盘共用扫描码的那些键要另外标明，否则会被当成小键盘上的数字。
    pub fn flags(self) -> KEYBD_EVENT_FLAGS {
        const EXTENDED: [VIRTUAL_KEY; 10] =
            [VK_LEFT, VK_RIGHT, VK_UP, VK_DOWN, VK_HOME, VK_END, VK_PRIOR, VK_NEXT, VK_DELETE, VK_LWIN];
        if EXTENDED.contains(&self.key) { KEYEVENTF_EXTENDEDKEY } else { KEYBD_EVENT_FLAGS(0) }
    }
}

pub(super) fn named(key: NamedKey) -> KeyPress {
    KeyPress::new(virtual_key(key), HKL::default())
}

fn virtual_key(key: NamedKey) -> VIRTUAL_KEY {
    match key {
        NamedKey::Return => VK_RETURN,
        NamedKey::Tab => VK_TAB,
        NamedKey::Space => VK_SPACE,
        NamedKey::Escape => VK_ESCAPE,
        NamedKey::Backspace => VK_BACK,
        NamedKey::Delete | NamedKey::ForwardDelete => VK_DELETE,
        NamedKey::Left => VK_LEFT,
        NamedKey::Right => VK_RIGHT,
        NamedKey::Down => VK_DOWN,
        NamedKey::Up => VK_UP,
        NamedKey::Home => VK_HOME,
        NamedKey::End => VK_END,
        NamedKey::PageUp => VK_PRIOR,
        NamedKey::PageDown => VK_NEXT,
        NamedKey::Function(number) => VIRTUAL_KEY(VK_F1.0 + u16::from(number.clamp(1, 12)) - 1),
    }
}

/// 要按住的键与最后按的键。字符在哪个键上，由收到它的窗口的键盘布局决定；布局上没有时为 `None`。
pub(super) fn resolve(stroke: &KeyStroke, front: HWND) -> Option<(Vec<KeyPress>, KeyPress)> {
    // SAFETY: 没有前提；窗口已经关掉时线程是 0，得到的是当前线程的布局。
    let layout = unsafe { GetKeyboardLayout(GetWindowThreadProcessId(front, None)) };
    let mut modifiers = stroke.modifiers;
    let key = match stroke.key {
        Key::Named(key) => virtual_key(key),
        Key::Character(character) => {
            let mut units = [0; 2];
            let &mut [unit] = character.encode_utf16(&mut units) else { return None };
            // SAFETY: 没有前提。
            let found = unsafe { VkKeyScanExW(unit, layout) };
            let (key, held) = scanned(found)?;
            modifiers.shift |= held & 1 != 0;
            modifiers.control |= held & 2 != 0;
            modifiers.alt |= held & 4 != 0;
            key
        }
    };
    let held = [
        (modifiers.control, VK_CONTROL),
        (modifiers.alt, VK_MENU),
        (modifiers.shift, VK_SHIFT),
        (modifiers.command, VK_LWIN),
    ];
    let held = held.into_iter().filter(|(is_held, _)| *is_held).map(|(_, key)| KeyPress::new(key, layout));
    Some((held.collect(), KeyPress::new(key, layout)))
}

/// `VkKeyScanEx` 的答案：低字节是键，高字节的前三位是要按住的 Shift、Ctrl、Alt，再高的是我们按不了的。
fn scanned(found: i16) -> Option<(VIRTUAL_KEY, u8)> {
    let [key, held] = found.to_le_bytes();
    (found != -1 && held <= 7).then_some((VIRTUAL_KEY(key.into()), held))
}

/// 输入期间关掉输入法，释放时恢复：打开着的中文、日文输入法会把按键当作拼写。
///
/// 问不到、关不掉的照常输入：文字不经过键盘，输入法多数原样放过，影响的只有单个字母的按键。
pub(super) struct ClosedInputMethod(Option<HWND>);

impl ClosedInputMethod {
    const IS_OPEN: usize = 5;
    const SET_OPEN: usize = 6;

    pub fn of(front: HWND) -> Self {
        let control = Focus::now().filter(|focus| focus.front == front).and_then(|focus| focus.control);
        // SAFETY: 句柄可以无效，那时没有输入法窗口。
        let window = unsafe { ImmGetDefaultIMEWnd(control.unwrap_or(front)) };
        let is_open = !window.is_invalid() && ask(window, Self::IS_OPEN, 0).is_some_and(|answer| answer != 0);
        Self((is_open && ask(window, Self::SET_OPEN, 0).is_some()).then_some(window))
    }
}

impl Drop for ClosedInputMethod {
    fn drop(&mut self) {
        /// 应用按顺序处理按键，太早打开，最后几个字会落进输入法。
        const SETTLE: std::time::Duration = std::time::Duration::from_millis(150);
        if let Some(window) = self.0 {
            std::thread::sleep(SETTLE);
            if ask(window, Self::SET_OPEN, 1).is_none() {
                tracing::warn!(target: "device_control", "the input method could not be restored");
            }
        }
    }
}

/// 向输入法窗口发一条控制消息。没有回应时为 `None`。
fn ask(window: HWND, command: usize, value: isize) -> Option<usize> {
    const LIMIT_MS: u32 = 200;
    let mut answer = 0;
    // SAFETY: 消息只带数值；输出指针有效；对方没有回应时到时返回。
    let sent = unsafe {
        SendMessageTimeoutW(
            window,
            WM_IME_CONTROL,
            WPARAM(command),
            LPARAM(value),
            SMTO_ABORTIFHUNG | SMTO_BLOCK,
            LIMIT_MS,
            Some(&mut answer),
        )
    };
    (sent.0 != 0).then_some(answer)
}

#[cfg(test)]
mod tests {
    use windows::Win32::UI::Input::KeyboardAndMouse::{VK_A, VK_F5};

    use super::*;

    #[test]
    fn keys_that_need_more_than_shift_control_and_alt_are_refused() {
        assert_eq!(scanned(0x0141), Some((VK_A, 1)));
        assert_eq!(scanned(0x0651), Some((VIRTUAL_KEY(0x51), 6)));
        assert_eq!(scanned(-1), None);
        assert_eq!(scanned(0x0841), None);
    }

    #[test]
    fn letters_are_where_the_layout_says() {
        let resolve = |text| resolve(&KeyStroke::parse(text).unwrap(), HWND::default());
        // 每种键盘布局上都有 a（或者要先切换，那时没有）。
        if let Some((held, key)) = resolve("ctrl+shift+a") {
            let held: Vec<_> = held.iter().map(|key| key.key).collect();
            assert_eq!((held, key.key), (vec![VK_CONTROL, VK_SHIFT], VK_A));
            assert_ne!(key.scan, 0);
        }
        assert_eq!(resolve("好"), None);
        assert_eq!(resolve("👋"), None);
        let (held, key) = resolve("win+left").unwrap();
        assert_eq!((held[0].key, key.key), (VK_LWIN, VK_LEFT));
        assert_eq!((key.flags(), named(NamedKey::Return).flags()), (KEYEVENTF_EXTENDEDKEY, KEYBD_EVENT_FLAGS(0)));
        assert_eq!(named(NamedKey::Function(5)).key, VK_F5);
    }
}
