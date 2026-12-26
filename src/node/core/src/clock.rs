//! 可注入的时间源。
//!
//! 等待与时限直接用 `tokio::time`（测试里可以暂停）；这里只管写进数据的时刻。

use std::sync::OnceLock;
use std::time::Instant;

use jiff::Timestamp;

pub trait Clock: Send + Sync {
    fn now(&self) -> Timestamp;
    /// 单调递增的纳秒数，不受系统时间调整影响。只用来比较先后与间隔。
    fn monotonic_nanos(&self) -> u64;
}

#[derive(Clone, Copy, Debug, Default)]
pub struct SystemClock;

impl Clock for SystemClock {
    fn now(&self) -> Timestamp {
        Timestamp::now()
    }

    /// 以进程启动时的系统时间为起点：同一进程里严格单调，重启之后也不会倒退回小的值。
    fn monotonic_nanos(&self) -> u64 {
        static ANCHOR: OnceLock<(Instant, u64)> = OnceLock::new();
        let (start, base) =
            ANCHOR.get_or_init(|| (Instant::now(), u64::try_from(Timestamp::now().as_nanosecond()).unwrap_or(0)));
        base + u64::try_from(start.elapsed().as_nanos()).unwrap_or(u64::MAX - base)
    }
}

/// 测试用：只在被拨动时前进。
#[cfg(any(test, feature = "testing"))]
pub struct ManualClock(std::sync::Mutex<(Timestamp, u64)>);

#[cfg(any(test, feature = "testing"))]
impl ManualClock {
    pub fn new(start: Timestamp) -> Self {
        Self(std::sync::Mutex::new((start, 1_000_000_000)))
    }

    pub fn advance(&self, by: std::time::Duration) {
        let mut state = self.0.lock().unwrap();
        state.0 += by;
        state.1 += u64::try_from(by.as_nanos()).unwrap();
    }

    /// 只改系统时间（用户调了时钟、换了时区），单调钟不动。
    pub fn set_now(&self, now: Timestamp) {
        self.0.lock().unwrap().0 = now;
    }
}

#[cfg(any(test, feature = "testing"))]
impl Clock for ManualClock {
    fn now(&self) -> Timestamp {
        self.0.lock().unwrap().0
    }

    fn monotonic_nanos(&self) -> u64 {
        self.0.lock().unwrap().1
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn monotonic_time_never_goes_back() {
        let readings: Vec<u64> = (0..100).map(|_| SystemClock.monotonic_nanos()).collect();
        assert!(readings.is_sorted());
    }
}
