//! 采集档位：由供电、电量、低电量模式与热状态决定采不采、隔多久采一次。

use std::sync::Arc;
use std::time::Duration;

use tokio::sync::watch;
use tokio::task::{AbortHandle, spawn_blocking};

use crate::platform::{PowerSnapshot, PowerSource, ThermalLevel};

/// 按省电程度从低到高排列，比较大小就是比较哪个更省。
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum PowerProfile {
    Performance,
    Balanced,
    Saver,
    /// 不采集。
    Paused,
}

impl PowerProfile {
    /// 过热时停；接电不省；用电池时电量越低越省，低于一成就停。低电量模式与偏热时至少是省电档。
    pub fn resolve(power: &PowerSnapshot) -> Self {
        let by_supply = match power.battery_percent {
            _ if power.on_ac_power => Self::Performance,
            Some(..=10) => Self::Paused,
            Some(..=40) => Self::Saver,
            Some(_) | None => Self::Balanced,
        };
        let by_condition = match power.thermal {
            ThermalLevel::Critical => Self::Paused,
            ThermalLevel::Serious => Self::Saver,
            ThermalLevel::Nominal | ThermalLevel::Fair if power.low_power_mode => Self::Saver,
            ThermalLevel::Nominal | ThermalLevel::Fair => Self::Performance,
        };
        by_supply.max(by_condition)
    }

    pub fn captures_screen(self) -> bool {
        self != Self::Paused
    }

    /// 省电档只留定时采集：不读输入计数，也就没有由操作触发的采集。
    pub fn allows_event_triggers(self) -> bool {
        self <= Self::Balanced
    }

    /// 用户配置的截图间隔在这一档下是多少；不采集时为 `None`。
    pub fn interval(self, configured: Duration) -> Option<Duration> {
        match self {
            Self::Performance | Self::Balanced => Some(configured),
            Self::Saver => Some(configured * 3),
            Self::Paused => None,
        }
    }
}

/// 定期读取电源状态，给出当前档位。释放后停止读取。
pub struct PowerMonitor {
    profile: watch::Receiver<PowerProfile>,
    minimum: watch::Sender<PowerProfile>,
    task: AbortHandle,
}

impl PowerMonitor {
    /// 电量与热状态变化得慢；用户插拔电源后最多晚这么久换档。
    const POLL_INTERVAL: Duration = Duration::from_secs(30);

    /// 读到第一次结果才返回：用电池启动时，第一次采集不能按接电的档位来。
    pub async fn start(source: Arc<dyn PowerSource>) -> Self {
        let (minimum, chosen) = watch::channel(PowerProfile::Performance);
        let mut poller = Poller { source, chosen, resolved: PowerProfile::Performance };
        poller.read().await;
        let (publish, profile) = watch::channel(poller.profile());
        let task = tokio::spawn(poller.run(publish)).abort_handle();
        Self { profile, minimum, task }
    }

    pub fn profile(&self) -> PowerProfile {
        *self.profile.borrow()
    }

    pub fn watch(&self) -> watch::Receiver<PowerProfile> {
        self.profile.clone()
    }

    /// 用户手动选的档位：至少省到这个程度，立即生效。它不能放宽电量与温度的保护。
    pub fn set_minimum(&self, profile: PowerProfile) {
        self.minimum.send_replace(profile);
    }
}

impl Drop for PowerMonitor {
    fn drop(&mut self) {
        self.task.abort();
    }
}

struct Poller {
    source: Arc<dyn PowerSource>,
    chosen: watch::Receiver<PowerProfile>,
    resolved: PowerProfile,
}

impl Poller {
    fn profile(&self) -> PowerProfile {
        self.resolved.max(*self.chosen.borrow())
    }

    async fn read(&mut self) {
        let source = self.source.clone();
        // 读不出来时沿用上一次的档位。
        match spawn_blocking(move || source.snapshot()).await {
            Ok(snapshot) => self.resolved = PowerProfile::resolve(&snapshot),
            Err(_) => tracing::error!("reading the power state failed"),
        }
    }

    async fn run(mut self, publish: watch::Sender<PowerProfile>) {
        let mut next_read = tokio::time::Instant::now() + PowerMonitor::POLL_INTERVAL;
        loop {
            tokio::select! {
                () = tokio::time::sleep_until(next_read) => {
                    self.read().await;
                    next_read = tokio::time::Instant::now() + PowerMonitor::POLL_INTERVAL;
                }
                changed = self.chosen.changed() => if changed.is_err() { return },
            }
            let profile = self.profile();
            let changed = publish.send_if_modified(|current| std::mem::replace(current, profile) != profile);
            if changed {
                tracing::info!(?profile, "power profile changed");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use super::*;

    const AC: PowerSnapshot = PowerSnapshot {
        on_ac_power: true,
        battery_percent: Some(50),
        low_power_mode: false,
        thermal: ThermalLevel::Nominal,
    };

    fn on_battery(percent: u8) -> PowerSnapshot {
        PowerSnapshot { on_ac_power: false, battery_percent: Some(percent), ..AC }
    }

    #[test]
    fn supply_and_charge_decide_the_profile() {
        assert_eq!(PowerProfile::resolve(&AC), PowerProfile::Performance);
        assert_eq!(PowerProfile::resolve(&PowerSnapshot { battery_percent: None, ..AC }), PowerProfile::Performance);
        for (percent, profile) in [
            (100, PowerProfile::Balanced),
            (41, PowerProfile::Balanced),
            (40, PowerProfile::Saver),
            (11, PowerProfile::Saver),
            (10, PowerProfile::Paused),
            (0, PowerProfile::Paused),
        ] {
            assert_eq!(PowerProfile::resolve(&on_battery(percent)), profile, "{percent}%");
        }
        // 读不到电量、也没有接电：不确定还剩多少，但不至于停下来。
        let unknown = PowerSnapshot { on_ac_power: false, battery_percent: None, ..AC };
        assert_eq!(PowerProfile::resolve(&unknown), PowerProfile::Balanced);
    }

    #[test]
    fn low_power_mode_and_heat_only_make_it_more_frugal() {
        let resolve = |snapshot| PowerProfile::resolve(&snapshot);
        assert_eq!(resolve(PowerSnapshot { low_power_mode: true, ..AC }), PowerProfile::Saver);
        assert_eq!(resolve(PowerSnapshot { thermal: ThermalLevel::Fair, ..AC }), PowerProfile::Performance);
        assert_eq!(resolve(PowerSnapshot { thermal: ThermalLevel::Serious, ..AC }), PowerProfile::Saver);
        assert_eq!(resolve(PowerSnapshot { thermal: ThermalLevel::Critical, ..AC }), PowerProfile::Paused);
        let nearly_empty = PowerSnapshot { low_power_mode: true, thermal: ThermalLevel::Serious, ..on_battery(5) };
        assert_eq!(resolve(nearly_empty), PowerProfile::Paused);
    }

    #[test]
    fn saver_stretches_the_interval_and_paused_has_none() {
        let configured = Duration::from_secs(10);
        assert_eq!(PowerProfile::Performance.interval(configured), Some(configured));
        assert_eq!(PowerProfile::Balanced.interval(configured), Some(configured));
        assert_eq!(PowerProfile::Saver.interval(configured), Some(Duration::from_secs(30)));
        assert_eq!(PowerProfile::Paused.interval(configured), None);
        assert!(!PowerProfile::Paused.captures_screen() && PowerProfile::Saver.captures_screen());
        assert!(!PowerProfile::Saver.allows_event_triggers() && PowerProfile::Balanced.allows_event_triggers());
    }

    struct FakePower(Mutex<(PowerSnapshot, u32)>);

    impl PowerSource for FakePower {
        fn snapshot(&self) -> PowerSnapshot {
            let mut state = self.0.lock().unwrap();
            state.1 += 1;
            state.0
        }
    }

    #[tokio::test(start_paused = true)]
    async fn the_monitor_reads_at_once_then_every_30_seconds_until_dropped() {
        let source = Arc::new(FakePower(Mutex::new((on_battery(30), 0))));
        let reads = || source.0.lock().unwrap().1;
        let monitor = PowerMonitor::start(source.clone()).await;
        assert_eq!((monitor.profile(), reads()), (PowerProfile::Saver, 1));

        source.0.lock().unwrap().0 = AC;
        let mut watch = monitor.watch();
        let before = tokio::time::Instant::now();
        watch.changed().await.unwrap();
        assert_eq!(before.elapsed().as_secs(), 30);
        assert_eq!((monitor.profile(), reads()), (PowerProfile::Performance, 2));
        // 档位没有变就不通知：等着它的人不会被白白唤醒。
        tokio::time::sleep(Duration::from_secs(301)).await;
        assert_eq!(reads(), 12);
        assert!(!watch.has_changed().unwrap());

        drop(monitor);
        tokio::time::sleep(Duration::from_secs(300)).await;
        assert_eq!(reads(), 12);
    }

    #[tokio::test(start_paused = true)]
    async fn a_manual_choice_applies_at_once_but_cannot_lift_the_protection() {
        let source = Arc::new(FakePower(Mutex::new((AC, 0))));
        let monitor = PowerMonitor::start(source.clone()).await;
        let mut watch = monitor.watch();
        monitor.set_minimum(PowerProfile::Saver);
        watch.changed().await.unwrap();
        assert_eq!(monitor.profile(), PowerProfile::Saver);

        source.0.lock().unwrap().0 = on_battery(5);
        monitor.set_minimum(PowerProfile::Performance);
        watch.changed().await.unwrap();
        assert_eq!(monitor.profile(), PowerProfile::Performance);
        watch.changed().await.unwrap();
        assert_eq!(monitor.profile(), PowerProfile::Paused);
    }
}
