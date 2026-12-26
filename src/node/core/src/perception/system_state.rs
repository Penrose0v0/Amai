//! 睡眠、锁屏、屏保期间不采集。

use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::sync::watch;
use tokio::time::Instant;

use crate::platform::{Subscription, SystemEvent, SystemEventSource};

/// 系统状态允不允许采集。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CaptureGate {
    Blocked,
    /// 从这一刻起可以采集。
    OpenFrom(Instant),
}

impl CaptureGate {
    pub fn is_open(self, now: Instant) -> bool {
        matches!(self, Self::OpenFrom(from) if now >= from)
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct Flags {
    asleep: bool,
    locked: bool,
    screensaver: bool,
}

impl Flags {
    fn blocks(self) -> bool {
        self != Self::default()
    }

    fn apply(&mut self, event: SystemEvent) {
        match event {
            SystemEvent::WillSleep => self.asleep = true,
            SystemEvent::DidWake => self.asleep = false,
            SystemEvent::ScreenLocked => self.locked = true,
            // 用户刚刚解锁，说明机器醒着、屏保也不在了：唤醒或屏保结束的通知漏了一次，不会让采集一直停着。
            SystemEvent::ScreenUnlocked => *self = Self::default(),
            SystemEvent::ScreensaverStarted => self.screensaver = true,
            SystemEvent::ScreensaverStopped => self.screensaver = false,
            SystemEvent::NetworkChanged => {}
        }
    }
}

/// 跟踪睡眠、锁屏与屏保。释放后停止跟踪。
pub struct SystemStateMonitor {
    gate: watch::Receiver<CaptureGate>,
    _events: Subscription,
}

impl SystemStateMonitor {
    /// 恢复之后再等一会儿：此刻截到的多半是解锁动画或空桌面。
    const RESUME_DELAY: Duration = Duration::from_secs(5);

    pub fn start(events: &dyn SystemEventSource) -> Self {
        let (publish, gate) = watch::channel(CaptureGate::OpenFrom(Instant::now()));
        let flags = Mutex::new(Flags::default());
        let events = events.subscribe(Arc::new(move |event| {
            // 发布也在锁里：两个线程同时送来的通知，后发布的必须是后算出来的。
            let mut flags = flags.lock().unwrap();
            let was_blocked = flags.blocks();
            flags.apply(event);
            let blocked = flags.blocks();
            if blocked != was_blocked {
                tracing::info!(blocked, "capture gate changed by system state");
                publish.send_replace(match blocked {
                    true => CaptureGate::Blocked,
                    false => CaptureGate::OpenFrom(Instant::now() + Self::RESUME_DELAY),
                });
            }
        }));
        Self { gate, _events: events }
    }

    pub fn is_blocked(&self) -> bool {
        !self.gate.borrow().is_open(Instant::now())
    }

    pub fn watch(&self) -> watch::Receiver<CaptureGate> {
        self.gate.clone()
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicBool, Ordering};

    use super::*;

    type Handler = Arc<dyn Fn(SystemEvent) + Send + Sync>;

    #[derive(Default)]
    struct FakeEvents {
        handler: Mutex<Option<Handler>>,
        starts_locked: bool,
        cancelled: Arc<AtomicBool>,
    }

    impl FakeEvents {
        fn send(&self, event: SystemEvent) {
            self.handler.lock().unwrap().as_ref().unwrap()(event);
        }
    }

    impl SystemEventSource for FakeEvents {
        fn subscribe(&self, handler: Handler) -> Subscription {
            if self.starts_locked {
                handler(SystemEvent::ScreenLocked);
            }
            *self.handler.lock().unwrap() = Some(handler);
            let cancelled = self.cancelled.clone();
            Subscription::new(move || cancelled.store(true, Ordering::SeqCst))
        }
    }

    async fn after(seconds: f64) {
        tokio::time::sleep(Duration::from_secs_f64(seconds)).await;
    }

    #[tokio::test(start_paused = true)]
    async fn each_state_blocks_and_opening_waits_for_the_screen_to_settle() {
        use SystemEvent::*;
        for (begin, end) in
            [(WillSleep, DidWake), (ScreenLocked, ScreenUnlocked), (ScreensaverStarted, ScreensaverStopped)]
        {
            let events = FakeEvents::default();
            let monitor = SystemStateMonitor::start(&events);
            assert!(!monitor.is_blocked(), "open from the start");
            events.send(begin);
            assert!(monitor.is_blocked(), "{begin:?}");
            after(60.0).await;
            assert!(monitor.is_blocked(), "{begin:?} lasts until {end:?}");
            events.send(end);
            after(4.9).await;
            assert!(monitor.is_blocked(), "still settling after {end:?}");
            after(0.1).await;
            assert!(!monitor.is_blocked());
        }
    }

    #[tokio::test(start_paused = true)]
    async fn every_reason_must_end_before_the_gate_opens() {
        let events = FakeEvents::default();
        let monitor = SystemStateMonitor::start(&events);
        events.send(SystemEvent::ScreenLocked);
        events.send(SystemEvent::WillSleep);
        events.send(SystemEvent::DidWake);
        after(60.0).await;
        assert!(monitor.is_blocked(), "awake but still locked");
        events.send(SystemEvent::ScreenUnlocked);
        after(3.0).await;
        // 稳定之前又锁上：重新计时。
        events.send(SystemEvent::ScreenLocked);
        events.send(SystemEvent::ScreenUnlocked);
        after(4.0).await;
        assert!(monitor.is_blocked());
        after(1.0).await;
        assert!(!monitor.is_blocked());
        // 与采集无关、或重复的通知不影响。
        let mut watch = monitor.watch();
        watch.mark_unchanged();
        events.send(SystemEvent::NetworkChanged);
        events.send(SystemEvent::DidWake);
        assert!(!monitor.is_blocked() && !watch.has_changed().unwrap());
    }

    #[tokio::test(start_paused = true)]
    async fn unlocking_recovers_from_a_missed_wake_notification() {
        let events = FakeEvents::default();
        let monitor = SystemStateMonitor::start(&events);
        for event in [SystemEvent::ScreensaverStarted, SystemEvent::WillSleep, SystemEvent::ScreenLocked] {
            events.send(event);
        }
        events.send(SystemEvent::ScreenUnlocked);
        after(5.0).await;
        assert!(!monitor.is_blocked());
    }

    #[tokio::test(start_paused = true)]
    async fn a_session_that_is_already_locked_blocks_from_the_first_moment() {
        let events = FakeEvents { starts_locked: true, ..FakeEvents::default() };
        let monitor = SystemStateMonitor::start(&events);
        assert!(monitor.is_blocked());
        drop(monitor);
        assert!(events.cancelled.load(Ordering::SeqCst), "dropping the monitor unsubscribes");
    }
}
