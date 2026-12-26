//! 由评测拨动的时钟：场景里的几小时在几分钟内跑完，而且每次跑都一样。

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use amai_node_core::clock::Clock;
use futures::FutureExt;
use jiff::{Timestamp, ToSpan};
use tokio::runtime::{Builder, Runtime};

/// 写进数据的时刻。
pub struct ScenarioClock {
    start: Timestamp,
    elapsed_ms: AtomicU64,
}

impl Clock for ScenarioClock {
    fn now(&self) -> Timestamp {
        let elapsed = i64::try_from(self.elapsed_ms.load(Ordering::Acquire)).unwrap_or(i64::MAX);
        self.start.saturating_add(elapsed.milliseconds()).unwrap_or(self.start)
    }

    fn monotonic_nanos(&self) -> u64 {
        self.elapsed_ms.load(Ordering::Acquire) * 1_000_000 + 1_000_000_000
    }
}

/// 场景在里面跑的运行时：单线程，先做什么、后做什么每次一样；计时器从一开始就停着。
///
/// 不能等跑起来再停：计时器按运行时启动之后的整毫秒触发，停在半毫秒上，刚好 200 ms 的等待就要到 201 ms 才醒，错过一拍。
pub fn runtime() -> std::io::Result<Runtime> {
    Builder::new_current_thread().enable_all().start_paused(true).build()
}

/// 把 [`ScenarioClock`] 与 tokio 的计时器一起拨动。两者必须始终一致：数据里写的时刻来自前者，什么时候采集由后者决定。
pub struct Time {
    clock: Arc<ScenarioClock>,
    _held: std::sync::mpsc::Sender<()>,
}

impl Time {
    /// 从此刻起计时器只由 [`Self::advance_to`] 拨动。要在 [`runtime`] 里调用。
    pub fn hold(start: Timestamp) -> Self {
        // 停着的计时器在运行时无事可做时会自己跳到下一个到期的时刻。等评测回话、等系统识别文字都会让运行时无事可做，
        // 那时跳过去，触发循环就会在场景之外空转，时限也会误到。有阻塞任务在运行时它不跳，所以一直留着一个。
        let (held, hold) = std::sync::mpsc::channel::<()>();
        tokio::task::spawn_blocking(move || {
            let _ = hold.recv();
        });
        Self { clock: Arc::new(ScenarioClock { start, elapsed_ms: AtomicU64::new(0) }), _held: held }
    }

    pub fn clock(&self) -> Arc<ScenarioClock> {
        self.clock.clone()
    }

    /// 拨到场景开始之后 `ms` 毫秒。返回时别的任务还没有机会运行；到期的计时器在下一次让出时触发，看到的已经是新的时刻。
    pub fn advance_to(&self, ms: u64) {
        let previous = self.clock.elapsed_ms.fetch_max(ms, Ordering::AcqRel);
        // 第一次轮询就拨好了时钟，余下的只是让出一次：什么时候让出由调用方决定。
        let _ = tokio::time::advance(Duration::from_millis(ms.saturating_sub(previous))).now_or_never();
    }
}

#[cfg(test)]
mod tests {
    use tokio::task::yield_now;
    use tokio::time::{Instant, sleep, timeout};

    use super::*;

    fn start() -> Timestamp {
        Timestamp::from_millisecond(1_766_700_000_000).unwrap()
    }

    /// 在另一个线程上真的过一会儿，这个运行时只能等。
    async fn outside(real: Duration) {
        let (done, finished) = tokio::sync::oneshot::channel();
        std::thread::spawn(move || {
            std::thread::sleep(real);
            let _ = done.send(());
        });
        finished.await.unwrap();
    }

    #[test]
    fn timers_never_move_on_their_own_however_long_the_answer_takes() {
        runtime().unwrap().block_on(async {
            let time = Time::hold(start());
            let before = Instant::now();
            let late = tokio::spawn(timeout(Duration::from_millis(1), std::future::pending::<()>()));
            outside(Duration::from_millis(80)).await;
            assert!(!late.is_finished(), "a time limit must not expire while the runtime waits for the outside");
            assert_eq!((Instant::now(), time.clock().now()), (before, start()));

            time.advance_to(1);
            assert!(late.await.unwrap().is_err(), "it expires when the scenario gets there");
        });
    }

    #[test]
    fn both_clocks_move_together_before_anything_else_runs() {
        runtime().unwrap().block_on(async {
            let time = Time::hold(start());
            let clock = time.clock();
            let origin = Instant::now();
            let woken_after = |ms| {
                tokio::spawn(async move {
                    sleep(Duration::from_millis(ms)).await;
                    Instant::now()
                })
            };
            let (between, exact) = (woken_after(150), woken_after(200));
            yield_now().await;

            time.advance_to(200);
            assert_eq!(Instant::now() - origin, Duration::from_millis(200));
            assert_eq!((clock.now(), clock.monotonic_nanos()), (start() + 200.milliseconds(), 1_200_000_000));
            assert!(!between.is_finished() && !exact.is_finished(), "nothing else has had a chance to run yet");
            for woken in [between, exact] {
                assert_eq!(woken.await.unwrap() - origin, Duration::from_millis(200), "both see the new moment");
            }

            time.advance_to(36_000_000);
            assert_eq!(Instant::now() - origin, Duration::from_secs(36_000), "a night passes at once");
            time.advance_to(1);
            assert_eq!(clock.now(), start() + 36_000_000.milliseconds(), "it never goes back");
        });
    }
}
