//! 在真机上量画面类适配，不输出任何桌面内容。
//!
//! - `ocr <JPEG>…`：逐张识别，每一行文字与位置写进当前目录的 `ocr.json`（只用于合成图）。
//! - `seal <JPEG>…`：识别之后照封装的做法涂黑、缩小、编码，写出涂了哪些行与封装好的图像。量图像上漏涂的凭据用（E5）。
//! - `identity <应用标识>`：启动一个打包应用，看它的窗口归到谁名下、截不截得到，然后关掉。需要已登录的桌面。

#[cfg(windows)]
fn main() {
    probe::main();
}

#[cfg(not(windows))]
fn main() {}

#[cfg(windows)]
mod probe {
    use std::collections::HashSet;
    use std::ffi::c_void;
    use std::path::Path;
    use std::sync::Arc;
    use std::time::{Duration, Instant};

    use amai_node_core::capture::{
        CapturedImage, CapturedSurface, ImageState, OcrResult, SurfaceScope, TextExtraction, WindowSurface,
    };
    use amai_node_core::geometry::Rect;
    use amai_node_core::platform::{RawWindow, ScreenSource, TextRecognizer, WindowListSource};
    use amai_node_core::rules::{ExactSecrets, PrivacyRules};
    use amai_node_core::seal::{ImageSource, Sealer};
    use amai_node_core::sealed::SealedImage;
    use amai_node_platform::windows::images::JpegImages;
    use amai_node_platform::windows::ocr::MediaOcr;
    use amai_node_platform::windows::screen::GraphicsCapture;
    use amai_node_platform::windows::windows::DesktopWindows;
    use bytes::Bytes;
    use futures::executor::block_on;
    use serde_json::{Value, json};
    use windows::Win32::Foundation::{FILETIME, HWND, LPARAM, WPARAM};
    use windows::Win32::System::Com::{CLSCTX_LOCAL_SERVER, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx};
    use windows::Win32::System::Threading::{GetCurrentProcess, GetProcessTimes};
    use windows::Win32::UI::Shell::{AO_NOERRORUI, ApplicationActivationManager, IApplicationActivationManager};
    use windows::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_CLOSE};
    use windows::core::HSTRING;

    pub fn main() {
        let arguments: Vec<String> = std::env::args().skip(1).collect();
        match arguments.first().map(String::as_str) {
            Some("ocr") => recognize("ocr.json", &arguments[1..], |_, _, _| Value::Null),
            Some("seal") => seal(&arguments[1..]),
            Some("identity") => identity(&arguments[1]),
            _ => eprintln!("usage: ocr <jpeg>... | seal <jpeg>... | identity <app id>"),
        }
    }

    /// 进程到现在用掉的 CPU 时间（毫秒）。
    fn cpu() -> f64 {
        let mut times = [FILETIME::default(); 4];
        let [created, exited, kernel, user] = &mut times;
        // SAFETY: 四个指针都指向上面的数组。
        let _ = unsafe { GetProcessTimes(GetCurrentProcess(), created, exited, kernel, user) };
        let ticks = |time: FILETIME| (u64::from(time.dwHighDateTime) << 32 | u64::from(time.dwLowDateTime)) as f64;
        (ticks(times[2]) + ticks(times[3])) / 10_000.0
    }

    /// 逐张识别，`then` 给出要一并记下的结果。
    fn recognize(output: &str, images: &[String], then: impl Fn(&str, &Bytes, &OcrResult) -> Value) {
        let recognizer = MediaOcr::new();
        let mut results = Vec::new();
        for image in images {
            let jpeg: Bytes = std::fs::read(image).expect("image").into();
            let (start, before) = (Instant::now(), cpu());
            let result = block_on(recognizer.recognize(jpeg.clone()));
            let (ms, cpu) = (start.elapsed().as_secs_f64() * 1000.0, cpu() - before);
            let id = Path::new(image).file_stem().unwrap_or_default().to_string_lossy();
            results.push(match result {
                Ok(result) => {
                    let lines = result.lines.iter().map(|line| {
                        let area = line.bounds.unwrap_or_default();
                        json!({ "text": line.text, "box": [area.x, area.y, area.width, area.height] })
                    });
                    let lines = lines.collect::<Vec<_>>();
                    json!({ "id": id, "ms": ms, "cpu": cpu, "lines": lines, "then": then(&id, &jpeg, &result) })
                }
                Err(error) => json!({ "id": id, "error": error.to_string() }),
            });
        }
        std::fs::write(output, serde_json::to_vec(&results).expect("json")).expect("write");
        println!("{} images", results.len());
    }

    fn seal(images: &[String]) {
        let rules = PrivacyRules::default();
        let sealer = Sealer::new(rules.clone(), Arc::new(JpegImages), "");
        recognize("seal.json", images, |id, jpeg, result| {
            let (width, height) = jpeg_size(jpeg);
            let frame = Rect::new(0.0, 0.0, width.into(), height.into());
            let surface = CapturedSurface {
                text: TextExtraction::Fresh(result.clone()),
                window: Some(WindowSurface {
                    pid: 0,
                    frame,
                    layer: 0,
                    z_order: 0,
                    visible_region: vec![frame],
                    visible_fraction: 1.0,
                    image_state: ImageState::Changed,
                    image_coverage: Some(frame),
                }),
                image: Some(CapturedImage { jpeg: jpeg.clone(), display_pixel_height: height.into() }),
                ..CapturedSurface::new(Default::default(), SurfaceScope::Window)
            };
            let source = ImageSource::of(&surface).expect("a window with an image");
            let (start, before) = (Instant::now(), cpu());
            let sealed = sealer.seal_image(&source);
            let (ms, cpu) = (start.elapsed().as_secs_f64() * 1000.0, cpu() - before);
            let lines: Vec<&str> = result.lines.iter().map(|line| line.text.as_str()).collect();
            let masked = rules.lines_to_mask(&lines, &ExactSecrets::default());
            match sealed {
                SealedImage::Encoded(image) => {
                    std::fs::write(format!("{id}.sealed.jpg"), image.data()).expect("write");
                    let (regions, bytes) = (image.describe().redaction_regions, image.data().len());
                    json!({ "masked": masked, "regions": regions, "bytes": bytes, "ms": ms, "cpu": cpu })
                }
                SealedImage::Withheld(reason) => json!({ "masked": masked, "withheld": format!("{reason:?}") }),
            }
        });
    }

    /// 宽高写在帧头里。
    fn jpeg_size(jpeg: &[u8]) -> (u16, u16) {
        let mut at = 2;
        loop {
            let length = usize::from(u16::from_be_bytes([jpeg[at + 2], jpeg[at + 3]]));
            if (0xc0..=0xc2).contains(&jpeg[at + 1]) {
                let side = |at: usize| u16::from_be_bytes([jpeg[at], jpeg[at + 1]]);
                return (side(at + 7), side(at + 5));
            }
            at += 2 + length;
        }
    }

    fn identity(app_id: &str) {
        let list = DesktopWindows::new();
        let listed = || list.snapshot().expect("window list").windows;
        let is_its = |window: &RawWindow| window.app_id.as_deref() == Some(app_id);
        // 已经开着的窗口不碰，只看新出现的。
        let known: HashSet<u32> = listed().iter().map(|window| window.window_id).collect();
        // SAFETY: 本线程在这之前没有进入别的套间；应用标识在调用期间有效。
        let pid = unsafe {
            CoInitializeEx(None, COINIT_MULTITHREADED).unwrap();
            let manager: IApplicationActivationManager =
                CoCreateInstance(&ApplicationActivationManager, None, CLSCTX_LOCAL_SERVER).expect("activation manager");
            manager.ActivateApplication(&HSTRING::from(app_id), None, AO_NOERRORUI).expect("activate")
        };
        let started = Instant::now();
        let mut last = None;
        let mut opened = None;
        while started.elapsed() < Duration::from_secs(6) {
            let windows = listed();
            // 别的程序这时打开的窗口不看。
            let is_host = |window: &RawWindow| window.app_id.as_deref() == Some("ApplicationFrameHost.exe");
            let new = windows.into_iter().filter(|window| !known.contains(&window.window_id));
            for window in new.filter(|window| is_its(window) || is_host(window) || window.pid == pid) {
                let state =
                    (window.pid == pid, window.is_owner_known, window.app_id.clone(), window.layer, window.frame);
                if last.as_ref() != Some(&state) {
                    let (is_app, is_known, app_id, layer, frame) = &state;
                    println!(
                        "{:5.2}s the app's process: {is_app}, owner known: {is_known}, {app_id:?} {:?}, layer {layer}, {frame:?}",
                        started.elapsed().as_secs_f64(),
                        window.app_name,
                    );
                    last = Some(state);
                }
                if is_its(&window) {
                    opened = Some(window);
                }
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        let Some(window) = opened else { return println!("no new window of {app_id}") };
        let image = block_on(GraphicsCapture::new().capture_window(window.window_id, 4320)).expect("capture");
        let size = image.map(|image| (f64::from(image.width()), f64::from(image.height())));
        println!("captured at its size: {}", size == Some((window.frame.width, window.frame.height)));
        // SAFETY: 只排队，不等待；是我们刚打开的窗口。
        let handle = HWND(window.window_id as i32 as isize as *mut c_void);
        let _ = unsafe { PostMessageW(Some(handle), WM_CLOSE, WPARAM(0), LPARAM(0)) };
        std::thread::sleep(Duration::from_secs(2));
        println!("closed: {}", listed().iter().all(|listed| listed.window_id != window.window_id));
    }
}
