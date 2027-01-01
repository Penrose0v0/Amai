//! 睡眠、锁屏、屏保与网络变化。
//!
//! 前三种经主线程的 run loop 送达，见 [`super::main_loop`]；网络变化在自己的队列上，不依赖它。

use std::ffi::c_void;
use std::ptr::NonNull;
use std::sync::{Arc, Mutex, PoisonError};

use amai_node_core::platform::{Subscription, SystemEvent, SystemEventSource};
use dispatch2::DispatchQueue;
use objc2_app_kit::{NSWorkspaceDidWakeNotification, NSWorkspaceWillSleepNotification};
use objc2_core_foundation::{CFArray, CFBoolean, CFNumber, CFRetained, CFString};
use objc2_core_graphics::CGSessionCopyCurrentDictionary;
use objc2_system_configuration::{SCDynamicStore, SCDynamicStoreContext};

use super::{cf, main_loop, notifications};

/// 系统没有给锁屏与屏保的通知名提供常量。
const DISTRIBUTED: [(&str, SystemEvent); 4] = [
    ("com.apple.screenIsLocked", SystemEvent::ScreenLocked),
    ("com.apple.screenIsUnlocked", SystemEvent::ScreenUnlocked),
    ("com.apple.screensaver.didstart", SystemEvent::ScreensaverStarted),
    ("com.apple.screensaver.didstop", SystemEvent::ScreensaverStopped),
];

#[derive(Clone, Copy, Debug, Default)]
pub struct SystemNotificationSource;

impl SystemEventSource for SystemNotificationSource {
    fn subscribe(&self, handler: Arc<dyn Fn(SystemEvent) + Send + Sync>) -> Subscription {
        main_loop::expect_running();
        let delivery = Arc::new(Delivery { order: Mutex::new(()), handler });

        // 先订阅、再查现状：反过来会漏掉两步之间的变化。
        let mut subscriptions = Vec::new();
        // SAFETY: 读取系统提供的常量。
        let power = unsafe {
            [
                (NSWorkspaceWillSleepNotification, SystemEvent::WillSleep),
                (NSWorkspaceDidWakeNotification, SystemEvent::DidWake),
            ]
        };
        for (name, event) in power {
            let delivery = delivery.clone();
            subscriptions.push(notifications::observe_workspace(name, move |_| delivery.send(event)));
        }
        for (name, event) in DISTRIBUTED {
            let delivery = delivery.clone();
            subscriptions.push(notifications::observe_distributed(name, move |_| delivery.send(event)));
        }
        let network = {
            let delivery = delivery.clone();
            NetworkWatch::new(move || delivery.send(SystemEvent::NetworkChanged))
        };
        delivery.send_current(|| is_screen_locked().then_some(SystemEvent::ScreenLocked));

        Subscription::new(move || drop((subscriptions, network)))
    }
}

/// 逐个送出事件。
struct Delivery {
    order: Mutex<()>,
    handler: Arc<dyn Fn(SystemEvent) + Send + Sync>,
}

impl Delivery {
    fn send(&self, event: SystemEvent) {
        self.send_current(|| Some(event));
    }

    /// 查现状与送出之间不让别的事件插进来：查到"已经锁屏"之后恰好解锁的话，颠倒的次序会让采集一直停着。
    fn send_current(&self, event: impl FnOnce() -> Option<SystemEvent>) {
        let _order = self.order.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(event) = event() {
            (self.handler)(event);
        }
    }
}

/// 屏幕此刻是否锁着。读不到会话信息时按锁着处理：宁可不采集。
pub(super) fn is_screen_locked() -> bool {
    let Some(session) = CGSessionCopyCurrentDictionary() else {
        tracing::warn!("no window server session; treating the screen as locked");
        return true;
    };
    // 没有锁屏时系统不写这一项。
    let key = CFString::from_static_str("CGSSessionScreenIsLocked");
    cf::entry::<CFBoolean>(&session, &key).is_some_and(|locked| locked.as_bool())
        || cf::entry::<CFNumber>(&session, &key).and_then(|locked| locked.as_i64()).is_some_and(|locked| locked != 0)
}

// MARK: 网络

/// 本机地址变化（换了网络、断开、恢复）时回调。
///
/// 看系统的动态配置而不是 `NWPathMonitor`：后者在什么都没变时也每隔几秒到几十秒重复通知一次，
/// 会让"网络变了就立即重连"变成不停地重连。
struct NetworkWatch(CFRetained<SCDynamicStore>);

// SAFETY: SCDynamicStore 的函数可以从任意线程调用（内部有锁），我们只在创建与释放时用它。
unsafe impl Send for NetworkWatch {}
// SAFETY: 同上。
unsafe impl Sync for NetworkWatch {}

type NetworkHandler = Box<dyn Fn() + Send + Sync>;

impl NetworkWatch {
    fn new(handler: impl Fn() + Send + Sync + 'static) -> Option<Self> {
        let watch = Self::start(Box::new(handler));
        if watch.is_none() {
            // 少了它只是重连慢一些（等退避到时），不影响采集与保存。
            tracing::error!("could not watch network changes");
        }
        watch
    }

    fn start(handler: NetworkHandler) -> Option<Self> {
        let info = Arc::new(handler);
        let mut context = SCDynamicStoreContext {
            version: 0,
            info: Arc::as_ptr(&info).cast_mut().cast(),
            retain: Some(retain_handler),
            release: Some(release_handler),
            copyDescription: None,
        };
        // SAFETY: `context` 在调用期间有效；系统经 `retain` 自己持有一份 `info`，与它的寿命一致。
        let store =
            unsafe { SCDynamicStore::new(None, &CFString::from_static_str("Amai"), Some(changed), &raw mut context) }?;

        let strings = |names: [&'static str; 2]| CFArray::from_retained_objects(&names.map(CFString::from_static_str));
        let keys = strings(["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"]);
        let patterns = strings(["State:/Network/Interface/[^/]+/IPv4", "State:/Network/Interface/[^/]+/IPv6"]);
        // SAFETY: 两个数组里都是字符串。
        let is_watching = unsafe { store.set_notification_keys(Some(keys.as_opaque()), Some(patterns.as_opaque())) };
        // SAFETY: 队列由系统持有，直到取消。
        let is_scheduled =
            unsafe { store.set_dispatch_queue(Some(&DispatchQueue::new("com.amai.node.network", None))) };
        (is_watching && is_scheduled).then_some(Self(store))
    }
}

impl Drop for NetworkWatch {
    fn drop(&mut self) {
        // SAFETY: 传空表示停止。正在执行的回调自己持有一份 `info`，不受影响。
        unsafe { self.0.set_dispatch_queue(None) };
    }
}

unsafe extern "C-unwind" fn retain_handler(info: NonNull<c_void>) -> NonNull<c_void> {
    // SAFETY: `info` 来自 `Arc<NetworkHandler>`，调用时至少还有一份引用。
    unsafe { Arc::increment_strong_count(info.as_ptr().cast::<NetworkHandler>()) };
    info
}

unsafe extern "C-unwind" fn release_handler(info: NonNull<c_void>) {
    // SAFETY: 与 `retain_handler` 成对。
    unsafe { Arc::decrement_strong_count(info.as_ptr().cast::<NetworkHandler>()) };
}

unsafe extern "C-unwind" fn changed(_store: NonNull<SCDynamicStore>, keys: NonNull<CFArray>, info: *mut c_void) {
    // SAFETY: 数组在回调期间有效，里面是字符串。
    let keys = unsafe { keys.as_ref().cast_unchecked::<CFString>() };
    if keys.iter().any(|key| can_affect_connections(&key.to_string())) {
        // SAFETY: 系统在回调期间持有 `info`，它指向 `NetworkHandler`。
        let handler = unsafe { &*info.cast::<NetworkHandler>() };
        handler();
    }
}

/// 附近设备之间直连（隔空投送等）用的网卡不算：没有人在用电脑时，它们也每隔两三分钟起落一次。
fn can_affect_connections(key: &str) -> bool {
    const PEER_TO_PEER: [&str; 2] = ["awdl", "llw"];
    let interface = key.strip_prefix("State:/Network/Interface/").and_then(|rest| rest.split('/').next());
    !interface.is_some_and(|interface| PEER_TO_PEER.iter().any(|prefix| interface.starts_with(prefix)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn peer_to_peer_interfaces_do_not_count_as_a_network_change() {
        for key in
            ["State:/Network/Global/IPv4", "State:/Network/Interface/en0/IPv4", "State:/Network/Interface/utun2/IPv6"]
        {
            assert!(can_affect_connections(key), "{key}");
        }
        for key in ["State:/Network/Interface/awdl0/IPv6", "State:/Network/Interface/llw0/IPv6"] {
            assert!(!can_affect_connections(key), "{key}");
        }
    }
}
