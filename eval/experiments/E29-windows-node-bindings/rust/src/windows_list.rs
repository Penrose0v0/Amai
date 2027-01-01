//! 窗口清单：EnumWindows（从前到后）+ DWM 的可见边界与 cloaked 状态 + 进程映像路径。
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Dwm::*;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::ProcessStatus::*;
use windows::Win32::System::Threading::*;
use windows::Win32::UI::HiDpi::*;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::*;

pub struct Window {
    pub hwnd: HWND,
    pub z: usize,
    pub title: String,
    pub exe: String,
    pub rect: [i32; 4],
    pub cloaked: bool,
}

pub struct Monitor {
    pub handle: HMONITOR,
    pub rect: [i32; 4],
    pub dpi: u32,
}

pub struct Snapshot {
    pub windows: Vec<Window>,
    pub monitors: Vec<Monitor>,
}

fn edges(r: RECT) -> [i32; 4] {
    [r.left, r.top, r.right, r.bottom]
}

unsafe extern "system" fn on_window(hwnd: HWND, param: LPARAM) -> BOOL {
    unsafe { (*(param.0 as *mut Vec<HWND>)).push(hwnd) };
    true.into()
}

unsafe extern "system" fn on_monitor(monitor: HMONITOR, _: HDC, rect: *mut RECT, param: LPARAM) -> BOOL {
    let (mut x, mut y) = (0, 0);
    unsafe {
        let _ = GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &mut x, &mut y);
        (*(param.0 as *mut Vec<Monitor>)).push(Monitor { handle: monitor, rect: edges(*rect), dpi: x });
    }
    true.into()
}

pub fn snapshot() -> Result<Snapshot> {
    let mut handles: Vec<HWND> = vec![];
    let mut monitors: Vec<Monitor> = vec![];
    unsafe {
        EnumWindows(Some(on_window), LPARAM(&raw mut handles as isize))?;
        EnumDisplayMonitors(None, None, Some(on_monitor), LPARAM(&raw mut monitors as isize)).ok()?;
    }
    let mut windows = vec![];
    for hwnd in handles {
        unsafe {
            if !IsWindowVisible(hwnd).as_bool() || IsIconic(hwnd).as_bool() {
                continue;
            }
            let mut cloaked = 0u32;
            let _ = DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, (&raw mut cloaked).cast(), 4);
            let mut rect = RECT::default();
            // GetWindowRect 含不可见的缩放边框；DWM 的边界才是画面上的范围。
            DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, (&raw mut rect).cast(), size_of::<RECT>() as u32)?;
            let mut title = [0u16; 512];
            let n = GetWindowTextW(hwnd, &mut title) as usize;
            windows.push(Window {
                hwnd, z: windows.len(), title: String::from_utf16_lossy(&title[..n]), exe: exe_of(hwnd), rect: edges(rect), cloaked: cloaked != 0,
            });
        }
    }
    Ok(Snapshot { windows, monitors })
}

unsafe fn exe_of(hwnd: HWND) -> String {
    unsafe {
        let mut pid = 0;
        GetWindowThreadProcessId(hwnd, Some(&mut pid));
        let Ok(process) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) else { return String::new() };
        let mut path = [0u16; 1024];
        let mut n = path.len() as u32;
        let ok = QueryFullProcessImageNameW(process, PROCESS_NAME_WIN32, PWSTR(path.as_mut_ptr()), &mut n);
        let _ = CloseHandle(process);
        if ok.is_ok() { String::from_utf16_lossy(&path[..n as usize]) } else { String::new() }
    }
}

pub struct Stats {
    pub private_mb: f64,
    pub peak_mb: f64,
    pub cpu_ms: f64,
    pub handles: u32,
}

pub fn process_stats() -> Stats {
    unsafe {
        let me = GetCurrentProcess();
        let mut mem = PROCESS_MEMORY_COUNTERS_EX::default();
        let _ = K32GetProcessMemoryInfo(me, (&raw mut mem).cast(), size_of::<PROCESS_MEMORY_COUNTERS_EX>() as u32);
        let (mut a, mut b, mut kernel, mut user) = Default::default();
        let _ = GetProcessTimes(me, &mut a, &mut b, &mut kernel, &mut user);
        let to_ms = |f: FILETIME| ((f.dwHighDateTime as u64) << 32 | f.dwLowDateTime as u64) as f64 / 10_000.0;
        let mut handles = 0;
        let _ = GetProcessHandleCount(me, &mut handles);
        Stats { private_mb: mem.PrivateUsage as f64 / 1048576.0, peak_mb: mem.PeakWorkingSetSize as f64 / 1048576.0, cpu_ms: to_ms(kernel) + to_ms(user), handles }
    }
}
