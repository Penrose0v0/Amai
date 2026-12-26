//! 推动触发与调度的循环。

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures::future::BoxFuture;
use tokio::sync::{Notify, watch};
use tokio::task::{JoinHandle, JoinSet};
use tokio::time::Instant;

use super::detector::{DetectorConfig, TriggerDetector, TriggerSignal};
use super::scheduler::{CaptureFeedback, CaptureRequest, CaptureScheduler, SchedulerConfig, SchedulerStats};
use crate::capture::TriggerKind;
use crate::perception::power::PowerProfile;
use crate::perception::system_state::CaptureGate;
use crate::platform::EventCounterSource;

// MARK: 配置

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TriggerConfig {
    /// 读输入计数的周期。macOS 的计数每 500 ms 才更新一次，读得更密只能缩短"更新之后多久发现"这一小段。
    pub poll_interval: Duration,
    pub detector: DetectorConfig,
    pub scheduler: SchedulerConfig,
}

impl Default for TriggerConfig {
    fn default() -> Self {
        Self {
            poll_interval: Duration::from_millis(200),
            detector: DetectorConfig::default(),
            scheduler: SchedulerConfig::default(),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum TriggerConfigError {
    #[error("the poll interval must be between 50 ms and 1 s")]
    PollInterval,
    #[error("quiet thresholds must exceed the counter update interval")]
    QuietThreshold,
    #[error("sustained intervals must exceed the quiet thresholds")]
    SustainedInterval,
    #[error("the capture intervals and limits contradict each other")]
    Scheduler,
}

impl TriggerConfig {
    /// 缺省的参数，定时兜底用用户配置的截图间隔。
    pub fn with_interval(interval: Duration) -> Self {
        let scheduler = SchedulerConfig { fallback_interval: interval, ..Default::default() };
        Self { scheduler, ..Default::default() }
    }

    fn validate(&self, counters: &dyn EventCounterSource) -> Result<(), TriggerConfigError> {
        if !(Duration::from_millis(50)..=Duration::from_secs(1)).contains(&self.poll_interval) {
            return Err(TriggerConfigError::PollInterval);
        }
        // 连续输入时计数隔一段才变一次，中间读到的必然相同。阈值不大于这一段，连续输入的中途就会被判成停顿。
        let update_interval = Duration::try_from_secs_f64(counters.update_interval()).unwrap_or(Duration::MAX);
        let DetectorConfig { typing_pause, typing_sustained, scroll_stop, scroll_sustained } = self.detector;
        if typing_pause.min(scroll_stop) <= update_interval {
            return Err(TriggerConfigError::QuietThreshold);
        }
        if typing_sustained <= typing_pause || scroll_sustained <= scroll_stop {
            return Err(TriggerConfigError::SustainedInterval);
        }
        if !self.scheduler.is_consistent() {
            return Err(TriggerConfigError::Scheduler);
        }
        Ok(())
    }
}

// MARK: 对外的类型

/// 循环此刻在做什么。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TriggerMode {
    /// 用户暂停了，或已经停止。
    Inactive,
    /// 系统不允许采集（睡眠、锁屏、屏保），或档位是 [`PowerProfile::Paused`]。
    ///
    /// 进入之后不会再有采集请求：采集侧要在这时结束写入中的分段、丢掉手里的画面。
    Suspended,
    /// 省电：不读输入计数，只有定时采集。
    TimerOnly,
    /// 读输入计数、接收切换通知。
    Events,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct TriggerStats {
    /// 循环醒来的次数。读输入计数时每秒约 5 次，其余状态只在有事可做时醒来。
    pub wakeups: u64,
    /// 得出的信号数，按种类分。
    pub signals: HashMap<TriggerKind, u64>,
    pub scheduler: SchedulerStats,
    /// 迟迟没有结束的采集数。
    pub stalled_captures: u64,
}

/// 做一次采集。同一时刻最多只有一次在进行，不必处理重入。
pub type CaptureHandler = Arc<dyn Fn(CaptureRequest) -> BoxFuture<'static, CaptureFeedback> + Send + Sync>;

pub struct TriggerInputs {
    pub counters: Arc<dyn EventCounterSource>,
    pub power: watch::Receiver<PowerProfile>,
    pub gate: watch::Receiver<CaptureGate>,
}

/// 按时推动触发检测与调度，把采集请求交给 `capture`。释放即停止。
///
/// - 上一次采集还没有结束时不发下一个请求。期间照常读计数，新的信号并进下一次采集。
/// - 暂停、锁屏、省电时不读输入计数：既没有唤醒，也不在锁屏界面上观察输入的节奏。恢复之后从新的基线开始，不补发。
/// - 没有事情可做时不会定时醒来：档位、系统状态与暂停的变化会唤醒它。
pub struct TriggerLoop {
    shared: Arc<Shared>,
    task: Option<JoinHandle<()>>,
}

struct Shared {
    driver: Mutex<Driver>,
    /// 状态从外面变了：不等计划好的时刻，马上重新判断。
    changed: Notify,
}

impl TriggerLoop {
    /// 停止时等进行中的采集这么久，仍没有结束就取消它。
    const STOP_LIMIT: Duration = Duration::from_secs(10);

    pub fn spawn(
        config: TriggerConfig,
        inputs: TriggerInputs,
        capture: CaptureHandler,
    ) -> Result<Self, TriggerConfigError> {
        let (power, gate) = (inputs.power.clone(), inputs.gate.clone());
        let driver = Driver::new(config, inputs)?;
        let shared = Arc::new(Shared { driver: Mutex::new(driver), changed: Notify::new() });
        let task = tokio::spawn(run(shared.clone(), capture, power, gate));
        Ok(Self { shared, task: Some(task) })
    }

    /// 前台应用换了。
    pub fn app_activated(&self, pid: u32) {
        self.update(|driver, now| driver.app_activated(pid, now));
    }

    /// 焦点窗口换了；没有可识别的窗口时 `window_id` 为 `None`。恢复之后的第一次只作为基线。
    pub fn focused_window_changed(&self, window_id: Option<u32>, pid: u32) {
        self.update(|driver, now| driver.focused_window_changed(window_id, pid, now));
    }

    /// 用户暂停或继续。返回之后不会再有新的采集开始；正在进行的那次由采集侧丢弃结果。
    pub fn set_paused(&self, paused: bool) {
        self.update(|driver, now| driver.set_paused(paused, now));
    }

    /// 立即生效。配置不成立时保持原来的。
    pub fn set_config(&self, config: TriggerConfig) -> Result<(), TriggerConfigError> {
        self.update(|driver, _| driver.set_config(config))
    }

    pub fn watch_mode(&self) -> watch::Receiver<TriggerMode> {
        self.shared.driver.lock().unwrap().mode.subscribe()
    }

    pub fn stats(&self) -> TriggerStats {
        self.shared.driver.lock().unwrap().stats()
    }

    /// 停止。返回时没有还在进行的采集。
    pub async fn stop(mut self) {
        self.halt();
        if let Some(task) = self.task.take()
            && task.await.is_err()
        {
            tracing::error!("the trigger loop ended abnormally");
        }
    }

    fn halt(&self) {
        self.update(Driver::stop);
    }

    fn update<T>(&self, change: impl FnOnce(&mut Driver, Instant) -> T) -> T {
        let mut driver = self.shared.driver.lock().unwrap();
        let result = change(&mut driver, Instant::now());
        self.shared.changed.notify_one();
        result
    }
}

impl Drop for TriggerLoop {
    fn drop(&mut self) {
        self.halt();
    }
}

// MARK: 循环

async fn run(
    shared: Arc<Shared>,
    capture: CaptureHandler,
    mut power: watch::Receiver<PowerProfile>,
    mut gate: watch::Receiver<CaptureGate>,
) {
    // 最多一个。
    let mut captures = JoinSet::new();
    loop {
        let wake = {
            let mut driver = shared.driver.lock().unwrap();
            if driver.is_stopped {
                break;
            }
            let now = Instant::now();
            // 在锁里交出去：`set_paused` 返回之后就不会再有采集开始。
            if let Some(request) = driver.step(now) {
                let capture = capture.clone();
                captures.spawn(async move { capture(request).await });
            }
            driver.next_wake(now)
        };
        tokio::select! {
            () = sleep_until(wake) => {}
            () = shared.changed.notified() => {}
            () = changed(&mut power) => {}
            () = changed(&mut gate) => {}
            Some(result) = captures.join_next() => {
                let feedback = result.unwrap_or_else(|_| {
                    tracing::error!("a capture ended abnormally");
                    CaptureFeedback::Failed
                });
                shared.driver.lock().unwrap().capture_finished(feedback, Instant::now());
            }
        }
    }
    let finish = async { while captures.join_next().await.is_some() {} };
    if tokio::time::timeout(TriggerLoop::STOP_LIMIT, finish).await.is_err() {
        tracing::error!("a capture did not finish while stopping; cancelling it");
        captures.shutdown().await;
    }
}

async fn sleep_until(at: Option<Instant>) {
    match at {
        Some(at) => tokio::time::sleep_until(at).await,
        None => std::future::pending().await,
    }
}

/// 另一端已经释放时不再有变化，也就不再唤醒。
async fn changed<T>(receiver: &mut watch::Receiver<T>) {
    if receiver.changed().await.is_err() {
        std::future::pending::<()>().await;
    }
}

// MARK: 一次迭代

struct InFlight {
    since: Instant,
    is_reported: bool,
}

/// 循环的全部状态与规则，不持有定时器：什么时候迭代由外面决定。
struct Driver {
    config: TriggerConfig,
    counters: Arc<dyn EventCounterSource>,
    power: watch::Receiver<PowerProfile>,
    gate: watch::Receiver<CaptureGate>,
    mode: watch::Sender<TriggerMode>,
    is_paused: bool,
    is_stopped: bool,
    detector: TriggerDetector,
    scheduler: CaptureScheduler,
    in_flight: Option<InFlight>,
    wakeups: u64,
    signals: HashMap<TriggerKind, u64>,
    stalled_captures: u64,
}

impl Driver {
    /// 一次采集超过这么久没有结束就记一次错误。只是提示：不会越过它发下一个请求。
    const STALL_WARNING: Duration = Duration::from_secs(30);

    fn new(config: TriggerConfig, inputs: TriggerInputs) -> Result<Self, TriggerConfigError> {
        let TriggerInputs { counters, power, gate } = inputs;
        config.validate(&*counters)?;
        Ok(Self {
            config,
            counters,
            power,
            gate,
            mode: watch::Sender::new(TriggerMode::Inactive),
            is_paused: false,
            is_stopped: false,
            detector: TriggerDetector::new(config.detector),
            scheduler: CaptureScheduler::new(config.scheduler, Instant::now()),
            in_flight: None,
            wakeups: 0,
            signals: HashMap::new(),
            stalled_captures: 0,
        })
    }

    fn stats(&self) -> TriggerStats {
        TriggerStats {
            wakeups: self.wakeups,
            signals: self.signals.clone(),
            scheduler: self.scheduler.stats().clone(),
            stalled_captures: self.stalled_captures,
        }
    }

    fn set_config(&mut self, config: TriggerConfig) -> Result<(), TriggerConfigError> {
        config.validate(&*self.counters)?;
        self.config = config;
        self.detector.set_config(config.detector);
        self.scheduler.set_config(config.scheduler);
        Ok(())
    }

    fn set_paused(&mut self, paused: bool, now: Instant) {
        self.is_paused = paused;
        self.refresh_mode(now);
    }

    fn stop(&mut self, now: Instant) {
        self.is_stopped = true;
        self.refresh_mode(now);
    }

    // MARK: 状态

    fn profile(&self) -> PowerProfile {
        *self.power.borrow()
    }

    /// 不再有人更新系统状态时按不允许处理：锁屏了也不会知道。
    fn gate(&self) -> CaptureGate {
        if self.gate.has_changed().is_err() { CaptureGate::Blocked } else { *self.gate.borrow() }
    }

    fn refresh_mode(&mut self, now: Instant) -> TriggerMode {
        let profile = self.profile();
        let next = if self.is_paused || self.is_stopped {
            TriggerMode::Inactive
        } else if !self.gate().is_open(now) || !profile.captures_screen() {
            TriggerMode::Suspended
        } else if profile.allows_event_triggers() {
            TriggerMode::Events
        } else {
            TriggerMode::TimerOnly
        };
        let previous = *self.mode.borrow();
        if next == previous {
            return next;
        }
        // 没在读计数的这段时间里发生的输入与切换不算新的信号。
        if previous == TriggerMode::Events || next == TriggerMode::Events {
            self.detector.reset();
        }
        let is_scheduling = |mode| matches!(mode, TriggerMode::TimerOnly | TriggerMode::Events);
        match (is_scheduling(previous), is_scheduling(next)) {
            (false, true) => self.scheduler.activate(now),
            (true, false) => self.scheduler.deactivate(),
            _ => {}
        }
        tracing::info!(?previous, ?next, "trigger mode changed");
        self.mode.send_replace(next);
        next
    }

    // MARK: 切换

    fn app_activated(&mut self, pid: u32, now: Instant) {
        // 先按此刻的状态判断：锁屏或档位可能刚变，而循环还没有迭代。
        if self.refresh_mode(now) == TriggerMode::Events {
            let signal = self.detector.app_activated(pid, now);
            self.submit(signal);
        }
    }

    fn focused_window_changed(&mut self, window_id: Option<u32>, pid: u32, now: Instant) {
        if self.refresh_mode(now) == TriggerMode::Events {
            let signal = self.detector.focused_window_changed(window_id, pid, now);
            self.submit(signal);
        }
    }

    fn submit(&mut self, signals: impl IntoIterator<Item = TriggerSignal>) {
        let profile = self.profile();
        for signal in signals {
            *self.signals.entry(signal.kind).or_default() += 1;
            self.scheduler.submit(signal, profile);
        }
    }

    // MARK: 迭代

    fn step(&mut self, now: Instant) -> Option<CaptureRequest> {
        self.wakeups += 1;
        match self.refresh_mode(now) {
            TriggerMode::Inactive | TriggerMode::Suspended => return None,
            TriggerMode::TimerOnly => {}
            TriggerMode::Events => {
                let signals = self.detector.ingest(self.counters.sample(), now);
                self.submit(signals);
            }
        }
        if let Some(in_flight) = &mut self.in_flight {
            if !in_flight.is_reported && now >= in_flight.since + Self::STALL_WARNING {
                in_flight.is_reported = true;
                self.stalled_captures += 1;
                tracing::error!("a capture has not finished for 30 s; no further captures until it does");
            }
            return None;
        }
        let request = self.scheduler.poll(now, self.profile())?;
        self.in_flight = Some(InFlight { since: now, is_reported: false });
        Some(request)
    }

    fn capture_finished(&mut self, feedback: CaptureFeedback, now: Instant) {
        if self.in_flight.take().is_some() {
            self.scheduler.capture_finished(feedback, now);
        }
    }

    /// 下一次迭代最晚在什么时候。`None`：除非状态变化，否则没有事情可做。
    fn next_wake(&self, now: Instant) -> Option<Instant> {
        let mode = *self.mode.borrow();
        let planned = match mode {
            TriggerMode::Inactive => None,
            TriggerMode::Suspended => match self.gate() {
                CaptureGate::OpenFrom(from) if from > now => Some(from),
                _ => None,
            },
            TriggerMode::TimerOnly | TriggerMode::Events => match &self.in_flight {
                Some(in_flight) if in_flight.is_reported => None,
                Some(in_flight) => Some(in_flight.since + Self::STALL_WARNING),
                None => self.scheduler.next_deadline(self.profile()),
            },
        };
        let poll = (mode == TriggerMode::Events).then(|| now + self.config.poll_interval);
        planned.into_iter().chain(poll).min()
    }
}

#[cfg(test)]
mod day;
#[cfg(test)]
mod tests;
