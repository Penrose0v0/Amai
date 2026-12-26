//! 输入的次数、空闲时长与安全输入。都不需要任何权限，也读不到键值。

use amai_node_core::geometry::Point;
use amai_node_core::platform::{
    EventCounterSample, EventCounterSource, IdleTimeSource, SecureInput, SecureInputDetector,
};
use objc2_core_graphics::{CGEvent, CGEventSource, CGEventSourceStateID, CGEventType};

#[derive(Clone, Copy, Debug, Default)]
pub struct SystemEventCounterSource;

impl EventCounterSource for SystemEventCounterSource {
    fn sample(&self) -> EventCounterSample {
        // 登录会话级的计数：既有硬件输入，也有其他进程合成的输入。
        let count = |kind| CGEventSource::counter_for_event_type(CGEventSourceStateID::CombinedSessionState, kind);
        EventCounterSample {
            key_down: count(CGEventType::KeyDown),
            left_mouse_down: count(CGEventType::LeftMouseDown),
            right_mouse_down: count(CGEventType::RightMouseDown),
            other_mouse_down: count(CGEventType::OtherMouseDown),
            scroll_wheel: count(CGEventType::ScrollWheel),
            mouse_location: CGEvent::new(None).map(|event| {
                let location = CGEvent::location(Some(&event));
                Point::new(location.x, location.y)
            }),
        }
    }

    /// 系统只在约 500 ms 的固定节拍上更新计数（E1 的实测，不是文档保证的行为）。
    fn update_interval(&self) -> f64 {
        0.5
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct SystemIdleTimeSource;

impl IdleTimeSource for SystemIdleTimeSource {
    /// 没有"任意输入"这一种事件：逐类询问，取最近的一次。
    fn seconds_since_last_input(&self) -> f64 {
        const KINDS: [CGEventType; 9] = [
            CGEventType::KeyDown,
            CGEventType::FlagsChanged,
            CGEventType::MouseMoved,
            CGEventType::LeftMouseDown,
            CGEventType::RightMouseDown,
            CGEventType::OtherMouseDown,
            CGEventType::ScrollWheel,
            CGEventType::LeftMouseDragged,
            CGEventType::RightMouseDragged,
        ];
        KINDS.into_iter().map(seconds_since).fold(f64::INFINITY, f64::min)
    }

    /// 取硬件输入的状态：它用来判断一段文字是不是本人此刻在这台设备上键入的。
    /// 其他进程合成的按键是否计入，取决于注入的层级。
    fn seconds_since_last_key_down(&self) -> Option<f64> {
        Some(seconds_since(CGEventType::KeyDown))
    }
}

fn seconds_since(kind: CGEventType) -> f64 {
    CGEventSource::seconds_since_last_event_type(CGEventSourceStateID::HIDSystemState, kind)
}

#[derive(Clone, Copy, Debug, Default)]
pub struct SystemSecureInputDetector;

impl SecureInputDetector for SystemSecureInputDetector {
    /// 系统级的状态，任何一个应用打开了安全输入都算；这个查询不会失败，所以没有"判断不了"的情况。
    fn secure_input(&self) -> SecureInput {
        if is_secure_event_input_enabled() { SecureInput::Active } else { SecureInput::Inactive }
    }
}

pub(super) fn is_secure_event_input_enabled() -> bool {
    #[link(name = "Carbon", kind = "framework")]
    unsafe extern "C" {
        fn IsSecureEventInputEnabled() -> u8;
    }
    // SAFETY: 没有参数，也没有调用条件。
    unsafe { IsSecureEventInputEnabled() != 0 }
}
