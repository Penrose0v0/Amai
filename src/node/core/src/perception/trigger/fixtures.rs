//! 触发测试用的时间轴与计数源。时间都写成从起点算起的毫秒数。

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::time::Instant;

use crate::geometry::Point;
use crate::platform::{EventCounterSample, EventCounterSource};

pub const fn ms(value: u64) -> Duration {
    Duration::from_millis(value)
}

/// 固定种子的伪随机数（SplitMix64）。
pub struct Random(pub u64);

impl Random {
    pub fn below(&mut self, limit: u64) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut value = self.0;
        value = (value ^ (value >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        value = (value ^ (value >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        (value ^ (value >> 31)) % limit
    }
}

/// 测试手动拨动的时间。
#[derive(Clone)]
pub struct ManualTime {
    start: Instant,
    elapsed: Arc<AtomicU64>,
}

impl ManualTime {
    pub fn new() -> Self {
        Self { start: Instant::now(), elapsed: Arc::default() }
    }

    pub fn at(&self, millis: u64) -> Instant {
        self.start + ms(millis)
    }

    /// 拨到这一刻，返回它。
    pub fn set(&self, millis: u64) -> Instant {
        self.elapsed.store(millis, Ordering::Relaxed);
        self.at(millis)
    }

    pub fn millis(&self) -> u64 {
        self.elapsed.load(Ordering::Relaxed)
    }
}

#[derive(Clone, Copy, Debug)]
pub enum Input {
    Key,
    LeftClick,
    RightClick,
    Scroll,
}

/// 按 E1 的实测模拟 macOS 的计数器：输入随时发生，计数只在 500 ms 的整数倍时刻更新。
pub struct BeatCounters {
    time: Box<dyn Fn() -> u64 + Send + Sync>,
    state: Mutex<BeatState>,
}

struct BeatState {
    /// 还没有计入的输入，按时间倒序。
    upcoming: Vec<(u64, Input)>,
    sample: EventCounterSample,
    reads: u64,
}

impl BeatCounters {
    const BEAT: u64 = 500;

    pub fn new(time: &ManualTime) -> Self {
        let time = time.clone();
        Self::with_time(move || time.millis())
    }

    pub fn with_time(time: impl Fn() -> u64 + Send + Sync + 'static) -> Self {
        let sample = EventCounterSample { mouse_location: Some(Point::new(10.0, 20.0)), ..Default::default() };
        let state = BeatState { upcoming: Vec::new(), sample, reads: 0 };
        Self { time: Box::new(time), state: Mutex::new(state) }
    }

    pub fn add(&self, input: Input, at: u64) {
        self.add_repeated(input, at, at, 1);
    }

    /// 从 `from` 到 `to`（含）每隔 `every` 毫秒一次输入。
    pub fn add_repeated(&self, input: Input, from: u64, to: u64, every: u64) {
        self.extend((from..=to).step_by(every as usize).map(|at| (at, input)));
    }

    pub fn extend(&self, inputs: impl IntoIterator<Item = (u64, Input)>) {
        let mut state = self.state.lock().unwrap();
        state.upcoming.extend(inputs);
        state.upcoming.sort_by_key(|(at, _)| std::cmp::Reverse(*at));
    }

    pub fn move_mouse(&self, x: f64, y: f64) {
        self.state.lock().unwrap().sample.mouse_location = Some(Point::new(x, y));
    }

    pub fn reads(&self) -> u64 {
        self.state.lock().unwrap().reads
    }

    pub fn read(&self) -> EventCounterSample {
        let visible_until = (self.time)() / Self::BEAT * Self::BEAT;
        let mut state = self.state.lock().unwrap();
        state.reads += 1;
        while let Some((_, input)) = state.upcoming.pop_if(|(at, _)| *at <= visible_until) {
            let sample = &mut state.sample;
            let count = match input {
                Input::Key => &mut sample.key_down,
                Input::LeftClick => &mut sample.left_mouse_down,
                Input::RightClick => &mut sample.right_mouse_down,
                Input::Scroll => &mut sample.scroll_wheel,
            };
            *count = count.wrapping_add(1);
        }
        state.sample
    }
}

impl EventCounterSource for BeatCounters {
    fn sample(&self) -> EventCounterSample {
        self.read()
    }

    fn update_interval(&self) -> f64 {
        0.5
    }
}
