//! Windows 的助手面板：置顶、没有边框的窗口，不进任务栏与 Alt+Tab。
//!
//! Windows 没有"得到键盘而不切换窗口"这回事：面板出现时，前台就是它。所以在它出现之前记下前台的窗口（核心也在这时读好焦点），
//! 收起时还回去。

use std::cell::{Cell, RefCell};
use std::path::{Path, PathBuf};
use std::ptr;

use tauri::utils::config::Color;
use tauri::{AppHandle, Manager, WebviewWindow, WebviewWindowBuilder, Wry};
use windows::Win32::Foundation::{HWND, POINT, RECT};
use windows::Win32::Graphics::Dwm::{
    DWM_SYSTEMBACKDROP_TYPE, DWMSBT_TRANSIENTWINDOW, DWMWA_SYSTEMBACKDROP_TYPE, DWMWA_USE_IMMERSIVE_DARK_MODE,
    DWMWINDOWATTRIBUTE, DwmSetWindowAttribute,
};
use windows::Win32::Graphics::Gdi::{
    GetMonitorInfoW, HMONITOR, MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromPoint, MonitorFromWindow,
};
use windows::Win32::UI::Accessibility::{HWINEVENTHOOK, SetWinEventHook};
use windows::Win32::UI::HiDpi::GetDpiForWindow;
use windows::Win32::UI::Input::KeyboardAndMouse::{INPUT, INPUT_MOUSE, SendInput};
use windows::Win32::UI::WindowsAndMessaging::{
    EVENT_SYSTEM_FOREGROUND, GWL_EXSTYLE, GetCursorPos, GetForegroundWindow, GetWindowLongPtrW, GetWindowRect,
    GetWindowThreadProcessId, HWND_TOPMOST, IsIconic, IsWindowVisible, SW_HIDE, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE,
    SWP_NOZORDER, SWP_SHOWWINDOW, SetForegroundWindow, SetWindowLongPtrW, SetWindowPos, ShowWindow,
    WINEVENT_OUTOFCONTEXT, WINEVENT_SKIPOWNPROCESS, WS_EX_APPWINDOW, WS_EX_TOOLWINDOW,
};
use windows::core::{BOOL, Owned, Result};

use crate::app::Parts;
use crate::placement::Placement;

/// 缺省的位置离屏幕右下角多远（按缩放换算之前）。
const MARGIN: i32 = 20;

struct Surface {
    app: AppHandle,
    window: WebviewWindow,
    hwnd: HWND,
    /// 位置记在这里。
    file: PathBuf,
    /// 显示着时才有：前台换成别的应用时得到通知。
    foreground: Option<Owned<HWINEVENTHOOK>>,
}

thread_local! {
    /// 都在主线程上。
    static SURFACE: RefCell<Option<Surface>> = const { RefCell::new(None) };
    /// 面板之外最近在前台的窗口，收起时还给它。
    static PREVIOUS: Cell<HWND> = const { Cell::new(HWND(ptr::null_mut())) };
}

// MARK: 准备

pub(crate) fn decorate(builder: WebviewWindowBuilder<'_, Wry, AppHandle>) -> WebviewWindowBuilder<'_, Wry, AppHandle> {
    builder
        .decorations(false)
        .minimizable(false)
        .maximizable(false)
        .always_on_top(true)
        .transparent(true)
        // 透明的只是网页；窗口自己的画面没有人画时是白的，会盖住材质。系统画的黑色不透明度为 0，材质从那里露出来。
        .background_color(Color(0, 0, 0, 0))
}

/// 窗口刚建好，还没有显示。
pub(crate) fn prepare(window: &WebviewWindow, state_directory: &Path) -> tauri::Result<()> {
    let file = state_directory.join("assistant-window.json");
    let window = window.clone();
    window.app_handle().clone().run_on_main_thread(move || match window.hwnd() {
        Ok(hwnd) => {
            style(&window, hwnd);
            let app = window.app_handle().clone();
            SURFACE.set(Some(Surface { app, window, hwnd, file, foreground: None }));
        }
        Err(error) => tracing::error!(%error, "the assistant's window is gone"),
    })
}

/// 不进任务栏与 Alt+Tab；深色的磨砂材质。系统换深浅时窗口库会按系统的改回去，所以每次显示之前都设。
fn style(window: &WebviewWindow, hwnd: HWND) {
    // SAFETY: 窗口由本线程创建，还在；只改扩展样式里的两位。
    unsafe {
        let style = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
        let style = style & !(WS_EX_APPWINDOW.0 as isize) | WS_EX_TOOLWINDOW.0 as isize;
        SetWindowLongPtrW(hwnd, GWL_EXSTYLE, style);
    }
    let is_styled = set_attribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &BOOL::from(true)).and_then(|()| {
        set_attribute::<DWM_SYSTEMBACKDROP_TYPE>(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, &DWMSBT_TRANSIENTWINDOW)
    });
    // Windows 11 22H2 之前没有这种材质。
    if is_styled.is_err()
        && let Err(error) = paint(window)
    {
        tracing::warn!(%error, "the assistant panel has no background");
    }
}

/// 没有材质时由网页视图铺一层底色，否则文字直接叠在后面的窗口上。
pub(crate) fn paint(window: &WebviewWindow) -> tauri::Result<()> {
    window.set_background_color(Some(Color(0x20, 0x20, 0x20, 0xFF)))
}

fn set_attribute<T>(hwnd: HWND, attribute: DWMWINDOWATTRIBUTE, value: &T) -> Result<()> {
    // SAFETY: 指针与大小属于同一个值，类型与属性的要求一致。
    unsafe { DwmSetWindowAttribute(hwnd, attribute, ptr::from_ref(value).cast(), size_of::<T>() as u32) }
}

pub(super) fn remove() {
    SURFACE.set(None);
}

fn hwnd() -> Option<HWND> {
    SURFACE.with_borrow(|surface| surface.as_ref().map(|surface| surface.hwnd))
}

// MARK: 出现与收起

pub(super) fn will_open() {
    // SAFETY: 没有调用条件。
    PREVIOUS.set(unsafe { GetForegroundWindow() });
}

pub(super) fn show(_: &AppHandle) -> bool {
    let taken = SURFACE.with_borrow(|surface| {
        surface.as_ref().map(|surface| (surface.window.clone(), surface.hwnd, surface.file.clone()))
    });
    let Some((window, hwnd, file)) = taken else { return false };
    style(&window, hwnd);
    let placed = match Placement::read(&file).filter(Placement::is_on_screen) {
        Some(placement) => placement.apply(hwnd),
        // SAFETY: 窗口不在时得到离它最近（主）的显示器。
        None => move_to_corner(hwnd, unsafe { MonitorFromWindow(PREVIOUS.get(), MONITOR_DEFAULTTONEAREST) }),
    };
    if let Err(error) = placed {
        tracing::warn!(code = error.code().0, "the assistant panel could not be placed");
    }
    // SAFETY: 窗口由本线程创建，还在。
    let shown = unsafe {
        SetWindowPos(hwnd, Some(HWND_TOPMOST), 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW)
    };
    if shown.is_err() {
        return false;
    }
    bring_to_foreground(hwnd);
    focus_page();
    let foreground = watch_foreground();
    SURFACE.with_borrow_mut(|surface| {
        if let Some(surface) = surface {
            surface.foreground = foreground;
        }
    });
    true
}

pub(super) fn hide(give_back: bool) {
    let taken = SURFACE.with_borrow_mut(|surface| {
        surface.as_mut().map(|surface| (surface.hwnd, surface.file.clone(), surface.foreground.take()))
    });
    let Some((hwnd, file, _)) = taken else { return };
    Placement::remember(hwnd, &file);
    // SAFETY: 之前的窗口可能已经没有了，那时各个调用只是失败；面板由本线程创建。
    unsafe {
        // 固定着、用户在别处时面板不是前台，没有要还的。
        if give_back && GetForegroundWindow() == hwnd {
            let previous = PREVIOUS.get();
            if IsWindowVisible(previous).as_bool() && !IsIconic(previous).as_bool() {
                let _ = SetForegroundWindow(previous);
            }
        }
        let _ = ShowWindow(hwnd, SW_HIDE);
    }
}

/// 固定着的面板在一块显示器上，鼠标在另一块上：搬过去。
pub(super) fn come_here() -> bool {
    let Some(hwnd) = hwnd() else { return false };
    let mut mouse = POINT::default();
    // SAFETY: `mouse` 可写；显示器的句柄只用来比较与查询。
    let (under_mouse, current) = unsafe {
        if GetCursorPos(&mut mouse).is_err() {
            return false;
        }
        (MonitorFromPoint(mouse, MONITOR_DEFAULTTONEAREST), MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST))
    };
    if under_mouse == current || move_to_corner(hwnd, under_mouse).is_err() {
        return false;
    }
    bring_to_foreground(hwnd);
    true
}

/// 前台是面板，或者应用的另一个窗口。
pub(super) fn has_focus() -> bool {
    // SAFETY: 没有调用条件；`process` 可写。
    unsafe {
        let foreground = GetForegroundWindow();
        // 正在切换，之后还有通知。
        if foreground.is_invalid() {
            return true;
        }
        let mut process = 0;
        GetWindowThreadProcessId(foreground, Some(&mut process));
        process == std::process::id()
    }
}

/// 键盘给网页，而不是停在窗口上。
pub(super) fn focus_page() {
    let window = SURFACE.with_borrow(|surface| surface.as_ref().map(|surface| surface.window.clone()));
    if let Some(window) = window
        && let Err(error) = AsRef::<tauri::Webview>::as_ref(&window).set_focus()
    {
        tracing::warn!(%error, "the assistant's page did not get the keyboard");
    }
}

/// 到前台。按下快捷键、点了菜单的进程才有这个权利。
fn bring_to_foreground(hwnd: HWND) {
    // SAFETY: 窗口由本线程创建；`input` 的大小与类型一致。
    unsafe {
        if SetForegroundWindow(hwnd).as_bool() {
            return;
        }
        // 读焦点花了一会儿，用户这期间又按了别的键，权利就没有了。最后一次输入来自自己的进程也有这个权利：送一个什么也不做的
        // 鼠标事件。
        let nothing = INPUT { r#type: INPUT_MOUSE, ..Default::default() };
        SendInput(&[nothing], size_of::<INPUT>() as i32);
        if !SetForegroundWindow(hwnd).as_bool() {
            tracing::warn!("the assistant panel appeared without the keyboard");
        }
    }
}

fn watch_foreground() -> Option<Owned<HWINEVENTHOOK>> {
    let flags = WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS;
    // SAFETY: 函数的声明与系统要求的一致；在本线程的消息循环里调用它，释放句柄之后不再调用。
    unsafe {
        let hook = SetWinEventHook(
            EVENT_SYSTEM_FOREGROUND,
            EVENT_SYSTEM_FOREGROUND,
            None,
            Some(foreground_changed),
            0,
            0,
            flags,
        );
        if hook.is_invalid() {
            tracing::error!("the assistant panel will not notice when the user leaves it");
            return None;
        }
        Some(Owned::new(hook))
    }
}

unsafe extern "system" fn foreground_changed(_: HWINEVENTHOOK, _: u32, window: HWND, _: i32, _: i32, _: u32, _: u32) {
    PREVIOUS.set(window);
    let app = SURFACE.with_borrow(|surface| surface.as_ref().map(|surface| surface.app.clone()));
    if let Some(app) = app {
        app.state::<Parts>().panel.lost_focus(&app);
    }
}

// MARK: 位置

/// 这块显示器的右下角，留出任务栏。
fn move_to_corner(hwnd: HWND, monitor: HMONITOR) -> Result<()> {
    let mut info = MONITORINFO { cbSize: size_of::<MONITORINFO>() as u32, ..Default::default() };
    let flags = SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE;
    // SAFETY: `info` 与 `rect` 可写，大小已经填好；窗口由本线程创建。
    unsafe {
        GetMonitorInfoW(monitor, &mut info).ok()?;
        let work = info.rcWork;
        // 先过去再量：两块显示器的缩放不同时，窗口在移动时改了大小。
        SetWindowPos(hwnd, None, work.left, work.top, 0, 0, flags)?;
        let mut rect = RECT::default();
        GetWindowRect(hwnd, &mut rect)?;
        let margin = MARGIN * GetDpiForWindow(hwnd) as i32 / 96;
        let x = work.right - (rect.right - rect.left) - margin;
        let y = work.bottom - (rect.bottom - rect.top) - margin;
        SetWindowPos(hwnd, None, x, y, 0, 0, flags)
    }
}
