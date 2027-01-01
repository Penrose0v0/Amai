use amai_node_core::platform::{RawWindow, WindowListSource};
use amai_node_platform::windows::windows::DesktopWindows;
use tauri::webview::PlatformWebview;
use webview2_com::CapturePreviewCompletedHandler;
use webview2_com::Microsoft::Web::WebView2::Win32::COREWEBVIEW2_CAPTURE_PREVIEW_IMAGE_FORMAT_PNG;
use windows::Win32::Foundation::HWND;
use windows::Win32::System::Com::{IStream, STATFLAG_NONAME, STATSTG, STREAM_SEEK_SET};
use windows::Win32::UI::Shell::SHCreateMemStream;
use windows::Win32::UI::WindowsAndMessaging::IsWindowVisible;
use windows::core::{Error, HRESULT, Result};

pub(super) fn windows() -> Option<Vec<RawWindow>> {
    Some(DesktopWindows::new().snapshot().ok()?.windows)
}

pub(super) fn is_visible(webview: &PlatformWebview) -> bool {
    let mut window = HWND::default();
    // SAFETY: 输出参数在调用期间有效；窗口由网页视图给出。
    unsafe { webview.controller().ParentWindow(&mut window).is_ok() && IsWindowVisible(window).as_bool() }
}

/// 在主线程上调用；`done` 稍后在主线程上收到 PNG。
pub(super) fn picture(webview: &PlatformWebview, done: impl Fn(Option<Vec<u8>>) + 'static) {
    if let Err(error) = capture(webview, done) {
        tracing::warn!(code = error.code().0, "a page could not be drawn");
    }
}

fn capture(webview: &PlatformWebview, done: impl Fn(Option<Vec<u8>>) + 'static) -> Result<()> {
    const E_OUTOFMEMORY: HRESULT = HRESULT(0x8007_000E_u32 as i32);
    // SAFETY: 各对象都由各自的接口指针持有；回调在同一个线程上执行。
    unsafe {
        let stream = SHCreateMemStream(None).ok_or_else(|| Error::from(E_OUTOFMEMORY))?;
        let drawn = stream.clone();
        let finished = CapturePreviewCompletedHandler::create(Box::new(move |result| {
            done(result.and_then(|()| read(&drawn)).ok());
            Ok(())
        }));
        let page = webview.controller().CoreWebView2()?;
        page.CapturePreview(COREWEBVIEW2_CAPTURE_PREVIEW_IMAGE_FORMAT_PNG, &stream, &finished)
    }
}

/// 从头读完内存里的流。
fn read(stream: &IStream) -> Result<Vec<u8>> {
    let mut about = STATSTG::default();
    // SAFETY: 缓冲区的长度就是流的长度；没有要名字，不用释放。
    unsafe {
        stream.Stat(&mut about, STATFLAG_NONAME)?;
        stream.Seek(0, STREAM_SEEK_SET, None)?;
        let mut content = vec![0; about.cbSize as usize];
        let mut length = 0;
        stream.Read(content.as_mut_ptr().cast(), content.len() as u32, Some(&mut length)).ok()?;
        content.truncate(length as usize);
        Ok(content)
    }
}
