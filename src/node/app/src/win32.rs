//! Windows 上几处共用的小工具。

use std::ptr;

use windows::Win32::Foundation::{ERROR_CLASS_ALREADY_EXISTS, HINSTANCE, HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::System::Com::{COINIT_APARTMENTTHREADED, COINIT_DISABLE_OLE1DDE, CoInitializeEx, CoUninitialize};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Registry::{HKEY_CURRENT_USER, RRF_RT_REG_DWORD, RegGetValueW};
use windows::Win32::UI::WindowsAndMessaging::{
    CREATESTRUCTW, CreateWindowExW, DefWindowProcW, DestroyWindow, GWLP_USERDATA, GetWindowLongPtrW, HWND_MESSAGE,
    RegisterClassExW, SetWindowLongPtrW, WM_NCCREATE, WNDCLASSEXW, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_POPUP,
};
use windows::core::{HSTRING, PCWSTR, Result, w};

/// 看不见的窗口：有些通知系统只发给窗口。只在创建它的线程（主线程）上使用与释放。
pub(crate) struct MessageWindow {
    hwnd: HWND,
    /// 窗口过程里用的就是它的地址，窗口销毁之前不能释放。
    _handler: Box<Box<Handler>>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Kind {
    /// 只收直接发给它的消息。
    MessageOnly,
    /// 看不见的顶层窗口。广播的消息（注销、设置变化、任务栏重建）只发给顶层窗口，别的进程也只找得到顶层窗口。
    TopLevel,
}

/// 返回 `None` 的消息交给系统的缺省处理。
type Handler = dyn Fn(HWND, u32, WPARAM, LPARAM) -> Option<LRESULT>;

impl MessageWindow {
    /// `class` 是窗口类的名字，在这个进程里每种窗口一个。消息在创建它的线程的消息循环里交给 `handler`。
    pub fn new(
        class: &str,
        title: &HSTRING,
        kind: Kind,
        handler: impl Fn(HWND, u32, WPARAM, LPARAM) -> Option<LRESULT> + 'static,
    ) -> Result<Self> {
        let class = HSTRING::from(class);
        let instance = module()?;
        register_class(&class, instance)?;
        let handler: Box<Box<Handler>> = Box::new(Box::new(handler));
        let parent = (kind == Kind::MessageOnly).then_some(HWND_MESSAGE);
        // SAFETY: 窗口类刚登记过；`handler` 的地址在窗口销毁（释放 `MessageWindow`）之前一直有效。
        let hwnd = unsafe {
            CreateWindowExW(
                WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
                &class,
                title,
                WS_POPUP,
                0,
                0,
                0,
                0,
                parent,
                None,
                Some(instance),
                Some(ptr::from_ref(&*handler).cast()),
            )
        }?;
        Ok(Self { hwnd, _handler: handler })
    }

    pub fn hwnd(&self) -> HWND {
        self.hwnd
    }
}

impl Drop for MessageWindow {
    fn drop(&mut self) {
        // SAFETY: 由本线程创建，只销毁一次。
        if let Err(error) = unsafe { DestroyWindow(self.hwnd) } {
            tracing::warn!(code = error.code().0, "a message window could not be destroyed");
        }
    }
}

pub(crate) fn module() -> Result<HINSTANCE> {
    // SAFETY: 没有调用条件。
    unsafe { GetModuleHandleW(None) }.map(Into::into)
}

fn register_class(name: &HSTRING, instance: HINSTANCE) -> Result<()> {
    let class = WNDCLASSEXW {
        cbSize: size_of::<WNDCLASSEXW>() as u32,
        lpfnWndProc: Some(window_procedure),
        hInstance: instance,
        lpszClassName: PCWSTR(name.as_ptr()),
        ..Default::default()
    };
    // SAFETY: 结构体里的指针在调用期间有效，系统会复制类名。
    if unsafe { RegisterClassExW(&class) } == 0 {
        let error = windows::core::Error::from_thread();
        if error.code() != ERROR_CLASS_ALREADY_EXISTS.to_hresult() {
            return Err(error);
        }
    }
    Ok(())
}

unsafe extern "system" fn window_procedure(hwnd: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    // SAFETY: 创建时把处理函数的地址存进窗口，它比窗口活得长；`WM_NCCREATE` 的 `lparam` 指向创建参数。
    unsafe {
        if message == WM_NCCREATE {
            let created = &*(lparam.0 as *const CREATESTRUCTW);
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, created.lpCreateParams as isize);
        }
        let handler = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *const Box<Handler>;
        handler
            .as_ref()
            .and_then(|handler| handler(hwnd, message, wparam, lparam))
            .unwrap_or_else(|| DefWindowProcW(hwnd, message, wparam, lparam))
    }
}

/// 在一个新的线程上执行，线程有单线程的 COM 环境：资源管理器的函数与对话框要求这样，它们还可能很久才返回。
pub(crate) fn in_apartment(work: impl FnOnce() + Send + 'static) {
    std::thread::spawn(move || {
        // SAFETY: 这个线程只做这一件事，结束之前释放。
        unsafe {
            let is_initialized = CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE).is_ok();
            work();
            if is_initialized {
                CoUninitialize();
            }
        }
    });
}

// MARK: 深色与浅色

/// 应用用浅色还是深色。
pub(crate) fn are_apps_light() -> bool {
    // 没有这个设置的系统只有浅色。
    personalization(w!("AppsUseLightTheme")).unwrap_or(true)
}

/// 任务栏用浅色还是深色：与应用分开设置，缺省是深色。
pub(crate) fn is_taskbar_light() -> bool {
    personalization(w!("SystemUsesLightTheme")).unwrap_or(false)
}

fn personalization(name: PCWSTR) -> Option<bool> {
    let mut value = 0u32;
    let mut size = size_of::<u32>() as u32;
    // SAFETY: `value` 与 `size` 可写，大小与要求的类型一致。
    let read = unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            w!(r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize"),
            name,
            RRF_RT_REG_DWORD,
            None,
            Some((&raw mut value).cast()),
            Some(&mut size),
        )
    };
    read.is_ok().then_some(value != 0)
}
