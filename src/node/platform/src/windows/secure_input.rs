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
//! 问不到就是 `Unknown`：没有回应、窗口的权限更高、网页的控件树还没有送到、Firefox 还不知道焦点在页面的哪里。应用根本
//! 不说焦点在哪个控件上的（自己画界面又不支持辅助功能）没有办法知道，按没有处理：否则它在前台时就什么都不能采集。

use std::cell::RefCell;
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
    UIA_IsPasswordPropertyId, UIA_PaneControlTypeId, UIA_WindowControlTypeId,
};
use windows::Win32::UI::WindowsAndMessaging::IsHungAppWindow;

use super::controls::{is_password_edit, is_standard};
use super::engine::{Engine, OPENED, web_content};
use super::focus::Focus;
use super::input::{elapsed_seconds, last_input_tick, tick_now};
use super::process::is_more_privileged;
use super::uia::{Client, ClientThread, Element, View, cached_text};
use super::windows::{creator_of, rect, window_process};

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

/// 接收输入的是用户自己的桌面。
pub(super) fn is_user_desktop_active() -> bool {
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
    // 有键盘焦点的窗口就在前台，随时可以问。
    let web = web_content(focus.front).and_then(|(engine, pid)| Some((engine, OPENED.enter(focus.front, pid)?)));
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
        if unsafe { element.CachedIsPassword() }.ok()?.as_bool() {
            return Some(true);
        }
        match web {
            Some((_, since)) if is_page_pending(&element, since) => {}
            Some((Engine::Gecko, _)) => return is_focus_known(client, focus.front, &element).then_some(false),
            _ => return Some(false),
        }
        if started.elapsed() >= PAGE_WAIT {
            return None;
        }
        std::thread::sleep(POLL);
    }
}

/// 焦点在网页里，而网页的控件树还没有送到。`since` 是第一次去问的时刻。
fn is_page_pending(element: &Element, since: Instant) -> bool {
    /// 辅助功能服务启动要这么久，这期间说不出焦点。
    const WARM_UP: Duration = Duration::from_secs(2);
    // SAFETY: 读取随元素一起取回的缓存。
    let (kind, frame) = unsafe { (element.CachedControlType(), element.CachedBoundingRectangle()) };
    let kind = kind.unwrap_or_default();
    let has_class = || cached_text(element, UIA_ClassNamePropertyId).is_some();
    // 还没有位置的空文档。
    kind == UIA_DocumentControlTypeId && frame.map_or(true, |frame| rect(frame).is_empty())
        // Chromium 放页面的那块区域。它有类名，网页里的元素没有。
        || kind == UIA_PaneControlTypeId && has_class()
        // 整个窗口。
        || kind == UIA_WindowControlTypeId && has_class() && since.elapsed() < WARM_UP
}

/// 最近问过的 Firefox，见 [`is_focus_known`]。
struct Gecko {
    pid: u32,
    /// 辅助功能刚启动时就有焦点的页面，里面有密码框。
    doubtful: Option<Element>,
}

thread_local! {
    /// 只留一个：换到另一个再换回来，不过是重新确认一次。
    static GECKO: RefCell<Option<Gecko>> = const { RefCell::new(None) };
}

/// Firefox 的辅助功能由第一次提问启动，那之前就有的焦点它不知道：答的是整个页面，哪怕用户正在里面的密码框里输入。
/// 焦点再动一次之后就准了。所以第一次问时答的是页面、而页面里有密码框的，在焦点离开这个元素之前都算不知道。
fn is_focus_known(client: &Client, window: HWND, element: &Element) -> bool {
    let pid = creator_of(window);
    GECKO.with_borrow_mut(|known| {
        let doubtful = match known.take() {
            Some(gecko) if gecko.pid == pid => gecko.doubtful.filter(|page| client.is_same(page, element)),
            _ => {
                // SAFETY: 读取随元素一起取回的缓存。
                let is_page = unsafe { element.CachedControlType() } == Ok(UIA_DocumentControlTypeId);
                (is_page && client.has_password_field(element) != Ok(false)).then(|| element.clone())
            }
        };
        let is_known = doubtful.is_none();
        *known = Some(Gecko { pid, doubtful });
        is_known
    })
}
