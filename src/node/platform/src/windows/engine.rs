//! 应用用什么画出内容。它决定怎样读控件树，以及读一次会不会改变那个应用的状态。
//!
//! Chromium（浏览器、Electron、WebView2）平时不建立网页的控件树，有客户端来问才开始，**并一直保持到它退出**，之后每次
//! 页面变化都要多花时间与内存去维护。问到什么程度，它就打开到什么程度（Chrome 159、Edge 159、Electron 45 上的实测）：
//!
//! | 问的内容 | 它打开的 |
//! |---|---|
//! | 只问位置、窗口句柄、键盘焦点 | 只有浏览器自己的界面，没有网页 |
//! | 角色、名字、值、是不是密码框 | 网页内容 |
//! | 文字模式（TextPattern），哪怕只问有没有 | 完整模式。Electron 应用会认为有屏幕阅读器在用（`accessibilitySupportEnabled` 变为真），VS Code 据此切换到读屏模式并弹出提示 |
//!
//! 所以这里的规则是：只读到过前台的应用；读控件树时不向 Chromium 要文字模式；对 Electron 任何时候都不要。

use std::collections::VecDeque;
use std::path::Path;
use std::sync::{Mutex, PoisonError};
use std::time::Instant;

use windows::Win32::Foundation::{HWND, LPARAM, TRUE};
use windows::Win32::UI::WindowsAndMessaging::{EnumChildWindows, GetForegroundWindow, IsWindowVisible};
use windows::core::BOOL;

use super::windows::{class_name, creator_of, window_process};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Engine {
    /// 系统的与各种原生界面框架。控件树一直都在。
    Native,
    Chromium,
    /// Firefox。
    Gecko,
}

impl Engine {
    /// 窗口类说明这里开始是网页引擎的内容。
    pub fn of_class(class: &str) -> Option<Self> {
        if class.starts_with("Chrome_") {
            Some(Self::Chromium)
        } else if class.starts_with("Mozilla") {
            Some(Self::Gecko)
        } else {
            None
        }
    }

    /// UIA 的 `FrameworkId`。嵌在原生界面里、没有自己窗口的网页只有它能说明。
    pub fn of_framework(framework: &str) -> Option<Self> {
        match framework {
            "Chrome" => Some(Self::Chromium),
            "Gecko" => Some(Self::Gecko),
            _ => None,
        }
    }

    pub fn is_web(self) -> bool {
        self != Self::Native
    }
}

/// 窗口里看得见的 Chromium 内容由哪个进程提供：窗口本身，或嵌在里面的 WebView2。只查窗口，不发消息。
pub(super) fn chromium_process(window: HWND) -> Option<u32> {
    if Engine::of_class(&class_name(window)) == Some(Engine::Chromium) {
        return Some(creator_of(window));
    }
    let mut found = None::<u32>;
    // SAFETY: 回调只在调用期间执行，`found` 在这期间独占地交给它。返回值没有意义。
    let _ = unsafe { EnumChildWindows(Some(window), Some(find_chromium), LPARAM(&raw mut found as isize)) };
    found
}

unsafe extern "system" fn find_chromium(window: HWND, found: LPARAM) -> BOOL {
    // SAFETY: 句柄来自枚举。
    let is_visible = unsafe { IsWindowVisible(window) }.as_bool();
    if !is_visible || Engine::of_class(&class_name(window)) != Some(Engine::Chromium) {
        return TRUE;
    }
    // SAFETY: `found` 是 `chromium_process` 里那个变量的地址，枚举期间没有别的引用。
    unsafe { *(found.0 as *mut Option<u32>) = Some(creator_of(window)) };
    BOOL(0)
}

/// 窗口所属的应用正在前台。
pub(super) fn is_in_front(window: HWND) -> bool {
    // SAFETY: 没有前提。
    let front = unsafe { GetForegroundWindow() };
    !front.is_invalid() && (front == window || window_process(front) == window_process(window))
}

/// 已经打开了网页控件树的 Chromium 进程，与第一次去问的时刻。
pub(super) struct OpenedProcesses(Mutex<VecDeque<(u32, Instant)>>);

/// 读控件树、查密码框、取选区都会打开它，所以是进程里共用的一份。
pub(super) static OPENED: OpenedProcesses = OpenedProcesses(Mutex::new(VecDeque::new()));

impl OpenedProcesses {
    /// 同时开着的浏览器与 Electron 应用不会有这么多。挤掉的只是要等它再到前台才读。
    const CAPACITY: usize = 64;

    /// 能不能去问 `window` 里由 `pid` 提供的网页内容：问过的随时可以，没问过的只在它到了前台时开始。
    /// 返回第一次去问的时刻。
    pub fn enter(&self, window: HWND, pid: u32) -> Option<Instant> {
        let mut processes = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some((_, since)) = processes.iter().find(|(known, _)| *known == pid) {
            return Some(*since);
        }
        if !is_in_front(window) {
            return None;
        }
        if processes.len() >= Self::CAPACITY {
            processes.pop_front();
        }
        let now = Instant::now();
        processes.push_back((pid, now));
        Some(now)
    }
}

/// 可执行文件属于 Electron 应用：旁边带着打包的网页代码。
pub(super) fn is_electron(executable: &Path) -> bool {
    let Some(resources) = executable.parent().map(|directory| directory.join("resources")) else { return false };
    ["app.asar", "app", "default_app.asar"].iter().any(|name| resources.join(name).exists())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn web_engines_are_recognized_by_window_class_and_framework() {
        assert_eq!(Engine::of_class("Chrome_WidgetWin_1"), Some(Engine::Chromium));
        assert_eq!(Engine::of_class("Chrome_RenderWidgetHostHWND"), Some(Engine::Chromium));
        assert_eq!(Engine::of_class("MozillaWindowClass"), Some(Engine::Gecko));
        assert_eq!(Engine::of_class("CabinetWClass"), None);
        assert_eq!(Engine::of_framework("Chrome"), Some(Engine::Chromium));
        assert_eq!(Engine::of_framework("XAML"), None);
    }

    #[test]
    fn electron_apps_carry_their_web_code_next_to_the_executable() {
        let directory = tempfile::tempdir().unwrap();
        let executable = directory.path().join("Example.exe");
        assert!(!is_electron(&executable));
        std::fs::create_dir(directory.path().join("resources")).unwrap();
        assert!(!is_electron(&executable));
        std::fs::write(directory.path().join("resources").join("app.asar"), b"").unwrap();
        assert!(is_electron(&executable));
    }
}
