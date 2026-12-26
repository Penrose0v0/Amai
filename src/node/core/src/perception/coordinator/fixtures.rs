//! 桌面之外的假系统：输入计数、电源、系统事件、选区与权限。桌面在 [`crate::perception::capturer::fixtures`]。

use std::sync::{Arc, Mutex};

use crate::platform::{
    EventCounterSample, EventCounterSource, FocusReading, FrontmostApp, Permission, PermissionSource, PermissionStatus,
    PowerSnapshot, PowerSource, SelectionSource, Subscription, SystemEvent, SystemEventSource, ThermalLevel,
};

/// 接着电源，电量过半。
pub(crate) const AC: PowerSnapshot = PowerSnapshot {
    on_ac_power: true,
    battery_percent: Some(50),
    low_power_mode: false,
    thermal: ThermalLevel::Nominal,
};

type EventHandler = Arc<dyn Fn(SystemEvent) + Send + Sync>;

pub(crate) struct Machine {
    input: Mutex<EventCounterSample>,
    input_delay: f64,
    power: Mutex<PowerSnapshot>,
    events: Mutex<Vec<EventHandler>>,
    can_record: Mutex<bool>,
}

impl Machine {
    /// `input_delay` 是系统隔多久才更新输入计数（秒）。
    pub fn new(power: PowerSnapshot, input_delay: f64) -> Self {
        Self {
            input: Mutex::default(),
            input_delay,
            power: Mutex::new(power),
            events: Mutex::default(),
            can_record: Mutex::new(true),
        }
    }

    pub fn click(&self) {
        self.input.lock().unwrap().left_mouse_down += 1;
    }

    pub fn set_power(&self, power: PowerSnapshot) {
        *self.power.lock().unwrap() = power;
    }

    pub fn send(&self, event: SystemEvent) {
        let handlers = self.events.lock().unwrap().clone();
        assert!(!handlers.is_empty(), "nobody listens to the system");
        handlers.iter().for_each(|handler| handler(event));
    }

    /// 用户在系统设置里授予或收回屏幕录制的权限。
    pub fn allow_recording(&self, allowed: bool) {
        *self.can_record.lock().unwrap() = allowed;
    }
}

impl EventCounterSource for Machine {
    fn sample(&self) -> EventCounterSample {
        *self.input.lock().unwrap()
    }

    fn update_interval(&self) -> f64 {
        self.input_delay
    }
}

impl PowerSource for Machine {
    fn snapshot(&self) -> PowerSnapshot {
        *self.power.lock().unwrap()
    }
}

impl SystemEventSource for Machine {
    fn subscribe(&self, handler: EventHandler) -> Subscription {
        self.events.lock().unwrap().push(handler);
        Subscription::new(|| {})
    }
}

impl SelectionSource for Machine {
    fn read(&self, _: &FrontmostApp, _: bool) -> FocusReading {
        FocusReading::default()
    }
}

impl PermissionSource for Machine {
    fn status(&self, permission: Permission) -> PermissionStatus {
        let is_missing = permission == Permission::ScreenRecording && !*self.can_record.lock().unwrap();
        if is_missing { PermissionStatus::Denied } else { PermissionStatus::Granted }
    }

    fn request(&self, _: Permission) -> bool {
        true
    }

    fn open_settings(&self, _: Permission) {}
}
