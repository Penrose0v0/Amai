//! 前台应用。
//!
//! 系统的"前台窗口"不总是用户在用的应用：按下 Alt+Tab、打开开始菜单、点任务栏或托盘时，系统界面自己的窗口会短暂地
//! 到前台；带托盘图标的应用弹出菜单之前，会先激活自己的一个看不见的窗口。这些都不算切换，前台应用仍是之前的那个。

use std::cell::Cell;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use amai_node_core::platform::{FrontmostApp, FrontmostAppSource, Subscription};
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::UI::Accessibility::{HWINEVENTHOOK, SetWinEventHook, UnhookWinEvent};
use windows::Win32::UI::WindowsAndMessaging::{
    EVENT_SYSTEM_FOREGROUND, GetForegroundWindow, KillTimer, PostMessageW, SetTimer, WINEVENT_OUTOFCONTEXT, WM_APP,
    WM_TIMER,
};

use super::messages::{MessageThread, Receiver, WindowKind};
use super::windows::{
    AppResolver, PhysicalPixels, class_name, creator_of, frame, is_normal, is_on_screen, top_level_windows,
    window_behind, window_id, window_process,
};

/// 由前台窗口判断。各个副本共用同一份记录。
#[derive(Clone, Default)]
pub struct SystemFrontmostAppSource(Arc<Shared>);

#[derive(Default)]
struct Shared {
    apps: AppResolver,
    /// 最近一个算数的前台窗口。
    last: Mutex<Option<Window>>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Window {
    handle: HWND,
    pid: u32,
}

// SAFETY: 窗口句柄只是编号，可以在任意线程上使用。
unsafe impl Send for Window {}

impl FrontmostAppSource for SystemFrontmostAppSource {
    fn frontmost_app(&self) -> Option<FrontmostApp> {
        self.0.look().1
    }

    /// 同一个应用里换了窗口也通知。
    fn on_activation(&self, handler: Arc<dyn Fn(FrontmostApp) + Send + Sync>) -> Subscription {
        let shared = self.0.clone();
        let thread = MessageThread::spawn("amai-frontmost", WindowKind::MessageOnly, Duration::ZERO, move |window| {
            let hook = Hook::new(window)?;
            let notified = Cell::new(shared.current());
            Some(Watch { shared, handler, notified, retries: Cell::new(0), _hook: hook })
        });
        if thread.is_none() {
            tracing::error!("could not watch the foreground window; captures follow the timer only");
        }
        Subscription::new(move || drop(thread))
    }
}

impl SystemFrontmostAppSource {
    /// 前台应用的窗口编号，与窗口清单里的相同。
    pub fn focused_window(&self) -> Option<u32> {
        self.0.current().map(|window| window_id(window.handle))
    }
}

impl Shared {
    /// 前台应用的窗口。系统界面在前台时是之前的那个；它也不在屏幕上了，就取最前面的一个。
    fn current(&self) -> Option<Window> {
        let _pixels = PhysicalPixels::enter();
        let mut last = self.last.lock().unwrap_or_else(PoisonError::into_inner);
        let on_top = || top_level_windows()?.into_iter().find(|window| is_plain(*window) && is_app_window(*window));
        let window = Some(foreground())
            .filter(|front| is_app_window(*front))
            .or_else(|| last.map(|last| last.handle).filter(|last| is_app_window(*last)))
            .or_else(on_top);
        *last = window.map(|handle| Window { handle, pid: self.apps.owner_of(handle).pid });
        *last
    }

    fn look(&self) -> (Option<Window>, Option<FrontmostApp>) {
        let Some(window) = self.current() else { return (None, None) };
        let owner = self.apps.owner_of(window.handle);
        let (name, app_id) = owner.app.map_or((None, None), |app| (app.app_name.clone(), Some(app.app_id.clone())));
        // 窗口在两次读取之间关掉了，进程编号会变成 0。
        let app = (owner.pid != 0).then_some(FrontmostApp { name, app_id, pid: owner.pid });
        (Some(window), app)
    }
}

/// 系统的前台窗口。正在切换时为空；应用不再回应时，系统会换上一个替身，这里仍给出原来的窗口。
fn foreground() -> HWND {
    // SAFETY: 没有前提。
    let front = unsafe { GetForegroundWindow() };
    if class_name(front) == "Ghost" { window_behind(front).unwrap_or(front) } else { front }
}

/// 应用正在用的窗口：它在前台时是前台的那个，否则是它最靠前的普通窗口。
pub(super) fn window_of(pid: u32) -> Option<HWND> {
    let _pixels = PhysicalPixels::enter();
    let is_its = |window: &HWND| is_app_window(*window) && window_process(*window) == pid;
    let on_top = || top_level_windows()?.into_iter().find(|window| is_plain(*window) && is_its(window));
    Some(foreground()).filter(is_its).or_else(on_top)
}

/// 普通窗口或者桌面，不是浮在上面的面板与提示。
fn is_plain(window: HWND) -> bool {
    is_normal(window) || class_name(window) == "Progman"
}

/// 用户看得见、能当作"正在用的应用"的窗口。桌面算资源管理器的。
fn is_app_window(window: HWND) -> bool {
    !window.is_invalid()
        && is_on_screen(window)
        && !is_shell_surface(&class_name(window))
        && frame(window).is_some_and(|frame| !frame.is_empty())
}

/// 系统界面：不是用户切换到的应用。文件夹窗口、桌面与"运行"之类的对话框虽然也属于资源管理器，但算应用。
fn is_shell_surface(class: &str) -> bool {
    const SURFACES: [&str; 14] = [
        // 任务栏，以及收起来的托盘图标。
        "Shell_TrayWnd",
        "Shell_SecondaryTrayWnd",
        "TopLevelWindowForOverflowXamlIsland",
        "NotifyIconOverflowWindow",
        // Alt+Tab 与任务视图，以及切换过程中的占位窗口。
        "XamlExplorerHostIslandWindow",
        "MultitaskingViewFrame",
        "TaskSwitcherWnd",
        "ForegroundStaging",
        // 开始菜单、搜索、通知、表情面板。应用自己的 CoreWindow 是宿主窗口的子窗口，不会到前台。
        "Windows.UI.Core.CoreWindow",
        "ControlCenterWindow",
        "Shell_InputSwitchTopLevelWindow",
        "LauncherTipWndClass",
        // 菜单与提示。
        "#32768",
        "tooltips_class32",
    ];
    SURFACES.contains(&class)
}

// MARK: 变化

/// 前台窗口可能变了：重新看一次。
const CHANGED: u32 = WM_APP;
const RETRY: usize = 1;

struct Watch {
    shared: Arc<Shared>,
    handler: Arc<dyn Fn(FrontmostApp) + Send + Sync>,
    notified: Cell<Option<Window>>,
    retries: Cell<u32>,
    _hook: Hook,
}

impl Watch {
    /// 事件到的时候，窗口可能还没有显示出来，UWP 应用的内容也可能还没有放进它的窗口。隔一会儿再看，直到它就绪。
    const RETRY_MS: u32 = 100;
    const MAX_RETRIES: u32 = 20;

    /// 事件带来的窗口不可靠：切换过程中的几个事件会乱序到达。一律以此刻的前台窗口为准。
    fn check(&self, own: HWND) {
        let front = foreground();
        let is_settled = {
            let _pixels = PhysicalPixels::enter();
            is_app_window(front) && !is_starting(front)
        };
        if is_settled {
            let (window, app) = self.shared.look();
            if window != self.notified.replace(window)
                && let Some(app) = app
            {
                (self.handler)(app);
            }
        }
        let retries = self.retries.get();
        // SAFETY: 窗口属于当前线程。同一编号的计时器只有一个。
        unsafe {
            if is_settled || retries == 0 {
                let _ = KillTimer(Some(own), RETRY);
            } else {
                self.retries.set(retries - 1);
                SetTimer(Some(own), RETRY, Self::RETRY_MS, None);
            }
        }
    }
}

impl Receiver for Watch {
    fn receive(&self, window: HWND, message: u32, wide: WPARAM, _long: LPARAM) -> Option<LRESULT> {
        match message {
            CHANGED => self.retries.set(Self::MAX_RETRIES),
            WM_TIMER if wide.0 == RETRY => {}
            _ => return None,
        }
        self.check(window);
        Some(LRESULT(0))
    }
}

/// UWP 应用的窗口已经在前台，里面还没有应用的内容，说不出它属于哪个进程。
fn is_starting(window: HWND) -> bool {
    class_name(window) == "ApplicationFrameWindow" && window_process(window) == creator_of(window)
}

/// 前台窗口变化的钩子。回调在设置它的线程上执行，不会注入到别的进程。
struct Hook(HWINEVENTHOOK);

thread_local! {
    /// 钩子的回调没有自己的参数，由它找到同一线程上的窗口。
    static TARGET: Cell<HWND> = const { Cell::new(HWND(std::ptr::null_mut())) };
}

impl Hook {
    fn new(window: HWND) -> Option<Self> {
        TARGET.set(window);
        // SAFETY: 回调函数一直有效；当前线程有消息循环。
        let hook = unsafe {
            SetWinEventHook(
                EVENT_SYSTEM_FOREGROUND,
                EVENT_SYSTEM_FOREGROUND,
                None,
                Some(foreground_changed),
                0,
                0,
                WINEVENT_OUTOFCONTEXT,
            )
        };
        (!hook.is_invalid()).then_some(Self(hook))
    }
}

impl Drop for Hook {
    fn drop(&mut self) {
        // SAFETY: 在设置它的线程上取消。
        let _ = unsafe { UnhookWinEvent(self.0) };
    }
}

unsafe extern "system" fn foreground_changed(
    _hook: HWINEVENTHOOK,
    _event: u32,
    _window: HWND,
    _object: i32,
    _child: i32,
    _thread: u32,
    _time: u32,
) {
    // 只留个记号：连着来的几个事件合起来看一次，也不在系统的回调里做事。
    // SAFETY: 窗口属于当前线程。
    let _ = unsafe { PostMessageW(Some(TARGET.get()), CHANGED, WPARAM(0), LPARAM(0)) };
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shell_surfaces_are_not_apps_but_folders_and_the_desktop_are() {
        for class in ["Shell_TrayWnd", "XamlExplorerHostIslandWindow", "Windows.UI.Core.CoreWindow", "#32768"] {
            assert!(is_shell_surface(class), "{class}");
        }
        for class in ["CabinetWClass", "Progman", "WorkerW", "#32770", "ApplicationFrameWindow", "Notepad"] {
            assert!(!is_shell_surface(class), "{class}");
        }
    }

    #[test]
    fn a_missing_window_is_not_an_app() {
        assert!(!is_app_window(HWND::default()));
        assert!(!is_starting(HWND::default()));
    }
}
