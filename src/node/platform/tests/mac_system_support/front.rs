//! 把一个应用换到前台，像用户点了它的窗口那样。需要辅助功能权限。

use std::time::{Duration, Instant};

use amai_node_core::platform::FrontmostAppSource;
use amai_node_platform::macos::SystemFrontmostAppSource;
use objc2_application_services::AXUIElement;
use objc2_core_foundation::{CFBoolean, CFString};

/// 换过去之后才返回；5 秒之内没有换成时为假。要在主线程以外调用，"前台应用是谁"由主线程的 run loop 更新。
pub fn bring_to_front(pid: u32) -> bool {
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        // SAFETY: 进程号只用来找应用，不在了时返回错误；值的类型与属性相符。
        let _ = unsafe {
            AXUIElement::new_application(pid as i32)
                .set_attribute_value(&CFString::from_static_str("AXFrontmost"), CFBoolean::new(true))
        };
        for _ in 0..10 {
            if is_in_front(pid) {
                return true;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }
    false
}

pub fn is_in_front(pid: u32) -> bool {
    SystemFrontmostAppSource.frontmost_app().is_some_and(|app| app.pid == pid)
}
