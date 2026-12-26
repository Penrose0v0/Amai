//! WebView2 里 Tauri 没有给出的设置：不向外发送任何东西；进程崩溃、页面关掉自己之后恢复。

use tauri::{AppHandle, Manager, WebviewWindow};
use webview2_com::Microsoft::Web::WebView2::Win32::{
    COREWEBVIEW2_PROCESS_FAILED_KIND, COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED,
    COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED, ICoreWebView2, ICoreWebView2Settings8,
};
use webview2_com::{ProcessFailedEventHandler, WindowCloseRequestedEventHandler};
use windows::core::{Interface, Result};

use crate::app::Parts;
use crate::bridge::Page;

pub(crate) fn configure(window: &WebviewWindow, page: Page) -> tauri::Result<()> {
    let app = window.app_handle().clone();
    window.with_webview(move |webview| {
        // SAFETY: 在主线程上，对象由 Tauri 持有，在这个闭包期间有效。
        let configured = unsafe {
            webview.controller().CoreWebView2().and_then(|webview| {
                let settings: ICoreWebView2Settings8 = webview.Settings()?.cast()?;
                // 不把访问过的地址拿去查信誉：这里只有应用自己的页面。
                settings.SetIsReputationCheckingRequired(false)?;
                close_with_page(&webview, app.clone(), page)?;
                recover(&webview, app, page)
            })
        };
        if let Err(error) = configured {
            tracing::warn!(page = page.label(), code = error.code().0, "a webview could not be configured");
        }
    })
}

/// 页面用 `window.close()` 关掉自己时，窗口也关掉：网页视图库只销毁网页视图，窗口会留着一片空白。
///
/// # Safety
///
/// 只在主线程上调用。
unsafe fn close_with_page(webview: &ICoreWebView2, app: AppHandle, page: Page) -> Result<()> {
    let handler = WindowCloseRequestedEventHandler::create(Box::new(move |_, _| {
        app.state::<Parts>().page_lost(&app, page);
        Ok(())
    }));
    let mut token = 0;
    // SAFETY: 由调用者保证在主线程上；`token` 可写。
    unsafe { webview.add_WindowCloseRequested(&handler, &mut token) }
}

/// 网页的进程崩溃后重新加载。
///
/// # Safety
///
/// 只在主线程上调用。
unsafe fn recover(webview: &ICoreWebView2, app: AppHandle, page: Page) -> Result<()> {
    let handler = ProcessFailedEventHandler::create(Box::new(move |_, failure| {
        let mut kind = COREWEBVIEW2_PROCESS_FAILED_KIND::default();
        if let Some(failure) = failure {
            // SAFETY: 系统给出的参数对象，`kind` 可写。
            unsafe { failure.ProcessFailedKind(&mut kind) }?;
        }
        match kind {
            COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED => app.state::<Parts>().page_crashed(&app, page),
            // 浏览器的进程没有了，这个网页视图不能再用：关掉窗口，再打开时会是新的。
            COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED => app.state::<Parts>().page_lost(&app, page),
            // 图形、网络等辅助的进程由 WebView2 自己重新启动。
            _ => {}
        }
        Ok(())
    }));
    let mut token = 0;
    // SAFETY: 由调用者保证在主线程上；`token` 可写。
    unsafe { webview.add_ProcessFailed(&handler, &mut token) }
}
