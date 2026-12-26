//! COM 的线程模型。

use std::sync::Once;

use windows::Win32::System::Com::CoIncrementMTAUsage;

/// 让进程里一直有多线程套间：没有自己初始化过 COM 的线程都算在里面，各处不必成对地初始化与释放。
/// 已经是单线程套间的线程（界面线程）不受影响。
pub(super) fn join_multithreaded() {
    static JOINED: Once = Once::new();
    JOINED.call_once(|| {
        // SAFETY: 没有前提。凭据有意不归还：套间与进程同寿命。失败时之后的 COM 调用会报"没有初始化"。
        let _ = unsafe { CoIncrementMTAUsage() };
    });
}
