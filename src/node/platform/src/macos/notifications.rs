//! 系统通知的订阅。通知经主线程的 run loop 送达，见 [`super::main_loop`]。

use amai_node_core::platform::Subscription;
use objc2::rc::{Retained, autoreleasepool};
use objc2::{AnyThread, DefinedClass, define_class, msg_send, sel};
use objc2_app_kit::NSWorkspace;
use objc2_foundation::{
    NSDistributedNotificationCenter, NSNotification, NSNotificationName, NSNotificationSuspensionBehavior, NSObject,
    NSString,
};

type Handler = Box<dyn Fn(&NSNotification) + Send + Sync>;

define_class!(
    // SAFETY: NSObject 对子类没有额外要求；这个类没有实现 `Drop`。
    #[unsafe(super(NSObject))]
    #[ivars = Handler]
    struct Observer;

    impl Observer {
        #[unsafe(method(receive:))]
        fn receive(&self, notification: &NSNotification) {
            (self.ivars())(notification);
        }
    }
);

// SAFETY: 唯一的实例变量是 `Send + Sync` 的闭包，创建之后不再改动；其余只有 NSObject 的引用计数，它是线程安全的。
unsafe impl Send for Observer {}
// SAFETY: 同上。
unsafe impl Sync for Observer {}

impl Observer {
    fn new(handler: Handler) -> Retained<Self> {
        let this = Self::alloc().set_ivars(handler);
        // SAFETY: `init` 是 NSObject 的指定初始化方法，签名相符。
        unsafe { msg_send![super(this), init] }
    }
}

/// 订阅 `NSWorkspace` 的一种通知。取消时正在执行的那一次回调仍会做完。
pub(super) fn observe_workspace(
    name: &NSNotificationName,
    handler: impl Fn(&NSNotification) + Send + Sync + 'static,
) -> Subscription {
    let observer = Observer::new(Box::new(handler));
    // SAFETY: `receive:` 存在，参数是一个通知；观察者在取消订阅之前一直活着。
    autoreleasepool(|_| unsafe {
        NSWorkspace::sharedWorkspace().notificationCenter().addObserver_selector_name_object(
            &observer,
            sel!(receive:),
            Some(name),
            None,
        );
    });
    Subscription::new(move || {
        // SAFETY: 观察者的类型相符。
        autoreleasepool(|_| unsafe {
            NSWorkspace::sharedWorkspace().notificationCenter().removeObserver(&observer);
        });
    })
}

/// 订阅别的进程发出的一种通知。取消时正在执行的那一次回调仍会做完。
///
/// 指定立即送达：按文档，AppKit 会在应用不处于前台时挂起这类通知，而我们几乎总在后台，
/// 等到回到前台才知道锁屏就没有意义了。
pub(super) fn observe_distributed(
    name: &str,
    handler: impl Fn(&NSNotification) + Send + Sync + 'static,
) -> Subscription {
    let observer = Observer::new(Box::new(handler));
    // SAFETY: 同 `observe_workspace`。
    autoreleasepool(|_| unsafe {
        NSDistributedNotificationCenter::defaultCenter().addObserver_selector_name_object_suspensionBehavior(
            &observer,
            sel!(receive:),
            Some(&NSString::from_str(name)),
            None,
            NSNotificationSuspensionBehavior::DeliverImmediately,
        );
    });
    Subscription::new(move || {
        // SAFETY: 观察者的类型相符；不指定名称与对象表示取消全部。
        autoreleasepool(|_| unsafe {
            NSDistributedNotificationCenter::defaultCenter().removeObserver_name_object(&observer, None, None);
        });
    })
}
