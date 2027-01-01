//! 带总时限的阻塞调用。

use std::sync::Arc;
use std::time::Duration;

use tokio::sync::Semaphore;
use tokio::task::spawn_blocking;

/// 依次执行会阻塞的系统调用（取窗口清单、读控件树、读选区）。
///
/// 目标应用可以一直在回答、却每条都很慢，所以除了单条消息的超时还要有总时限：到时先返回 `None`，迟到的结果丢弃。
/// 同一条通道里最多一个在执行：多次读取不会并发打到同一个应用，一个卡住的应用也最多占住一个线程。
/// 排队等到时限的调用不再执行。
pub struct BlockingLane {
    name: &'static str,
    turn: Arc<Semaphore>,
}

impl BlockingLane {
    pub fn new(name: &'static str) -> Self {
        Self { name, turn: Arc::new(Semaphore::new(1)) }
    }

    /// 有一次还在执行，包括过了时限、已经没有人等的。
    pub fn is_busy(&self) -> bool {
        self.turn.available_permits() == 0
    }

    /// 没有在时限内得到结果（或 `work` panic 了）时为 `None`。
    pub async fn call<T: Send + 'static>(
        &self,
        limit: Duration,
        work: impl FnOnce() -> T + Send + 'static,
    ) -> Option<T> {
        let turn = self.turn.clone();
        let result = tokio::time::timeout(limit, async move {
            let turn = turn.acquire_owned().await.ok()?;
            spawn_blocking(move || {
                // 跟着这段工作走：调用方不等了，也要等它真的结束才轮到下一个。
                let _turn = turn;
                work()
            })
            .await
            .ok()
        });
        let result = result.await.ok().flatten();
        if result.is_none() {
            tracing::debug!(lane = self.name, "a blocking call gave no result in time");
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicU32, Ordering};

    use super::*;

    #[tokio::test]
    async fn late_results_are_dropped_and_expired_calls_do_not_run() {
        let lane = BlockingLane::new("test");
        let ran = Arc::new(AtomicU32::new(0));
        let (release, blocked) = std::sync::mpsc::channel::<()>();
        let slow = lane.call(Duration::from_millis(20), move || blocked.recv().unwrap()).await;
        assert!(slow.is_none());
        let counter = ran.clone();
        let queued = lane.call(Duration::from_millis(20), move || counter.fetch_add(1, Ordering::SeqCst)).await;
        assert!(queued.is_none() && lane.is_busy());
        release.send(()).unwrap();
        assert_eq!(lane.call(Duration::from_secs(5), || 7).await, Some(7));
        assert!(!lane.is_busy());
        assert_eq!(ran.load(Ordering::SeqCst), 0);
    }

    #[tokio::test]
    async fn a_panic_does_not_block_the_lane() {
        let lane = BlockingLane::new("test");
        assert_eq!(lane.call(Duration::from_secs(5), || panic!("in the middle of a call")).await, None::<u32>);
        assert_eq!(lane.call(Duration::from_secs(5), || 7).await, Some(7));
    }

    /// 模拟的时钟下（测试、离线评测），正在执行的调用不会因为时钟自动前进而被判成超时。
    #[tokio::test(start_paused = true)]
    async fn a_call_in_progress_holds_a_paused_clock() {
        let lane = BlockingLane::new("test");
        let result = lane.call(Duration::from_millis(1), || {
            std::thread::sleep(Duration::from_millis(30));
            7
        });
        assert_eq!(result.await, Some(7));
    }
}
