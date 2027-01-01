//! 系统编译好的识别模型在运行中被清理之后，识别要能自己恢复，不用重新启动应用。单独一个程序，因为模型是整个程序共用的。
//!
//! 清理工具、系统腾出磁盘空间都会清空 `~/Library/Caches`。只删这个测试程序自己的那一份：
//!
//! ```text
//! cargo test -p amai-node-platform --test mac_vision_reload -- --ignored --nocapture
//! ```

#![cfg(target_os = "macos")]

mod mac_screen_support;

use std::path::PathBuf;
use std::time::Instant;

use amai_node_core::platform::TextRecognizer;
use amai_node_platform::macos::VisionTextRecognizer;
use mac_screen_support::{images, page};

/// 系统按进程的名字建的缓存目录。
fn cache() -> PathBuf {
    let program = std::env::current_exe().expect("the test program");
    PathBuf::from(std::env::var_os("HOME").expect("HOME"))
        .join("Library/Caches")
        .join(program.file_name().expect("a name"))
}

struct RemoveCache;

impl Drop for RemoveCache {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(cache());
    }
}

#[tokio::test]
#[ignore = "the system compiles its recognition models twice, about 35 seconds"]
async fn recognition_comes_back_after_the_compiled_models_are_deleted() {
    tracing_subscriber::fmt().with_test_writer().init();
    let _cleanup = RemoveCache;
    let recognizer = VisionTextRecognizer::new();
    let jpeg: bytes::Bytes = images::jpeg(&page::render(0, 2.0), 0.9).into();
    let read = async || {
        let started = Instant::now();
        let result = recognizer.recognize(jpeg.clone()).await;
        let elapsed = started.elapsed();
        println!("{} in {elapsed:.1?}", if result.is_ok() { "recognized" } else { "failed" });
        (result.map(|result| result.lines.into_iter().map(|line| line.text).collect::<Vec<_>>()), elapsed)
    };
    let expected = read().await.0.expect("recognize");
    assert!(!expected.is_empty());

    std::fs::remove_dir_all(cache()).expect("the system keeps its compiled models here");
    let (text, elapsed) = read().await;
    assert_eq!(text.expect("recognition comes back"), expected);
    // 很快就成功说明系统不再依赖那些文件，这一处恢复可以去掉了。
    assert!(elapsed.as_secs() >= 2, "deleting the compiled models no longer matters");
    // 之后与平时一样快。
    let (text, elapsed) = read().await;
    assert_eq!(text.expect("recognize"), expected);
    assert!(elapsed.as_secs() < 2);

    // 刚恢复过，一分钟之内不再试：两个程序抢同一份缓存时不会一直轮流编译。
    std::fs::remove_dir_all(cache()).expect("the system keeps its compiled models here");
    let (text, elapsed) = read().await;
    assert!(text.is_err() && elapsed.as_secs() < 2);
}
