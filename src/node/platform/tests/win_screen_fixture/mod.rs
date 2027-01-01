//! 桌面测试用的合成窗口。
//!
//! 每个测试先搭一座台（[`Stage`]）：一块铺满屏幕的幕布盖住用户的桌面，测试窗口都在它上面。截整屏之前先确认幕布上面
//! 没有别的进程的窗口（[`Stage::assert_only_ours`]），所以画面里只有合成内容。只能在一块屏幕的机器上运行。
#![allow(dead_code, reason = "测试与探针各用一部分")]

pub mod page;

use std::ffi::c_void;
use std::sync::mpsc;
use std::sync::{Mutex, MutexGuard, Once, PoisonError};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use amai_node_core::geometry::Rect;
use amai_node_core::image::PixelImage;
use amai_node_core::platform::{RawWindow, VisibleWindow, WindowListSnapshot, WindowListSource};
use amai_node_platform::windows::windows::DesktopWindows;
use windows::Win32::Foundation::{COLORREF, HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::{
    BITMAPINFO, BITMAPINFOHEADER, BeginPaint, ClientToScreen, CreateSolidBrush, DIB_RGB_COLORS, DeleteObject, EndPaint,
    FillRect, PAINTSTRUCT, SRCCOPY, StretchDIBits, UpdateWindow,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::HiDpi::{DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetThreadDpiAwarenessContext};
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW, GWLP_USERDATA, GetClientRect, GetMessageW,
    GetSystemMetrics, GetWindowLongPtrW, HWND_TOPMOST, MA_NOACTIVATE, MSG, PostMessageW, PostQuitMessage,
    RegisterClassW, SM_CXSCREEN, SM_CYSCREEN, SW_SHOWNOACTIVATE, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE,
    SetWindowLongPtrW, SetWindowPos, ShowWindow, TranslateMessage, WINDOW_EX_STYLE, WINDOW_STYLE, WM_APP, WM_CLOSE,
    WM_DESTROY, WM_MOUSEACTIVATE, WM_PAINT, WNDCLASSW, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_POPUP,
};
use windows::core::{HSTRING, w};

/// B、G、R。
pub type Color = [u8; 3];

pub const CURTAIN: Color = [96, 64, 32];
pub const RED: Color = [0, 0, 255];
pub const GREEN: Color = [0, 200, 0];

#[derive(Clone, Copy)]
pub enum Fill {
    Solid(Color),
    /// 每个像素的颜色编码它在客户区里的坐标（[`coordinate_color`]），画面错开一个像素也看得出来。
    Coordinates,
}

/// 客户区坐标 (`x`, `y`) 处的颜色。
pub fn coordinate_color(x: usize, y: usize) -> Color {
    [x as u8, y as u8, ((x >> 8 & 15) << 4 | (y >> 8 & 15)) as u8]
}

#[derive(Clone, Copy)]
pub struct Spec {
    pub title: &'static str,
    pub style: WINDOW_STYLE,
    pub ex_style: WINDOW_EX_STYLE,
    /// 左、上、宽、高。
    pub frame: (i32, i32, i32, i32),
    pub fill: Fill,
    /// 显示之前的设置。
    pub setup: fn(HWND),
}

impl Default for Spec {
    /// 没有边框的窗口：客户区就是整个窗口。置顶是为了留在幕布上面。
    fn default() -> Self {
        Self {
            title: "Amai Test",
            style: WS_POPUP,
            ex_style: WS_EX_TOPMOST,
            frame: (0, 0, 100, 100),
            fill: Fill::Coordinates,
            setup: |_| {},
        }
    }
}

pub struct Window {
    handle: isize,
    thread: Option<JoinHandle<()>>,
}

impl Window {
    pub fn open(spec: Spec) -> Self {
        register_class();
        let (send, receive) = mpsc::channel();
        let thread = std::thread::spawn(move || {
            // SAFETY: 窗口在这条线程上创建、收发消息、销毁；标题与类名在调用期间有效。
            unsafe {
                SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
                let instance = GetModuleHandleW(None).unwrap().into();
                let (x, y, width, height) = spec.frame;
                let title = HSTRING::from(spec.title);
                let class = w!("AmaiTestWindow");
                let hwnd = CreateWindowExW(
                    spec.ex_style,
                    class,
                    &title,
                    spec.style,
                    x,
                    y,
                    width,
                    height,
                    None,
                    None,
                    Some(instance),
                    None,
                )
                .unwrap();
                SetWindowLongPtrW(hwnd, GWLP_USERDATA, encode(spec.fill));
                (spec.setup)(hwnd);
                let _ = ShowWindow(hwnd, SW_SHOWNOACTIVATE);
                let _ = UpdateWindow(hwnd);
                send.send(hwnd.0 as isize).unwrap();
                let mut message = MSG::default();
                while GetMessageW(&mut message, None, 0, 0).as_bool() {
                    let _ = TranslateMessage(&message);
                    DispatchMessageW(&message);
                }
            }
        });
        let window = Self { handle: receive.recv().expect("window was not created"), thread: Some(thread) };
        // 等桌面合成器把它画上去。
        std::thread::sleep(Duration::from_millis(150));
        window
    }

    pub fn hwnd(&self) -> HWND {
        HWND(self.handle as *mut c_void)
    }

    pub fn id(&self) -> u32 {
        self.handle as u32
    }

    /// 客户区的左上角在屏幕上的哪里。
    pub fn client_origin(&self) -> (usize, usize) {
        let mut origin = POINT::default();
        // SAFETY: 自己的窗口；输出指针有效。
        assert!(unsafe { ClientToScreen(self.hwnd(), &mut origin) }.as_bool());
        (origin.x as usize, origin.y as usize)
    }

    /// 放到所有窗口的最前面，不取得焦点。
    pub fn raise(&self) {
        let flags = SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE;
        // SAFETY: 自己的窗口。
        unsafe { SetWindowPos(self.hwnd(), Some(HWND_TOPMOST), 0, 0, 0, 0, flags) }.unwrap();
    }

    /// 让窗口在 `seconds` 秒内不处理消息。
    pub fn hang(&self, seconds: u64) {
        self.post(WM_APP, seconds as usize);
    }

    pub fn post(&self, message: u32, parameter: usize) {
        // SAFETY: 只排队，不等待。窗口已经关掉时失败。
        let _ = unsafe { PostMessageW(Some(self.hwnd()), message, WPARAM(parameter), LPARAM(0)) };
    }
}

impl Drop for Window {
    fn drop(&mut self) {
        self.post(WM_CLOSE, 0);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

fn encode(fill: Fill) -> isize {
    match fill {
        Fill::Coordinates => 0,
        Fill::Solid([b, g, r]) => 1 << 24 | (b as isize) << 16 | (g as isize) << 8 | r as isize,
    }
}

fn register_class() {
    static REGISTERED: Once = Once::new();
    REGISTERED.call_once(|| {
        // SAFETY: 窗口过程与类名在进程存活期间有效。
        unsafe {
            let class = WNDCLASSW {
                lpfnWndProc: Some(procedure),
                hInstance: GetModuleHandleW(None).unwrap().into(),
                lpszClassName: w!("AmaiTestWindow"),
                ..Default::default()
            };
            assert_ne!(RegisterClassW(&class), 0);
        }
    });
}

unsafe extern "system" fn procedure(hwnd: HWND, message: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    // SAFETY: 系统在创建窗口的线程上调用，参数都是系统给的。
    unsafe {
        match message {
            WM_PAINT => {
                let mut area = RECT::default();
                let mut paint = PAINTSTRUCT::default();
                let _ = GetClientRect(hwnd, &mut area);
                let context = BeginPaint(hwnd, &mut paint);
                let fill = GetWindowLongPtrW(hwnd, GWLP_USERDATA);
                if fill == 0 {
                    let (width, height) = (area.right, area.bottom);
                    let mut pixels = Vec::with_capacity((width * height * 4) as usize);
                    for y in 0..height as usize {
                        for x in 0..width as usize {
                            let [b, g, r] = coordinate_color(x, y);
                            pixels.extend([b, g, r, 255]);
                        }
                    }
                    let header = BITMAPINFOHEADER {
                        biSize: size_of::<BITMAPINFOHEADER>() as u32,
                        biWidth: width,
                        biHeight: -height,
                        biPlanes: 1,
                        biBitCount: 32,
                        ..Default::default()
                    };
                    let info = BITMAPINFO { bmiHeader: header, ..Default::default() };
                    let source = Some(pixels.as_ptr().cast());
                    StretchDIBits(
                        context,
                        0,
                        0,
                        width,
                        height,
                        0,
                        0,
                        width,
                        height,
                        source,
                        &info,
                        DIB_RGB_COLORS,
                        SRCCOPY,
                    );
                } else {
                    let brush = CreateSolidBrush(COLORREF(fill as u32 & 0xFF_FFFF));
                    FillRect(context, &area, brush);
                    let _ = DeleteObject(brush.into());
                }
                let _ = EndPaint(hwnd, &paint);
                LRESULT(0)
            }
            WM_APP => {
                std::thread::sleep(Duration::from_secs(w.0 as u64));
                LRESULT(0)
            }
            WM_MOUSEACTIVATE => LRESULT(MA_NOACTIVATE as isize),
            WM_CLOSE => {
                let _ = DestroyWindow(hwnd);
                LRESULT(0)
            }
            WM_DESTROY => {
                PostQuitMessage(0);
                LRESULT(0)
            }
            _ => DefWindowProcW(hwnd, message, w, l),
        }
    }
}

/// 桌面只有一个：同一进程里的测试依次使用。
static DESKTOP: Mutex<()> = Mutex::new(());

pub struct Stage {
    pub curtain: Window,
    pub list: DesktopWindows,
    pub width: u32,
    pub height: u32,
    _turn: MutexGuard<'static, ()>,
}

impl Stage {
    pub fn set() -> Self {
        let turn = DESKTOP.lock().unwrap_or_else(PoisonError::into_inner);
        // SAFETY: 只影响当前线程；只读查询。
        let (width, height) = unsafe {
            SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
            (GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN))
        };
        let curtain = Window::open(Spec {
            title: "Amai Test Curtain",
            ex_style: WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
            frame: (0, 0, width, height),
            fill: Fill::Solid(CURTAIN),
            ..Spec::default()
        });
        let stage =
            Self { curtain, list: DesktopWindows::new(), width: width as u32, height: height as u32, _turn: turn };
        std::thread::sleep(Duration::from_millis(300));
        assert_eq!(stage.snapshot().displays.len(), 1, "the curtain covers only one display");
        stage
    }

    pub fn snapshot(&self) -> WindowListSnapshot {
        self.list.snapshot().expect("window list")
    }

    /// 我们的窗口，从前到后，不含幕布。
    pub fn ours(&self) -> Vec<RawWindow> {
        let own = |window: &RawWindow| window.pid == std::process::id() && window.window_id != self.curtain.id();
        self.snapshot().windows.into_iter().filter(own).collect()
    }

    pub fn listed(&self, window: &Window) -> RawWindow {
        let mut listed = self.ours().into_iter().filter(|raw| raw.window_id == window.id());
        listed.next().expect("window is listed")
    }

    /// 幕布上面第一个别的进程的窗口；没有时截整屏不会带进用户的内容。点击穿透的浮层（显卡驱动、录屏工具的）没有内容，
    /// 不算。
    pub fn intruder(&self) -> Option<Intruder> {
        let windows = self.snapshot().windows;
        assert!(windows.iter().any(|window| window.window_id == self.curtain.id()), "the curtain is not visible");
        let above = windows.into_iter().take_while(|window| window.window_id != self.curtain.id());
        let mut foreign = above
            .filter(|window| window.pid != std::process::id() && window.layer < 1000 && window.frame.area() >= 4.0);
        foreign.next().map(|window| Intruder { layer: window.layer, app_id: window.app_id })
    }

    /// 通知画在幕布前面，通常几秒后消失：等一等。一直不消失的就不截。
    pub fn assert_only_ours(&self) {
        let started = Instant::now();
        while self.intruder().is_some() && started.elapsed() < Duration::from_secs(10) {
            std::thread::sleep(Duration::from_millis(200));
        }
        assert_eq!(self.intruder(), None, "a window of another program is above the curtain");
    }
}

/// 只说明是哪一类窗口，不带标题。
#[derive(Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Intruder {
    pub layer: i32,
    pub app_id: Option<String>,
}

pub fn visible(window: &RawWindow, region: &[Rect]) -> VisibleWindow {
    VisibleWindow { window_id: window.window_id, frame: window.frame, visible_region: region.to_vec() }
}

pub fn pixel(image: &PixelImage, x: usize, y: usize) -> Color {
    let row = image.row(y as u32);
    [row[x * 4], row[x * 4 + 1], row[x * 4 + 2]]
}

/// `area`（左、上、右、下）里有多少个像素不等于 `expected` 给出的颜色。
pub fn mismatches(
    image: &PixelImage,
    (left, top, right, bottom): (usize, usize, usize, usize),
    expected: impl Fn(usize, usize) -> Color,
) -> usize {
    let points = (top..bottom).flat_map(|y| (left..right).map(move |x| (x, y)));
    points.filter(|(x, y)| pixel(image, *x, *y) != expected(*x, *y)).count()
}
