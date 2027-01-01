//! 截图：ScreenCaptureKit 的单帧接口。
//!
//! 用 `SCScreenshotManager` 而不是持续的流：不触发系统的录屏指示器，两次采集之间也不占资源。
//! 被排除的应用与窗口由系统在合成时去掉，它们的像素不进入本进程。

use std::collections::BTreeSet;
use std::sync::Mutex;
use std::time::Duration;

use amai_node_core::geometry::{DisplayGeometry, Point, Rect};
use amai_node_core::image::PixelImage;
use amai_node_core::platform::{CapturedFrame, ScreenCapture, ScreenCaptureError, ScreenCaptureRequest, ScreenSource};
use block2::RcBlock;
use futures::future::{BoxFuture, join_all};
use objc2::AnyThread;
use objc2::rc::{Retained, autoreleasepool};
use objc2_core_graphics::{CGEvent, CGMainDisplayID, CGPreflightScreenCaptureAccess, kCGColorSpaceSRGB};
use objc2_core_media::CMSampleBuffer;
use objc2_core_video::kCVPixelFormatType_32BGRA;
use objc2_foundation::{NSArray, NSError};
use objc2_screen_capture_kit::{
    SCContentFilter, SCRunningApplication, SCScreenshotManager, SCShareableContent, SCStreamConfiguration,
    SCStreamErrorCode, SCStreamErrorDomain, SCWindow,
};
use tokio::sync::oneshot;
use tokio::time::Instant;

use super::pixels;
use super::windows::rect;

/// 一次截图的总时限。平时一屏几十到一百多毫秒，进程内第一次更久；系统的截图服务卡住时不能让采集一直等下去。
const TIME_LIMIT: Duration = Duration::from_secs(10);

/// ScreenCaptureKit 截图。没有状态：可共享内容每次重新枚举。
///
/// 不缓存枚举结果是有意的：排除靠的是名单里的应用此刻的对象，沿用旧结果会漏掉刚启动的应用。
#[derive(Clone, Copy, Debug, Default)]
pub struct ScreenCaptureKitSource;

impl ScreenSource for ScreenCaptureKitSource {
    fn removes_excluded_apps(&self) -> bool {
        true
    }

    fn capture_displays(
        &self,
        request: ScreenCaptureRequest,
    ) -> BoxFuture<'_, Result<ScreenCapture, ScreenCaptureError>> {
        Box::pin(capture_displays(request))
    }

    fn capture_window(
        &self,
        window_id: u32,
        max_height: u32,
    ) -> BoxFuture<'_, Result<Option<PixelImage>, ScreenCaptureError>> {
        Box::pin(capture_window(window_id, max_height))
    }
}

type FrameResult = Result<PixelImage, ScreenCaptureError>;

async fn capture_displays(request: ScreenCaptureRequest) -> Result<ScreenCapture, ScreenCaptureError> {
    let deadline = Instant::now() + TIME_LIMIT;
    let started = with_shareable_content(false, deadline, move |content| start_displays(content, &request)).await??;
    let results = join_all(started.frames.into_iter().map(async |(display_id, frame)| {
        let image = received(frame, deadline).await?;
        Ok(CapturedFrame { display_id, image })
    }))
    .await;
    Ok(ScreenCapture { frames: usable_frames(results)?, focus_display_id: started.focus_display_id })
}

/// 有的显示器截不到时用其余的画面，全部失败才报错。
fn usable_frames(
    results: Vec<Result<CapturedFrame, ScreenCaptureError>>,
) -> Result<Vec<CapturedFrame>, ScreenCaptureError> {
    let mut frames = Vec::new();
    let mut failure = None;
    for result in results {
        match result {
            Ok(frame) => frames.push(frame),
            // 权限问题要让用户知道，优先于其他原因。
            Err(ScreenCaptureError::PermissionDenied) => failure = Some(ScreenCaptureError::PermissionDenied),
            Err(error) => failure = failure.or(Some(error)),
        }
    }
    if frames.is_empty() {
        return Err(failure.unwrap_or(ScreenCaptureError::NoDisplay));
    }
    frames.sort_by_key(|frame| frame.display_id);
    Ok(frames)
}

async fn capture_window(window_id: u32, max_height: u32) -> Result<Option<PixelImage>, ScreenCaptureError> {
    let deadline = Instant::now() + TIME_LIMIT;
    let started =
        with_shareable_content(true, deadline, move |content| start_window(content, window_id, max_height)).await??;
    match started {
        Some(frame) => received(frame, deadline).await.map(Some),
        None => Ok(None),
    }
}

struct StartedCapture {
    frames: Vec<(u32, oneshot::Receiver<FrameResult>)>,
    focus_display_id: Option<u32>,
}

/// 同时开始截每块显示器：各屏的画面尽量是同一时刻的。
fn start_displays(
    content: &SCShareableContent,
    request: &ScreenCaptureRequest,
) -> Result<StartedCapture, ScreenCaptureError> {
    // SAFETY: 都是只读属性，`content` 是系统刚交来的完整对象。
    let (displays, applications, windows) = unsafe { (content.displays(), content.applications(), content.windows()) };
    if displays.is_empty() {
        return Err(ScreenCaptureError::NoDisplay);
    }
    if !can_exclude(&request.excluded_app_ids, applications.len(), windows.len()) {
        return Err(ScreenCaptureError::Failed("shareable content incomplete".into()));
    }
    let excluded = excluded_applications(&applications, &request.excluded_app_ids);
    let excluded = NSArray::from_retained_slice(&excluded);
    let excepted = NSArray::from_retained_slice(&excluded_windows(&windows, request));

    let frames = displays
        .iter()
        .map(|display| {
            // SAFETY: 参数都是有效对象。
            let filter = unsafe {
                SCContentFilter::initWithDisplay_excludingApplications_exceptingWindows(
                    SCContentFilter::alloc(),
                    &display,
                    &excluded,
                    &excepted,
                )
            };
            // SAFETY: 只读属性。
            let (id, width, height, scale) =
                unsafe { (display.displayID(), display.width(), display.height(), filter.pointPixelScale()) };
            let (width, height) = output_size(width as f64, height as f64, scale.into(), request.target_height);
            (id, start_screenshot(&filter, width, height))
        })
        .collect();

    let geometry: Vec<DisplayGeometry> = displays
        .iter()
        // SAFETY: 只读属性。
        .map(|display| unsafe { DisplayGeometry { display_id: display.displayID(), bounds: rect(display.frame()) } })
        .collect();
    let focus_display_id = request
        .frontmost_pid
        .and_then(|pid| display_showing(&geometry, app_windows(&windows, pid)))
        .or_else(|| display_under(&geometry, mouse_location()));
    Ok(StartedCapture { frames, focus_display_id })
}

/// 要排除的应用有没有可能找得到。有窗口却枚举不到任何应用，说明共享内容不完整，排除无法保证生效：宁可丢这一帧。
fn can_exclude(app_ids: &BTreeSet<String>, applications: usize, windows: usize) -> bool {
    app_ids.is_empty() || applications > 0 || windows == 0
}

/// 名单里的应用。应用标识的比较不分大小写。
fn excluded_applications(
    applications: &NSArray<SCRunningApplication>,
    app_ids: &BTreeSet<String>,
) -> Vec<Retained<SCRunningApplication>> {
    let app_ids: BTreeSet<String> = app_ids.iter().map(|id| id.to_lowercase()).collect();
    applications
        .iter()
        // SAFETY: 只读属性。
        .filter(|app| app_ids.contains(&unsafe { app.bundleIdentifier() }.to_string().to_lowercase()))
        .collect()
}

/// 要单独去掉的窗口。
///
/// 过滤器里"例外"的意思取决于窗口属于谁：应用在排除名单里的，例外的窗口反而会显示；不在名单里的，例外的窗口不显示。
/// 所以只给后一种，前一种已经随应用一起去掉。
fn excluded_windows(windows: &NSArray<SCWindow>, request: &ScreenCaptureRequest) -> Vec<Retained<SCWindow>> {
    let ids: BTreeSet<u32> = request.exclusions.excluded_windows.iter().map(|window| window.window_id).collect();
    if ids.is_empty() {
        return Vec::new();
    }
    let app_ids: BTreeSet<String> = request.excluded_app_ids.iter().map(|id| id.to_lowercase()).collect();
    let is_removed_with_its_app = |window: &SCWindow| {
        // SAFETY: 只读属性。
        let owner = unsafe { window.owningApplication().map(|app| app.bundleIdentifier()) };
        owner.is_some_and(|id| app_ids.contains(&id.to_string().to_lowercase()))
    };
    windows
        .iter()
        // SAFETY: 只读属性。
        .filter(|window| ids.contains(&unsafe { window.windowID() }) && !is_removed_with_its_app(window))
        .collect()
}

/// 屏幕上找不到这个窗口时返回 `None`。
fn start_window(
    content: &SCShareableContent,
    window_id: u32,
    max_height: u32,
) -> Result<Option<oneshot::Receiver<FrameResult>>, ScreenCaptureError> {
    // SAFETY: 都是只读属性，`content` 是系统刚交来的完整对象。
    let (displays, windows) = unsafe { (content.displays(), content.windows()) };
    // 熄屏时窗口还在清单里，截图的回调却一直不来，要等到超时。
    if displays.is_empty() {
        return Err(ScreenCaptureError::NoDisplay);
    }
    // SAFETY: 都是只读属性。
    let is_wanted = |window: &SCWindow| unsafe { window.windowID() == window_id && window.isOnScreen() };
    let Some(window) = windows.iter().find(|window| is_wanted(window)) else { return Ok(None) };
    // SAFETY: `window` 是刚枚举到的有效对象。
    let filter = unsafe { SCContentFilter::initWithDesktopIndependentWindow(SCContentFilter::alloc(), &window) };
    // SAFETY: 只读属性。
    let (frame, scale) = unsafe { (window.frame(), filter.pointPixelScale()) };
    let (width, height) = output_size(frame.size.width, frame.size.height, scale.into(), max_height);
    Ok(Some(start_screenshot(&filter, width, height)))
}

/// 输出的像素尺寸：高度超过 `max_height` 时等比缩小，不放大。宽高取偶数——视频编码要求如此。
fn output_size(width: f64, height: f64, scale: f64, max_height: u32) -> (usize, usize) {
    let (width, height) = (width * scale, height * scale);
    let ratio = (f64::from(max_height) / height.max(1.0)).min(1.0);
    let even = |value: f64| (value as usize & !1).max(2);
    (even(width * ratio), even(height * ratio))
}

fn start_screenshot(filter: &SCContentFilter, width: usize, height: usize) -> oneshot::Receiver<FrameResult> {
    // SAFETY: 尺寸大于 0；`setColorSpaceName` 不持有参数，传入的是系统的常量，一直有效。
    let config = unsafe {
        let config = SCStreamConfiguration::new();
        config.setWidth(width);
        config.setHeight(height);
        config.setScalesToFit(true);
        // 单窗口截图缺省带阴影，窗口会为它缩小一圈。整屏截图不受这一项影响。
        config.setIgnoreShadowsSingleWindow(true);
        config.setShowsCursor(false);
        config.setCapturesAudio(false);
        config.setPixelFormat(kCVPixelFormatType_32BGRA);
        config.setColorSpaceName(kCGColorSpaceSRGB);
        config
    };
    let (reply, frame) = oneshot::channel();
    let reply = Once::new(reply);
    let completion = RcBlock::new(move |sample: *mut CMSampleBuffer, error: *mut NSError| {
        let Some(reply) = reply.take() else { return };
        // SAFETY: 系统交来的指针为空或在回调期间有效。
        let (sample, error) = unsafe { (sample.as_ref(), error.as_ref()) };
        // SAFETY: 只读的查询，返回的缓冲自己加了引用。
        let result = autoreleasepool(|_| match sample.and_then(|sample| unsafe { sample.image_buffer() }) {
            Some(buffer) => {
                pixels::image_from_buffer(buffer).map_err(|reason| ScreenCaptureError::Failed(reason.into()))
            }
            None => Err(capture_error(error)),
        });
        // 请求已经取消或超时：结果在这里释放。
        let _ = reply.send(result);
    });
    // SAFETY: 参数都是有效对象；系统自己复制回调的 block。
    unsafe {
        SCScreenshotManager::captureSampleBufferWithFilter_configuration_completionHandler(
            filter,
            &config,
            Some(&completion),
        );
    }
    frame
}

/// 枚举可共享的内容，在系统的回调里交给 `then`。
///
/// ScreenCaptureKit 的对象只在这个回调里使用，不跨线程、不跨 `await`；`then` 只建立过滤器并发起截图，很快返回。
/// 请求已经取消时不再调用 `then`，也就不会开始截图。
async fn with_shareable_content<T: Send + 'static>(
    excludes_desktop: bool,
    deadline: Instant,
    then: impl FnOnce(&SCShareableContent) -> T + Send + 'static,
) -> Result<T, ScreenCaptureError> {
    if !CGPreflightScreenCaptureAccess() {
        return Err(ScreenCaptureError::PermissionDenied);
    }
    // 建立单窗口过滤器要求进程已经连上窗口服务器，否则系统的断言会中止整个进程。
    // 有界面的进程由 AppKit 连好了；没有界面的，这个调用会连上。
    CGMainDisplayID();
    let (reply, result) = oneshot::channel();
    autoreleasepool(|_| {
        let pending = Once::new((reply, then));
        let completion = RcBlock::new(move |content: *mut SCShareableContent, error: *mut NSError| {
            let Some((reply, then)) = pending.take() else { return };
            if reply.is_closed() {
                return;
            }
            // SAFETY: 系统交来的指针为空或在回调期间有效。
            let (content, error) = unsafe { (content.as_ref(), error.as_ref()) };
            let result = autoreleasepool(|_| content.map(then).ok_or_else(|| capture_error(error)));
            let _ = reply.send(result);
        });
        // SAFETY: 系统自己复制回调的 block。
        unsafe {
            SCShareableContent::getShareableContentExcludingDesktopWindows_onScreenWindowsOnly_completionHandler(
                excludes_desktop,
                true,
                &completion,
            );
        }
    });
    received(result, deadline).await
}

async fn received<T>(
    result: oneshot::Receiver<Result<T, ScreenCaptureError>>,
    deadline: Instant,
) -> Result<T, ScreenCaptureError> {
    match tokio::time::timeout_at(deadline, result).await {
        Ok(Ok(result)) => result,
        // 系统放弃了回调（连接中断），没有调用它。
        Ok(Err(_)) => Err(ScreenCaptureError::Failed("no reply".into())),
        Err(_) => Err(ScreenCaptureError::Failed("timeout".into())),
    }
}

/// 只能取出一次的值：block 的类型是 `Fn`，但完成回调只应当生效一次。
struct Once<T>(Mutex<Option<T>>);

impl<T> Once<T> {
    fn new(value: T) -> Self {
        Self(Mutex::new(Some(value)))
    }

    fn take(&self) -> Option<T> {
        self.0.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).take()
    }
}

/// 错误只留域名与代码：系统的描述里可能带应用或窗口的名字。
fn capture_error(error: Option<&NSError>) -> ScreenCaptureError {
    let Some(error) = error else { return ScreenCaptureError::Failed("no image".into()) };
    let (domain, code) = (error.domain(), error.code());
    // SAFETY: 系统的常量。
    if *domain == *unsafe { SCStreamErrorDomain } {
        match SCStreamErrorCode(code) {
            SCStreamErrorCode::UserDeclined => return ScreenCaptureError::PermissionDenied,
            SCStreamErrorCode::NoDisplayList => return ScreenCaptureError::NoDisplay,
            _ => {}
        }
    }
    ScreenCaptureError::Failed(format!("{domain}#{code}"))
}

/// 一个应用在屏幕上的普通窗口。只取几何，不读标题。
fn app_windows(windows: &NSArray<SCWindow>, pid: u32) -> impl Iterator<Item = Rect> {
    // SAFETY: 都是只读属性。
    windows.iter().filter_map(move |window| unsafe {
        let is_owner = window.owningApplication().is_some_and(|app| u32::try_from(app.processID()) == Ok(pid));
        (is_owner && window.windowLayer() == 0 && window.isOnScreen()).then(|| rect(window.frame()))
    })
}

/// 面积最大的窗口与哪块显示器重叠最多。
fn display_showing(displays: &[DisplayGeometry], windows: impl Iterator<Item = Rect>) -> Option<u32> {
    let window = windows.max_by(|a, b| a.area().total_cmp(&b.area()))?;
    displays
        .iter()
        .filter_map(|display| Some((display.display_id, display.bounds.intersection(&window)?.area())))
        .max_by(|(_, a), (_, b)| a.total_cmp(b))
        .map(|(id, _)| id)
}

fn display_under(displays: &[DisplayGeometry], point: Point) -> Option<u32> {
    displays.iter().find(|display| display.bounds.contains(point)).map(|display| display.display_id)
}

fn mouse_location() -> Point {
    let location = CGEvent::location(CGEvent::new(None).as_deref());
    Point::new(location.x, location.y)
}

#[cfg(test)]
mod tests {
    use objc2_foundation::NSString;

    use super::*;

    fn error(domain: &NSString, code: isize) -> ScreenCaptureError {
        // SAFETY: 没有附加信息。
        let error = unsafe { NSError::errorWithDomain_code_userInfo(domain, code, None) };
        capture_error(Some(&error))
    }

    #[test]
    fn output_size_never_enlarges_and_is_even() {
        // 不超过上限时保持原始像素（Retina 按倍数）。
        assert_eq!(output_size(1512.0, 982.0, 2.0, 100_000), (3024, 1964));
        assert_eq!(output_size(2560.0, 1440.0, 1.0, 1440), (2560, 1440));
        // 缩小时等比，宽高都取偶数。
        assert_eq!(output_size(1512.0, 982.0, 2.0, 1080), (1662, 1080));
        assert_eq!(output_size(1000.0, 333.0, 1.0, 221), (662, 220));
        // 奇数尺寸与过小的窗口。
        assert_eq!(output_size(301.0, 201.0, 1.0, 1080), (300, 200));
        assert_eq!(output_size(1.0, 0.0, 1.0, 1080), (2, 2));
    }

    #[test]
    fn errors_are_told_apart_and_carry_no_description() {
        // SAFETY: 系统的常量。
        let stream = unsafe { SCStreamErrorDomain };
        assert_eq!(error(stream, SCStreamErrorCode::UserDeclined.0), ScreenCaptureError::PermissionDenied);
        assert_eq!(error(stream, SCStreamErrorCode::NoDisplayList.0), ScreenCaptureError::NoDisplay);
        let other = NSString::from_str("com.example.other");
        assert_eq!(
            error(&other, SCStreamErrorCode::UserDeclined.0),
            ScreenCaptureError::Failed("com.example.other#-3801".into())
        );
        assert_eq!(capture_error(None), ScreenCaptureError::Failed("no image".into()));
    }

    #[test]
    fn one_failed_display_does_not_lose_the_others() {
        let frame = |display_id| Ok(CapturedFrame { display_id, image: PixelImage::filled(2, 2, [0, 0, 0]) });
        let failed = |reason: &str| Err(ScreenCaptureError::Failed(reason.into()));
        let frames = usable_frames(vec![frame(5), failed("timeout"), frame(2)]).expect("two displays");
        assert_eq!(frames.iter().map(|frame| frame.display_id).collect::<Vec<_>>(), [2, 5]);

        let error = |results| usable_frames(results).expect_err("no frames");
        assert_eq!(error(vec![failed("a"), failed("b")]), ScreenCaptureError::Failed("a".into()));
        let denied = || Err(ScreenCaptureError::PermissionDenied);
        assert_eq!(error(vec![failed("a"), denied(), failed("b")]), ScreenCaptureError::PermissionDenied);
        assert_eq!(error(Vec::new()), ScreenCaptureError::NoDisplay);
    }

    #[test]
    fn windows_without_any_application_are_not_captured_while_something_is_excluded() {
        let excluded = BTreeSet::from(["com.example.vault".to_owned()]);
        assert!(!can_exclude(&excluded, 0, 3));
        // 枚举到了应用，只是名单里的没在运行；桌面上本来就没有窗口；没有要排除的应用。
        assert!(can_exclude(&excluded, 1, 3));
        assert!(can_exclude(&excluded, 0, 0));
        assert!(can_exclude(&BTreeSet::new(), 0, 3));
    }

    #[test]
    fn a_completion_takes_effect_once() {
        let once = Once::new(7);
        assert_eq!((once.take(), once.take()), (Some(7), None));
    }

    #[test]
    fn focus_is_the_display_showing_most_of_the_largest_window() {
        let displays = [
            DisplayGeometry { display_id: 1, bounds: Rect::new(0.0, 0.0, 1000.0, 800.0) },
            DisplayGeometry { display_id: 5, bounds: Rect::new(1000.0, -200.0, 1600.0, 1000.0) },
        ];
        let small_on_1 = Rect::new(10.0, 10.0, 300.0, 300.0);
        let large_mostly_on_5 = Rect::new(900.0, 0.0, 800.0, 600.0);
        assert_eq!(display_showing(&displays, [small_on_1, large_mostly_on_5].into_iter()), Some(5));
        assert_eq!(display_showing(&displays, [small_on_1].into_iter()), Some(1));
        // 没有窗口、或窗口不在任何屏幕上：交给鼠标位置决定。
        assert_eq!(display_showing(&displays, std::iter::empty()), None);
        assert_eq!(display_showing(&displays, [Rect::new(5000.0, 0.0, 300.0, 300.0)].into_iter()), None);

        assert_eq!(display_under(&displays, Point::new(999.0, 0.0)), Some(1));
        assert_eq!(display_under(&displays, Point::new(1000.0, -200.0)), Some(5));
        assert_eq!(display_under(&displays, Point::new(-1.0, 0.0)), None);
    }

    #[tokio::test(start_paused = true)]
    async fn a_missing_reply_becomes_an_error() {
        // 系统丢掉了回调。
        let (reply, result) = oneshot::channel::<Result<(), ScreenCaptureError>>();
        drop(reply);
        let deadline = Instant::now() + TIME_LIMIT;
        assert_eq!(received(result, deadline).await, Err(ScreenCaptureError::Failed("no reply".into())));
        // 系统一直不回答。
        let (_reply, result) = oneshot::channel::<Result<(), ScreenCaptureError>>();
        assert_eq!(received(result, deadline).await, Err(ScreenCaptureError::Failed("timeout".into())));
    }
}
