//! 把一个应用换到前台，像用户点了它的窗口那样。需要辅助功能权限。

use std::ptr::{self, NonNull};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use amai_node_core::platform::{FrontmostAppSource, Subscription};
use amai_node_platform::macos::SystemFrontmostAppSource;
use objc2_app_kit::NSPasteboard;
use objc2_application_services::AXUIElement;
use objc2_core_foundation::{CFBoolean, CFRetained, CFString, CFType};

/// 它的窗口也提到别的应用前面。换过去之后才返回；5 秒之内没有换成时为假。要在主线程以外调用，"前台应用是谁"由主线程的 run loop 更新。
pub fn bring_to_front(pid: u32) -> bool {
    keep_up_to_date();
    let deadline = Instant::now() + Duration::from_secs(5);
    // SAFETY: 进程号只用来找应用，不在了时下面的调用返回错误。
    let app = unsafe { AXUIElement::new_application(pid as i32) };
    while Instant::now() < deadline {
        // SAFETY: 值的类型与属性相符。
        let _ = unsafe { app.set_attribute_value(&CFString::from_static_str("AXFrontmost"), CFBoolean::new(true)) };
        for _ in 0..10 {
            if is_in_front(pid) {
                raise_window(&app);
                return true;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }
    false
}

/// 没有界面的进程要订阅着应用的切换，系统才更新"前台应用是谁"；否则一直是第一次问到的那个。
fn keep_up_to_date() {
    static ACTIVATIONS: OnceLock<Subscription> = OnceLock::new();
    ACTIVATIONS.get_or_init(|| SystemFrontmostAppSource.on_activation(Arc::new(|_| ())));
}

/// 应用到了前台，它的窗口不一定跟着到最上面。
fn raise_window(app: &AXUIElement) {
    let mut window: *const CFType = ptr::null();
    // SAFETY: 输出位置有效，成功时得到一个由这里释放的对象；不支持的动作返回错误。
    unsafe {
        let _ = app.copy_attribute_value(&CFString::from_static_str("AXFocusedWindow"), NonNull::from(&mut window));
        let Some(window) = NonNull::new(window.cast_mut()) else { return };
        if let Ok(window) = CFRetained::from_raw(window).downcast::<AXUIElement>() {
            let _ = window.perform_action(&CFString::from_static_str("AXRaise"));
        }
    }
}

pub fn is_in_front(pid: u32) -> bool {
    SystemFrontmostAppSource.frontmost_app().is_some_and(|app| app.pid == pid)
}

/// 剪贴板上的内容是在另一台设备上复制的（通用剪贴板）。产品不动它，这时"复制"的后备检查不了。只看类型的名字。
#[allow(dead_code)] // 不是每个用到这个文件的程序都检查复制
pub fn clipboard_is_from_another_device() -> bool {
    let kinds = NSPasteboard::generalPasteboard().types();
    kinds.is_some_and(|kinds| kinds.iter().any(|kind| kind.to_string() == "com.apple.is-remote-clipboard"))
}
