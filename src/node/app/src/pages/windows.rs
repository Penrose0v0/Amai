use std::path::Path;

use tauri::window::Color;
use tauri::{AppHandle, WebviewWindow, WebviewWindowBuilder, WindowEvent, Wry};
use windows::Win32::UI::WindowsAndMessaging::{SW_HIDE, SW_SHOWNOACTIVATE, ShowWindow};

use super::bring_to_front;
use crate::bridge::Page;
use crate::placement::Placement;
use crate::{panel, webview2};

type Builder<'a> = WebviewWindowBuilder<'a, Wry, AppHandle>;

pub(super) fn configure<'a>(builder: Builder<'a>, state_directory: &Path) -> Builder<'a> {
    let directory = webview2::directory(state_directory);
    let environment = webview2::environment(&directory);
    let builder = builder
        .initialization_script(include_str!("../scripts/drag_regions.js"))
        .data_directory(directory)
        // 刷新、打印、查找这些是浏览器的快捷键；拷贝、粘贴、全选不受影响。
        .browser_accelerator_keys(false);
    match environment {
        Ok(environment) => builder.with_environment(environment),
        // 网页视图库会自己再建一次；还是不行时窗口打不开，由它报告。
        Err(error) => {
            tracing::warn!(code = error.code().0, "the webview environment could not be created");
            builder
        }
    }
}

pub(super) fn decorate<'a>(builder: Builder<'a>, _: &AppHandle, page: Page) -> Builder<'a> {
    match page {
        Page::Assistant => panel::decorate(builder),
        // 浮在别的窗口之上，但不抢走键盘（见 `reveal`）。
        Page::Pairing => builder.always_on_top(true).minimizable(false).background_color(background()),
        Page::Main | Page::Settings | Page::Onboarding => builder.background_color(background()),
    }
}

/// 网页还没有画出来、窗口正在变大时露出来的底色：与界面的底色相同，不闪白。
fn background() -> Color {
    if crate::win32::are_apps_light() { Color(0xF4, 0xF4, 0xF4, 0xFF) } else { Color(0x1D, 0x1D, 0x1D, 0xFF) }
}

/// 窗口建好、还没有显示时：放回上次的位置，之后关闭时记住。
pub(super) fn prepare(window: &WebviewWindow, page: Page, state_directory: &Path) -> tauri::Result<()> {
    webview2::configure(window, page, webview2::directory(state_directory))?;
    match page {
        Page::Main => {}
        Page::Assistant => return panel::prepare(window, state_directory),
        Page::Settings | Page::Onboarding | Page::Pairing => return Ok(()),
    }
    let file = state_directory.join("main-window.json");
    if let Some(placement) = Placement::read(&file) {
        placement.apply(window.hwnd()?).map_err(std::io::Error::from)?;
        if placement.is_maximized {
            window.maximize()?;
        }
    }
    let closing = window.clone();
    window.on_window_event(move |event| {
        // 失去焦点时也记：退出应用时窗口直接销毁，不会先收到关闭。
        if matches!(event, WindowEvent::CloseRequested { .. } | WindowEvent::Focused(false))
            && let Ok(window) = closing.hwnd()
        {
            Placement::remember(window, &file);
        }
    });
    Ok(())
}

pub(super) fn reveal(window: &WebviewWindow, page: Page) -> tauri::Result<()> {
    if page != Page::Pairing {
        return bring_to_front(window);
    }
    // SAFETY: 窗口不在时调用只是失败。
    let _ = unsafe { ShowWindow(window.hwnd()?, SW_SHOWNOACTIVATE) };
    Ok(())
}

/// 直接交给系统：有的窗口不是经窗口库显示的，它以为已经藏着，什么也不会做。
pub(super) fn hide(windows: impl Iterator<Item = WebviewWindow>) {
    for window in windows.filter_map(|window| window.hwnd().ok()) {
        // SAFETY: 窗口不在时调用只是失败。
        let _ = unsafe { ShowWindow(window, SW_HIDE) };
    }
}

pub(super) fn retitle(window: &WebviewWindow, _: Page, title: &str) -> tauri::Result<()> {
    window.set_title(title)
}

pub(super) fn closed(_: Page) {}
