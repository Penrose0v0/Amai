//! 窗口清单。
//!
//! `EnumWindows` 从前到后给出当前桌面的顶层窗口，加上它不列出的系统界面（[`shell_windows`]），再逐个取位置、层级、
//! 不透明度与所属应用。
//!
//! - 位置是 DWM 的扩展边界：不含看不见的调整边框与阴影。单独截一个窗口时，画面的左上角与尺寸恰好等于它。
//! - 坐标一律是物理像素，与进程声明了哪种 DPI 感知无关（[`PhysicalPixels`]）。
//! - 不向任何窗口发消息，挂起的窗口不会拖住清单。

use std::collections::{HashMap, HashSet};
use std::ffi::c_void;
use std::sync::{Arc, Mutex, OnceLock, PoisonError};

use amai_node_core::geometry::{DisplayGeometry, Rect};
use amai_node_core::platform::{RawWindow, WindowListError, WindowListSnapshot, WindowListSource};
use windows::Win32::Foundation::{
    CloseHandle, ERROR_SUCCESS, FILETIME, GetLastError, HANDLE, HWND, LPARAM, PROPERTYKEY, RECT, SetLastError, TRUE,
};
use windows::Win32::Graphics::Dwm::{
    DWMWA_CLOAKED, DWMWA_EXTENDED_FRAME_BOUNDS, DWMWINDOWATTRIBUTE, DwmGetWindowAttribute,
};
use windows::Win32::Graphics::Gdi::{
    DISPLAY_DEVICEW, EnumDisplayDevicesW, EnumDisplayMonitors, GetMonitorInfoW, GetWindowRgnBox, HDC, HMONITOR,
    MONITORINFO, MONITORINFOEXW, RGN_ERROR, SIMPLEREGION,
};
use windows::Win32::Storage::FileSystem::{
    FILE_VER_GET_LOCALISED, GetFileVersionInfoExW, GetFileVersionInfoSizeExW, VerQueryValueW,
};
use windows::Win32::Storage::Packaging::Appx::GetApplicationUserModelId;
use windows::Win32::System::Com::CoTaskMemFree;
use windows::Win32::System::Com::StructuredStorage::{PropVariantClear, PropVariantToString};
use windows::Win32::System::LibraryLoader::{GetModuleHandleW, GetProcAddress};
use windows::Win32::System::Threading::{
    GetProcessTimes, OpenProcess, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION, QueryFullProcessImageNameW,
};
use windows::Win32::UI::HiDpi::{
    DPI_AWARENESS_CONTEXT, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetThreadDpiAwarenessContext,
};
use windows::Win32::UI::Shell::PropertiesSystem::{IPropertyStore, SHGetPropertyStoreForWindow};
use windows::Win32::UI::Shell::{IShellItem, SHCreateItemFromParsingName, SIGDN_NORMALDISPLAY};
use windows::Win32::UI::WindowsAndMessaging::{
    EDD_GET_DEVICE_INTERFACE_NAME, EnumChildWindows, EnumWindows, FindWindowExW, GW_OWNER, GWL_EXSTYLE, GWL_STYLE,
    GetClassNameW, GetLayeredWindowAttributes, GetWindow, GetWindowDisplayAffinity, GetWindowLongPtrW, GetWindowRect,
    GetWindowThreadProcessId, InternalGetWindowText, IsIconic, IsWindow, IsWindowVisible,
    LAYERED_WINDOW_ATTRIBUTES_FLAGS, LWA_ALPHA, LWA_COLORKEY, WDA_EXCLUDEFROMCAPTURE, WDA_NONE, WINDOW_EX_STYLE,
    WINDOW_STYLE, WS_CAPTION, WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_EX_TRANSPARENT,
};
use windows::core::{BOOL, GUID, HSTRING, PCWSTR, PWSTR, s, w};

/// 从系统读取窗口清单。
#[derive(Default)]
pub struct DesktopWindows {
    apps: AppResolver,
}

impl DesktopWindows {
    pub fn new() -> Self {
        Self::default()
    }
}

impl WindowListSource for DesktopWindows {
    fn snapshot(&self) -> Result<WindowListSnapshot, WindowListError> {
        let _pixels = PhysicalPixels::enter();
        let displays: Vec<_> = monitors().iter().map(|monitor| monitor.geometry).collect();
        if displays.is_empty() {
            return Err(WindowListError::NoDisplay);
        }
        let (shell, handles) = shell_windows().ok_or(WindowListError::Unavailable)?;
        let ghosts = Ghosts::among(&handles);
        let mut windows = Vec::with_capacity(handles.len());
        let every = shell.into_iter().map(|hwnd| (hwnd, true)).chain(handles.into_iter().map(|hwnd| (hwnd, false)));
        for (hwnd, is_shell) in every {
            if !is_on_screen(hwnd) || ghosts.is_stand_in(hwnd) {
                continue;
            }
            // 枚举之后关掉的窗口不在屏幕上了；还在却取不到位置的，无法判断它遮住了什么。
            let Some(frame) = frame(ghosts.shown_as(hwnd)) else {
                if is_window(hwnd) {
                    return Err(WindowListError::Unavailable);
                }
                continue;
            };
            // 没有面积的什么也没有画：系统与一些程序留着几个这样的窗口。
            if frame.is_empty() {
                continue;
            }
            let traits = WindowTraits::of(hwnd);
            let owner = self.apps.owner_of(hwnd);
            let (app_id, app_name) = match &owner.app {
                Some(app) => (Some(app.app_id.clone()), app.app_name.clone()),
                None => (None, None),
            };
            windows.push(RawWindow {
                window_id: window_id(hwnd),
                pid: owner.pid,
                is_owner_known: owner.app.is_some(),
                app_id,
                app_name,
                title: title(hwnd),
                frame,
                layer: match traits.layer() {
                    0 | 3 if is_shell => SHELL_LAYER,
                    // 开始菜单打开时任务栏也在系统界面之列，它仍是任务栏。
                    layer => layer,
                },
                alpha: opacity(hwnd, traits.ex_style, &frame),
            });
        }
        // 桌面本身与任务栏总在：一个都没有说明读到的不是用户的桌面。
        if windows.is_empty() {
            return Err(WindowListError::Unavailable);
        }
        Ok(WindowListSnapshot { windows, displays })
    }
}

// MARK: 句柄与编号

/// 窗口句柄只有低 32 位有意义，可以当编号用。
pub(super) fn window_id(hwnd: HWND) -> u32 {
    hwnd.0 as usize as u32
}

/// 还原成句柄。系统要求按有符号数扩展到 64 位。
pub(super) fn window_handle(window_id: u32) -> HWND {
    HWND(window_id as i32 as isize as *mut c_void)
}

pub(super) fn is_window(hwnd: HWND) -> bool {
    // SAFETY: 句柄可以无效，这正是要问的。
    unsafe { IsWindow(Some(hwnd)) }.as_bool()
}

// MARK: 坐标

/// 持有期间，当前线程按物理像素取坐标。
///
/// 进程没有声明 Per-Monitor-V2 时，系统会按缩放比例换算窗口与显示器的位置，与截到的像素对不上。
pub(super) struct PhysicalPixels(DPI_AWARENESS_CONTEXT);

impl PhysicalPixels {
    pub fn enter() -> Self {
        // SAFETY: 只影响当前线程。
        Self(unsafe { SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) })
    }
}

impl Drop for PhysicalPixels {
    fn drop(&mut self) {
        // 进入失败时原来的值为空，没有什么要还原。
        if !self.0.0.is_null() {
            // SAFETY: 还原成同一线程先前的值（这个类型不能跨线程移动）。
            unsafe { SetThreadDpiAwarenessContext(self.0) };
        }
    }
}

pub(super) fn rect(rect: RECT) -> Rect {
    Rect::from_edges(rect.left.into(), rect.top.into(), rect.right.into(), rect.bottom.into())
}

fn dwm_attribute<T: Default>(hwnd: HWND, attribute: DWMWINDOWATTRIBUTE) -> Option<T> {
    let mut value = T::default();
    // SAFETY: 缓冲区是 `T`，大小照实给出；类型由调用处按文档选定。
    unsafe { DwmGetWindowAttribute(hwnd, attribute, (&raw mut value).cast(), size_of::<T>() as u32) }.ok()?;
    Some(value)
}

/// 窗口画出来的范围。要在 [`PhysicalPixels`] 里调用。
pub(super) fn frame(hwnd: HWND) -> Option<Rect> {
    let bounds = dwm_attribute::<RECT>(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS).map(rect);
    // 没有这个范围时用窗口自己的位置：多出看不见的调整边框，但不会把一个看得见的窗口当成没有。
    bounds.filter(|bounds| !bounds.is_empty()).or_else(|| {
        let mut bounds = RECT::default();
        // SAFETY: 输出指针有效。
        unsafe { GetWindowRect(hwnd, &mut bounds) }.ok().map(|()| rect(bounds))
    })
}

// MARK: 显示器

pub(super) struct Monitor {
    pub handle: HMONITOR,
    /// GDI 设备名，例如 `\\.\DISPLAY1`，以 0 结尾。
    pub device: [u16; 32],
    pub geometry: DisplayGeometry,
}

/// 连接着的显示器，按编号排序。要在 [`PhysicalPixels`] 里调用。
pub(super) fn monitors() -> Vec<Monitor> {
    let mut handles: Vec<HMONITOR> = Vec::new();
    // SAFETY: 回调只在调用期间执行，`handles` 在这期间独占地交给它。失败时留下空的清单，由调用者当作没有显示器。
    let _ = unsafe { EnumDisplayMonitors(None, None, Some(collect_monitor), LPARAM(&raw mut handles as isize)) };
    let mut monitors: Vec<Monitor> = handles.into_iter().filter_map(monitor).collect();
    monitors.sort_by(|a, b| {
        let key =
            |monitor: &Monitor| (monitor.geometry.display_id, monitor.geometry.bounds.x, monitor.geometry.bounds.y);
        key(a).partial_cmp(&key(b)).unwrap_or(std::cmp::Ordering::Equal)
    });
    // 两块显示器不能共用一个编号（取不到设备路径的虚拟显示器、极少见的散列冲突）。
    for index in 1..monitors.len() {
        let previous = monitors[index - 1].geometry.display_id;
        let current = &mut monitors[index].geometry.display_id;
        *current = (*current).max(previous.saturating_add(1));
    }
    monitors
}

unsafe extern "system" fn collect_monitor(monitor: HMONITOR, _: HDC, _: *mut RECT, list: LPARAM) -> BOOL {
    // SAFETY: `list` 是 `monitors` 里那个清单的地址，枚举期间没有别的引用。
    unsafe { &mut *(list.0 as *mut Vec<HMONITOR>) }.push(monitor);
    TRUE
}

fn monitor(handle: HMONITOR) -> Option<Monitor> {
    let mut info = MONITORINFOEXW::default();
    info.monitorInfo.cbSize = size_of::<MONITORINFOEXW>() as u32;
    // SAFETY: `MONITORINFOEXW` 以 `MONITORINFO` 开头，`cbSize` 说明了实际大小。枚举之后拔掉的显示器返回失败。
    if !unsafe { GetMonitorInfoW(handle, (&raw mut info).cast::<MONITORINFO>()) }.as_bool() {
        return None;
    }
    let bounds = rect(info.monitorInfo.rcMonitor);
    let geometry = DisplayGeometry { display_id: display_id(&info.szDevice), bounds };
    Some(Monitor { handle, device: info.szDevice, geometry })
}

/// 显示器的编号：由它的设备接口路径算出，改变排列、休眠、重启之后不变。句柄与 `DISPLAY1` 这样的名字都会变。
fn display_id(device: &[u16; 32]) -> u32 {
    let mut info = DISPLAY_DEVICEW { cb: size_of::<DISPLAY_DEVICEW>() as u32, ..Default::default() };
    // SAFETY: `device` 以 0 结尾；`cb` 说明了结构大小。
    let found =
        unsafe { EnumDisplayDevicesW(PCWSTR(device.as_ptr()), 0, &mut info, EDD_GET_DEVICE_INTERFACE_NAME) }.as_bool();
    let path = until_nul(&info.DeviceID);
    // 远程桌面等虚拟显示器没有设备路径，只有名字。
    stable_hash(if found && !path.is_empty() { path } else { until_nul(device) })
}

/// FNV-1a。
fn stable_hash(units: &[u16]) -> u32 {
    units
        .iter()
        .flat_map(|unit| unit.to_le_bytes())
        .fold(0x811C_9DC5, |hash, byte| (hash ^ u32::from(byte)).wrapping_mul(0x0100_0193))
}

fn until_nul(units: &[u16]) -> &[u16] {
    &units[..units.iter().position(|unit| *unit == 0).unwrap_or(units.len())]
}

// MARK: 窗口

/// 当前桌面的顶层窗口，从前到后，含不可见的，不含一部分系统界面（[`shell_windows`]）。
pub(super) fn top_level_windows() -> Option<Vec<HWND>> {
    let mut handles: Vec<HWND> = Vec::with_capacity(256);
    // SAFETY: 回调只在调用期间执行，`handles` 在这期间独占地交给它。
    unsafe { EnumWindows(Some(collect_window), LPARAM(&raw mut handles as isize)) }.ok()?;
    Some(handles)
}

/// `EnumWindows` 不列出的系统界面，与它列出的窗口。前者有通知、开始菜单、搜索、任务切换，都画在后者的前面。
///
/// 用户可以排除它们（通知里有别的应用的内容），所以不能当作没有。逐个往后找才找得到：途中有窗口关掉时从头再来，
/// 一直不成时为 `None`。
fn shell_windows() -> Option<(Vec<HWND>, Vec<HWND>)> {
    const ATTEMPTS: usize = 5;
    /// 窗口的次序变个不停时，不能一直找下去。一个桌面上通常几百个。
    const LIMIT: usize = 10_000;
    let every = (0..ATTEMPTS).find_map(|_| {
        let mut found: Vec<HWND> = Vec::with_capacity(512);
        while found.len() < LIMIT {
            // SAFETY: 不查标题，不向窗口发消息；前一个窗口关掉了时返回错误。
            let next = unsafe {
                SetLastError(ERROR_SUCCESS);
                FindWindowExW(None, found.last().copied(), None, None)
            };
            match next {
                Ok(hwnd) => found.push(hwnd),
                // 没有错误代码：到末尾了。
                Err(error) => return error.code().is_ok().then_some(found),
            }
        }
        None
    })?;
    // 后取这一份：这之间新开的窗口在它里面，不会当成系统界面。
    let listed = top_level_windows()?;
    let known: HashSet<usize> = listed.iter().map(|hwnd| hwnd.0 as usize).collect();
    Some((every.into_iter().filter(|hwnd| !known.contains(&(hwnd.0 as usize))).collect(), listed))
}

unsafe extern "system" fn collect_window(hwnd: HWND, list: LPARAM) -> BOOL {
    // SAFETY: `list` 是 `top_level_windows` 里那个清单的地址，枚举期间没有别的引用。
    unsafe { &mut *(list.0 as *mut Vec<HWND>) }.push(hwnd);
    TRUE
}

/// 窗口现在画在屏幕上（可能被别的窗口遮住）。隐藏、最小化、在别的虚拟桌面上、被系统挂起的应用窗口都不算。
pub(super) fn is_on_screen(hwnd: HWND) -> bool {
    // SAFETY: 句柄可以无效，返回假。
    let shown = unsafe { IsWindowVisible(hwnd).as_bool() && !IsIconic(hwnd).as_bool() };
    // 取不到这个属性时按没有隐藏处理：宁可多列一个。
    shown && dwm_attribute::<u32>(hwnd, DWMWA_CLOAKED).unwrap_or(0) == 0
}

/// 普通应用窗口，不是桌面、任务栏、菜单、浮动面板。
pub(super) fn is_normal(hwnd: HWND) -> bool {
    WindowTraits::of(hwnd).layer() == 0
}

/// 应用对截图的限制。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum CaptureProtection {
    None,
    /// `WDA_MONITOR`：在画面里是一块黑色。
    Blank,
    /// `WDA_EXCLUDEFROMCAPTURE`：整屏画面里没有它，它的位置露出的是下面的窗口；单独截它则一帧也没有。
    Absent,
}

pub(super) fn capture_protection(hwnd: HWND) -> CaptureProtection {
    let mut affinity = 0;
    // SAFETY: 输出指针有效；可以查询别的进程的窗口。
    match unsafe { GetWindowDisplayAffinity(hwnd, &mut affinity) } {
        Ok(()) if affinity == WDA_EXCLUDEFROMCAPTURE.0 => CaptureProtection::Absent,
        Ok(()) if affinity != WDA_NONE.0 => CaptureProtection::Blank,
        _ => CaptureProtection::None,
    }
}

/// 窗口标题。用这个函数而不是 `GetWindowText`：后者读本进程的窗口时会发消息。
pub(super) fn title(hwnd: HWND) -> Option<String> {
    let mut buffer = vec![0u16; 512];
    loop {
        // SAFETY: 缓冲区长度由切片给出。先清掉错误码，才能分清空标题与读取失败。
        let (length, error) = unsafe {
            SetLastError(ERROR_SUCCESS);
            (InternalGetWindowText(hwnd, &mut buffer) as usize, GetLastError())
        };
        if length == 0 {
            return (error == ERROR_SUCCESS).then(String::new);
        }
        if length + 1 < buffer.len() || buffer.len() >= 1 << 16 {
            return Some(String::from_utf16_lossy(&buffer[..length]));
        }
        buffer.resize(buffer.len() * 4, 0);
    }
}

pub(super) fn class_name(hwnd: HWND) -> String {
    let mut buffer = [0u16; 256];
    // SAFETY: 缓冲区长度由切片给出。
    let length = unsafe { GetClassNameW(hwnd, &mut buffer) };
    String::from_utf16_lossy(&buffer[..length as usize])
}

/// 开始菜单、通知、任务切换等所在的层。
const SHELL_LAYER: i32 = 25;

/// 判断层级所需的窗口属性。
struct WindowTraits {
    class: String,
    style: WINDOW_STYLE,
    ex_style: WINDOW_EX_STYLE,
    has_owner: bool,
}

impl WindowTraits {
    fn of(hwnd: HWND) -> Self {
        // SAFETY: 只读查询，句柄无效时返回 0。
        let (style, ex_style, owner) = unsafe {
            (GetWindowLongPtrW(hwnd, GWL_STYLE), GetWindowLongPtrW(hwnd, GWL_EXSTYLE), GetWindow(hwnd, GW_OWNER))
        };
        Self {
            class: class_name(hwnd),
            style: WINDOW_STYLE(style as u32),
            ex_style: WINDOW_EX_STYLE(ex_style as u32),
            has_owner: owner.is_ok_and(|owner| !owner.is_invalid()),
        }
    }

    /// 层级。0 是普通窗口；数值的含义与 macOS 的窗口层级一致（3 浮动面板、20 任务栏、25 系统界面、101 菜单……）。
    ///
    /// 用户钉在最前面的应用窗口仍是普通窗口：它有自己的内容，也确实遮住了下面的窗口。
    fn layer(&self) -> i32 {
        match self.class.as_str() {
            "Progman" | "WorkerW" => return -1,
            "Shell_TrayWnd" | "Shell_SecondaryTrayWnd" => return 20,
            // 普通应用的 CoreWindow 是宿主窗口的子窗口，不会出现在顶层。
            "Windows.UI.Core.CoreWindow" | "XamlExplorerHostIslandWindow" => return SHELL_LAYER,
            "#32768" => return 101,
            "tooltips_class32" => return 102,
            _ => {}
        }
        // 点击会穿过去的浮层，常常铺满全屏。
        if self.ex_style.contains(WS_EX_LAYERED | WS_EX_TRANSPARENT) {
            return 1000;
        }
        if !self.ex_style.contains(WS_EX_TOPMOST) {
            return 0;
        }
        let is_panel = self.ex_style.contains(WS_EX_TOOLWINDOW)
            || self.ex_style.contains(WS_EX_NOACTIVATE)
            || (self.has_owner && !self.style.contains(WS_CAPTION));
        if is_panel { 3 } else { 0 }
    }
}

/// 确认不了窗口完全不透明时给出的值：低于核心"不透明"的界限，所以它下面被排除的窗口仍会涂黑；
/// 又高于"当作不存在"的界限，所以它自己照常采集。
const NOT_PROVABLY_OPAQUE: f64 = 0.9;

/// 整体不透明度。
fn opacity(hwnd: HWND, ex_style: WINDOW_EX_STYLE, frame: &Rect) -> f64 {
    let layered = if ex_style.contains(WS_EX_LAYERED) { layered_opacity(hwnd) } else { 1.0 };
    // 不进入截图的窗口在画面里等于透明：它盖住的被排除窗口会整个露出来。
    let shows_through = capture_protection(hwnd) == CaptureProtection::Absent || has_partial_region(hwnd, frame);
    if shows_through { layered.min(NOT_PROVABLY_OPAQUE) } else { layered }
}

fn layered_opacity(hwnd: HWND) -> f64 {
    let (mut alpha, mut flags) = (0u8, LAYERED_WINDOW_ATTRIBUTES_FLAGS::default());
    // SAFETY: 输出指针有效。逐像素透明的窗口（`UpdateLayeredWindow`）没有这些属性，调用失败。
    if unsafe { GetLayeredWindowAttributes(hwnd, None, Some(&mut alpha), Some(&mut flags)) }.is_err() {
        return NOT_PROVABLY_OPAQUE;
    }
    let whole = if flags.contains(LWA_ALPHA) { f64::from(alpha) / 255.0 } else { 1.0 };
    if flags.contains(LWA_COLORKEY) { whole.min(NOT_PROVABLY_OPAQUE) } else { whole }
}

/// 窗口被裁成了比 `frame` 小的形状：裁掉的地方看得到下面的窗口。
fn has_partial_region(hwnd: HWND, frame: &Rect) -> bool {
    let (mut region, mut window) = (RECT::default(), RECT::default());
    // SAFETY: 输出指针有效。没有设置形状时返回 `RGN_ERROR`。
    let kind = unsafe { GetWindowRgnBox(hwnd, &mut region) };
    if kind == RGN_ERROR {
        return false;
    }
    // SAFETY: 同上。区域的坐标以窗口（含看不见的边框）的左上角为原点。
    if unsafe { GetWindowRect(hwnd, &mut window) }.is_err() {
        return true;
    }
    let region = rect(region);
    let on_screen =
        Rect::new(region.x + f64::from(window.left), region.y + f64::from(window.top), region.width, region.height);
    // 最大化的浏览器用一个矩形区域裁掉伸出屏幕的边框，剩下的仍盖满自己的范围。
    kind != SIMPLEREGION || on_screen.intersection(frame) != Some(*frame)
}

// MARK: 挂起的窗口

/// 窗口挂起几秒之后，系统在它下面放一个属于窗口管理器的替身（类名 `Ghost`），画面与位置从此以替身为准；
/// 原来的窗口仍在清单里，但再也截不到画面。清单里只留原来的窗口，这样编号、标题与所属应用不变。
struct Ghosts(HashMap<usize, HWND>);

impl Ghosts {
    fn among(handles: &[HWND]) -> Self {
        let ghosts = handles.iter().filter(|hwnd| is_on_screen(**hwnd) && class_name(**hwnd) == "Ghost");
        Self(ghosts.filter_map(|ghost| Some((window_behind(*ghost)?.0 as usize, *ghost))).collect())
    }

    /// 替身，而且知道它代表哪个窗口。不知道的照常列出，归属未知。
    fn is_stand_in(&self, hwnd: HWND) -> bool {
        self.0.values().any(|ghost| *ghost == hwnd)
    }

    /// 屏幕上实际显示的那个窗口。
    fn shown_as(&self, hwnd: HWND) -> HWND {
        self.0.get(&(hwnd.0 as usize)).copied().unwrap_or(hwnd)
    }
}

type MapWindow = unsafe extern "system" fn(HWND) -> HWND;

/// user32 里替身与原窗口互查的函数。没有公开的文档，缺了就当没有替身。
fn ghost_functions() -> Option<&'static (MapWindow, MapWindow)> {
    static FUNCTIONS: OnceLock<Option<(MapWindow, MapWindow)>> = OnceLock::new();
    FUNCTIONS
        .get_or_init(|| {
            // SAFETY: 用到窗口的进程一定加载了 user32，它不会被卸载；两个函数都是接收、返回一个窗口句柄。
            unsafe {
                let user32 = GetModuleHandleW(w!("user32.dll")).ok()?;
                let hung = GetProcAddress(user32, s!("HungWindowFromGhostWindow"))?;
                let ghost = GetProcAddress(user32, s!("GhostWindowFromHungWindow"))?;
                type Export = unsafe extern "system" fn() -> isize;
                Some((std::mem::transmute::<Export, MapWindow>(hung), std::mem::transmute::<Export, MapWindow>(ghost)))
            }
        })
        .as_ref()
}

pub(super) fn window_behind(ghost: HWND) -> Option<HWND> {
    // SAFETY: 句柄可以无效，返回空。
    let hwnd = unsafe { ghost_functions()?.0(ghost) };
    is_window(hwnd).then_some(hwnd)
}

/// 要截 `hwnd` 的画面时应当截哪个窗口：挂起的窗口是它的替身。
pub(super) fn capture_target(hwnd: HWND) -> HWND {
    // SAFETY: 句柄可以无效，返回空。
    let ghost = ghost_functions().map(|functions| unsafe { functions.1(hwnd) });
    ghost.filter(|ghost| is_window(*ghost)).unwrap_or(hwnd)
}

// MARK: 所属应用

/// 应用的身份。
pub(crate) struct AppIdentity {
    /// 打包应用是 AUMID，其余是可执行文件名（`chrome.exe`）。
    pub app_id: String,
    pub app_name: Option<String>,
}

/// 窗口所属的进程与应用。
pub(crate) struct WindowOwner {
    /// UWP 应用的窗口由系统的宿主进程（`ApplicationFrameHost`）创建，这里是里面那个应用的进程；网页视图弹出的提示与
    /// 列表由网页视图的进程创建，这里是嵌着它的应用。
    pub pid: u32,
    /// 解析不出来时没有。
    pub app: Option<Arc<AppIdentity>>,
}

/// 由窗口找到应用。判断前台应用也应当用它：同一个窗口在两处必须得到同样的进程与标识。
#[derive(Default)]
pub(crate) struct AppResolver {
    /// 读名字要打开文件，按进程记住。进程编号会被重用，所以连同创建时间一起作键。
    known: Mutex<HashMap<(u32, u64), Arc<AppIdentity>>>,
}

impl AppResolver {
    /// 到了上限就从头再来：重新读一遍也只要几十毫秒。
    const CAPACITY: usize = 512;

    pub fn owner_of(&self, hwnd: HWND) -> WindowOwner {
        let creator = creator_of(hwnd);
        if !self.app(creator).is_some_and(|app| app.app_id.eq_ignore_ascii_case(WEB_VIEW)) {
            return self.owner_of_app_window(hwnd);
        }
        match embedding_window(creator) {
            Some(window) => self.owner_of_app_window(window),
            None => WindowOwner { pid: creator, app: None },
        }
    }

    fn owner_of_app_window(&self, hwnd: HWND) -> WindowOwner {
        let pid = window_process(hwnd);
        // 宿主窗口里还没有应用的内容（正在启动，或已经被系统挂起）时，窗口上记着它是哪个应用。
        if is_host_frame(hwnd) && pid == creator_of(hwnd) {
            let app = window_app_id(hwnd)
                .map(|app_id| Arc::new(AppIdentity { app_name: package_display_name(&app_id), app_id }));
            return WindowOwner { pid, app };
        }
        WindowOwner { pid, app: self.app(pid) }
    }

    /// 进程是哪个应用。打不开进程（别的用户的、受保护的）时没有结果。
    pub fn app(&self, pid: u32) -> Option<Arc<AppIdentity>> {
        let process = Process::open(pid)?;
        let key = (pid, process.created()?);
        let mut known = self.known.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(app) = known.get(&key) {
            return Some(app.clone());
        }
        let app = Arc::new(process.identity()?);
        if known.len() >= Self::CAPACITY {
            known.clear();
        }
        known.insert(key, app.clone());
        Some(app)
    }
}

/// 应用里的网页视图（WebView2）的进程。它自己不是用户认识的应用：网页里的提示、下拉列表、右键菜单是它的顶层窗口，
/// 内容却是应用的，应用被排除（包括 Amai 自己）时也要跟着排除。
const WEB_VIEW: &str = "msedgewebview2.exe";

/// 把 `web_view` 进程的网页嵌在里面的顶层窗口，取最靠前的。
///
/// 不能靠弹出窗口的所有者：Chromium 后来才给提示与下拉列表设所有者，用户装着的版本多半没有。
fn embedding_window(web_view: u32) -> Option<HWND> {
    let embeds = |window: &HWND| creator_of(*window) != web_view && has_child_of(*window, web_view);
    top_level_windows()?.into_iter().find(embeds)
}

fn has_child_of(window: HWND, pid: u32) -> bool {
    unsafe extern "system" fn look(child: HWND, search: LPARAM) -> BOOL {
        // SAFETY: `search` 是下面那个变量的地址，枚举期间没有别的引用。
        let (pid, found) = unsafe { &mut *(search.0 as *mut (u32, bool)) };
        *found = creator_of(child) == *pid;
        BOOL::from(!*found)
    }
    let mut search = (pid, false);
    // SAFETY: 回调只在调用期间执行，`search` 在这期间独占地交给它。返回值没有意义。
    let _ = unsafe { EnumChildWindows(Some(window), Some(look), LPARAM(&raw mut search as isize)) };
    search.1
}

/// 窗口属于这个进程，与 [`AppResolver::owner_of`] 给出的一致。
pub(super) fn belongs_to(hwnd: HWND, pid: u32) -> bool {
    let creator = creator_of(hwnd);
    creator == pid
        || window_process(hwnd) == pid
        || embedding_window(creator).is_some_and(|window| window_process(window) == pid)
}

/// 窗口所属的进程。UWP 应用的窗口由系统的宿主进程创建，返回的是里面那个应用的进程；找不到时才是宿主。
pub(super) fn window_process(hwnd: HWND) -> u32 {
    let creator = creator_of(hwnd);
    if is_host_frame(hwnd) { hosted_process(hwnd, creator).unwrap_or(creator) } else { creator }
}

fn is_host_frame(hwnd: HWND) -> bool {
    class_name(hwnd) == "ApplicationFrameWindow"
}

pub(super) fn creator_of(hwnd: HWND) -> u32 {
    let mut pid = 0;
    // SAFETY: 输出指针有效；窗口已经关掉时编号保持为 0。
    unsafe { GetWindowThreadProcessId(hwnd, Some(&mut pid)) };
    pid
}

/// 应用的内容在宿主窗口的一个 CoreWindow 子窗口里，由应用自己的进程创建。
fn hosted_process(frame: HWND, host: u32) -> Option<u32> {
    let mut child = None;
    loop {
        // SAFETY: 没有给窗口标题，不会向子窗口发消息。
        child = Some(unsafe { FindWindowExW(Some(frame), child, w!("Windows.UI.Core.CoreWindow"), None) }.ok()?);
        let pid = creator_of(child?);
        if pid != 0 && pid != host {
            return Some(pid);
        }
    }
}

/// 窗口属性里的 AUMID。
fn window_app_id(hwnd: HWND) -> Option<String> {
    /// `PKEY_AppUserModel_ID`
    const APP_ID: PROPERTYKEY = PROPERTYKEY { fmtid: GUID::from_u128(0x9f4c2855_9f79_4b39_a8d0_e1d42de1d5f3), pid: 5 };
    super::apartment::join_multithreaded();
    let mut buffer = [0u16; 256];
    // SAFETY: 只读取窗口上记录的属性；取出的值用完即清除，缓冲区长度由切片给出。
    unsafe {
        let store: IPropertyStore = SHGetPropertyStoreForWindow(hwnd).ok()?;
        let mut value = store.GetValue(&APP_ID).ok()?;
        let copied = PropVariantToString(&value, &mut buffer);
        let _ = PropVariantClear(&mut value);
        copied.ok()?;
    }
    let app_id = String::from_utf16_lossy(until_nul(&buffer));
    (!app_id.is_empty()).then_some(app_id)
}

/// 只能查询基本信息的进程句柄。
pub(super) struct Process(HANDLE);

impl Process {
    pub fn open(pid: u32) -> Option<Self> {
        if pid == 0 {
            return None;
        }
        // SAFETY: 句柄由 `Drop` 关闭。
        unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) }.ok().map(Self)
    }

    pub fn handle(&self) -> HANDLE {
        self.0
    }

    fn created(&self) -> Option<u64> {
        let (mut created, mut other) = (FILETIME::default(), [FILETIME::default(); 3]);
        let [exited, kernel, user] = &mut other;
        // SAFETY: 句柄有查询权限，输出指针有效。
        unsafe { GetProcessTimes(self.0, &mut created, exited, kernel, user) }.ok()?;
        Some(u64::from(created.dwHighDateTime) << 32 | u64::from(created.dwLowDateTime))
    }

    fn identity(&self) -> Option<AppIdentity> {
        if let Some(app_id) = self.package_app_id() {
            let app_name = package_display_name(&app_id).or_else(|| file_description(&self.executable()?));
            return Some(AppIdentity { app_id, app_name });
        }
        let path = self.executable()?;
        let file = file_name(&path)?;
        super::apps::remember(&file, &path);
        Some(AppIdentity { app_id: file, app_name: program_name(&path) })
    }

    /// 打包应用的 AUMID。普通程序没有。
    fn package_app_id(&self) -> Option<String> {
        let mut buffer = [0u16; 256];
        let mut length = buffer.len() as u32;
        // SAFETY: `length` 是缓冲区的长度，成功时改为实际长度（含结尾的 0）。
        let status = unsafe { GetApplicationUserModelId(self.0, &mut length, Some(PWSTR(buffer.as_mut_ptr()))) };
        (status == ERROR_SUCCESS).then(|| String::from_utf16_lossy(until_nul(&buffer)))
    }

    pub fn executable(&self) -> Option<HSTRING> {
        let mut buffer = vec![0u16; 1024];
        loop {
            let mut length = buffer.len() as u32;
            // SAFETY: `length` 是缓冲区的长度，成功时改为实际长度（不含结尾的 0）。
            let copied = unsafe {
                QueryFullProcessImageNameW(self.0, PROCESS_NAME_WIN32, PWSTR(buffer.as_mut_ptr()), &mut length)
            };
            if copied.is_ok() {
                return Some(HSTRING::from_wide(&buffer[..length as usize]));
            }
            // 路径最长约 32767 个字符。
            if buffer.len() >= 1 << 15 {
                return None;
            }
            buffer.resize(1 << 15, 0);
        }
    }
}

impl Drop for Process {
    fn drop(&mut self) {
        // SAFETY: 句柄由 `open` 得到，只关一次。
        let _ = unsafe { CloseHandle(self.0) };
    }
}

fn file_name(path: &HSTRING) -> Option<String> {
    let path = path.to_string_lossy();
    path.rsplit('\\').next().filter(|file| !file.is_empty()).map(str::to_owned)
}

/// 不是打包应用的程序的显示名：版本信息里的说明，没有时是文件名。
pub(super) fn program_name(path: &HSTRING) -> Option<String> {
    file_description(path).or_else(|| {
        let file = file_name(path)?;
        let stem = file.strip_suffix(".exe").or_else(|| file.strip_suffix(".EXE")).unwrap_or(&file);
        Some(stem.to_owned())
    })
}

/// 打包应用在开始菜单里的名字。
pub(super) fn package_display_name(app_id: &str) -> Option<String> {
    super::apartment::join_multithreaded();
    let path = HSTRING::from(format!("shell:AppsFolder\\{app_id}"));
    // SAFETY: 返回的字符串由调用者释放，复制之后立即释放。
    unsafe {
        let item: IShellItem = SHCreateItemFromParsingName(&path, None).ok()?;
        let name = item.GetDisplayName(SIGDN_NORMALDISPLAY).ok()?;
        let copied = name.to_string().ok();
        CoTaskMemFree(Some(name.0.cast()));
        copied.filter(|name| !name.is_empty())
    }
}

/// 可执行文件版本信息里的说明，例如 `Google Chrome`。
fn file_description(path: &HSTRING) -> Option<String> {
    let mut ignored = 0;
    // SAFETY: 先问大小，再按这个大小给缓冲区；`VerQueryValueW` 返回的指针指向 `block` 内部，在 `block` 释放之前用完。
    unsafe {
        let size = GetFileVersionInfoSizeExW(FILE_VER_GET_LOCALISED, path, &mut ignored);
        if size == 0 {
            return None;
        }
        // 版本信息里有 16 位与 32 位的字段，按 4 字节对齐分配。
        let mut block = vec![0u32; size.div_ceil(4) as usize];
        GetFileVersionInfoExW(FILE_VER_GET_LOCALISED, path, None, size, block.as_mut_ptr().cast()).ok()?;
        let query = |key: &HSTRING| {
            let (mut value, mut length) = (std::ptr::null_mut(), 0);
            let found = VerQueryValueW(block.as_ptr().cast(), key, &mut value, &mut length).as_bool();
            (found && !value.is_null() && length > 0).then_some((value, length as usize))
        };
        // 文件自己列出的第一种语言；没有列出的按英文、Unicode。
        let (language, code_page) = query(&HSTRING::from("\\VarFileInfo\\Translation"))
            .filter(|(_, bytes)| *bytes >= 4)
            .map_or((0x0409, 0x04B0), |(value, _)| *value.cast::<(u16, u16)>());
        let key = format!("\\StringFileInfo\\{language:04x}{code_page:04x}\\FileDescription");
        let (value, length) = query(&HSTRING::from(key))?;
        // 长度是文件自己写的，不能越过这块内存。
        let end = block.as_ptr_range().end.cast::<u16>();
        let room = usize::try_from(end.offset_from(value.cast::<u16>())).unwrap_or(0);
        let text = std::slice::from_raw_parts(value.cast::<u16>(), length.min(room));
        let text = String::from_utf16_lossy(until_nul(text));
        let text = text.trim();
        (!text.is_empty()).then(|| text.to_owned())
    }
}

#[cfg(test)]
mod tests {
    use windows::Win32::UI::WindowsAndMessaging::{WS_OVERLAPPEDWINDOW, WS_POPUP};

    use super::*;

    fn layer(class: &str, style: WINDOW_STYLE, ex_style: WINDOW_EX_STYLE, has_owner: bool) -> i32 {
        WindowTraits { class: class.into(), style, ex_style, has_owner }.layer()
    }

    #[test]
    fn application_windows_are_on_the_normal_layer_even_when_pinned_on_top() {
        let none = WINDOW_EX_STYLE::default();
        assert_eq!(layer("Notepad", WS_OVERLAPPEDWINDOW, none, false), 0);
        assert_eq!(layer("Dialog", WS_POPUP, none, true), 0);
        assert_eq!(layer("Player", WS_OVERLAPPEDWINDOW, WS_EX_TOPMOST, false), 0);
        assert_eq!(layer("SlideShow", WS_POPUP, WS_EX_TOPMOST, false), 0);
        assert_eq!(layer("TopmostDialog", WS_POPUP | WS_CAPTION, WS_EX_TOPMOST, true), 0);
    }

    #[test]
    fn panels_menus_and_the_shell_are_on_other_layers() {
        let none = WINDOW_EX_STYLE::default();
        assert_eq!(layer("Progman", WS_POPUP, none, false), -1);
        assert_eq!(layer("Shell_TrayWnd", WS_POPUP, WS_EX_TOPMOST | WS_EX_TOOLWINDOW, false), 20);
        assert_eq!(layer("#32768", WS_POPUP, WS_EX_TOPMOST | WS_EX_TOOLWINDOW, false), 101);
        assert_eq!(layer("Palette", WS_POPUP, WS_EX_TOPMOST | WS_EX_TOOLWINDOW, false), 3);
        assert_eq!(layer("DropDown", WS_POPUP, WS_EX_TOPMOST, true), 3);
        // 铺满全屏、点击穿透的浮层，无论是否置顶。
        let overlay = WS_EX_LAYERED | WS_EX_TRANSPARENT;
        assert_eq!(layer("Overlay", WS_POPUP, overlay | WS_EX_TOPMOST, false), 1000);
        assert_eq!(layer("Overlay", WS_POPUP, overlay, false), 1000);
    }

    #[test]
    fn window_ids_round_trip_through_sign_extended_handles() {
        for id in [1, 0x000A_02C0, 0xFFFF_0123] {
            assert_eq!(window_id(window_handle(id)), id);
        }
        assert_eq!(window_handle(0xFFFF_0123).0 as isize, -0xFEDD);
    }

    #[test]
    fn this_process_resolves_to_its_executable() {
        let resolver = AppResolver::default();
        let app = resolver.app(std::process::id()).expect("own process");
        let own = std::env::current_exe().unwrap();
        assert_eq!(app.app_id, own.file_name().unwrap().to_str().unwrap());
        assert!(app.app_name.as_deref().is_some_and(|name| !name.is_empty()));
        // 第二次来自记住的结果。
        assert!(Arc::ptr_eq(&app, &resolver.app(std::process::id()).unwrap()));
        assert!(resolver.app(0).is_none());
    }

    #[test]
    fn a_system_program_has_a_readable_name() {
        let path = HSTRING::from(format!("{}\\explorer.exe", std::env::var("SystemRoot").unwrap()));
        assert!(file_description(&path).is_some());
        assert_eq!(file_description(&HSTRING::from("C:\\does-not-exist.exe")), None);
    }
}
