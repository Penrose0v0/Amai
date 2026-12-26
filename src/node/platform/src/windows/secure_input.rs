//! 用户是不是正在密码框里输入。
//!
//! 系统没有一个"安全输入"的开关，只能看有键盘焦点的控件是不是密码框。每次采集之前都要问，所以先看不用打扰
//! 目标应用就能知道的：
//!
//! 1. 接收输入的是安全桌面（UAC 提示、锁屏、登录）：当作正在输入。
//! 2. 焦点在标准控件上：窗口的类与样式就说明了它是不是密码框。
//! 3. 上次问过之后没有任何输入，焦点也还在同一个窗口：没有人打过字，答案照旧。"最近一次输入的时刻"由系统记录，
//!    不会漏。焦点变化的事件没有用：订阅它会让桌面上每个应用都开始产生事件，漏掉一次答案就错了。
//! 4. 其余的向目标应用问一次焦点元素（UI Automation，通常 1–3 毫秒）。
//!
//! 问不到就是 `Unknown`：没有回应、窗口的权限更高、网页的控件树还没有送到。应用根本不说焦点在哪个控件上的
//! （自己画界面又不支持辅助功能）没有办法知道，按没有处理：否则它在前台时就什么都不能采集。

use std::sync::atomic::AtomicUsize;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use amai_node_core::platform::{SecureInput, SecureInputDetector};
use windows::Win32::Foundation::{HANDLE, HWND};
use windows::Win32::System::StationsAndDesktops::{
    CloseDesktop, DESKTOP_CONTROL_FLAGS, DESKTOP_READOBJECTS, GetUserObjectInformationW, HDESK, OpenInputDesktop,
    UOI_NAME,
};
use windows::Win32::UI::Accessibility::{
    UIA_BoundingRectanglePropertyId, UIA_ClassNamePropertyId, UIA_ControlTypePropertyId, UIA_DocumentControlTypeId,
    UIA_IsPasswordPropertyId, UIA_PaneControlTypeId,
};
use windows::Win32::UI::WindowsAndMessaging::{
    GUITHREADINFO, GetForegroundWindow, GetGUIThreadInfo, GetWindowThreadProcessId, IsHungAppWindow,
};

use super::controls::{is_password_edit, is_standard};
use super::engine::{OPENED, chromium_process};
use super::input::{elapsed_seconds, last_input_tick, tick_now};
use super::process::is_more_privileged;
use super::uia::{Client, ClientThread, Element, View, cached_text};
use super::windows::{rect, window_process};

/// 由有键盘焦点的控件判断。
pub struct SystemSecureInputDetector {
    thread: ClientThread,
    last: Mutex<Option<Answer>>,
}

/// 上一次向应用问到的。
#[derive(Clone, Copy)]
struct Answer {
    focus: Focus,
    /// 问的时候，最近一次输入的时刻。
    input: u32,
    is_password: bool,
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Focus {
    front: HWND,
    /// 有焦点的窗口：标准控件各有自己的，其他界面框架往往整个窗口只有一个。
    control: Option<HWND>,
}

// SAFETY: 窗口句柄只是编号，可以在任意线程上使用。
unsafe impl Send for Focus {}

impl Default for SystemSecureInputDetector {
    fn default() -> Self {
        Self { thread: ClientThread::new("amai-focus", Arc::new(AtomicUsize::new(0))), last: Mutex::new(None) }
    }
}

impl SecureInputDetector for SystemSecureInputDetector {
    /// 多数时候不到 0.1 毫秒，要问应用时几毫秒，最长约 [`SystemSecureInputDetector::LIMIT`]。
    fn secure_input(&self) -> SecureInput {
        if !is_user_desktop_active() {
            return SecureInput::Active;
        }
        match self.is_password_focused() {
            Some(true) => SecureInput::Active,
            Some(false) => SecureInput::Inactive,
            None => SecureInput::Unknown,
        }
    }
}

impl SystemSecureInputDetector {
    /// 有的应用第一次被问到时才建立它的控件树，要一两百毫秒。
    const LIMIT: Duration = Duration::from_millis(400);
    /// 应用处理完一次输入需要的时间。刚按过 Tab 就问，焦点可能还没有移过去，那时的答案不记。
    const SETTLED_SECONDS: f64 = 0.3;

    fn is_password_focused(&self) -> Option<bool> {
        let focus = Focus::now()?;
        let pid = window_process(focus.front);
        // 自己的窗口不会被采集。
        if pid == std::process::id() {
            return Some(false);
        }
        if let Some(is_password) = focus.control.and_then(answer_of_standard_control) {
            return Some(is_password);
        }
        let input = last_input_tick()?;
        if let Some(answer) = *self.last()
            && answer.focus == focus
            && answer.input == input
        {
            return Some(answer.is_password);
        }
        // SAFETY: 句柄可以无效。
        if unsafe { IsHungAppWindow(focus.front) }.as_bool() || is_more_privileged(pid) {
            return None;
        }
        let is_password = self.thread.call(Self::LIMIT, move |client| ask(client, focus)).ok().flatten()?;
        if elapsed_seconds(input, tick_now()) >= Self::SETTLED_SECONDS {
            *self.last() = Some(Answer { focus, input, is_password });
        }
        Some(is_password)
    }

    fn last(&self) -> std::sync::MutexGuard<'_, Option<Answer>> {
        self.last.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

impl Focus {
    /// 正在切换窗口时没有。
    fn now() -> Option<Self> {
        // SAFETY: 没有前提。
        let front = unsafe { GetForegroundWindow() };
        if front.is_invalid() {
            return None;
        }
        let mut info = GUITHREADINFO { cbSize: size_of::<GUITHREADINFO>() as u32, ..GUITHREADINFO::default() };
        // SAFETY: 结构的大小已经填好。只读取系统记录的状态，不向窗口发消息。
        let read = unsafe { GetGUIThreadInfo(GetWindowThreadProcessId(front, None), &mut info) };
        let control = read.is_ok().then_some(info.hwndFocus).filter(|control| !control.is_invalid());
        Some(Self { front, control })
    }
}

/// 接收输入的是用户自己的桌面。
fn is_user_desktop_active() -> bool {
    struct Desktop(HDESK);
    impl Drop for Desktop {
        fn drop(&mut self) {
            // SAFETY: 句柄由 `OpenInputDesktop` 得到，只关一次。
            let _ = unsafe { CloseDesktop(self.0) };
        }
    }
    // SAFETY: 没有前提。安全桌面不让普通进程打开。
    let Ok(desktop) = (unsafe { OpenInputDesktop(DESKTOP_CONTROL_FLAGS(0), false, DESKTOP_READOBJECTS) }) else {
        return false;
    };
    let desktop = Desktop(desktop);
    let mut name = [0u16; 32];
    // SAFETY: 缓冲区的大小（字节）照实给出。
    let read = unsafe {
        GetUserObjectInformationW(
            HANDLE(desktop.0.0),
            UOI_NAME,
            Some(name.as_mut_ptr().cast()),
            size_of_val(&name) as u32,
            None,
        )
    };
    let name = &name[..name.iter().position(|unit| *unit == 0).unwrap_or(name.len())];
    read.is_ok() && String::from_utf16_lossy(name) == "Default"
}

/// 焦点所在的标准控件是不是密码框。不是标准控件的没有。
fn answer_of_standard_control(control: HWND) -> Option<bool> {
    /// 不能打字的，以及不会是密码框的。对话框自己有焦点说明里面没有控件有焦点。
    const WITHOUT_PASSWORD: [&str; 14] = [
        "Button",
        "ComboBox",
        "ComboLBox",
        "ListBox",
        "SysListView32",
        "SysTreeView32",
        "SysTabControl32",
        "SysHeader32",
        "ToolbarWindow32",
        "msctls_trackbar32",
        "msctls_updown32",
        "ScrollBar",
        "#32770",
        "ConsoleWindowClass",
    ];
    is_password_edit(control)
        .or_else(|| WITHOUT_PASSWORD.iter().any(|class| is_standard(control, class)).then_some(false))
}

/// 向应用问焦点元素是不是密码框。
fn ask(client: &Client, focus: Focus) -> Option<bool> {
    /// 第一次去问浏览器时，网页的控件树要过几十毫秒才送到。
    const PAGE_WAIT: Duration = Duration::from_millis(200);
    const POLL: Duration = Duration::from_millis(10);
    let is_web = chromium_process(focus.front).is_some_and(|pid| OPENED.enter(focus.front, pid).is_some());
    let properties =
        [UIA_IsPasswordPropertyId, UIA_ControlTypePropertyId, UIA_ClassNamePropertyId, UIA_BoundingRectanglePropertyId];
    let request = client.element_request(View::Raw, &properties).ok()?;
    let started = Instant::now();
    loop {
        let element = client.focused(&request).ok()?;
        // 问的过程中换了窗口，答的可能是另一个。
        if Focus::now()? != focus {
            return None;
        }
        // SAFETY: 读取随元素一起取回的缓存。
        let is_password = unsafe { element.CachedIsPassword() }.ok()?.as_bool();
        if is_password || !(is_web && is_page_pending(&element)) {
            return Some(is_password);
        }
        if started.elapsed() >= PAGE_WAIT {
            return None;
        }
        std::thread::sleep(POLL);
    }
}

/// 焦点在网页里，而网页的控件树还没有送到：答的是浏览器放页面的那块区域（有类名，网页里的元素没有），
/// 或者还没有位置的空文档。
fn is_page_pending(element: &Element) -> bool {
    // SAFETY: 读取随元素一起取回的缓存。
    let (kind, frame) = unsafe { (element.CachedControlType(), element.CachedBoundingRectangle()) };
    let kind = kind.unwrap_or_default();
    kind == UIA_PaneControlTypeId && cached_text(element, UIA_ClassNamePropertyId).is_some()
        || kind == UIA_DocumentControlTypeId && frame.map_or(true, |frame| rect(frame).is_empty())
}
