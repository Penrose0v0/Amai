//! 带总时限的阻塞调用。

use std::sync::mpsc::{SyncSender, sync_channel};
use std::time::Duration;

use tokio::sync::oneshot;

type Job = Box<dyn FnOnce() + Send>;

/// 一条专用线程，依次执行会阻塞的系统调用（读控件树、读选区）。
///
/// 目标应用可以一直在回答、却每条都很慢，所以除了单条消息的超时还要有总时限：到时先返回 `None`，迟到的结果丢弃。
/// 用专用线程而不是共享的阻塞线程池：多次读取不会并发打到同一个应用，一个卡住的应用也占不满线程池。
/// 排队等到时限的调用不再执行。
pub struct BlockingLane {
    jobs: SyncSender<Job>,
}

impl BlockingLane {
    /// 排队的上限。正常时队列里最多一两个；到了上限说明线程卡住了，新的调用直接当作超时。
    const CAPACITY: usize = 16;

    pub fn new(name: &str) -> Self {
        let (jobs, queue) = sync_channel::<Job>(Self::CAPACITY);
        std::thread::Builder::new()
            .name(name.to_owned())
            .spawn(move || {
                for job in queue {
                    job();
                }
            })
            .expect("spawning a thread");
        Self { jobs }
    }

    pub async fn call<T: Send + 'static>(
        &self,
        limit: Duration,
        work: impl FnOnce() -> T + Send + 'static,
    ) -> Option<T> {
        let (reply, result) = oneshot::channel();
        let job = Box::new(move || {
            if !reply.is_closed() {
                let _ = reply.send(work());
            }
        });
        self.jobs.try_send(job).ok()?;
        tokio::time::timeout(limit, result).await.ok()?.ok()
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;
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
        assert!(queued.is_none());
        release.send(()).unwrap();
        assert_eq!(lane.call(Duration::from_secs(5), || 7).await, Some(7));
        assert_eq!(ran.load(Ordering::SeqCst), 0);
    }
}
