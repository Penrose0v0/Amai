//! WebView2 里 Tauri 没有给出的设置：不向外发送任何东西；进程崩溃、页面关掉自己之后恢复。

use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::sync::mpsc;

use tauri::{AppHandle, Manager, WebviewWindow};
use webview2_com::Microsoft::Web::WebView2::Win32::{
    COREWEBVIEW2_PROCESS_FAILED_KIND, COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED,
    COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED, CreateCoreWebView2EnvironmentWithOptions, ICoreWebView2,
    ICoreWebView2Environment, ICoreWebView2EnvironmentOptions, ICoreWebView2Settings8,
};
use webview2_com::{
    CoreWebView2EnvironmentOptions, CreateCoreWebView2EnvironmentCompletedHandler, ProcessFailedEventHandler,
    WindowCloseRequestedEventHandler, wait_with_pump,
};
use windows::Win32::Foundation::E_POINTER;
use windows::core::{HSTRING, Interface, PCWSTR, Result};

use crate::app::Parts;
use crate::bridge::Page;

/// WebView2 自己的文件，不含用户的数据。
pub(crate) fn directory(state_directory: &Path) -> PathBuf {
    state_directory.join("webview")
}

/// 网页视图的运行环境。与 Tauri 自己建的只差一处：网页的进程崩溃时，内存转储留在本机（[`discard_crash_dumps`] 删掉它们），
/// 不按系统的设置交给微软：里面可能有页面上的内容。
///
/// 数据目录相同的网页视图，设置也必须都相同，所以每个窗口都用这里的。
pub(crate) fn environment(directory: &Path) -> Result<ICoreWebView2Environment> {
    let options = CoreWebView2EnvironmentOptions::default();
    // SAFETY: 还没有交出去，只有这里在用。
    unsafe {
        // 与 wry 缺省的相同：不要选中文字时浮出的菜单、PDF 的工具栏，不把地址拿去查信誉。
        options.set_additional_browser_arguments(
            "--disable-features=msWebOOUI,msPdfOOUI,msSmartScreenProtection".to_owned(),
        );
        options.set_is_custom_crash_reporting_enabled(true);
    }
    let options = ICoreWebView2EnvironmentOptions::from(options);
    let (sender, created) = mpsc::channel();
    let handler = CreateCoreWebView2EnvironmentCompletedHandler::create(Box::new(move |result, environment| {
        let _ = sender.send(result.and_then(|()| environment.ok_or_else(|| E_POINTER.into())));
        Ok(())
    }));
    // SAFETY: 字符串在调用期间有效；回调在这个线程的消息循环里执行，下面就在等它。
    unsafe {
        CreateCoreWebView2EnvironmentWithOptions(PCWSTR::null(), &HSTRING::from(directory), &options, &handler)?;
    }
    wait_with_pump(created).unwrap_or_else(|_| Err(E_POINTER.into()))
}

/// 删掉网页的进程崩溃时写在本机的内存转储。刚写完、还占着的删不掉，下次启动时再删。
pub(crate) fn discard_crash_dumps(directory: &Path) {
    if let Err(error) = std::fs::remove_dir_all(directory.join("EBWebView/Crashpad/reports"))
        && error.kind() != ErrorKind::NotFound
    {
        tracing::info!(kind = ?error.kind(), "the crash dumps of a page are left for the next start");
    }
}

pub(crate) fn configure(window: &WebviewWindow, page: Page, directory: PathBuf) -> tauri::Result<()> {
    let app = window.app_handle().clone();
    window.with_webview(move |webview| {
        // SAFETY: 在主线程上，对象由 Tauri 持有，在这个闭包期间有效。
        let configured = unsafe {
            webview.controller().CoreWebView2().and_then(|webview| {
                let settings: ICoreWebView2Settings8 = webview.Settings()?.cast()?;
                // 不把访问过的地址拿去查信誉：这里只有应用自己的页面。
                settings.SetIsReputationCheckingRequired(false)?;
                close_with_page(&webview, app.clone(), page)?;
                recover(&webview, app, page, directory)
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
unsafe fn recover(webview: &ICoreWebView2, app: AppHandle, page: Page, directory: PathBuf) -> Result<()> {
    let handler = ProcessFailedEventHandler::create(Box::new(move |_, failure| {
        let mut kind = COREWEBVIEW2_PROCESS_FAILED_KIND::default();
        if let Some(failure) = failure {
            // SAFETY: 系统给出的参数对象，`kind` 可写。
            unsafe { failure.ProcessFailedKind(&mut kind) }?;
        }
        discard_crash_dumps(&directory);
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
