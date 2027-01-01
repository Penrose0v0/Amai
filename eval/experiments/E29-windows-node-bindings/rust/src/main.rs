//! E29：Windows 原生感知探针（Rust，windows-rs）。与 ../go 的探针做同样的事、输出同样的 JSON。
//! 只读取 fixture 窗口的文字；整屏画面只在内存里，不落盘。
mod capture;
mod events;
mod imaging;
mod ocr;
mod uia;
mod windows_list;

use serde_json::{Value, json};
use std::time::Instant;
use windows::Win32::System::WinRT::{RO_INIT_MULTITHREADED, RoInitialize};
use windows::Win32::UI::HiDpi::{DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext};

pub const PUBLIC: &str = "Amai Probe Public";
pub const SECRET: &str = "Amai Probe Secret";
pub const AFFINITY: &str = "Amai Probe Affinity";
pub const HUNG: &str = "Amai Probe Hung";

fn ms(t: Instant) -> f64 {
    t.elapsed().as_secs_f64() * 1000.0
}

fn step(out: &mut Value, name: &str, f: impl FnOnce() -> windows::core::Result<Value>) {
    out[name] = match f() {
        Ok(v) => v,
        Err(e) => json!({ "error": format!("{:#010x} {}", e.code().0, e.message()) }),
    };
}

fn main() {
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        RoInitialize(RO_INIT_MULTITHREADED).expect("RoInitialize");
    }
    let loops: usize = std::env::args().nth(1).and_then(|s| s.parse().ok()).unwrap_or(100);
    let mut out = json!({ "impl": "rust", "arch": std::env::consts::ARCH });

    let t = Instant::now();
    let snapshot = match windows_list::snapshot() {
        Ok(s) => s,
        Err(e) => {
            out["windows"] = json!({ "error": e.to_string() });
            println!("{out:#}");
            return;
        }
    };
    let list_ms = ms(t);
    let find = |title: &str| snapshot.windows.iter().find(|w| w.title.starts_with(title));
    let fixtures: Vec<Value> = [PUBLIC, SECRET, AFFINITY, HUNG].iter().filter_map(|t| find(t)).map(|w| json!({
        "title": w.title, "z": w.z, "rect": w.rect.to_vec(), "exe": w.exe.rsplit('\\').next(), "cloaked": w.cloaked,
    })).collect();
    out["windows"] = json!({
        "ms": list_ms,
        "count": snapshot.windows.len(),
        "monitors": snapshot.monitors.iter().map(|m| json!({"rect": m.rect.to_vec(), "dpi": m.dpi})).collect::<Vec<_>>(),
        "fixtures": fixtures,
    });

    // 只截合成窗口所在的显示器；合成窗口不齐就不截图。
    let (Some(secret), Some(public_window)) = (find(SECRET).map(|w| w.rect), find(PUBLIC)) else {
        out["error"] = json!("fixture windows not found; nothing captured");
        println!("{out:#}");
        return;
    };
    let public = public_window.rect;
    let Some(monitor) = snapshot.monitors.iter().find(|m| m.rect[0] <= public[0] && public[0] < m.rect[2] && m.rect[1] <= public[1] && public[1] < m.rect[3]) else {
        out["error"] = json!("no monitor contains the fixture; nothing captured");
        println!("{out:#}");
        return;
    };
    let mut frame = None;
    step(&mut out, "capture", || {
        let mut grabber = capture::Grabber::new(monitor)?;
        let t = Instant::now();
        let first = grabber.grab()?;
        let first_ms = ms(t);
        let mut times = vec![];
        for _ in 0..10 {
            let t = Instant::now();
            capture::Grabber::new(monitor)?.grab()?;
            times.push(ms(t));
        }
        times.sort_by(f64::total_cmp);
        let affinity = imaging::count_color(&first, [255, 0, 255], 4);
        let v = json!({
            "size": [first.width, first.height], "first_ms": first_ms, "one_shot_median_ms": times[5], "one_shot_max_ms": times[9],
            "border_disabled": grabber.border_disabled, "affinity_magenta_pixels": affinity,
        });
        frame = Some(first);
        Ok(v)
    });

    if let Some(frame) = frame {
        let origin = monitor.rect;
        let local = |r: [i32; 4]| [r[0] - origin[0], r[1] - origin[1], r[2] - origin[0], r[3] - origin[1]];
        step(&mut out, "redaction", || {
            let mut masked = frame.clone();
            let t = Instant::now();
            imaging::blackout(&mut masked, local(secret));
            let blackout_ms = ms(t);
            let t = Instant::now();
            let _ = imaging::fingerprint(&masked);
            let fingerprint_ms = ms(t);
            let t = Instant::now();
            let jpeg = imaging::jpeg(&masked, 80);
            let jpeg_ms = ms(t);
            let has = |f: &imaging::Frame| -> windows::core::Result<Value> {
                let text = ocr::recognize(&imaging::crop(f, local(secret)), "en-US")?.text;
                Ok(json!(text.to_uppercase().contains("SECRET")))
            };
            Ok(json!({
                "blackout_ms": blackout_ms, "fingerprint_ms": fingerprint_ms, "jpeg_ms": jpeg_ms, "jpeg_bytes": jpeg.len(),
                "secret_readable_before": has(&frame)?, "secret_readable_after": has(&masked)?,
            }))
        });
    }

    // 识别出的文字会写进结果，所以图像只来自逐窗口截取：盖在上面的真实窗口不会进来。
    step(&mut out, "ocr", || {
        let image = capture::Grabber::for_window(public_window.hwnd)?.grab()?;
        let mut v = json!({ "languages": ocr::languages()?, "max_dimension": ocr::max_dimension()? });
        for language in ["en-US", "zh-Hans-CN", "ja"] {
            let t = Instant::now();
            v[language] = match ocr::recognize(&image, language) {
                Ok(r) => json!({ "ms": ms(t), "lines": r.lines, "words": r.words, "text": r.text }),
                Err(e) => json!({ "error": e.message() }),
            };
        }
        Ok(v)
    });

    step(&mut out, "window_capture", || {
        let w = public_window;
        let mut times = vec![];
        let mut last = None;
        for _ in 0..10 {
            let t = Instant::now();
            last = Some(capture::Grabber::for_window(w.hwnd)?.grab()?);
            times.push(ms(t));
        }
        times.sort_by(f64::total_cmp);
        let image = last.unwrap();
        let text = ocr::recognize(&image, "en-US")?.text.to_uppercase();
        Ok(json!({ "size": [image.width, image.height], "one_shot_median_ms": times[5], "one_shot_max_ms": times[9],
            "own_text": text.contains("GARDEN"), "secret_leaked": text.contains("SECRET") }))
    });

    step(&mut out, "uia", || {
        let reader = uia::Reader::new(250)?;
        let mut v = json!({});
        if let Some(w) = find(PUBLIC) {
            let t = Instant::now();
            let tree = reader.read(w.hwnd, 2000)?;
            v["public"] = json!({ "ms": ms(t), "nodes": tree.nodes, "chars": tree.text.chars().count(), "text": tree.text });
        }
        if let Some(w) = find(HUNG) {
            let t = Instant::now();
            let result = reader.read(w.hwnd, 2000);
            v["hung"] = json!({ "ms": ms(t), "outcome": match result { Ok(t) => format!("ok nodes={}", t.nodes), Err(e) => format!("{:#010x}", e.code().0) } });
        }
        Ok(v)
    });

    step(&mut out, "events", events::run);

    step(&mut out, "soak", || {
        let before = windows_list::process_stats();
        let t = Instant::now();
        for _ in 0..loops {
            let frame = capture::Grabber::new(monitor)?.grab()?;
            let (r, o) = (public, monitor.rect);
            let image = imaging::crop(&frame, [r[0] - o[0], r[1] - o[1], r[2] - o[0], r[3] - o[1]]);
            let _ = ocr::recognize(&image, "en-US");
        }
        let wall = ms(t);
        let after = windows_list::process_stats();
        Ok(json!({ "loops": loops, "wall_ms_per_loop": wall / loops as f64, "cpu_ms_per_loop": (after.cpu_ms - before.cpu_ms) / loops as f64,
            "private_mb_before": before.private_mb, "private_mb_after": after.private_mb, "peak_working_set_mb": after.peak_mb,
            "handles_before": before.handles, "handles_after": after.handles }))
    });
    println!("{out:#}");
}
