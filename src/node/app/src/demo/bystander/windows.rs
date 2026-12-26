use std::cell::OnceCell;
use std::process::ExitCode;

use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, RECT, WPARAM};
use windows::Win32::UI::Input::KeyboardAndMouse::{GetFocus, SetFocus};
use windows::Win32::UI::WindowsAndMessaging::{
    CS_HREDRAW, CreateWindowExW, DefWindowProcW, DispatchMessageW, ES_AUTOVSCROLL, ES_MULTILINE, GetClientRect,
    GetForegroundWindow, GetMessageW, GetWindowTextLengthW, GetWindowTextW, MSG, MoveWindow, RegisterClassExW,
    SW_MAXIMIZE, SW_SHOW, SetForegroundWindow, SetTimer, SetWindowTextW, ShowWindow, TranslateMessage, WINDOW_EX_STYLE,
    WINDOW_STYLE, WM_ACTIVATE, WM_TIMER, WNDCLASSEXW, WS_CHILD, WS_EX_TOPMOST, WS_OVERLAPPEDWINDOW, WS_VISIBLE,
};
use windows::core::{HSTRING, Result, w};

use super::{Act, Bystander, FILLER, TITLE};
use crate::win32::module;

struct Shown {
    bystander: Bystander,
    window: HWND,
    edit: HWND,
}

thread_local! {
    static SHOWN: OnceCell<Shown> = const { OnceCell::new() };
}

pub(super) fn run(bystander: Bystander) -> ExitCode {
    match show(bystander) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}

fn show(bystander: Bystander) -> Result<()> {
    let class = w!("AmaiShellCheckBystander");
    // SAFETY: 窗口与它的消息循环都在这个线程上；字符串在调用期间有效。
    unsafe {
        let instance = module()?;
        RegisterClassExW(&WNDCLASSEXW {
            cbSize: size_of::<WNDCLASSEXW>() as u32,
            style: CS_HREDRAW,
            lpfnWndProc: Some(procedure),
            hInstance: instance,
            lpszClassName: class,
            ..Default::default()
        });
        // 置顶：检查要点它，不能被用户的窗口盖住。
        let window = CreateWindowExW(
            WS_EX_TOPMOST,
            class,
            &HSTRING::from(TITLE),
            WS_OVERLAPPEDWINDOW,
            200,
            200,
            520,
            360,
            None,
            None,
            Some(instance),
            None,
        )?;
        let style = WS_CHILD | WS_VISIBLE | WINDOW_STYLE((ES_MULTILINE | ES_AUTOVSCROLL) as u32);
        let edit = CreateWindowExW(
            WINDOW_EX_STYLE::default(),
            w!("EDIT"),
            None,
            style,
            0,
            0,
            500,
            320,
            Some(window),
            None,
            Some(instance),
            None,
        )?;
        SHOWN.with(|shown| shown.set(Shown { bystander, window, edit }).map_err(|_| ()).expect("shown once"));
        let _ = ShowWindow(window, SW_SHOW);
        let _ = SetFocus(Some(edit));
        SetTimer(Some(window), 1, 50, None);
        let mut message = MSG::default();
        while GetMessageW(&mut message, None, 0, 0).as_bool() {
            let _ = TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    }
    Ok(())
}

unsafe extern "system" fn procedure(window: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    SHOWN.with(|shown| {
        let Some(shown) = shown.get().filter(|shown| shown.window == window) else { return };
        // SAFETY: 两个窗口都由这个线程创建，还在。
        unsafe {
            match message {
                // 换到这个窗口时，键盘给里面的输入框。
                WM_ACTIVATE if wparam.0 & 0xFFFF != 0 => {
                    let _ = SetFocus(Some(shown.edit));
                }
                WM_TIMER => tick(shown),
                _ => {}
            }
        }
    });
    // SAFETY: 参数原样转交。
    unsafe { DefWindowProcW(window, message, wparam, lparam) }
}

/// # Safety
///
/// 在创建窗口的线程上调用。
unsafe fn tick(shown: &Shown) {
    let Shown { bystander, window, edit } = shown;
    let act = |act| {
        // SAFETY: 同上。
        unsafe {
            match act {
                Act::Activate => {
                    let _ = SetForegroundWindow(*window);
                }
                Act::Clear => {
                    let _ = SetWindowTextW(*edit, w!(""));
                }
                Act::Cover => {
                    let _ = SetWindowTextW(*edit, &HSTRING::from(FILLER.repeat(400)));
                    let _ = ShowWindow(*window, SW_MAXIMIZE);
                    let mut inner = RECT::default();
                    let _ = GetClientRect(*window, &mut inner);
                    let _ = MoveWindow(*edit, 0, 0, inner.right, inner.bottom, true);
                }
                Act::Leave => std::process::exit(0),
            }
        }
    };
    // SAFETY: 同上；缓冲区比文字长一个结尾的 0。
    let (has_keyboard, text) = unsafe {
        let mut text = vec![0; GetWindowTextLengthW(*edit) as usize + 1];
        let length = GetWindowTextW(*edit, &mut text) as usize;
        (GetForegroundWindow() == *window && GetFocus() == *edit, String::from_utf16_lossy(&text[..length]))
    };
    bystander.tick(act, has_keyboard, text);
}
