//! 独占一份状态的专用线程。

use std::convert::Infallible;
use std::sync::mpsc::{Receiver, RecvTimeoutError, SyncSender, TrySendError, channel, sync_channel};
use std::sync::{Mutex, PoisonError};
use std::thread::JoinHandle;
use std::time::Duration;

use futures::future::BoxFuture;
use tokio::sync::oneshot;

type Job<S> = Box<dyn FnOnce(&mut S) + Send>;

/// 依次执行会阻塞的系统调用。状态（图形设备、识别引擎）在线程里创建、使用、释放，不必能在线程间移动。
///
/// 线程在第一次使用时启动；工作中出现 panic 时状态随线程一起丢掉，下一次从头创建。
pub(super) struct Worker<S> {
    name: &'static str,
    start: fn() -> S,
    idle_limit: Option<Duration>,
    running: Mutex<Option<Running<S>>>,
}

struct Running<S> {
    jobs: SyncSender<Job<S>>,
    /// 线程释放完状态时断开。
    finished: Receiver<Infallible>,
    thread: JoinHandle<()>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub(super) enum WorkerError {
    /// 排队到了上限：说明线程卡住了。
    #[error("busy")]
    Busy,
    /// 线程起不来，或在做这件事时退出了。
    #[error("worker lost")]
    Lost,
}

impl<S: 'static> Worker<S> {
    /// 正常时队列里最多一两个。
    const CAPACITY: usize = 8;

    pub const fn new(name: &'static str, start: fn() -> S) -> Self {
        Self { name, start, idle_limit: None, running: Mutex::new(None) }
    }

    /// 闲置这么久之后丢掉状态，下一次从头创建：状态里有用户的内容、或者占着不少内存时用。
    pub const fn released_after(mut self, limit: Duration) -> Self {
        self.idle_limit = Some(limit);
        self
    }

    /// 排队执行 `work`。返回的 future 释放时，还没开始的不再执行。
    pub fn run<T: Send + 'static>(
        &self,
        work: impl FnOnce(&mut S) -> T + Send + 'static,
    ) -> BoxFuture<'static, Result<T, WorkerError>> {
        let (reply, result) = oneshot::channel();
        let queued = self.enqueue(Box::new(move |state| {
            if !reply.is_closed() {
                let _ = reply.send(work(state));
            }
        }));
        Box::pin(async move {
            queued?;
            result.await.map_err(|_| WorkerError::Lost)
        })
    }

    fn enqueue(&self, mut job: Job<S>) -> Result<(), WorkerError> {
        let mut running = self.running.lock().unwrap_or_else(PoisonError::into_inner);
        // 第二次是给上次出错退出的线程换一条新的。
        for _ in 0..2 {
            let jobs = match &*running {
                Some(running) => &running.jobs,
                None => &running.insert(self.spawn()?).jobs,
            };
            match jobs.try_send(job) {
                Ok(()) => return Ok(()),
                Err(TrySendError::Full(_)) => return Err(WorkerError::Busy),
                Err(TrySendError::Disconnected(returned)) => {
                    job = returned;
                    *running = None;
                }
            }
        }
        Err(WorkerError::Lost)
    }

    fn spawn(&self) -> Result<Running<S>, WorkerError> {
        let (jobs, queue) = sync_channel::<Job<S>>(Self::CAPACITY);
        let (finishing, finished) = channel();
        let (start, idle_limit) = (self.start, self.idle_limit);
        let thread = std::thread::Builder::new()
            .name(self.name.to_owned())
            .spawn(move || {
                // 先声明的后释放：在状态之后断开。
                let _finishing = finishing;
                super::apartment::join_multithreaded();
                let mut state = None;
                loop {
                    let job = match idle_limit.filter(|_| state.is_some()) {
                        Some(limit) => queue.recv_timeout(limit),
                        None => queue.recv().map_err(RecvTimeoutError::from),
                    };
                    match job {
                        Ok(job) => job(state.get_or_insert_with(start)),
                        Err(RecvTimeoutError::Timeout) => state = None,
                        Err(RecvTimeoutError::Disconnected) => break,
                    }
                }
            })
            .map_err(|_| WorkerError::Lost)?;
        Ok(Running { jobs, finished, thread })
    }
}

/// 等线程释放完状态再返回：进程如果在它释放系统对象的中途退出，会在系统库里崩溃。
impl<S> Drop for Worker<S> {
    fn drop(&mut self) {
        /// 卡在系统调用里的线程不等到底，否则程序退不出去。
        const LIMIT: Duration = Duration::from_secs(3);
        let running = self.running.get_mut().unwrap_or_else(PoisonError::into_inner).take();
        if let Some(Running { jobs, finished, thread }) = running {
            drop(jobs);
            if finished.recv_timeout(LIMIT) == Err(RecvTimeoutError::Disconnected) {
                let _ = thread.join();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicBool, Ordering};

    use super::*;

    #[tokio::test]
    async fn state_survives_between_jobs_and_is_rebuilt_after_a_panic() {
        let worker = Worker::new("test", || 0u32);
        let add = |n: u32| worker.run(move |total| std::mem::replace(total, *total + n) + n);
        assert_eq!(add(2).await, Ok(2));
        assert_eq!(add(3).await, Ok(5));
        assert_eq!(worker.run(|_| -> u32 { panic!("expected") }).await, Err(WorkerError::Lost));
        assert_eq!(add(1).await, Ok(1));
    }

    #[tokio::test]
    async fn an_idle_state_is_released_and_rebuilt() {
        static RELEASED: AtomicBool = AtomicBool::new(false);
        struct Counter(u32);
        impl Drop for Counter {
            fn drop(&mut self) {
                RELEASED.store(true, Ordering::SeqCst);
            }
        }
        let worker = Worker::new("test", || Counter(0)).released_after(Duration::from_millis(200));
        let next = || {
            worker.run(|counter| {
                counter.0 += 1;
                counter.0
            })
        };
        assert_eq!((next().await, next().await), (Ok(1), Ok(2)));
        for _ in 0..100 {
            if RELEASED.load(Ordering::SeqCst) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert!(RELEASED.load(Ordering::SeqCst));
        assert_eq!(next().await, Ok(1));
    }

    #[tokio::test]
    async fn dropping_waits_until_the_state_is_released() {
        static RELEASED: AtomicBool = AtomicBool::new(false);
        struct Slow;
        impl Drop for Slow {
            fn drop(&mut self) {
                std::thread::sleep(Duration::from_millis(50));
                RELEASED.store(true, Ordering::SeqCst);
            }
        }
        let worker = Worker::new("test", || Slow);
        assert_eq!(worker.run(|_| ()).await, Ok(()));
        drop(worker);
        assert!(RELEASED.load(Ordering::SeqCst));
    }

    #[tokio::test]
    async fn abandoned_jobs_do_not_run_and_the_queue_is_bounded() {
        let worker = Worker::new("test", || 0u32);
        let (release, blocked) = std::sync::mpsc::channel::<()>();
        let (started, running) = std::sync::mpsc::channel::<()>();
        let first = worker.run(move |_| {
            started.send(()).unwrap();
            blocked.recv().unwrap();
        });
        running.recv().unwrap();
        drop(worker.run(|total| *total += 100));
        let queued: Vec<_> = (1..Worker::<u32>::CAPACITY).map(|_| worker.run(|total| *total += 1)).collect();
        assert_eq!(worker.run(|_| ()).await, Err(WorkerError::Busy));
        release.send(()).unwrap();
        assert_eq!(first.await, Ok(()));
        for job in queued {
            assert_eq!(job.await, Ok(()));
        }
        assert_eq!(worker.run(|total| *total).await, Ok(Worker::<u32>::CAPACITY as u32 - 1));
    }
}
