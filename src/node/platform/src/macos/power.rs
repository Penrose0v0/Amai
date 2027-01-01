//! 电源与热状态。

use std::ffi::CStr;

use amai_node_core::platform::{PowerSnapshot, PowerSource, ThermalLevel};
use objc2::rc::autoreleasepool;
use objc2_core_foundation::{CFArray, CFDictionary, CFRetained, CFString, CFType};
use objc2_foundation::{NSProcessInfo, NSProcessInfoThermalState};
use objc2_io_kit::{
    IOPSCopyPowerSourcesInfo, IOPSCopyPowerSourcesList, IOPSGetPowerSourceDescription, IOPSGetProvidingPowerSourceType,
    kIOPSACPowerValue, kIOPSCurrentCapacityKey, kIOPSInternalBatteryType, kIOPSMaxCapacityKey, kIOPSTypeKey,
};

use super::cf;

#[derive(Clone, Copy, Debug, Default)]
pub struct SystemPowerSource;

impl PowerSource for SystemPowerSource {
    fn snapshot(&self) -> PowerSnapshot {
        autoreleasepool(|_| {
            // 读不到电源信息时按接着电源算：没有电池的机器就是这样，而且不会因此把采集降到最低。
            let (is_on_ac, batteries) = read_sources().unwrap_or((true, Vec::new()));
            let process = NSProcessInfo::processInfo();
            PowerSnapshot {
                on_ac_power: is_on_ac,
                battery_percent: main_battery(&batteries),
                low_power_mode: process.isLowPowerModeEnabled(),
                thermal: thermal_level(process.thermalState()),
            }
        })
    }
}

/// 一个有电量的电源：内置电池，或者接在台式机上的 UPS。
#[derive(Clone, Copy, Debug, PartialEq)]
struct Battery {
    is_internal: bool,
    current: i64,
    capacity: i64,
}

fn read_sources() -> Option<(bool, Vec<Battery>)> {
    let info = IOPSCopyPowerSourcesInfo()?;
    // SAFETY: `info` 就是 `IOPSCopyPowerSourcesInfo` 的结果。
    let providing = unsafe { IOPSGetProvidingPowerSourceType(Some(&info)) };
    let is_on_ac = providing.is_none_or(|kind| kind.to_string().as_bytes() == kIOPSACPowerValue.to_bytes());
    // SAFETY: 同上。
    let sources = unsafe { IOPSCopyPowerSourcesList(Some(&info)) }?;
    // SAFETY: 列表里的每一项都是 CF 对象。
    let sources = unsafe { CFRetained::cast_unchecked::<CFArray<CFType>>(sources) };
    let batteries = sources
        .iter()
        // SAFETY: `source` 是同一份 `info` 的列表里的一项。
        .filter_map(|source| unsafe { IOPSGetPowerSourceDescription(Some(&info), Some(&source)) })
        .filter_map(|description| battery(&description))
        .collect();
    Some((is_on_ac, batteries))
}

fn battery(description: &CFDictionary) -> Option<Battery> {
    Some(Battery {
        is_internal: cf::string(description, &key(kIOPSTypeKey))
            .is_some_and(|kind| kind.as_bytes() == kIOPSInternalBatteryType.to_bytes()),
        current: cf::integer(description, &key(kIOPSCurrentCapacityKey))?,
        capacity: cf::integer(description, &key(kIOPSMaxCapacityKey))?,
    })
}

fn key(name: &CStr) -> CFRetained<CFString> {
    CFString::from_str(&name.to_string_lossy())
}

/// 内置电池优先；没有时（台式机接着 UPS）取第一个有电量的。
fn main_battery(batteries: &[Battery]) -> Option<u8> {
    let usable = || batteries.iter().filter(|battery| battery.capacity > 0);
    let battery = usable().find(|battery| battery.is_internal).or_else(|| usable().next())?;
    let percent = (battery.current as f64 / battery.capacity as f64 * 100.0).round();
    Some(percent.clamp(0.0, 100.0) as u8)
}

/// 不认识的取值按 `Fair`：系统新增的级别不该被当成一切正常，也没有依据停下采集。
fn thermal_level(state: NSProcessInfoThermalState) -> ThermalLevel {
    match state {
        NSProcessInfoThermalState::Nominal => ThermalLevel::Nominal,
        NSProcessInfoThermalState::Serious => ThermalLevel::Serious,
        NSProcessInfoThermalState::Critical => ThermalLevel::Critical,
        _ => ThermalLevel::Fair,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn internal_battery_wins_over_a_ups() {
        let ups = Battery { is_internal: false, current: 50, capacity: 100 };
        let internal = Battery { is_internal: true, current: 2667, capacity: 4000 };
        assert_eq!(main_battery(&[]), None);
        assert_eq!(main_battery(&[ups]), Some(50));
        assert_eq!(main_battery(&[ups, internal]), Some(67));
        assert_eq!(main_battery(&[internal, ups]), Some(67));
    }

    #[test]
    fn nonsense_capacities_do_not_break_the_percentage() {
        let battery = |current, capacity| Battery { is_internal: true, current, capacity };
        assert_eq!(main_battery(&[battery(10, 0)]), None);
        assert_eq!(main_battery(&[battery(120, 100)]), Some(100));
        assert_eq!(main_battery(&[battery(-1, 100)]), Some(0));
    }

    #[test]
    fn unknown_thermal_states_count_as_fair() {
        assert_eq!(thermal_level(NSProcessInfoThermalState::Nominal), ThermalLevel::Nominal);
        assert_eq!(thermal_level(NSProcessInfoThermalState::Critical), ThermalLevel::Critical);
        assert_eq!(thermal_level(NSProcessInfoThermalState(9)), ThermalLevel::Fair);
    }
}
