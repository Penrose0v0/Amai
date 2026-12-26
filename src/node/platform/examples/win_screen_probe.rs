//! 在真机上量画面类适配：结果写到当前目录的 JSON，不含任何桌面内容。
//!
//! `ocr <JPEG>…`：逐张识别，写出每一行文字与位置（只用于合成图）。

#[cfg(windows)]
fn main() {
    probe::main();
}

#[cfg(not(windows))]
fn main() {}

#[cfg(windows)]
mod probe {
    use std::path::Path;
    use std::time::Instant;

    use amai_node_core::platform::TextRecognizer;
    use amai_node_platform::windows::ocr::MediaOcr;
    use futures::executor::block_on;
    use serde_json::json;
    use windows::Win32::Foundation::FILETIME;
    use windows::Win32::System::Threading::{GetCurrentProcess, GetProcessTimes};

    pub fn main() {
        let arguments: Vec<String> = std::env::args().skip(1).collect();
        match arguments.first().map(String::as_str) {
            Some("ocr") => ocr(&arguments[1..]),
            _ => eprintln!("usage: ocr <jpeg>..."),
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

    fn ocr(images: &[String]) {
        let recognizer = MediaOcr::new();
        let mut results = Vec::new();
        for image in images {
            let jpeg = std::fs::read(image).expect("image");
            let (start, before) = (Instant::now(), cpu());
            let result = block_on(recognizer.recognize(jpeg.into()));
            let (ms, cpu) = (start.elapsed().as_secs_f64() * 1000.0, cpu() - before);
            let id = Path::new(image).file_stem().unwrap_or_default().to_string_lossy();
            results.push(match result {
                Ok(result) => {
                    let lines = result.lines.iter().map(|line| {
                        let area = line.bounds.unwrap_or_default();
                        json!({ "text": line.text, "box": [area.x, area.y, area.width, area.height] })
                    });
                    json!({ "id": id, "ms": ms, "cpu": cpu, "lines": lines.collect::<Vec<_>>() })
                }
                Err(error) => json!({ "id": id, "error": error.to_string() }),
            });
        }
        std::fs::write("ocr.json", serde_json::to_vec(&results).expect("json")).expect("write");
        println!("{} images", results.len());
    }
}
