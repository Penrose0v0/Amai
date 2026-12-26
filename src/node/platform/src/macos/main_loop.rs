//! 主线程的 run loop：谁来跑它。
//!
//! 睡眠、锁屏、屏保与应用切换的通知，以及"前台应用是谁"的更新，系统都只经主线程的 run loop 送达。它没有在跑时，
//! 通知不会到达、[`frontmost_app`](amai_node_core::platform::FrontmostAppSource::frontmost_app) 停在旧值，
//! 而且没有任何错误。适配器不占用主线程，由宿主进程负责：
//!
//! - 有界面的进程：Tauri（AppKit）的主循环就是它，不需要做别的。
//! - 没有界面的进程（probe、测试）：在 `main` 里用 [`block_on`] 代替运行时自己的 `block_on`。

use std::panic::resume_unwind;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, Once, PoisonError, mpsc};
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

/// 在主线程上执行并等到结果。主线程在 `limit` 之内没有轮到它时放弃，之后也不再执行；已经开始的，等它做完。
pub(super) fn run<R: Send + 'static>(
    limit: Duration,
    work: impl FnOnce(MainThreadMarker) -> R + Send + 'static,
) -> Option<R> {
    if let Some(main) = MainThreadMarker::new() {
        return Some(work(main));
    }
    // SAFETY: 主队列里的任务只在主线程上执行。
    run_on(DispatchQueue::main(), limit, move || work(unsafe { MainThreadMarker::new_unchecked() }))
}

fn run_on<R: Send + 'static>(
    queue: &DispatchQueue,
    limit: Duration,
    work: impl FnOnce() -> R + Send + 'static,
) -> Option<R> {
    // 谁先取走 `work` 谁说了算：队列取走就一定做完，等的一方取走就不会再执行。
    let slot = Arc::new(Mutex::new(Some(work)));
    let (sender, receiver) = mpsc::sync_channel(1);
    let queued = slot.clone();
    queue.exec_async(move || {
        let work = queued.lock().unwrap_or_else(PoisonError::into_inner).take();
        if let Some(work) = work {
            // 等的一方不会先走：它只在拿到 `work` 之后才放弃。
            let _ = sender.send(work());
        }
    });
    if let Ok(result) = receiver.recv_timeout(limit) {
        return Some(result);
    }
    let was_waiting = slot.lock().unwrap_or_else(PoisonError::into_inner).take().is_some();
    if was_waiting { None } else { receiver.recv().ok() }
}

/// 主循环一直没有跑起来时记一条错误。少了它，通知不会到达，也不会有任何别的迹象：锁屏之后会继续采集。
///
/// 每次订阅系统通知时调用，整个进程只查一次。
pub(super) fn expect_running() {
    /// 宿主通常先创建各个对象、再进入主循环。
    const GRACE: Duration = Duration::from_secs(30);
    static IS_ALIVE: AtomicBool = AtomicBool::new(false);
    static CHECK: Once = Once::new();

    CHECK.call_once(|| {
        DispatchQueue::main().exec_async(|| IS_ALIVE.store(true, Ordering::Relaxed));
        let check = || {
            if !IS_ALIVE.load(Ordering::Relaxed) {
                tracing::error!("the main run loop is not running; system notifications will not arrive");
            }
        };
        let queue = DispatchQueue::global_queue(GlobalQueueIdentifier::QualityOfService(DispatchQoS::Utility));
        let scheduled = DispatchTime::try_from(GRACE).is_ok_and(|when| queue.after(when, check).is_ok());
        debug_assert!(scheduled, "a delay of {GRACE:?} always fits");
    });
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::AtomicU32;

    use super::*;

    #[test]
    fn work_that_did_not_start_in_time_never_runs() {
        let queue = DispatchQueue::new("com.amai.node-test.mac-system.run-on", None);
        assert_eq!(run_on(&queue, Duration::from_secs(60), || 7), Some(7));

        let (release, blocked) = mpsc::channel::<()>();
        queue.exec_async(move || blocked.recv().unwrap());
        let runs = Arc::new(AtomicU32::new(0));
        let count = runs.clone();
        assert_eq!(run_on(&queue, Duration::from_millis(20), move || count.fetch_add(1, Ordering::SeqCst)), None);
        release.send(()).unwrap();
        // 队列按顺序执行：轮到这一个时，前面放弃的那个已经被跳过。
        assert_eq!(run_on(&queue, Duration::from_secs(60), || ()), Some(()));
        assert_eq!(runs.load(Ordering::SeqCst), 0);
    }

    #[test]
    fn work_that_started_is_waited_for() {
        let queue = DispatchQueue::new("com.amai.node-test.mac-system.run-on", None);
        let (started, has_started) = mpsc::channel::<()>();
        let finish = std::thread::spawn({
            let queue = queue.clone();
            move || {
                run_on(&queue, Duration::from_millis(500), move || {
                    started.send(()).unwrap();
                    std::thread::sleep(Duration::from_millis(800));
                    "done"
                })
            }
        });
        has_started.recv().unwrap();
        assert_eq!(finish.join().unwrap(), Some("done"));
    }
}
