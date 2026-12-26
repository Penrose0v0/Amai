//! 触发源：SetWinEventHook（前台切换）、Raw Input（只计数，不取键值）、GetLastInputInfo。
use serde_json::{Value, json};
use std::sync::atomic::{AtomicU32, Ordering::Relaxed};
use std::time::{Duration, Instant};
use windows::Win32::Foundation::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::SystemInformation::GetTickCount;
use windows::Win32::UI::Accessibility::*;
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::Input::*;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::*;

static FOREGROUND: AtomicU32 = AtomicU32::new(0);
static KEYS: AtomicU32 = AtomicU32::new(0);
static MOUSE: AtomicU32 = AtomicU32::new(0);

unsafe extern "system" fn on_event(_: HWINEVENTHOOK, _: u32, _: HWND, _: i32, _: i32, _: u32, _: u32) {
    FOREGROUND.fetch_add(1, Relaxed);
}

unsafe extern "system" fn on_message(hwnd: HWND, message: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    unsafe {
        if message == WM_INPUT {
            // 只取头部：RID_HEADER 不会把键值读进本进程。
            let mut header = RAWINPUTHEADER::default();
            let mut size = size_of::<RAWINPUTHEADER>() as u32;
            GetRawInputData(HRAWINPUT(l.0 as _), RID_HEADER, Some((&raw mut header).cast()), &mut size, size);
            match RID_DEVICE_INFO_TYPE(header.dwType) {
                RIM_TYPEKEYBOARD => KEYS.fetch_add(1, Relaxed),
                RIM_TYPEMOUSE => MOUSE.fetch_add(1, Relaxed),
                _ => 0,
            };
        }
        DefWindowProcW(hwnd, message, w, l)
    }
}

pub fn run() -> Result<Value> {
    unsafe {
        let hook = SetWinEventHook(EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND, None, Some(on_event), 0, 0, WINEVENT_OUTOFCONTEXT);
        let instance = GetModuleHandleW(None)?;
        let class = WNDCLASSW { lpfnWndProc: Some(on_message), hInstance: instance.into(), lpszClassName: w!("AmaiProbeInput"), ..Default::default() };
        RegisterClassW(&class);
        let window = CreateWindowExW(WINDOW_EX_STYLE(0), class.lpszClassName, None, WINDOW_STYLE(0), 0, 0, 0, 0, Some(HWND_MESSAGE), None, Some(instance.into()), None)?;
        let device = |usage| RAWINPUTDEVICE { usUsagePage: 1, usUsage: usage, dwFlags: RIDEV_INPUTSINK, hwndTarget: window };
        RegisterRawInputDevices(&[device(2), device(6)], size_of::<RAWINPUTDEVICE>() as u32)?;

        // 合成输入：右移一像素、按放 F15（没有应用使用的键）。
        let mouse = INPUT { r#type: INPUT_MOUSE, Anonymous: INPUT_0 { mi: MOUSEINPUT { dx: 1, dwFlags: MOUSEEVENTF_MOVE, ..Default::default() } } };
        let key = |flags| INPUT { r#type: INPUT_KEYBOARD, Anonymous: INPUT_0 { ki: KEYBDINPUT { wVk: VK_F15, dwFlags: flags, ..Default::default() } } };
        let sent = SendInput(&[mouse, key(KEYBD_EVENT_FLAGS(0)), key(KEYEVENTF_KEYUP)], size_of::<INPUT>() as i32);
        // fixture 每 500 ms 轮换一次前台窗口。
        let until = Instant::now() + Duration::from_millis(1800);
        while Instant::now() < until {
            let mut message = MSG::default();
            while PeekMessageW(&mut message, None, 0, 0, PM_REMOVE).as_bool() {
                DispatchMessageW(&message);
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        let mut last = LASTINPUTINFO { cbSize: size_of::<LASTINPUTINFO>() as u32, dwTime: 0 };
        let idle = GetLastInputInfo(&mut last).as_bool().then(|| GetTickCount().wrapping_sub(last.dwTime));
        let _ = UnhookWinEvent(hook);
        let _ = DestroyWindow(window);
        Ok(json!({ "foreground": FOREGROUND.load(Relaxed), "sent": sent, "raw_keys": KEYS.load(Relaxed), "raw_mouse": MOUSE.load(Relaxed), "idle_ms": idle }))
    }
}
