//! 从访达或聚焦再次打开时，系统只通知正在运行的那个（`RunEvent::Reopen`），不启动新的。这里管系统管不到的：直接运行程序、同一个
//! 应用有两份副本。那时有两个在运行，系统分不清该通知哪一个，由后来的自己通知用同一个数据目录的那个。

use std::path::Path;

use block2::RcBlock;
use objc2_foundation::{NSDistributedNotificationCenter, NSOperationQueue, NSString};
use tauri::AppHandle;

/// 通知的对象是数据目录。
const OPEN_MAIN: &str = "com.amai.node.open-main";

pub(crate) fn wake_running(state_directory: &Path) {
    let (name, directory) = (NSString::from_str(OPEN_MAIN), object(state_directory));
    let center = NSDistributedNotificationCenter::defaultCenter();
    // 立即送达：菜单栏应用多半不在前台，缺省要等它到前台。
    // SAFETY: 没有附带别的内容，不涉及它的类型。
    unsafe { center.postNotificationName_object_userInfo_deliverImmediately(&name, Some(&directory), None, true) };
}

/// 从现在起，后来的副本能让这一个打开主窗口。
pub(crate) fn listen(app: &AppHandle, state_directory: &Path) {
    let (name, directory) = (NSString::from_str(OPEN_MAIN), object(state_directory));
    let app = app.clone();
    let opened = RcBlock::new(move |_| crate::app::open_main(&app));
    let main = NSOperationQueue::mainQueue();
    let center = NSDistributedNotificationCenter::defaultCenter();
    // SAFETY: 分布式通知的对象就是字符串；回调只在主队列上执行。
    let observer = unsafe {
        center.addObserverForName_object_queue_usingBlock(Some(&name), Some(&directory), Some(&main), &opened)
    };
    // 直到应用退出都要收，不用取消。
    std::mem::forget(observer);
}

fn object(state_directory: &Path) -> objc2::rc::Retained<NSString> {
    NSString::from_str(&state_directory.to_string_lossy())
}
