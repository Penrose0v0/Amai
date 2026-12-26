use block2::RcBlock;
use objc2::AnyThread;
use objc2_app_kit::{NSBitmapImageFileType, NSBitmapImageRep, NSImage};
use objc2_foundation::{NSDictionary, NSError};
use objc2_web_kit::WKWebView;
use tauri::webview::PlatformWebview;

/// 在主线程上调用；`done` 稍后在主线程上收到 PNG。
pub(super) fn picture(webview: &PlatformWebview, done: impl Fn(Option<Vec<u8>>) + 'static) {
    // SAFETY: Tauri 给出的就是这个窗口的 WKWebView，调用期间有效。
    let view = unsafe { &*webview.inner().cast::<WKWebView>() };
    let finished = RcBlock::new(move |image: *mut NSImage, _: *mut NSError| {
        // SAFETY: 系统给出的图像在回调期间有效；失败时是空指针。
        done(unsafe { image.as_ref() }.and_then(png));
    });
    // SAFETY: 在主线程上；没有给出配置，画的是现在看得到的部分。
    unsafe { view.takeSnapshotWithConfiguration_completionHandler(None, &finished) };
}

fn png(image: &NSImage) -> Option<Vec<u8>> {
    let pixels = NSBitmapImageRep::initWithData(NSBitmapImageRep::alloc(), &*image.TIFFRepresentation()?)?;
    // SAFETY: 没有给出属性，用缺省的。
    let data = unsafe { pixels.representationUsingType_properties(NSBitmapImageFileType::PNG, &NSDictionary::new()) };
    Some(data?.to_vec())
}
