//! 主线程的 run loop：谁来跑它。
//!
//! 睡眠、锁屏、屏保与应用切换的通知，以及"前台应用是谁"的更新，系统都只经主线程的 run loop 送达。它没有在跑时，
//! 通知不会到达、[`frontmost_app`](amai_node_core::platform::FrontmostAppSource::frontmost_app) 停在旧值，
//! 而且没有任何错误。适配器不占用主线程，由宿主进程负责：
//!
//! - 有界面的进程：Tauri（AppKit）的主循环就是它，不需要做别的。
//! - 没有界面的进程（probe、测试）：在 `main` 里用 [`block_on`] 代替运行时自己的 `block_on`。

use std::panic::resume_unwind;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use dispatch2::{DispatchQoS, DispatchQueue, DispatchTime, GlobalQueueIdentifier};
use objc2::MainThreadMarker;
use objc2::rc::autoreleasepool;
use objc2_core_foundation::{CFRunLoop, kCFRunLoopDefaultMode};
use tokio::runtime::Runtime;

/// 在另一条线程上执行 `future`，这期间由主线程跑 run loop；完成后返回它的结果。
///
/// # Panics
///
/// 不在主线程上调用时；`future` 里的 panic 会原样传出来。
pub fn block_on<F>(runtime: &Runtime, future: F) -> F::Output
where
    F: Future + Send,
    F::Output: Send,
{
    assert!(MainThreadMarker::new().is_some(), "main_loop::block_on must run on the main thread");
    let finished = Arc::new(AtomicBool::new(false));
    std::thread::scope(|scope| {
        let signal = FinishSignal(finished.clone());
        let worker = std::thread::Builder::new()
            .name("main-future".into())
            .spawn_scoped(scope, move || {
                let _signal = signal;
                runtime.block_on(future)
            })
            .expect("spawning a thread");
        while !finished.load(Ordering::Acquire) {
            // 每处理一件事就清一次自动释放池：没有 NSApplication 的主循环不会替我们清，长时间运行会越积越多。
            // 主队列始终算作一个来源，所以没有事件时这里是等待，不会空转。
            autoreleasepool(|_| {
                // SAFETY: 读取系统提供的常量。
                let mode = unsafe { kCFRunLoopDefaultMode };
                CFRunLoop::run_in_mode(mode, f64::MAX, true);
            });
        }
        worker.join().unwrap_or_else(|panic| resume_unwind(panic))
    })
}

/// 释放时（正常结束或 panic）让主线程的循环停下。
struct FinishSignal(Arc<AtomicBool>);

impl Drop for FinishSignal {
    fn drop(&mut self) {
        let finished = self.0.clone();
        // 经主队列通知：队列里的任务只在 run loop 里执行，并且会让它处理完就返回，所以不会有"先通知、后等待"的空档。
        DispatchQueue::main().exec_async(move || finished.store(true, Ordering::Release));
    }
}

/// 主循环一直没有跑起来时记一条错误。少了它，通知不会到达，也不会有任何别的迹象：锁屏之后会继续采集。
pub(super) fn expect_running(purpose: &'static str) {
    /// 宿主通常先创建各个对象、再进入主循环。
    const GRACE: Duration = Duration::from_secs(30);

    let is_alive = Arc::new(AtomicBool::new(false));
    let mark = is_alive.clone();
    DispatchQueue::main().exec_async(move || mark.store(true, Ordering::Relaxed));
    let check = move || {
        if !is_alive.load(Ordering::Relaxed) {
            tracing::error!(purpose, "the main run loop is not running; system notifications will not arrive");
        }
    };
    let queue = DispatchQueue::global_queue(GlobalQueueIdentifier::QualityOfService(DispatchQoS::Utility));
    let scheduled = DispatchTime::try_from(GRACE).is_ok_and(|when| queue.after(when, check).is_ok());
    debug_assert!(scheduled, "a delay of {GRACE:?} always fits");
}
