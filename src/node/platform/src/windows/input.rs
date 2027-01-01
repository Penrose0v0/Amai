//! 输入的次数、鼠标位置与空闲时长。
//!
//! 次数来自 Raw Input。键盘的消息只看它来自哪一类设备，**不取数据**：键值从不进入本进程，也就无从记录。
//! 所以松开、修饰键与按下一样各算一次；触发采集的规则只看次数变了没有。
//!
//! Raw Input 的登记每个进程只有一份，读数的线程也就只有一条，各处共用。没有人读数的时候它自己停下。

use std::ffi::c_void;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use amai_node_core::geometry::Point;
use amai_node_core::platform::{EventCounterSample, EventCounterSource, IdleTimeSource};
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, POINT, WPARAM};
use windows::Win32::System::SystemInformation::{GetTickCount, GetTickCount64};
use windows::Win32::UI::Input::KeyboardAndMouse::{GetLastInputInfo, LASTINPUTINFO};
use windows::Win32::UI::Input::{
    GetRawInputData, GetRegisteredRawInputDevices, HRAWINPUT, RAWINPUT, RAWINPUTDEVICE, RAWINPUTDEVICE_FLAGS,
    RAWINPUTHEADER, RID_HEADER, RID_INPUT, RIDEV_INPUTSINK, RIDEV_REMOVE, RIM_TYPEKEYBOARD, RIM_TYPEMOUSE,
    RegisterRawInputDevices,
};
use windows::Win32::UI::WindowsAndMessaging::{
    GetCursorPos, GetMessageTime, RI_MOUSE_BUTTON_4_DOWN, RI_MOUSE_BUTTON_5_DOWN, RI_MOUSE_HWHEEL,
    RI_MOUSE_LEFT_BUTTON_DOWN, RI_MOUSE_MIDDLE_BUTTON_DOWN, RI_MOUSE_RIGHT_BUTTON_DOWN, RI_MOUSE_WHEEL, SetTimer,
    WM_INPUT, WM_TIMER,
};

use super::messages::{MessageThread, Receiver, WindowKind};
use super::windows::PhysicalPixels;

static INPUT: Input = Input::new();

/// 登录会话里各类输入的累计次数。
#[derive(Clone, Copy, Debug, Default)]
pub struct SystemEventCounterSource;

impl EventCounterSource for SystemEventCounterSource {
    fn sample(&self) -> EventCounterSample {
        INPUT.listen();
        INPUT.counts.note_gestures(last_input_tick());
        EventCounterSample { mouse_location: mouse_location(), ..INPUT.counts.sample() }
    }

    /// 攒一会儿再取的时间，加上线程被调度到的余量。
    fn update_interval(&self) -> f64 {
        0.2
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct SystemIdleTimeSource;

impl IdleTimeSource for SystemIdleTimeSource {
    fn seconds_since_last_input(&self) -> f64 {
        last_input_tick().map_or(0.0, |tick| elapsed_seconds(tick, tick_now()))
    }

    /// 只在一直有人读数、并且这期间按过键时知道。
    fn seconds_since_last_key_down(&self) -> Option<f64> {
        INPUT.is_listening().then(|| INPUT.counts.key_age(tick_now())).flatten()
    }
}

fn mouse_location() -> Option<Point> {
    let _pixels = PhysicalPixels::enter();
    let mut point = POINT::default();
    // SAFETY: 输出指针有效。锁屏时读不到。
    unsafe { GetCursorPos(&mut point) }.ok()?;
    Some(Point::new(point.x.into(), point.y.into()))
}

/// 最近一次输入的时刻：键盘、鼠标、触摸、触控笔都算。
pub(super) fn last_input_tick() -> Option<u32> {
    let mut info = LASTINPUTINFO { cbSize: size_of::<LASTINPUTINFO>() as u32, dwTime: 0 };
    // SAFETY: 结构的大小已经填好。
    unsafe { GetLastInputInfo(&mut info) }.as_bool().then_some(info.dwTime)
}

/// 开机以来的毫秒数，约 49.7 天回绕一次。
pub(super) fn tick_now() -> u32 {
    // SAFETY: 没有前提。
    unsafe { GetTickCount() }
}

/// 从 `tick` 到 `now` 过了几秒。输入可能就发生在读时钟之后。
pub(super) fn elapsed_seconds(tick: u32, now: u32) -> f64 {
    let milliseconds = now.wrapping_sub(tick);
    if is_later(tick, now) { 0.0 } else { f64::from(milliseconds) / 1000.0 }
}

/// `a` 在 `b` 之后。
fn is_later(a: u32, b: u32) -> bool {
    a != b && a.wrapping_sub(b) < 1 << 31
}

// MARK: 次数

struct Counts {
    keys: AtomicU32,
    left: AtomicU32,
    right: AtomicU32,
    other: AtomicU32,
    wheel: AtomicU32,
    /// 见过的最后一条消息的时刻，不管是不是要计数的。
    last_message: AtomicU32,
    /// 最后一次按键的时刻，高位标记有没有。
    last_key: AtomicU64,
    /// 上一次读数时，系统记下的最近一次输入。
    last_seen: AtomicU32,
}

impl Counts {
    const HAS_KEY: u64 = 1 << 32;

    const fn new() -> Self {
        Self {
            keys: AtomicU32::new(0),
            left: AtomicU32::new(0),
            right: AtomicU32::new(0),
            other: AtomicU32::new(0),
            wheel: AtomicU32::new(0),
            last_message: AtomicU32::new(0),
            last_key: AtomicU64::new(0),
            last_seen: AtomicU32::new(0),
        }
    }

    /// 开始收消息。之前的输入不归它管。
    fn start(&self, now: u32) {
        self.last_message.store(now, Ordering::Release);
        self.last_seen.store(now, Ordering::Release);
        self.last_key.store(0, Ordering::Release);
    }

    fn key(&self, time: u32) {
        self.keys.fetch_add(1, Ordering::Relaxed);
        self.last_key.store(Self::HAS_KEY | u64::from(time), Ordering::Release);
        self.last_message.store(time, Ordering::Release);
    }

    fn mouse(&self, buttons: u32, time: u32) {
        let count = |counter: &AtomicU32, mask: u32| {
            if buttons & mask != 0 {
                counter.fetch_add(1, Ordering::Relaxed);
            }
        };
        count(&self.left, RI_MOUSE_LEFT_BUTTON_DOWN);
        count(&self.right, RI_MOUSE_RIGHT_BUTTON_DOWN);
        count(&self.other, RI_MOUSE_MIDDLE_BUTTON_DOWN | RI_MOUSE_BUTTON_4_DOWN | RI_MOUSE_BUTTON_5_DOWN);
        count(&self.wheel, RI_MOUSE_WHEEL | RI_MOUSE_HWHEEL);
        self.last_message.store(time, Ordering::Release);
    }

    /// 触摸、触控笔与精密触摸板的手势不产生 Raw Input，权限更高的窗口在前台时也收不到。系统仍然记下有过输入，
    /// 按滚动算：它们停下来时，屏幕上的内容多半也变了。
    ///
    /// 消息攒一会儿才取，所以比的是上一次读数时看到的输入：到现在还没有对应的消息，就是没有。
    fn note_gestures(&self, latest: Option<u32>) {
        let Some(latest) = latest else { return };
        let seen = self.last_seen.swap(latest, Ordering::AcqRel);
        let message = self.last_message.load(Ordering::Acquire);
        // 换不进去说明恰好有新的消息到了，那一次不用补。
        if is_later(seen, message)
            && self.last_message.compare_exchange(message, seen, Ordering::AcqRel, Ordering::Relaxed).is_ok()
        {
            self.wheel.fetch_add(1, Ordering::Relaxed);
        }
    }

    fn key_age(&self, now: u32) -> Option<f64> {
        let key = self.last_key.load(Ordering::Acquire);
        (key & Self::HAS_KEY != 0).then(|| elapsed_seconds(key as u32, now))
    }

    fn sample(&self) -> EventCounterSample {
        EventCounterSample {
            key_down: self.keys.load(Ordering::Relaxed),
            left_mouse_down: self.left.load(Ordering::Relaxed),
            right_mouse_down: self.right.load(Ordering::Relaxed),
            other_mouse_down: self.other.load(Ordering::Relaxed),
            scroll_wheel: self.wheel.load(Ordering::Relaxed),
            mouse_location: None,
        }
    }
}

// MARK: 收消息

struct Input {
    counts: Counts,
    listening: Mutex<Listening>,
    /// 最近一次有人读数的时刻（毫秒，不回绕）。
    sampled_at: AtomicU64,
}

enum Listening {
    Off,
    On(#[expect(dead_code, reason = "释放时停下")] MessageThread),
    /// 登记不上，到这个时刻之前不再试。
    Failed(u64),
}

impl Input {
    /// 鼠标移动时每秒有上百到几千条消息，攒到一起取。
    const PACE: Duration = Duration::from_millis(100);
    /// 多久检查一次还有没有人读数、登记还在不在。
    const UPKEEP: Duration = Duration::from_secs(5);
    const UNUSED: u64 = 10_000;
    const RETRY: u64 = 30_000;

    const fn new() -> Self {
        Self { counts: Counts::new(), listening: Mutex::new(Listening::Off), sampled_at: AtomicU64::new(0) }
    }

    fn is_listening(&self) -> bool {
        matches!(*self.listening.lock().unwrap_or_else(PoisonError::into_inner), Listening::On(_))
    }

    fn listen(&'static self) {
        let now = milliseconds();
        let mut listening = self.listening.lock().unwrap_or_else(PoisonError::into_inner);
        self.sampled_at.store(now, Ordering::Release);
        match &*listening {
            Listening::On(_) => return,
            Listening::Failed(until) if now < *until => return,
            _ => {}
        }
        self.counts.start(tick_now());
        let started = MessageThread::spawn("amai-input", WindowKind::MessageOnly, Self::PACE, move |window| {
            // SAFETY: 窗口属于当前线程。
            let timer = unsafe { SetTimer(Some(window), 1, Self::UPKEEP.as_millis() as u32, None) };
            (timer != 0 && register(window)).then_some(Listener { input: self, window })
        });
        *listening = match started {
            Some(thread) => Listening::On(thread),
            None => {
                tracing::error!("raw input is not available; captures follow the timer only");
                Listening::Failed(now + Self::RETRY)
            }
        };
    }

    /// 没有人读数了就停下。
    fn stop_if_unused(&self) {
        // 与 `listen` 用同一把锁：否则可能刚有人来读，就把线程停了。
        let mut listening = self.listening.lock().unwrap_or_else(PoisonError::into_inner);
        if milliseconds().saturating_sub(self.sampled_at.load(Ordering::Acquire)) > Self::UNUSED {
            *listening = Listening::Off;
        }
    }
}

fn milliseconds() -> u64 {
    // SAFETY: 没有前提。
    unsafe { GetTickCount64() }
}

struct Listener {
    input: &'static Input,
    window: HWND,
}

impl Receiver for Listener {
    fn receive(&self, window: HWND, message: u32, _wide: WPARAM, long: LPARAM) -> Option<LRESULT> {
        match message {
            WM_INPUT => {
                self.count(HRAWINPUT(long.0 as *mut c_void));
                // 缺省处理负责释放系统为这条消息保留的数据。
                None
            }
            WM_TIMER => {
                // 登记可能被进程里的其他代码换走：窗口框架在启动时也会登记自己的。
                if registered_window() != Some(window) {
                    register(window);
                }
                self.input.stop_if_unused();
                Some(LRESULT(0))
            }
            _ => None,
        }
    }
}

impl Listener {
    fn count(&self, handle: HRAWINPUT) {
        // SAFETY: 没有前提；此刻正在处理的消息的时刻，与系统记下的输入时刻是同一个数。
        let time = unsafe { GetMessageTime() } as u32;
        match device_kind(handle) {
            Some(kind) if kind == RIM_TYPEKEYBOARD.0 => self.input.counts.key(time),
            Some(kind) if kind == RIM_TYPEMOUSE.0 => self.input.counts.mouse(mouse_buttons(handle), time),
            _ => {}
        }
    }
}

impl Drop for Listener {
    fn drop(&mut self) {
        // 已经换成了别的窗口（自己停下之后又有人来读，或者被其他代码换走）时不能动它。
        let _registration = REGISTRATION.lock().unwrap_or_else(PoisonError::into_inner);
        if registered_window() == Some(self.window) {
            set_registration(RIDEV_REMOVE, HWND::default());
        }
    }
}

/// 只取消息头：来自哪一类设备。
fn device_kind(handle: HRAWINPUT) -> Option<u32> {
    let mut header = RAWINPUTHEADER::default();
    let mut size = size_of::<RAWINPUTHEADER>() as u32;
    // SAFETY: 输出缓冲区的大小照实给出。
    let copied = unsafe { GetRawInputData(handle, RID_HEADER, Some((&raw mut header).cast()), &mut size, size) };
    (copied == size_of::<RAWINPUTHEADER>() as u32).then_some(header.dwType)
}

/// 鼠标消息里的按键与滚轮标记。只对鼠标的消息调用。
fn mouse_buttons(handle: HRAWINPUT) -> u32 {
    let mut raw = RAWINPUT::default();
    let mut size = size_of::<RAWINPUT>() as u32;
    let header = size_of::<RAWINPUTHEADER>() as u32;
    // SAFETY: 输出缓冲区的大小照实给出。
    let copied = unsafe { GetRawInputData(handle, RID_INPUT, Some((&raw mut raw).cast()), &mut size, header) };
    if copied == 0 || copied == u32::MAX || raw.header.dwType != RIM_TYPEMOUSE.0 {
        return 0;
    }
    // SAFETY: 类型是鼠标，联合体里就是鼠标的数据。
    unsafe { raw.data.mouse.Anonymous.Anonymous.usButtonFlags.into() }
}

/// 登记与取消要先看再改，不能让两条线程交错。
static REGISTRATION: Mutex<()> = Mutex::new(());

const GENERIC_DESKTOP: u16 = 1;
const MOUSE: u16 = 2;
const KEYBOARD: u16 = 6;

fn register(window: HWND) -> bool {
    let _registration = REGISTRATION.lock().unwrap_or_else(PoisonError::into_inner);
    // 不在前台也收。
    set_registration(RIDEV_INPUTSINK, window)
}

fn set_registration(flags: RAWINPUTDEVICE_FLAGS, window: HWND) -> bool {
    let devices = [MOUSE, KEYBOARD].map(|usage| RAWINPUTDEVICE {
        usUsagePage: GENERIC_DESKTOP,
        usUsage: usage,
        dwFlags: flags,
        hwndTarget: window,
    });
    // SAFETY: 结构的大小照实给出；窗口属于本进程，取消登记时为空。
    let result = unsafe { RegisterRawInputDevices(&devices, size_of::<RAWINPUTDEVICE>() as u32) };
    result.map_err(|error| tracing::warn!(code = error.code().0, "raw input registration failed")).is_ok()
}

/// 本进程的键盘消息现在送给哪个窗口。
fn registered_window() -> Option<HWND> {
    let mut devices = [RAWINPUTDEVICE::default(); 16];
    let mut count = devices.len() as u32;
    // SAFETY: 数组的长度照实给出。
    let copied = unsafe {
        GetRegisteredRawInputDevices(Some(devices.as_mut_ptr()), &mut count, size_of::<RAWINPUTDEVICE>() as u32)
    };
    let devices = devices.get(..copied as usize)?;
    devices
        .iter()
        .find(|device| device.usUsagePage == GENERIC_DESKTOP && device.usUsage == KEYBOARD)
        .map(|device| device.hwndTarget)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn elapsed_time_survives_the_clock_wrapping_around() {
        assert_eq!(elapsed_seconds(1_000, 3_500), 2.5);
        assert_eq!(elapsed_seconds(u32::MAX - 499, 500), 1.0);
        // 输入比读到的时钟还新。
        assert_eq!(elapsed_seconds(3_500, 3_490), 0.0);
        assert_eq!(elapsed_seconds(10, u32::MAX), 0.0);
        assert_eq!(elapsed_seconds(7, 7), 0.0);
    }

    #[test]
    fn mouse_messages_count_presses_and_scrolling_only() {
        let counts = Counts::new();
        counts.mouse(0, 1);
        counts.mouse(RI_MOUSE_LEFT_BUTTON_DOWN, 2);
        // 松开不算。
        counts.mouse(2, 3);
        counts.mouse(RI_MOUSE_RIGHT_BUTTON_DOWN | RI_MOUSE_WHEEL, 4);
        counts.mouse(RI_MOUSE_BUTTON_5_DOWN, 5);
        counts.mouse(RI_MOUSE_HWHEEL, 6);
        let sample = counts.sample();
        assert_eq!((sample.left_mouse_down, sample.right_mouse_down, sample.other_mouse_down), (1, 1, 1));
        assert_eq!((sample.scroll_wheel, sample.key_down), (2, 0));
    }

    #[test]
    fn the_last_key_is_unknown_until_one_is_seen() {
        let counts = Counts::new();
        counts.start(1_000);
        assert_eq!(counts.key_age(2_000), None);
        counts.key(2_500);
        assert_eq!(counts.key_age(4_000), Some(1.5));
        assert_eq!(counts.sample().key_down, 1);
        // 重新开始之后，之前的不能当作一直在看着。
        counts.start(9_000);
        assert_eq!(counts.key_age(9_500), None);
        assert_eq!(counts.sample().key_down, 1);
    }

    #[test]
    fn input_without_messages_counts_as_scrolling_once_per_reading() {
        let counts = Counts::new();
        counts.start(1_000);
        // 有消息的输入：第二次读数时消息已经到了。
        counts.note_gestures(Some(1_200));
        counts.mouse(0, 1_200);
        counts.note_gestures(Some(1_200));
        assert_eq!(counts.sample().scroll_wheel, 0);
        // 触摸：输入的时刻在前进，一直没有消息。
        counts.note_gestures(Some(1_400));
        assert_eq!(counts.sample().scroll_wheel, 0);
        counts.note_gestures(Some(1_600));
        counts.note_gestures(Some(1_800));
        assert_eq!(counts.sample().scroll_wheel, 2);
        // 停下之后不再增加。
        counts.note_gestures(Some(1_800));
        counts.note_gestures(Some(1_800));
        counts.note_gestures(Some(1_800));
        assert_eq!(counts.sample().scroll_wheel, 3);
        counts.note_gestures(None);
        assert_eq!(counts.sample().scroll_wheel, 3);
    }
}
