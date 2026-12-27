//! 收窗口消息的线程。
//!
//! 会话通知、电源通知、窗口事件钩子与 Raw Input 都只送给一直在取消息的线程。各处用自己的线程，不占界面线程，
//! 界面忙的时候也不会漏掉或推迟。

use std::ffi::c_void;
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::mpsc::sync_channel;
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use windows::Win32::Foundation::{HANDLE, HINSTANCE, HWND, LPARAM, LRESULT, WAIT_FAILED, WAIT_OBJECT_0, WPARAM};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Threading::{CreateEventW, INFINITE, SetEvent, WaitForSingleObject};
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW, GWLP_USERDATA, GetWindowLongPtrW, HWND_MESSAGE,
    MSG, MWMO_INPUTAVAILABLE, MsgWaitForMultipleObjectsEx, PM_REMOVE, PeekMessageW, QS_ALLINPUT, RegisterClassW,
    SetWindowLongPtrW, WNDCLASSW, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_POPUP,
};
use windows::core::{PCWSTR, w};

use super::windows::PhysicalPixels;

/// 收消息的一方。只在它自己的线程上创建、使用、释放。
pub(super) trait Receiver: 'static {
    /// 返回 `None` 时按系统缺省的方式处理。
    fn receive(&self, window: HWND, message: u32, wide: WPARAM, long: LPARAM) -> Option<LRESULT>;
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum WindowKind {
    /// 只收专门发给它的消息。
    MessageOnly,
    /// 还收得到广播。不显示，也不出现在任务栏与切换窗口的列表里。
    TopLevel,
}

/// 一条带着隐藏窗口、在循环里取消息的线程。释放时让它退出，不等它：释放的一方可能正拿着接收方要用的锁。
pub(super) struct MessageThread {
    stop: Event,
}

impl MessageThread {
    /// 启动线程，等到 `start` 在它上面跑完。窗口建不起来或者 `start` 返回 `None` 时没有。
    ///
    /// `pace` 是被唤醒之后先攒多久再取：消息很密时不必每一条都醒一次。
    pub fn spawn<R: Receiver>(
        name: &str,
        kind: WindowKind,
        pace: Duration,
        start: impl FnOnce(HWND) -> Option<R> + Send + 'static,
    ) -> Option<Self> {
        let stop = Event::new()?;
        let stopped = stop.clone();
        let (report, is_ready) = sync_channel(1);
        std::thread::Builder::new()
            .name(name.to_owned())
            .spawn(move || {
                super::apartment::join_multithreaded();
                let _pixels = PhysicalPixels::enter();
                let Some(window) = HiddenWindow::new(kind) else { return };
                let Some(receiver) = start(window.0) else { return };
                let receiver = Slot(Box::new(receiver));
                // 声明在后面的先释放：窗口先不再指向接收方，再释放接收方（它要用窗口去取消登记），最后销毁窗口。
                let _connection = Connection::new(&window, &receiver);
                let _ = report.send(());
                pump(&stopped, pace);
            })
            .ok()?;
        is_ready.recv().is_ok().then_some(Self { stop })
    }
}

impl Drop for MessageThread {
    fn drop(&mut self) {
        self.stop.set();
    }
}

fn pump(stop: &Event, pace: Duration) {
    loop {
        // SAFETY: 句柄在这期间有效。
        let woken =
            unsafe { MsgWaitForMultipleObjectsEx(Some(&[stop.raw()]), INFINITE, QS_ALLINPUT, MWMO_INPUTAVAILABLE) };
        if woken == WAIT_FAILED {
            // 之后的系统通知（锁屏、睡眠、焦点变化）都收不到了，要留下痕迹。
            tracing::error!(error = %windows::core::Error::from_thread(), "a message loop stopped");
            return;
        }
        if woken == WAIT_OBJECT_0 || !pace.is_zero() && stop.is_set_within(pace) {
            return;
        }
        let mut message = MSG::default();
        // SAFETY: 取出的消息当场派发，窗口都在当前线程上。
        while unsafe { PeekMessageW(&mut message, None, 0, 0, PM_REMOVE) }.as_bool() {
            // SAFETY: 同上。
            unsafe { DispatchMessageW(&message) };
        }
    }
}

/// 看不见的窗口，属于创建它的线程。
pub(super) struct HiddenWindow(HWND);

impl HiddenWindow {
    const CLASS: PCWSTR = w!("AmaiNodeMessages");

    pub fn handle(&self) -> HWND {
        self.0
    }

    pub fn new(kind: WindowKind) -> Option<Self> {
        static INSTANCE: OnceLock<usize> = OnceLock::new();
        let instance = *INSTANCE.get_or_init(|| {
            // SAFETY: 取本进程自己的模块；窗口过程一直有效。重复登记只会失败。
            unsafe {
                let instance: HINSTANCE = GetModuleHandleW(None).unwrap_or_default().into();
                RegisterClassW(&WNDCLASSW {
                    lpfnWndProc: Some(procedure),
                    hInstance: instance,
                    lpszClassName: Self::CLASS,
                    ..WNDCLASSW::default()
                });
                instance.0 as usize
            }
        });
        let parent = (kind == WindowKind::MessageOnly).then_some(HWND_MESSAGE);
        // SAFETY: 类已经登记；没有传给窗口过程的参数。
        let window = unsafe {
            CreateWindowExW(
                WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
                Self::CLASS,
                PCWSTR::null(),
                WS_POPUP,
                0,
                0,
                0,
                0,
                parent,
                None,
                Some(HINSTANCE(instance as *mut c_void)),
                None,
            )
        };
        window.map(Self).map_err(|error| tracing::error!(code = error.code().0, "could not create a window")).ok()
    }
}

impl Drop for HiddenWindow {
    fn drop(&mut self) {
        // SAFETY: 在创建它的线程上销毁。
        let _ = unsafe { DestroyWindow(self.0) };
    }
}

/// 窗口上只能存一个指针的大小，指向特征对象的指针有两个。
struct Slot(Box<dyn Receiver>);

/// 窗口指向接收方的这一段时间。
struct Connection<'a>(&'a HiddenWindow);

impl<'a> Connection<'a> {
    fn new(window: &'a HiddenWindow, receiver: &'a Slot) -> Self {
        // SAFETY: 两者都活得比这个连接久，断开之前指针一直有效。
        unsafe { SetWindowLongPtrW(window.0, GWLP_USERDATA, std::ptr::from_ref(receiver) as isize) };
        Self(window)
    }
}

impl Drop for Connection<'_> {
    fn drop(&mut self) {
        // SAFETY: 句柄有效。
        unsafe { SetWindowLongPtrW(self.0.0, GWLP_USERDATA, 0) };
    }
}

unsafe extern "system" fn procedure(window: HWND, message: u32, wide: WPARAM, long: LPARAM) -> LRESULT {
    // SAFETY: 句柄来自系统。
    let receiver = unsafe { GetWindowLongPtrW(window, GWLP_USERDATA) } as *const Slot;
    // SAFETY: 不为空时由 `Connection` 设下，此刻仍然有效；窗口过程只在它的线程上执行。
    if let Some(Slot(receiver)) = unsafe { receiver.as_ref() } {
        // 恐慌不能穿过系统的调用帧。
        match catch_unwind(AssertUnwindSafe(|| receiver.receive(window, message, wide, long))) {
            Ok(Some(answer)) => return answer,
            Ok(None) => {}
            Err(_) => tracing::error!(message, "a message handler panicked"),
        }
    }
    // SAFETY: 参数原样转交。
    unsafe { DefWindowProcW(window, message, wide, long) }
}

/// 设置之后一直有效的事件。
#[derive(Clone)]
struct Event(Arc<OwnedHandle>);

impl Event {
    fn new() -> Option<Self> {
        // SAFETY: 新建的事件归自己所有，由 `OwnedHandle` 关闭。
        unsafe {
            let event = CreateEventW(None, true, false, None).ok()?;
            Some(Self(Arc::new(OwnedHandle::from_raw_handle(event.0))))
        }
    }

    fn raw(&self) -> HANDLE {
        HANDLE(self.0.as_raw_handle())
    }

    fn set(&self) {
        // SAFETY: 句柄有效。
        let _ = unsafe { SetEvent(self.raw()) };
    }

    fn is_set_within(&self, limit: Duration) -> bool {
        // SAFETY: 句柄有效。
        unsafe { WaitForSingleObject(self.raw(), limit.as_millis() as u32) == WAIT_OBJECT_0 }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc::{Receiver as Queue, Sender, channel};

    use windows::Win32::UI::WindowsAndMessaging::{IsWindow, PostMessageW, SendMessageW, WM_APP};

    use super::*;

    struct Echo {
        seen: Sender<u32>,
        window: HWND,
        released: Sender<bool>,
    }

    impl Receiver for Echo {
        fn receive(&self, _window: HWND, message: u32, wide: WPARAM, _long: LPARAM) -> Option<LRESULT> {
            assert_ne!(message, WM_APP + 9, "expected");
            if message < WM_APP {
                return None;
            }
            self.seen.send(message - WM_APP).unwrap();
            Some(LRESULT(wide.0 as isize + 1))
        }
    }

    impl Drop for Echo {
        fn drop(&mut self) {
            // SAFETY: 只问句柄是否有效。
            let _ = self.released.send(unsafe { IsWindow(Some(self.window)) }.as_bool());
        }
    }

    fn echo(pace: Duration) -> (MessageThread, usize, Queue<u32>, Queue<bool>) {
        let (seen, messages) = channel();
        let (released, is_released) = channel();
        let (window, handle) = channel();
        let thread = MessageThread::spawn("test", WindowKind::MessageOnly, pace, move |hwnd| {
            window.send(hwnd.0 as usize).unwrap();
            Some(Echo { seen, window: hwnd, released })
        });
        (thread.unwrap(), handle.recv().unwrap(), messages, is_released)
    }

    #[test]
    fn messages_reach_the_receiver_until_the_thread_is_dropped() {
        let (thread, window, messages, released) = echo(Duration::ZERO);
        let window = HWND(window as *mut c_void);
        // SAFETY: 发给自己的测试窗口。
        unsafe {
            assert_eq!(SendMessageW(window, WM_APP + 1, Some(WPARAM(41)), None).0, 42);
            // 处理函数出错不影响之后的消息。
            SendMessageW(window, WM_APP + 9, None, None);
            PostMessageW(Some(window), WM_APP + 2, WPARAM(0), LPARAM(0)).unwrap();
        }
        assert_eq!((messages.recv().unwrap(), messages.recv().unwrap()), (1, 2));
        drop(thread);
        // 接收方释放时窗口还在，之后才销毁。
        assert!(released.recv_timeout(Duration::from_secs(5)).unwrap());
        assert!(messages.recv().is_err());
    }

    #[test]
    fn a_paced_thread_collects_messages_and_still_stops_at_once() {
        let (thread, window, messages, released) = echo(Duration::from_millis(200));
        let started = std::time::Instant::now();
        for _ in 0..3 {
            // SAFETY: 发给自己的测试窗口。
            unsafe { PostMessageW(Some(HWND(window as *mut c_void)), WM_APP + 1, WPARAM(0), LPARAM(0)) }.unwrap();
        }
        assert_eq!(messages.recv().unwrap(), 1);
        assert!(started.elapsed() >= Duration::from_millis(190));
        drop(thread);
        assert!(released.recv_timeout(Duration::from_secs(5)).unwrap());
    }

    #[test]
    fn a_failed_start_leaves_no_thread_behind() {
        struct Nothing;
        impl Receiver for Nothing {
            fn receive(&self, _: HWND, _: u32, _: WPARAM, _: LPARAM) -> Option<LRESULT> {
                None
            }
        }
        assert!(MessageThread::spawn("test", WindowKind::TopLevel, Duration::ZERO, |_| None::<Nothing>).is_none());
    }
}
