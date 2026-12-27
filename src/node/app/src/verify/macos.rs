use amai_node_platform::macos::SystemWindowListSource;
use block2::RcBlock;
use objc2::AnyThread;
use objc2_app_kit::{NSBitmapImageFileType, NSBitmapImageRep, NSImage};
use objc2_foundation::{NSDictionary, NSError};
use objc2_web_kit::WKWebView;
use tauri::webview::PlatformWebview;

pub(super) fn windows() -> SystemWindowListSource {
    SystemWindowListSource
}

/// 问网页视图自己在哪个窗口里：助手的页面在面板里，不在 Tauri 建的那个窗口里。
pub(super) fn is_visible(webview: &PlatformWebview) -> bool {
    view(webview).window().is_some_and(|window| window.isVisible())
}

/// 在主线程上调用；`done` 稍后在主线程上收到 PNG。
pub(super) fn picture(webview: &PlatformWebview, done: impl Fn(Option<Vec<u8>>) + 'static) {
    let finished = RcBlock::new(move |image: *mut NSImage, _: *mut NSError| {
        // SAFETY: 系统给出的图像在回调期间有效；失败时是空指针。
        done(unsafe { image.as_ref() }.and_then(png));
    });
    // SAFETY: 在主线程上；没有给出配置，画的是现在看得到的部分。
    unsafe { view(webview).takeSnapshotWithConfiguration_completionHandler(None, &finished) };
}

fn view(webview: &PlatformWebview) -> &WKWebView {
    // SAFETY: Tauri 给出的就是这个窗口的 WKWebView，它在的时候一直有效。
    unsafe { &*webview.inner().cast() }
}

fn png(image: &NSImage) -> Option<Vec<u8>> {
    let pixels = NSBitmapImageRep::initWithData(NSBitmapImageRep::alloc(), &*image.TIFFRepresentation()?)?;
    // SAFETY: 没有给出属性，用缺省的。
    let data = unsafe { pixels.representationUsingType_properties(NSBitmapImageFileType::PNG, &NSDictionary::new()) };
    Some(data?.to_vec())
}
