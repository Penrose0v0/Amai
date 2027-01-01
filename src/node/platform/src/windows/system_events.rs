//! 睡眠、锁屏、屏保与网络变化。
//!
//! 全部在同一条收消息的线程上得知并送出，见 [`super::messages`]：送出的次序就是发生的次序。

use std::cell::{Cell, RefCell};
use std::ffi::c_void;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::sync::Arc;
use std::time::Duration;

use amai_node_core::platform::{Subscription, SystemEvent, SystemEventSource};
use windows::Win32::Foundation::{HANDLE, HWND, LPARAM, LRESULT, NO_ERROR, WPARAM};
use windows::Win32::NetworkManagement::IpHelper::{
    CancelMibChangeNotify2, FreeMibTable, GetUnicastIpAddressTable, MIB_NOTIFICATION_TYPE, MIB_UNICASTIPADDRESS_ROW,
    NotifyUnicastIpAddressChange,
};
use windows::Win32::Networking::WinSock::{AF_INET, AF_INET6, AF_UNSPEC, IpDadStatePreferred};
use windows::Win32::System::Power::{
    HPOWERNOTIFY, RegisterSuspendResumeNotification, UnregisterSuspendResumeNotification,
};
use windows::Win32::System::RemoteDesktop::{
    NOTIFY_FOR_THIS_SESSION, WTS_CURRENT_SESSION, WTSActive, WTSFreeMemory, WTSINFOEXW, WTSQuerySessionInformationW,
    WTSRegisterSessionNotification, WTSSessionInfoEx, WTSUnRegisterSessionNotification,
};
use windows::Win32::UI::WindowsAndMessaging::{
    DEVICE_NOTIFY_WINDOW_HANDLE, KillTimer, PBT_APMRESUMEAUTOMATIC, PBT_APMRESUMESUSPEND, PBT_APMSUSPEND, PostMessageW,
    SPI_GETSCREENSAVERRUNNING, SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS, SetCoalescableTimer, SetTimer,
    SystemParametersInfoW, WM_APP, WM_POWERBROADCAST, WM_TIMER, WM_WTSSESSION_CHANGE, WTS_CONSOLE_CONNECT,
    WTS_CONSOLE_DISCONNECT, WTS_REMOTE_CONNECT, WTS_REMOTE_DISCONNECT, WTS_SESSION_LOCK, WTS_SESSION_UNLOCK,
};
use windows::core::{BOOL, PWSTR};

use super::messages::{MessageThread, Receiver, WindowKind};

#[derive(Clone, Copy, Debug, Default)]
pub struct SystemNotificationSource;

impl SystemEventSource for SystemNotificationSource {
    fn subscribe(&self, handler: Arc<dyn Fn(SystemEvent) + Send + Sync>) -> Subscription {
        let thread = {
            let handler = handler.clone();
            MessageThread::spawn("amai-system", WindowKind::TopLevel, Duration::ZERO, move |window| {
                Some(Watch::new(window, handler))
            })
        };
        if thread.is_none() {
            // 不知道有没有锁屏：宁可不采集。
            tracing::error!("could not watch the system state; treating the screen as locked");
            handler(SystemEvent::ScreenLocked);
        }
        Subscription::new(move || drop(thread))
    }
}

/// 要隔一会儿看一次的状态。
const LOOK: usize = 1;
/// 地址变了之后等它稳定。
const SETTLE: usize = 2;
/// 由网络的回调投递过来：本机地址可能变了。
const ADDRESSES_CHANGED: u32 = WM_APP;

struct Watch {
    handler: Arc<dyn Fn(SystemEvent) + Send + Sync>,
    session: Cell<Session>,
    is_asleep: Cell<bool>,
    has_screensaver: Cell<bool>,
    addresses: RefCell<Option<Vec<IpAddr>>>,
    session_notices: RefCell<Option<SessionNotices>>,
    _power_notices: Option<PowerNotices>,
    _address_notices: Option<AddressNotices>,
}

impl Watch {
    /// 系统不通知屏保的开始与结束，只能隔一会儿问一次。屏保在没有人用时才出现，晚几秒知道没有关系。
    const LOOK_MS: u32 = 5000;
    /// 屏保期间问得勤一些：结束就是用户回来了。
    const SCREENSAVER_LOOK_MS: u32 = 1000;
    /// 换一次网络，地址会接连变好几次。
    const SETTLE_MS: u32 = 1000;

    fn new(window: HWND, handler: Arc<dyn Fn(SystemEvent) + Send + Sync>) -> Self {
        // 先订阅、再查现状：反过来会漏掉两步之间的变化。
        let watch = Self {
            handler,
            session: Cell::new(Session::Open),
            is_asleep: Cell::new(false),
            has_screensaver: Cell::new(false),
            session_notices: RefCell::new(SessionNotices::new(window)),
            _power_notices: PowerNotices::new(window),
            _address_notices: AddressNotices::new(window),
            addresses: RefCell::new(usable_addresses()),
        };
        watch.set_session(Session::now());
        watch.set_screensaver(is_screensaver_running());
        watch.look_again(window);
        watch
    }

    fn send(&self, event: SystemEvent) {
        (self.handler)(event);
    }

    fn set_session(&self, session: Session) {
        let was_open = self.session.replace(session) == Session::Open;
        match (was_open, session == Session::Open) {
            (true, false) => self.send(SystemEvent::ScreenLocked),
            (false, true) => self.send(SystemEvent::ScreenUnlocked),
            _ => {}
        }
    }

    /// 同一次睡眠或唤醒，系统可能通知两遍（登记过的窗口也收得到广播）。
    fn set_asleep(&self, is_asleep: bool) {
        if self.is_asleep.replace(is_asleep) != is_asleep {
            self.send(if is_asleep { SystemEvent::WillSleep } else { SystemEvent::DidWake });
        }
    }

    fn set_screensaver(&self, is_running: bool) {
        if self.has_screensaver.replace(is_running) != is_running {
            self.send(if is_running { SystemEvent::ScreensaverStarted } else { SystemEvent::ScreensaverStopped });
        }
    }

    fn look(&self, window: HWND) {
        let mut notices = self.session_notices.borrow_mut();
        if notices.is_none() {
            *notices = SessionNotices::new(window);
        }
        // 不会有通知告诉我们它恢复了的，自己去看。
        if notices.is_none() || self.session.get() == Session::Away {
            self.set_session(Session::now());
        }
        self.set_screensaver(is_screensaver_running());
        self.look_again(window);
    }

    fn look_again(&self, window: HWND) {
        let wait = if self.has_screensaver.get() { Self::SCREENSAVER_LOOK_MS } else { Self::LOOK_MS };
        // SAFETY: 窗口属于当前线程。允许系统把它与别的定时器合在一起唤醒。
        unsafe { SetCoalescableTimer(Some(window), LOOK, wait, None, wait / 5) };
    }

    /// 只在真的不一样了时送出：系统在地址的寿命、检测状态变化时也通知。
    fn compare_addresses(&self) {
        let addresses = usable_addresses();
        let is_same = addresses.is_some() && *self.addresses.borrow() == addresses;
        self.addresses.replace(addresses);
        if !is_same {
            self.send(SystemEvent::NetworkChanged);
        }
    }
}

impl Receiver for Watch {
    fn receive(&self, window: HWND, message: u32, wide: WPARAM, _long: LPARAM) -> Option<LRESULT> {
        match (message, wide.0) {
            (WM_WTSSESSION_CHANGE, change) => {
                if let Some(session) = Session::after(change as u32) {
                    self.set_session(session);
                }
            }
            (WM_POWERBROADCAST, event) => match event as u32 {
                PBT_APMSUSPEND => self.set_asleep(true),
                PBT_APMRESUMEAUTOMATIC | PBT_APMRESUMESUSPEND => self.set_asleep(false),
                _ => return None,
            },
            (ADDRESSES_CHANGED, _) => {
                // 已经在等的话重新计时。
                // SAFETY: 窗口属于当前线程。
                unsafe { SetTimer(Some(window), SETTLE, Self::SETTLE_MS, None) };
            }
            (WM_TIMER, SETTLE) => {
                // SAFETY: 同上。
                let _ = unsafe { KillTimer(Some(window), SETTLE) };
                self.compare_addresses();
            }
            (WM_TIMER, LOOK) => self.look(window),
            _ => return None,
        }
        Some(LRESULT(1))
    }
}

/// 用户的会话此刻能不能采集。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Session {
    /// 用户正看着的，没有锁。
    Open,
    /// 锁着。解锁时有通知。
    Locked,
    /// 不在任何屏幕上（切换到了别的用户、远程桌面断开），或者读不出来。
    Away,
}

impl Session {
    /// 收到会话变化的通知之后的状态。不影响采集的变化没有。
    fn after(change: u32) -> Option<Self> {
        match change {
            WTS_SESSION_LOCK => Some(Self::Locked),
            WTS_SESSION_UNLOCK => Some(Self::Open),
            WTS_CONSOLE_DISCONNECT | WTS_REMOTE_DISCONNECT => Some(Self::Away),
            // 重新连上时可能还锁着。
            WTS_CONSOLE_CONNECT | WTS_REMOTE_CONNECT => Some(Self::now()),
            _ => None,
        }
    }

    fn now() -> Self {
        // `WTS_SESSIONSTATE_LOCK` 与 `WTS_SESSIONSTATE_UNLOCK`，另外还有"未知"。
        const LOCKED: i32 = 0;
        const UNLOCKED: i32 = 1;
        match query_session() {
            Some((true, UNLOCKED)) => Self::Open,
            Some((true, LOCKED)) => Self::Locked,
            _ => Self::Away,
        }
    }
}

/// 用户正看着这个会话，没有锁。读不出来时为 `false`。
pub(super) fn is_session_open() -> bool {
    Session::now() == Session::Open
}

/// 当前会话是否连着屏幕，以及它的锁定标志。
fn query_session() -> Option<(bool, i32)> {
    let (mut buffer, mut length) = (PWSTR::null(), 0);
    // SAFETY: 输出指针有效；成功时得到一块系统分配的内存，长度够才读，用完释放。其中的用户名没有读出来。
    unsafe {
        WTSQuerySessionInformationW(None, WTS_CURRENT_SESSION, WTSSessionInfoEx, &mut buffer, &mut length).ok()?;
        let info = buffer.0.cast::<WTSINFOEXW>();
        let is_complete = length as usize >= size_of::<WTSINFOEXW>() && (*info).Level == 1;
        let state = is_complete.then(|| {
            let level = &(*info).Data.WTSInfoExLevel1;
            (level.SessionState == WTSActive, level.SessionFlags)
        });
        WTSFreeMemory(buffer.0.cast());
        state
    }
}

fn is_screensaver_running() -> bool {
    let mut is_running = BOOL::default();
    // SAFETY: 这一项写回一个 `BOOL`。
    let asked = unsafe {
        SystemParametersInfoW(
            SPI_GETSCREENSAVERRUNNING,
            0,
            Some((&raw mut is_running).cast()),
            SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS(0),
        )
    };
    asked.is_ok() && is_running.as_bool()
}

/// 能用来与别的设备通信的本机地址。只在一条线路上有效的（没有连上网络时自动分配的、附近设备之间直连用的）不算。
fn usable_addresses() -> Option<Vec<IpAddr>> {
    let mut table = std::ptr::null_mut();
    // SAFETY: 输出指针有效；成功时得到系统分配的一张表，`NumEntries` 是其中的行数，用完释放。
    let mut addresses: Vec<IpAddr> = unsafe {
        if GetUnicastIpAddressTable(AF_UNSPEC, &mut table) != NO_ERROR {
            return None;
        }
        let rows = std::slice::from_raw_parts((&raw const (*table).Table).cast(), (*table).NumEntries as usize);
        let addresses = rows.iter().filter_map(usable_address).collect();
        FreeMibTable(table.cast());
        addresses
    };
    addresses.sort_unstable();
    Some(addresses)
}

fn usable_address(row: &MIB_UNICASTIPADDRESS_ROW) -> Option<IpAddr> {
    // SAFETY: 三种写法都以地址族开头，地址族说明了是哪一种。
    let address = unsafe {
        match row.Address.si_family {
            AF_INET => IpAddr::V4(Ipv4Addr::from(u32::from_be(row.Address.Ipv4.sin_addr.S_un.S_addr))),
            AF_INET6 => IpAddr::V6(Ipv6Addr::from(row.Address.Ipv6.sin6_addr.u.Byte)),
            _ => return None,
        }
    };
    let is_local = match address {
        IpAddr::V4(address) => address.is_loopback() || address.is_link_local(),
        IpAddr::V6(address) => address.is_loopback() || address.is_unicast_link_local(),
    };
    (row.DadState == IpDadStatePreferred && !is_local).then_some(address)
}

// MARK: 登记

/// 锁屏、解锁、切换用户时向窗口发消息。
struct SessionNotices(HWND);

impl SessionNotices {
    /// 刚开机、系统的会话服务还没有启动时会失败，过一会儿再试。
    fn new(window: HWND) -> Option<Self> {
        // SAFETY: 窗口有效，属于当前线程。
        match unsafe { WTSRegisterSessionNotification(window, NOTIFY_FOR_THIS_SESSION) } {
            Ok(()) => Some(Self(window)),
            Err(error) => {
                tracing::warn!(code = error.code().0, "could not watch the lock screen yet");
                None
            }
        }
    }
}

impl Drop for SessionNotices {
    fn drop(&mut self) {
        // SAFETY: 窗口还没有销毁。
        let _ = unsafe { WTSUnRegisterSessionNotification(self.0) };
    }
}

/// 睡眠与唤醒时向窗口发消息。只靠广播不够：屏幕关着、机器仍在低功耗运行的那种睡眠没有广播。
struct PowerNotices(HPOWERNOTIFY);

impl PowerNotices {
    fn new(window: HWND) -> Option<Self> {
        // SAFETY: 窗口有效；登记由 `Drop` 取消。
        unsafe { RegisterSuspendResumeNotification(HANDLE(window.0), DEVICE_NOTIFY_WINDOW_HANDLE) }
            .map(Self)
            .map_err(|error| tracing::error!(code = error.code().0, "could not watch sleep and wake"))
            .ok()
    }
}

impl Drop for PowerNotices {
    fn drop(&mut self) {
        // SAFETY: 由 `new` 得到，只取消一次。
        let _ = unsafe { UnregisterSuspendResumeNotification(self.0) };
    }
}

/// 本机地址变化时向窗口投递 [`ADDRESSES_CHANGED`]。
struct AddressNotices(HANDLE);

impl AddressNotices {
    fn new(window: HWND) -> Option<Self> {
        let mut handle = HANDLE::default();
        // SAFETY: 输出指针有效；回调一直有效，它的参数是窗口句柄，不指向任何内存。
        let status = unsafe {
            NotifyUnicastIpAddressChange(AF_UNSPEC, Some(address_changed), Some(window.0), false.into(), &mut handle)
        };
        if status != NO_ERROR {
            // 少了它只是重连慢一些（等退避到时），不影响采集与保存。
            tracing::error!(code = status.0, "could not watch network changes");
            return None;
        }
        Some(Self(handle))
    }
}

impl Drop for AddressNotices {
    fn drop(&mut self) {
        // SAFETY: 由 `new` 得到，只取消一次；会等正在执行的回调结束，这里不在回调里。
        let _ = unsafe { CancelMibChangeNotify2(self.0) };
    }
}

unsafe extern "system" fn address_changed(
    window: *const c_void,
    _row: *const MIB_UNICASTIPADDRESS_ROW,
    _kind: MIB_NOTIFICATION_TYPE,
) {
    // SAFETY: 窗口已经销毁时投递失败，没有别的影响。
    let _ = unsafe { PostMessageW(Some(HWND(window.cast_mut())), ADDRESSES_CHANGED, WPARAM(0), LPARAM(0)) };
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc::{Receiver as Queue, RecvTimeoutError, channel};

    use windows::Win32::UI::WindowsAndMessaging::{PBT_POWERSETTINGCHANGE, SendMessageW, WTS_SESSION_LOGON};

    use super::*;

    /// 不论测试在什么会话里跑（SSH 的会话没有屏幕），都从没有锁屏开始。
    fn watch() -> (MessageThread, HWND, Queue<SystemEvent>) {
        let (sender, events) = channel();
        let (window, handle) = channel();
        let thread = MessageThread::spawn("test", WindowKind::TopLevel, Duration::ZERO, move |hwnd| {
            window.send(hwnd.0 as usize).unwrap();
            let watch = Watch::new(hwnd, Arc::new(move |event| sender.send(event).unwrap()));
            watch.set_session(Session::Open);
            Some(watch)
        });
        let window = HWND(handle.recv().unwrap() as *mut c_void);
        while events.try_recv().is_ok() {}
        (thread.unwrap(), window, events)
    }

    fn tell(window: HWND, message: u32, wide: u32) {
        // SAFETY: 发给自己的测试窗口。
        unsafe { SendMessageW(window, message, Some(WPARAM(wide as usize)), None) };
    }

    #[test]
    fn the_current_state_is_known_before_subscribing_returns() {
        let (sender, events) = channel();
        let subscription = SystemNotificationSource.subscribe(Arc::new(move |event| sender.send(event).unwrap()));
        // 没有屏幕的会话（SSH）与锁着的一样。
        let expected = (Session::now() != Session::Open).then_some(SystemEvent::ScreenLocked);
        assert_eq!(events.try_recv().ok(), expected);
        drop(subscription);
        // 取消之后不再持有处理函数。
        assert_eq!(events.recv_timeout(Duration::from_secs(5)), Err(RecvTimeoutError::Disconnected));
    }

    #[test]
    fn each_change_is_reported_once_in_order() {
        use SystemEvent::*;
        let (_thread, window, events) = watch();
        for change in [WTS_SESSION_LOCK, WTS_SESSION_LOCK, WTS_SESSION_LOGON, WTS_SESSION_UNLOCK, WTS_SESSION_UNLOCK] {
            tell(window, WM_WTSSESSION_CHANGE, change);
        }
        assert_eq!(events.try_iter().collect::<Vec<_>>(), [ScreenLocked, ScreenUnlocked]);

        // 切换到别的用户：先锁屏，再断开。
        for change in [WTS_SESSION_LOCK, WTS_CONSOLE_DISCONNECT, WTS_SESSION_UNLOCK] {
            tell(window, WM_WTSSESSION_CHANGE, change);
        }
        assert_eq!(events.try_iter().collect::<Vec<_>>(), [ScreenLocked, ScreenUnlocked]);

        // 登记的通知与广播各来一遍；用户唤醒时另有一条。
        for event in [PBT_APMSUSPEND, PBT_APMSUSPEND, PBT_APMRESUMEAUTOMATIC, PBT_APMRESUMESUSPEND] {
            tell(window, WM_POWERBROADCAST, event);
        }
        tell(window, WM_POWERBROADCAST, PBT_POWERSETTINGCHANGE);
        assert_eq!(events.try_iter().collect::<Vec<_>>(), [WillSleep, DidWake]);
    }

    #[test]
    fn a_disconnected_session_is_looked_at_again() {
        let (_thread, window, events) = watch();
        tell(window, WM_WTSSESSION_CHANGE, WTS_CONSOLE_DISCONNECT);
        assert_eq!(events.try_recv(), Ok(SystemEvent::ScreenLocked));
        // 没有"解锁"的通知，由下一次查询发现它恢复了。测试跑在没有屏幕的会话里时，它一直没有恢复。
        tell(window, WM_TIMER, LOOK as u32);
        let expected = if Session::now() == Session::Open { vec![SystemEvent::ScreenUnlocked] } else { vec![] };
        assert_eq!(events.try_iter().collect::<Vec<_>>(), expected);
    }

    #[test]
    fn a_notice_without_a_new_address_is_not_a_network_change() {
        let (_thread, window, events) = watch();
        tell(window, ADDRESSES_CHANGED, 0);
        tell(window, ADDRESSES_CHANGED, 0);
        assert!(events.recv_timeout(Duration::from_millis(1500)).is_err());
    }

    #[test]
    fn a_new_or_missing_address_is_a_network_change() {
        let (sender, events) = channel();
        let thread = MessageThread::spawn("test", WindowKind::TopLevel, Duration::ZERO, move |window| {
            let watch = Watch::new(window, Arc::new(move |event| sender.send(event).unwrap()));
            watch.addresses.borrow_mut().as_mut().unwrap().push(Ipv4Addr::new(192, 0, 2, 7).into());
            address_changed_on(window);
            Some(watch)
        });
        let changes = std::iter::from_fn(|| events.recv_timeout(Duration::from_secs(3)).ok())
            .filter(|event| *event == SystemEvent::NetworkChanged);
        assert_eq!(changes.count(), 1);
        drop(thread);
    }

    fn address_changed_on(window: HWND) {
        // SAFETY: 与系统调用它时一样，只是没有给出是哪个地址。
        unsafe { address_changed(window.0, std::ptr::null(), MIB_NOTIFICATION_TYPE::default()) };
    }

    #[test]
    fn only_addresses_that_reach_other_devices_count() {
        let row = |address: IpAddr| {
            let mut row = MIB_UNICASTIPADDRESS_ROW { DadState: IpDadStatePreferred, ..Default::default() };
            match address {
                IpAddr::V4(address) => {
                    row.Address.Ipv4.sin_family = AF_INET;
                    row.Address.Ipv4.sin_addr.S_un.S_addr = u32::from(address).to_be();
                }
                IpAddr::V6(address) => {
                    row.Address.Ipv6.sin6_family = AF_INET6;
                    row.Address.Ipv6.sin6_addr.u.Byte = address.octets();
                }
            }
            row
        };
        for address in ["192.0.2.7", "100.64.1.2", "2001:db8::1", "fd00::1"] {
            let address = address.parse().unwrap();
            assert_eq!(usable_address(&row(address)), Some(address));
            // 还在检测有没有冲突的地址不能用。
            assert_eq!(
                usable_address(&MIB_UNICASTIPADDRESS_ROW { DadState: Default::default(), ..row(address) }),
                None
            );
        }
        for address in ["127.0.0.1", "169.254.10.20", "::1", "fe80::1"] {
            assert_eq!(usable_address(&row(address.parse().unwrap())), None, "{address}");
        }
        assert_eq!(usable_address(&MIB_UNICASTIPADDRESS_ROW::default()), None);
    }
}
