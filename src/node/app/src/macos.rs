//! macOS 上几处共用的小工具。

use std::cell::Cell;
use std::path::{Path, PathBuf};

use block2::RcBlock;
use objc2::MainThreadMarker;
use objc2_core_foundation::{CFRunLoop, kCFRunLoopCommonModes, kCFRunLoopDefaultMode};
use objc2_foundation::NSBundle;

/// 正在运行的应用包（`.app`）；直接运行程序时没有。
pub(crate) fn bundle_path() -> Option<PathBuf> {
    let path = PathBuf::from(NSBundle::mainBundle().bundlePath().to_string());
    is_bundle(&path).then_some(path)
}

pub(crate) fn is_bundle(path: &Path) -> bool {
    path.extension().is_some_and(|extension| extension == "app")
}

/// 菜单或对话框开着时怎么办。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum When {
    Now,
    /// 等它们关掉。
    Idle,
}

/// 由主线程的事件循环直接执行 `work`，不在任何别的回调里面。
///
/// 会再转一层事件循环的事（对话框、等待收尾）要这样做：在 Tauri 的事件处理里做，窗口的其他事件都要等它返回；在 GCD 主队列的任务里
/// 做，主队列也停下来，而核心靠它在主线程上取东西。
pub(crate) fn on_main_loop(when: When, work: impl FnOnce(MainThreadMarker) + Send + 'static) {
    let work = Cell::new(Some(work));
    let block = RcBlock::new(move || {
        let main = MainThreadMarker::new().expect("the main run loop runs on the main thread");
        if let Some(work) = work.take() {
            work(main);
        }
    });
    let main_loop = CFRunLoop::main().expect("every process has a main run loop");
    // SAFETY: 模式是系统给出的常量；`work` 可以送到别的线程，只执行一次。
    unsafe {
        let mode = match when {
            When::Now => kCFRunLoopCommonModes,
            When::Idle => kCFRunLoopDefaultMode,
        };
        main_loop.perform_block(mode.map(AsRef::as_ref), Some(&block));
    }
    main_loop.wake_up();
}
