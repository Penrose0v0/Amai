//! 从系统那里看实际的样子，像用户那样按键与点击。除了注明的，都在主线程上调用。

use std::collections::HashMap;
use std::ffi::c_void;
use std::path::Path;
use std::thread::sleep;
use std::time::Duration;

use amai_node_core::platform::WindowListSource;
use amai_node_platform::windows::windows::DesktopWindows;
use tauri::{AppHandle, Manager};
use webview2_com::CallDevToolsProtocolMethodCompletedHandler;
use windows::Win32::Foundation::{CloseHandle, HANDLE, HWND, LPARAM, POINT, RECT, WPARAM};
use windows::Win32::Graphics::Dwm::{DWMSBT_TRANSIENTWINDOW, DWMWA_SYSTEMBACKDROP_TYPE, DwmGetWindowAttribute};
use windows::Win32::Graphics::Gdi::{
    BI_RGB, BITMAPINFO, BITMAPINFOHEADER, BitBlt, ClientToScreen, CreateCompatibleBitmap, CreateCompatibleDC,
    DIB_RGB_COLORS, DeleteDC, DeleteObject, GetDC, GetDIBits, GetMonitorInfoW, MONITOR_DEFAULTTONEAREST, MONITORINFO,
    MonitorFromWindow, ReleaseDC, SRCCOPY, SelectObject,
};
use windows::Win32::System::Diagnostics::ToolHelp::{
    CreateToolhelp32Snapshot, PROCESSENTRY32W, Process32FirstW, Process32NextW, TH32CS_SNAPPROCESS,
};
use windows::Win32::System::ProcessStatus::{GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS_EX2};
use windows::Win32::System::StationsAndDesktops::{CloseDesktop, DESKTOP_READOBJECTS, OpenInputDesktop};
use windows::Win32::System::Threading::{GetCurrentThreadId, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    INPUT, INPUT_0, INPUT_KEYBOARD, INPUT_MOUSE, KEYBDINPUT, KEYEVENTF_KEYUP, MAPVK_VK_TO_VSC, MOUSE_EVENT_FLAGS,
    MOUSEEVENTF_ABSOLUTE, MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP, MOUSEEVENTF_MOVE, MOUSEINPUT, MapVirtualKeyW,
    SendInput, VIRTUAL_KEY, VK_CONTROL, VK_ESCAPE, VK_LWIN, VK_MENU,
};
use windows::Win32::UI::WindowsAndMessaging::{
    EndMenu, FindWindowExW, FindWindowW, GA_ROOT, GUI_POPUPMENUMODE, GUITHREADINFO, GW_OWNER, GWL_EXSTYLE, GetAncestor,
    GetClassNameW, GetClientRect, GetForegroundWindow, GetGUIThreadInfo, GetSystemMetrics, GetWindow,
    GetWindowLongPtrW, GetWindowRect, GetWindowTextW, GetWindowThreadProcessId, IDCANCEL, IsWindowVisible, MINMAXINFO,
    PostMessageW, SM_CXSCREEN, SM_CYSCREEN, SMTO_NORMAL, SWP_NOACTIVATE, SWP_NOZORDER, SendMessageTimeoutW,
    SendMessageW, SendNotifyMessageW, SetWindowPos, WINDOW_EX_STYLE, WM_CLOSE, WM_COMMAND, WM_ENDSESSION,
    WM_GETMINMAXINFO, WM_QUERYENDSESSION, WM_RBUTTONUP, WS_EX_APPWINDOW, WS_EX_TOOLWINDOW, WS_EX_TOPMOST,
    WindowFromPoint,
};
use windows::core::{HSTRING, PCWSTR, w};

use super::{Check, Seen, pause};
use crate::bridge::Page;
use crate::demo::bystander::{Running, TITLE};
use crate::{panel, system_window};

fn window(app: &AppHandle, page: Page) -> Option<HWND> {
    app.get_webview_window(page.label())?.hwnd().ok()
}

fn rect(window: HWND) -> RECT {
    let mut rect = RECT::default();
    // SAFETY: `rect` 可写；窗口不在时是空的。
    let _ = unsafe { GetWindowRect(window, &mut rect) };
    rect
}

pub(super) fn look(app: &AppHandle, page: Page) -> Option<Seen> {
    let window = window(app, page)?;
    let RECT { left, top, right, bottom } = rect(window);
    let mut title = [0; 128];
    // SAFETY: 缓冲区可写；窗口还在。
    let (is_visible, has_keyboard, length) = unsafe {
        (IsWindowVisible(window).as_bool(), GetForegroundWindow() == window, GetWindowTextW(window, &mut title))
    };
    Some(Seen {
        is_visible,
        has_keyboard,
        x: left.into(),
        y: top.into(),
        width: (right - left).into(),
        height: (bottom - top).into(),
        title: String::from_utf16_lossy(&title[..length as usize]),
    })
}

/// 锁着屏、没有登录时，普通的桌面打不开。
pub(super) fn is_desktop_usable() -> bool {
    // SAFETY: 句柄打开之后立即关闭。
    unsafe {
        let Ok(desktop) = OpenInputDesktop(Default::default(), false, DESKTOP_READOBJECTS) else { return false };
        CloseDesktop(desktop).is_ok() && !GetForegroundWindow().is_invalid()
    }
}

/// 内容区的最小尺寸，按缩放换算之前。
pub(super) fn minimum_size(app: &AppHandle, page: Page) -> Option<(i32, i32)> {
    let scale = app.get_webview_window(page.label())?.scale_factor().ok()?;
    let window = window(app, page)?;
    let (outer, mut inner, mut limits) = (rect(window), RECT::default(), MINMAXINFO::default());
    // SAFETY: 窗口由本线程创建；两个指针在调用期间有效。
    unsafe {
        GetClientRect(window, &mut inner).ok()?;
        SendMessageW(window, WM_GETMINMAXINFO, None, Some(LPARAM(&raw mut limits as isize)));
    }
    let content = |minimum: i32, outer: i32, inner: i32| (f64::from(minimum - (outer - inner)) / scale).round() as i32;
    Some((
        content(limits.ptMinTrackSize.x, outer.right - outer.left, inner.right),
        content(limits.ptMinTrackSize.y, outer.bottom - outer.top, inner.bottom),
    ))
}

// MARK: 面板

/// 面板的样子里不对的地方。
pub(super) fn problems_of_panel(app: &AppHandle) -> Vec<String> {
    let Some(panel) = window(app, Page::Assistant) else { return vec!["no panel".into()] };
    let mut problems = Vec::new();
    let mut require = |holds: bool, what: &str| {
        if !holds {
            problems.push(what.to_owned());
        }
    };
    let mut backdrop = 0i32;
    let mut monitor = MONITORINFO { cbSize: size_of::<MONITORINFO>() as u32, ..Default::default() };
    // SAFETY: 窗口由本线程创建；各个指针可写，大小与它们一致。
    let style = unsafe {
        let _ = DwmGetWindowAttribute(panel, DWMWA_SYSTEMBACKDROP_TYPE, (&raw mut backdrop).cast(), 4);
        let _ = GetMonitorInfoW(MonitorFromWindow(panel, MONITOR_DEFAULTTONEAREST), &mut monitor);
        WINDOW_EX_STYLE(GetWindowLongPtrW(panel, GWL_EXSTYLE) as u32)
    };
    require(style.contains(WS_EX_TOPMOST), "it is not above other windows");
    require(style.contains(WS_EX_TOOLWINDOW) && !style.contains(WS_EX_APPWINDOW), "it is in the taskbar");
    require(backdrop == DWMSBT_TRANSIENTWINDOW.0, "it has no acrylic behind it");
    let (own, work) = (rect(panel), monitor.rcWork);
    let gap = (work.right - own.right, work.bottom - own.bottom);
    require(gap == (20, 20), &format!("it is {gap:?} from the corner"));
    problems
}

pub(super) fn paint_panel(app: &AppHandle) -> bool {
    app.get_webview_window(Page::Assistant.label()).is_some_and(|panel| panel::paint(&panel).is_ok())
}

pub(super) fn move_panel(app: &AppHandle) {
    if let Some(panel) = window(app, Page::Assistant) {
        // SAFETY: 窗口由本线程创建。
        let _ = unsafe { SetWindowPos(panel, None, 1100, 300, 520, 640, SWP_NOZORDER | SWP_NOACTIVATE) };
    }
}

/// 用鼠标拖顶栏与边缘。
pub(super) async fn drag_panel(check: &mut Check) {
    let place = async |check: &Check| check.seen(Page::Assistant).await.expect("the panel is open");
    let before = place(check).await;
    let (x, y) = (before.x as i32, before.y as i32);
    let dragged = drag((x + 200, y + 26), (x + 260, y + 66));
    pause(300).await;
    let after = place(check).await;
    let is_moved = (after.x - before.x, after.y - before.y) == (60.0, 40.0) && after.width == before.width;
    check.expect("the panel can be dragged by its title bar", dragged && is_moved, (&before, &after));

    let edge = ((after.x + after.width) as i32 - 2, y + 300);
    let dragged = drag(edge, (edge.0 + 50, edge.1));
    pause(300).await;
    let wider = place(check).await;
    let is_wider = (wider.width - after.width - 50.0).abs() <= 2.0 && wider.x == after.x;
    check.expect("the panel can be resized by its edge", dragged && is_wider, (&after, &wider));

    for _ in 0..2 {
        click((x + 260, y + 66));
    }
    pause(500).await;
    let clicked = place(check).await;
    check.expect("a double click on its title bar does not maximize it", clicked == wider, clicked);
}

pub(super) fn click_close(app: &AppHandle, page: Page) {
    if let Some(window) = window(app, page) {
        // SAFETY: 窗口由本线程创建。
        let _ = unsafe { PostMessageW(Some(window), WM_CLOSE, WPARAM(0), LPARAM(0)) };
    }
}

// MARK: 鼠标与键盘（可以在任意线程上调用）

fn send(input: INPUT_0, kind: windows::Win32::UI::Input::KeyboardAndMouse::INPUT_TYPE) {
    let input = INPUT { r#type: kind, Anonymous: input };
    // SAFETY: 大小与类型一致。
    unsafe { SendInput(&[input], size_of::<INPUT>() as i32) };
    sleep(Duration::from_millis(15));
}

fn mouse((x, y): (i32, i32), flags: MOUSE_EVENT_FLAGS) {
    // SAFETY: 没有调用条件。
    let (width, height) = unsafe { (GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN)) };
    let scaled = |value: i32, length: i32| (value * 65536 + 32768) / length;
    let input = MOUSEINPUT {
        dx: scaled(x, width),
        dy: scaled(y, height),
        dwFlags: flags | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_MOVE,
        ..Default::default()
    };
    send(INPUT_0 { mi: input }, INPUT_MOUSE);
}

/// 这个位置上是不是检查自己的窗口（面板，或者另一个应用）。不是时不点：那里可能是用户的窗口。
fn is_ours((x, y): (i32, i32)) -> bool {
    // SAFETY: 没有调用条件；窗口不在时得到空的。
    unsafe {
        let root = GetAncestor(WindowFromPoint(POINT { x, y }), GA_ROOT);
        let mut title = [0; 128];
        let length = GetWindowTextW(root, &mut title) as usize;
        let title = String::from_utf16_lossy(&title[..length]);
        process_of(root) == std::process::id() || title == TITLE
    }
}

fn process_of(window: HWND) -> u32 {
    let mut process = 0;
    // SAFETY: `process` 可写。
    unsafe { GetWindowThreadProcessId(window, Some(&mut process)) };
    process
}

fn click(at: (i32, i32)) -> bool {
    if !is_ours(at) {
        return false;
    }
    mouse(at, MOUSE_EVENT_FLAGS(0));
    mouse(at, MOUSEEVENTF_LEFTDOWN);
    mouse(at, MOUSEEVENTF_LEFTUP);
    true
}

fn drag(from: (i32, i32), to: (i32, i32)) -> bool {
    const STEPS: i32 = 10;
    if !is_ours(from) {
        return false;
    }
    mouse(from, MOUSE_EVENT_FLAGS(0));
    mouse(from, MOUSEEVENTF_LEFTDOWN);
    sleep(Duration::from_millis(80));
    for step in 1..=STEPS {
        let part = |from: i32, to: i32| from + (to - from) * step / STEPS;
        mouse((part(from.0, to.0), part(from.1, to.1)), MOUSE_EVENT_FLAGS(0));
    }
    sleep(Duration::from_millis(80));
    mouse(to, MOUSEEVENTF_LEFTUP);
    true
}

fn key(code: VIRTUAL_KEY, is_down: bool) {
    // SAFETY: 没有调用条件。
    let scan = unsafe { MapVirtualKeyW(code.0.into(), MAPVK_VK_TO_VSC) } as u16;
    let flags = if is_down { Default::default() } else { KEYEVENTF_KEYUP };
    let input = KEYBDINPUT { wVk: code, wScan: scan, dwFlags: flags, ..Default::default() };
    send(INPUT_0 { ki: input }, INPUT_KEYBOARD);
}

/// 依次按下，再倒着松开。
pub(super) fn may_press_keys() -> bool {
    true
}

pub(super) fn press(keys: &[VIRTUAL_KEY]) {
    for &code in keys {
        key(code, true);
    }
    for &code in keys.iter().rev() {
        key(code, false);
    }
}

/// 页面上的一点（按缩放换算之后）在屏幕上的位置。
pub(super) fn point_in(app: &AppHandle, page: Page, (x, y): (i32, i32)) -> Option<(i32, i32)> {
    let mut at = POINT { x, y };
    // SAFETY: `at` 可写；窗口不在时失败。
    unsafe { ClientToScreen(window(app, page)?, &mut at) }.as_bool().then_some((at.x, at.y))
}

pub(super) fn click_at(at: (i32, i32)) -> bool {
    click(at)
}

/// 把鼠标停在这里，等页面给出提示。
pub(super) fn hover(at: (i32, i32)) -> bool {
    let is_ours = is_ours(at);
    if is_ours {
        mouse(at, MOUSE_EVENT_FLAGS(0));
        mouse((at.0 + 2, at.1), MOUSE_EVENT_FLAGS(0));
    }
    is_ours
}

/// 窗口清单算作这个应用的窗口里，由别的进程（网页视图的）创建的有几个。
pub(super) fn popups() -> usize {
    let own = std::process::id();
    let windows = DesktopWindows::new().snapshot().map(|list| list.windows).unwrap_or_default();
    let creator = |window_id: u32| process_of(HWND(window_id as i32 as isize as *mut c_void));
    windows.iter().filter(|window| window.pid == own && creator(window.window_id) != own).count()
}

pub(super) async fn press_hot_key(_: &Check) {
    let letter = VIRTUAL_KEY(u16::from(b'T'));
    press(&[VK_CONTROL, VK_MENU, letter]);
}

pub(super) fn press_escape() {
    press(&[VK_ESCAPE]);
}

/// 点面板的中间，那里什么也没有。
pub(super) fn click_panel(app: &AppHandle) -> bool {
    window(app, Page::Assistant).is_some_and(|window| {
        let RECT { left, top, right, bottom } = rect(window);
        click(((left + right) / 2, (top + bottom) / 2))
    })
}

/// 在这个窗口的中心点一下，会不会落在它上面。
pub(super) fn takes_clicks(app: &AppHandle, page: Page) -> bool {
    window(app, page).is_some_and(|window| {
        let RECT { left, top, right, bottom } = rect(window);
        // SAFETY: 没有调用条件；网页视图是它的子窗口。
        unsafe {
            let hit = WindowFromPoint(POINT { x: (left + right) / 2, y: (top + bottom) / 2 });
            GetAncestor(hit, GA_ROOT) == window
        }
    })
}

/// 打开开始菜单，或者关掉它。
pub(super) async fn toggle_start_menu(check: &Check, opens: bool) -> bool {
    let is_open = || {
        let mut class = [0; 64];
        // SAFETY: 缓冲区可写，长度随它一起给出。
        let length = unsafe { GetClassNameW(GetForegroundWindow(), &mut class) } as usize;
        // 系统的这些界面都用这一类窗口。
        String::from_utf16_lossy(&class[..length]) == "Windows.UI.Core.CoreWindow"
    };
    if is_open() != opens {
        press(&[VK_LWIN]);
    }
    check.until(|_| is_open() == opens).await
}

// MARK: 系统的窗口

/// 取消应用自己打开的对话框，返回它是不是属于设置窗口。还没有出现时没有。
pub(super) fn cancel_dialog_of_settings(app: &AppHandle) -> Option<bool> {
    let dialog = own_window(w!("#32770"))?;
    // SAFETY: 窗口随时可能没有了，那时各个调用失败。
    unsafe {
        if !IsWindowVisible(dialog).as_bool() {
            return None;
        }
        let owner = GetWindow(dialog, GW_OWNER).ok();
        let _ = PostMessageW(Some(dialog), WM_COMMAND, WPARAM(IDCANCEL.0 as usize), LPARAM(0));
        Some(owner.is_some() && owner == window(app, Page::Settings))
    }
}

/// 资源管理器开着的窗口。它还会预先备好一个看不见的，下一次打开时拿来用：不算开着，否则认不出新打开的那一个。
pub(super) fn explorer_windows() -> Vec<isize> {
    let (mut found, mut after) = (Vec::new(), None);
    // SAFETY: 字符串是静态的；窗口在两次调用之间没有了时调用失败，列举到此为止。
    while let Ok(window) = unsafe { FindWindowExW(None, after, w!("CabinetWClass"), PCWSTR::null()) } {
        // SAFETY: 窗口不在时是假。
        if unsafe { IsWindowVisible(window) }.as_bool() {
            found.push(window.0 as isize);
        }
        after = Some(window);
    }
    found
}

/// 关掉新打开的、标题以 `name` 开头的那一个。`already_open` 是用户自己开着的，连标题也不读。
pub(super) fn close_explorer(name: &str, already_open: &[isize]) -> bool {
    let new = explorer_windows().into_iter().filter(|window| !already_open.contains(window));
    new.map(|window| HWND(window as *mut c_void)).any(|window| {
        let mut title = [0; 128];
        // SAFETY: 缓冲区可写，长度随它一起给出；窗口随时可能没有了，那时调用失败。
        unsafe {
            let length = GetWindowTextW(window, &mut title) as usize;
            String::from_utf16_lossy(&title[..length]).starts_with(name)
                && PostMessageW(Some(window), WM_CLOSE, WPARAM(0), LPARAM(0)).is_ok()
        }
    })
}

// MARK: 另一个应用（可以在任意线程上调用）

pub(super) fn is_another_app_in_front() -> bool {
    // SAFETY: 没有调用条件。
    let window = unsafe { GetForegroundWindow() };
    !window.is_invalid() && process_of(window) != std::process::id()
}

pub(super) fn window_of(process: u32) -> bool {
    other_window(process).is_some()
}

fn other_window(process: u32) -> Option<HWND> {
    // SAFETY: 字符串在调用期间有效。
    let window = unsafe { FindWindowW(PCWSTR::null(), &HSTRING::from(TITLE)) }.ok()?;
    // SAFETY: 窗口不在时是假。
    (process_of(window) == process && unsafe { IsWindowVisible(window) }.as_bool()).then_some(window)
}

pub(super) fn switch_to(other: &mut Running) {
    let Some(window) = other_window(other.id()) else { return };
    let RECT { left, top, right, bottom } = rect(window);
    if !click(((left + right) / 2, (top + bottom) / 2)) {
        println!("      the other app is covered by another window");
    }
}

// MARK: 菜单

/// 托盘图标的库用的消息。
const TRAY_ICON: u32 = 6002;

/// 打开托盘的菜单，做 `change`，看它是不是一直开着，再关掉。菜单的样子存成 `<name>.bmp`。
pub(super) async fn menu_while(check: &Check, name: &str, change: impl AsyncFn(&Check)) -> bool {
    // SAFETY: 主线程的编号在主线程上取；`info` 可写，大小已经填好。
    let main = check.on_main(|_| unsafe { GetCurrentThreadId() }).await;
    let is_open = || {
        let mut info = GUITHREADINFO { cbSize: size_of::<GUITHREADINFO>() as u32, ..Default::default() };
        let read = unsafe { GetGUIThreadInfo(main, &mut info) };
        read.is_ok() && info.flags.0 & GUI_POPUPMENUMODE.0 != 0
    };
    let Some(tray) = own_window(w!("tray_icon_app")) else { return false };
    // SAFETY: 窗口属于这个进程。
    let _ = unsafe { PostMessageW(Some(tray), TRAY_ICON, WPARAM(0), LPARAM(WM_RBUTTONUP as isize)) };
    let opened = check.until(|_| is_open()).await;
    pause(400).await;
    if let Some(menu) = own_window(w!("#32768")) {
        capture(rect(menu), Path::new(&format!("{name}.bmp")));
    }
    change(check).await;
    let stayed = is_open();
    // SAFETY: 菜单由主线程打开，在主线程上关。
    let _ = check.on_main(|_| unsafe { EndMenu() }.is_ok()).await;
    let closed = check.until(|_| !is_open()).await;
    opened && stayed && closed
}

/// 打开另一份应用的托盘菜单。还没有打开时返回假，过一会儿再来。
///
/// 像任务栏那样发过去：不等对方处理完，对方在等消息的时候直接处理，不经过它的消息队列。
pub(super) fn open_menu_of(process: u32) -> bool {
    if has_open_menu(process) {
        return true;
    }
    if let Some(tray) = window_of_class(process, w!("tray_icon_app")) {
        // SAFETY: 窗口随时可能没有了，那时调用失败。
        let _ = unsafe { SendNotifyMessageW(tray, TRAY_ICON, WPARAM(0), LPARAM(WM_RBUTTONUP as isize)) };
    }
    sleep(Duration::from_millis(200));
    false
}

fn has_open_menu(process: u32) -> bool {
    // SAFETY: 窗口没有了时是假。
    window_of_class(process, w!("#32768")).is_some_and(|menu| unsafe { IsWindowVisible(menu) }.as_bool())
}

/// 这个进程的一个顶层窗口。
fn own_window(class: PCWSTR) -> Option<HWND> {
    window_of_class(std::process::id(), class)
}

fn window_of_class(process: u32, class: PCWSTR) -> Option<HWND> {
    let mut after = None;
    loop {
        // SAFETY: 字符串是静态的；窗口在两次调用之间没有了时，从头开始或失败。
        after = Some(unsafe { FindWindowExW(None, after, class, PCWSTR::null()) }.ok()?);
        if after.is_some_and(|window| process_of(window) == process) {
            return after;
        }
    }
}

/// 存下来的图像的格式。
pub(super) const PICTURE: &str = "bmp";

/// 把一个窗口与它周围的一圈存成图像。只在周围也都是检查自己的窗口时用。
///
/// 返回窗口中间一块（面板里那里什么也没有）的平均颜色：红、绿、蓝。
pub(super) async fn capture_around(check: &Check, page: Page, file: &Path) -> Option<[u8; 3]> {
    const MARGIN: i32 = 160;
    let area = check.on_main(move |app| {
        let window = window(app, page)?;
        let mut monitor = MONITORINFO { cbSize: size_of::<MONITORINFO>() as u32, ..Default::default() };
        // SAFETY: 窗口由本线程创建；结构体可写，大小已经填好。
        unsafe { GetMonitorInfoW(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST), &mut monitor) }.ok().ok()?;
        let (own, work) = (rect(window), monitor.rcWork);
        let around = RECT {
            left: work.left.max(own.left - MARGIN),
            top: work.top.max(own.top - MARGIN),
            right: work.right.min(own.right + MARGIN),
            bottom: work.bottom.min(own.bottom + MARGIN),
        };
        Some((own, around))
    });
    let (own, around) = area.await?;
    let pixels = capture(around, file);
    let (width, height) = (around.right - around.left, around.bottom - around.top);
    let (middle, across) = ((own.top + own.bottom) / 2 - around.top, (own.left + own.right) / 2 - around.left);
    let mut sum = [0u64; 3];
    for y in middle - 40..middle + 40 {
        for x in across - 100..across + 100 {
            // 从最下面一行开始，每点是蓝、绿、红与一个空的字节。
            let at = (((height - 1 - y) * width + x) * 4) as usize;
            for (sum, value) in sum.iter_mut().zip([pixels[at + 2], pixels[at + 1], pixels[at]]) {
                *sum += u64::from(value);
            }
        }
    }
    Some(sum.map(|sum| (sum / (80 * 200)) as u8))
}

/// 把屏幕上的一块存成图像，并返回它的各点。只用来看检查自己的窗口。
fn capture(area: RECT, file: &Path) -> Vec<u8> {
    let (width, height) = (area.right - area.left, area.bottom - area.top);
    let mut pixels = vec![0u8; (width * height * 4) as usize];
    let header = BITMAPINFOHEADER {
        biSize: size_of::<BITMAPINFOHEADER>() as u32,
        biWidth: width,
        biHeight: height,
        biPlanes: 1,
        biBitCount: 32,
        biCompression: BI_RGB.0,
        ..Default::default()
    };
    // SAFETY: 各个句柄都在这里建立与释放；缓冲区的大小与图像一致。
    unsafe {
        let screen = GetDC(None);
        let memory = CreateCompatibleDC(Some(screen));
        let bitmap = CreateCompatibleBitmap(screen, width, height);
        let previous = SelectObject(memory, bitmap.into());
        let _ = BitBlt(memory, 0, 0, width, height, Some(screen), area.left, area.top, SRCCOPY);
        SelectObject(memory, previous);
        let mut info = BITMAPINFO { bmiHeader: header, ..Default::default() };
        let into: *mut c_void = pixels.as_mut_ptr().cast();
        GetDIBits(memory, bitmap, 0, height as u32, Some(into), &mut info, DIB_RGB_COLORS);
        let _ = DeleteObject(bitmap.into());
        let _ = DeleteDC(memory);
        ReleaseDC(None, screen);
    }
    let offset = 14 + header.biSize;
    let mut bytes = b"BM".to_vec();
    bytes.extend((offset + pixels.len() as u32).to_le_bytes());
    bytes.extend([0; 4]);
    bytes.extend(offset.to_le_bytes());
    // SAFETY: 结构体里都是整数，没有空隙。
    bytes.extend(unsafe { std::slice::from_raw_parts((&raw const header).cast::<u8>(), header.biSize as usize) });
    bytes.extend(&pixels);
    if let Err(error) = std::fs::write(file, bytes) {
        println!("      {}: {error}", file.display());
    }
    pixels
}

// MARK: 进程

pub(super) fn crash(app: &AppHandle, page: Page) -> bool {
    let Some(window) = app.get_webview_window(page.label()) else { return false };
    let asked = window.with_webview(|webview| {
        let done = CallDevToolsProtocolMethodCompletedHandler::create(Box::new(|_, _| Ok(())));
        // SAFETY: 在主线程上，对象由 Tauri 持有。
        let _ = unsafe {
            webview
                .controller()
                .CoreWebView2()
                .and_then(|webview| webview.CallDevToolsProtocolMethod(w!("Page.crash"), w!("{}"), &done))
        };
    });
    asked.is_ok()
}

/// 这个进程与它的全部子孙占用的内存（MB，独占的工作集，与任务管理器的"内存"一列相同）。
pub(super) fn processes(_: &AppHandle) -> Vec<(String, f64)> {
    let mut parents = HashMap::new();
    // SAFETY: 句柄在这里关闭；结构体的大小已经填好。
    unsafe {
        let Ok(snapshot) = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) else { return Vec::new() };
        let mut entry = PROCESSENTRY32W { dwSize: size_of::<PROCESSENTRY32W>() as u32, ..Default::default() };
        let mut next = Process32FirstW(snapshot, &mut entry);
        while next.is_ok() {
            parents.insert(entry.th32ProcessID, entry.th32ParentProcessID);
            next = Process32NextW(snapshot, &mut entry);
        }
        let _ = CloseHandle(snapshot);
    }
    let own = std::process::id();
    let depth = |mut process: u32| {
        for depth in 0..8 {
            if process == own {
                return Some(depth);
            }
            process = *parents.get(&process)?;
        }
        None
    };
    let mut measured: Vec<_> =
        parents.keys().filter_map(|&process| Some((depth(process)?, memory(process)?))).collect();
    measured.sort_by(|a, b| a.0.cmp(&b.0).then(b.1.total_cmp(&a.1)));
    let name = |depth| ["app", "browser"].get(depth as usize).copied().unwrap_or("web").to_owned();
    measured.into_iter().map(|(depth, megabytes)| (name(depth), megabytes)).collect()
}

fn memory(process: u32) -> Option<f64> {
    let mut counters =
        PROCESS_MEMORY_COUNTERS_EX2 { cb: size_of::<PROCESS_MEMORY_COUNTERS_EX2>() as u32, ..Default::default() };
    // SAFETY: 句柄在这里关闭；结构体的大小已经填好。
    unsafe {
        let handle: HANDLE = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, process).ok()?;
        let read = GetProcessMemoryInfo(handle, (&raw mut counters).cast(), counters.cb);
        let _ = CloseHandle(handle);
        read.ok()?;
    }
    Some((counters.PrivateWorkingSetSize as f64 / 1_048_576.0 * 10.0).round() / 10.0)
}

/// 像系统注销时那样通知应用。在别的线程上调用，返回时应用已经处理完。
pub(super) fn end_session(state_directory: &Path) -> bool {
    // SAFETY: 字符串在调用期间有效；窗口属于这个进程。
    unsafe {
        let class = HSTRING::from(system_window::CLASS);
        let Ok(window) = FindWindowW(&class, &system_window::title(state_directory)) else { return false };
        let send = |message, wparam| {
            let mut answer = 0;
            SendMessageTimeoutW(window, message, WPARAM(wparam), LPARAM(0), SMTO_NORMAL, 10_000, Some(&mut answer));
            answer
        };
        let agreed = send(WM_QUERYENDSESSION, 0) == 1;
        send(WM_ENDSESSION, 1);
        agreed
    }
}
