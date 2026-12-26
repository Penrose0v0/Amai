//! 电源。Windows 不对应用公开热状态。

use amai_node_core::platform::{PowerSnapshot, PowerSource, ThermalLevel};
use windows::System::Power::{EnergySaverStatus, PowerManager};
use windows::Win32::System::Power::{GetSystemPowerStatus, SYSTEM_POWER_STATUS};

#[derive(Clone, Copy, Debug, Default)]
pub struct SystemPowerSource;

impl PowerSource for SystemPowerSource {
    fn snapshot(&self) -> PowerSnapshot {
        // 读不到时各项都是"未知"。
        let mut status = SYSTEM_POWER_STATUS { ACLineStatus: UNKNOWN, BatteryFlag: UNKNOWN, ..Default::default() };
        // SAFETY: 输出指针有效。
        if let Err(error) = unsafe { GetSystemPowerStatus(&mut status) } {
            tracing::debug!(code = error.code().0, "could not read the power status");
        }
        snapshot(&status, is_energy_saver_on())
    }
}

const UNKNOWN: u8 = 255;

fn snapshot(status: &SYSTEM_POWER_STATUS, is_energy_saver_on: bool) -> PowerSnapshot {
    const NO_BATTERY: u8 = 128;
    // "未知"的标志位里也含着这一位。
    let has_battery = status.BatteryFlag & NO_BATTERY == 0;
    PowerSnapshot {
        // 读不到时按接着电源算：没有电池的机器就是这样，而且不会因此把采集降到最低。
        on_ac_power: status.ACLineStatus != 0,
        battery_percent: Some(status.BatteryLifePercent).filter(|percent| has_battery && *percent <= 100),
        low_power_mode: status.SystemStatusFlag & 1 == 1 || is_energy_saver_on,
        thermal: ThermalLevel::Nominal,
    }
}

/// 节能模式。较新的系统在接着电源时也能打开它，旧接口的那一位只说电池。
fn is_energy_saver_on() -> bool {
    super::apartment::join_multithreaded();
    PowerManager::EnergySaverStatus() == Ok(EnergySaverStatus::On)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn status(line: u8, flag: u8, percent: u8, saver: u8) -> SYSTEM_POWER_STATUS {
        SYSTEM_POWER_STATUS {
            ACLineStatus: line,
            BatteryFlag: flag,
            BatteryLifePercent: percent,
            SystemStatusFlag: saver,
            ..Default::default()
        }
    }

    #[test]
    fn a_laptop_reports_its_battery_and_saver() {
        let unplugged = snapshot(&status(0, 0, 43, 1), false);
        assert_eq!(
            (unplugged.on_ac_power, unplugged.battery_percent, unplugged.low_power_mode),
            (false, Some(43), true)
        );
        let charging = snapshot(&status(1, 8, 100, 0), false);
        assert_eq!((charging.on_ac_power, charging.battery_percent, charging.low_power_mode), (true, Some(100), false));
        assert!(snapshot(&status(1, 8, 100, 0), true).low_power_mode);
    }

    #[test]
    fn unknown_values_count_as_a_desktop_on_mains_power() {
        for status in [status(1, 128, UNKNOWN, 0), status(UNKNOWN, UNKNOWN, UNKNOWN, 0), status(1, 0, UNKNOWN, 0)] {
            let snapshot = snapshot(&status, false);
            assert_eq!((snapshot.on_ac_power, snapshot.battery_percent), (true, None));
            assert_eq!(snapshot.thermal, ThermalLevel::Nominal);
        }
    }

    #[test]
    fn this_computer_has_a_power_state() {
        let snapshot = SystemPowerSource.snapshot();
        assert!(snapshot.on_ac_power || snapshot.battery_percent.is_some());
    }
}
