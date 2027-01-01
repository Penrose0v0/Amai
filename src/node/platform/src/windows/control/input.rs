//! 合成鼠标与键盘的输入（`SendInput`）。
//!
//! 系统对权限更高的窗口不出声地丢掉合成的输入，`SendInput` 照样说做成了：发之前先看目标是谁。

use std::ffi::c_void;
use std::thread::sleep;
use std::time::{Duration, Instant};

use amai_node_core::control::keys::{KeyStroke, TypingStep};
use amai_node_core::geometry::Point;
use amai_node_core::platform::{InputError, InputPoster, MouseButton};
use windows::Win32::Foundation::{HWND, POINT};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    GetAsyncKeyState, INPUT, INPUT_0, INPUT_KEYBOARD, INPUT_MOUSE, KEYBD_EVENT_FLAGS, KEYBDINPUT, KEYEVENTF_KEYUP,
    KEYEVENTF_UNICODE, MOUSE_EVENT_FLAGS, MOUSEEVENTF_ABSOLUTE, MOUSEEVENTF_HWHEEL, MOUSEEVENTF_LEFTDOWN,
    MOUSEEVENTF_LEFTUP, MOUSEEVENTF_MOVE, MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_VIRTUALDESK,
    MOUSEEVENTF_WHEEL, MOUSEINPUT, SendInput, VK_CONTROL, VK_LWIN, VK_MENU, VK_RWIN, VK_SHIFT,
};
use windows::Win32::UI::WindowsAndMessaging::{
    GA_ROOT, GA_ROOTOWNER, GetAncestor, GetCursorPos, GetSystemMetrics, SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN,
    SM_SWAPBUTTON, SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN, SPI_GETWHEELSCROLLCHARS, SPI_GETWHEELSCROLLLINES,
    SYSTEM_PARAMETERS_INFO_ACTION, SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS, SystemParametersInfoW, WHEEL_DELTA,
    WindowFromPoint,
};

use super::keyboard::{self, ClosedInputMethod, KeyPress};
use crate::windows::focus::Focus;
use crate::windows::process::is_more_privileged;
use crate::windows::windows::{PhysicalPixels, creator_of, window_process};

/// 指针移到位置之后、按下之前，留给应用反应的时间（悬停效果、窗口归属）。
const HOVER: Duration = Duration::from_millis(40);
const HOLD: Duration = Duration::from_millis(25);
const BETWEEN: Duration = Duration::from_millis(60);
/// 滚轮的两格之间。
const NOTCH: Duration = Duration::from_millis(10);
/// 两段文字之间的间隔。再快，有的应用会丢字。
const TYPING: Duration = Duration::from_millis(12);

#[derive(Clone, Copy, Debug, Default)]
pub struct SystemInputPoster;

impl InputPoster for SystemInputPoster {
    fn click(&self, at: Point, button: MouseButton, count: u32) -> Result<(), InputError> {
        let _pixels = PhysicalPixels::enter();
        let at = pixel(at);
        wait_for_modifiers()?;
        move_to(at)?;
        // 用户换了左右键时，系统把合成的也换过来：先换回去。
        // SAFETY: 没有前提。
        let is_swapped = unsafe { GetSystemMetrics(SM_SWAPBUTTON) } != 0;
        let (down, up) = if (button == MouseButton::Right) != is_swapped {
            (MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP)
        } else {
            (MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP)
        };
        for _ in 0..count.max(1) {
            send(&[mouse(down, 0, 0, 0)])?;
            sleep(HOLD);
            release(&[mouse(up, 0, 0, 0)]);
            sleep(BETWEEN);
        }
        Ok(())
    }

    fn scroll(&self, at: Point, right: i32, down: i32) -> Result<(), InputError> {
        let _pixels = PhysicalPixels::enter();
        wait_for_modifiers()?;
        move_to(pixel(at))?;
        // 竖着的正数是向上，横着的是向右。
        let wheels = [
            (MOUSEEVENTF_WHEEL, SPI_GETWHEELSCROLLLINES, down.saturating_neg()),
            (MOUSEEVENTF_HWHEEL, SPI_GETWHEELSCROLLCHARS, right),
        ];
        for (kind, setting, lines) in wheels {
            let delta = WHEEL_DELTA.cast_signed() * lines.signum();
            for _ in 0..notches(lines.unsigned_abs(), lines_per_notch(setting)) {
                send(&[mouse(kind, 0, 0, delta)])?;
                sleep(NOTCH);
            }
        }
        sleep(BETWEEN);
        Ok(())
    }

    fn type_text(&self, into: u32, steps: &[TypingStep], may_continue: &dyn Fn() -> bool) -> Result<(), InputError> {
        let front = keyboard_window(into)?;
        wait_for_modifiers()?;
        let _method = ClosedInputMethod::of(front);
        for (index, step) in steps.iter().enumerate() {
            // 第一步之前没有做成的，是什么也没有输入。
            let stopped = |error| if index == 0 { error } else { InputError::Interrupted };
            if !may_continue() {
                return Err(InputError::Interrupted);
            }
            keyboard_window(into).map_err(stopped)?;
            let events = match step {
                TypingStep::Text(text) => text_events(text),
                TypingStep::Key(key) => key_events(&[], keyboard::named(*key)),
            };
            send(&events).map_err(stopped)?;
            sleep(TYPING);
        }
        Ok(())
    }

    fn press(&self, into: u32, stroke: &KeyStroke) -> Result<(), InputError> {
        let front = keyboard_window(into)?;
        let (held, key) = keyboard::resolve(stroke, front).ok_or(InputError::NoSuchKey)?;
        wait_for_modifiers()?;
        let _method = ClosedInputMethod::of(front);
        let sent = send(&key_events(&held, key));
        if sent.is_err() {
            // 只进去了一部分：按下的都松开。
            release(&held.iter().rev().chain([&key]).map(|key| key_event(*key, true)).collect::<Vec<_>>());
        }
        sent
    }
}

// MARK: 目标

/// 自己的窗口不点：批准的按钮在里面。一个窗口的内容可以来自别的进程（网页），所以连同最外层的与它的主人一起看。
fn check_target(at: POINT) -> Result<(), InputError> {
    // SAFETY: 没有前提；坐标与当前线程一样是物理像素。让鼠标穿过的窗口不算。
    let hit = unsafe { WindowFromPoint(at) };
    // SAFETY: 句柄可以无效，那时得到空的。
    let around = unsafe { [hit, GetAncestor(hit, GA_ROOT), GetAncestor(hit, GA_ROOTOWNER)] };
    judge(around.map(creator_of), std::process::id(), is_more_privileged)
}

/// `owners`：会收到点击的窗口、它最外层的窗口、最外层窗口的主人各属于哪个进程，0 是查不到。
fn judge(owners: [u32; 3], own: u32, is_privileged: impl Fn(u32) -> bool) -> Result<(), InputError> {
    if owners.iter().any(|pid| *pid == own || *pid == 0) {
        return Err(InputError::OwnWindow);
    }
    // 前两个收得到消息；主人只说明它是谁开的。
    if owners[..2].iter().any(|pid| is_privileged(*pid)) { Err(InputError::MorePrivileged) } else { Ok(()) }
}

/// 收得到按键的窗口。开始菜单、搜索框与任务切换不算前台应用，键盘在那里时不能输入。
fn keyboard_window(into: u32) -> Result<HWND, InputError> {
    let front = Focus::now().ok_or(InputError::Elsewhere)?.front;
    if window_process(front) != into {
        return Err(InputError::Elsewhere);
    }
    if is_more_privileged(into) { Err(InputError::MorePrivileged) } else { Ok(front) }
}

/// 合成的输入与真的键盘共用一份状态：用户按着 Ctrl 时，点击会变成 Ctrl+点击，字会变成快捷键。等他松开。
fn wait_for_modifiers() -> Result<(), InputError> {
    const PATIENCE: Duration = Duration::from_secs(1);
    let started = Instant::now();
    loop {
        // SAFETY: 没有前提。最高位表示此刻按着。
        let is_held = |key: i32| unsafe { GetAsyncKeyState(key) } < 0;
        if ![VK_SHIFT, VK_CONTROL, VK_MENU, VK_LWIN, VK_RWIN].iter().any(|key| is_held(key.0.into())) {
            return Ok(());
        }
        if started.elapsed() > PATIENCE {
            return Err(InputError::ModifierHeld);
        }
        sleep(Duration::from_millis(20));
    }
}

// MARK: 鼠标

fn pixel(at: Point) -> POINT {
    POINT { x: at.x.floor() as i32, y: at.y.floor() as i32 }
}

/// 移过去，确认到了、而且那里的窗口可以点。
fn move_to(at: POINT) -> Result<(), InputError> {
    check_target(at)?;
    let (x, y) = desktop().normalized(at);
    send(&[mouse(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK, x, y, 0)])?;
    sleep(HOVER);
    let mut now = POINT::default();
    // SAFETY: 输出指针有效。
    let is_known = unsafe { GetCursorPos(&mut now) }.is_ok();
    // 用户这时动了鼠标，或者某个程序把它关在自己的窗口里：按下去就点到别处了。
    if !is_known || (now.x - at.x).abs() > 1 || (now.y - at.y).abs() > 1 {
        return Err(InputError::Failed);
    }
    // 移过去可能引出新的窗口。
    check_target(now)
}

/// 全部显示器合在一起的范围（物理像素）。
struct VirtualDesktop {
    left: i32,
    top: i32,
    width: i32,
    height: i32,
}

fn desktop() -> VirtualDesktop {
    // SAFETY: 没有前提。
    let metric = |index| unsafe { GetSystemMetrics(index) };
    VirtualDesktop {
        left: metric(SM_XVIRTUALSCREEN),
        top: metric(SM_YVIRTUALSCREEN),
        width: metric(SM_CXVIRTUALSCREEN),
        height: metric(SM_CYVIRTUALSCREEN),
    }
}

impl VirtualDesktop {
    /// 系统用 0–65535 表示整个范围，换算回像素时舍去小数。取像素的正中间，舍入误差不会让它差一个像素。
    fn normalized(&self, at: POINT) -> (i32, i32) {
        let scale = |value: i32, origin: i32, length: i32| {
            let doubled = i64::from(value - origin) * 2 + 1;
            let normalized = doubled * 65536 / (i64::from(length.max(1)) * 2);
            normalized.clamp(0, 65535) as i32
        };
        (scale(at.x, self.left, self.width), scale(at.y, self.top, self.height))
    }
}

/// 滚轮的一格滚几行。按页滚动（最大值）时一格算一页，要滚多少行就不准了。
fn lines_per_notch(setting: SYSTEM_PARAMETERS_INFO_ACTION) -> u32 {
    const DEFAULT: u32 = 3;
    let mut lines = DEFAULT;
    // SAFETY: 这两项写回一个 `u32`。
    let read = unsafe {
        SystemParametersInfoW(
            setting,
            0,
            Some((&raw mut lines).cast::<c_void>()),
            SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS::default(),
        )
    };
    if read.is_ok() && lines != 0 { lines } else { DEFAULT }
}

/// 要滚几格。不发不足一格的：老的程序不理会。
fn notches(lines: u32, per_notch: u32) -> u32 {
    lines.div_ceil(per_notch.max(1))
}

fn mouse(flags: MOUSE_EVENT_FLAGS, x: i32, y: i32, delta: i32) -> INPUT {
    let event = MOUSEINPUT { dx: x, dy: y, mouseData: delta.cast_unsigned(), dwFlags: flags, ..Default::default() };
    INPUT { r#type: INPUT_MOUSE, Anonymous: INPUT_0 { mi: event } }
}

// MARK: 键盘

/// 文字不经过键盘布局，直接带着字符。
fn text_events(text: &str) -> Vec<INPUT> {
    let event = |unit: u16, flags: KEYBD_EVENT_FLAGS| {
        let event = KEYBDINPUT { wScan: unit, dwFlags: KEYEVENTF_UNICODE | flags, ..Default::default() };
        INPUT { r#type: INPUT_KEYBOARD, Anonymous: INPUT_0 { ki: event } }
    };
    text.encode_utf16().flat_map(|unit| [event(unit, KEYBD_EVENT_FLAGS(0)), event(unit, KEYEVENTF_KEYUP)]).collect()
}

/// 修饰键依次按下，最后松开。
fn key_events(held: &[KeyPress], key: KeyPress) -> Vec<INPUT> {
    let down = held.iter().chain([&key]).map(|key| key_event(*key, false));
    let up = held.iter().chain([&key]).rev().map(|key| key_event(*key, true));
    down.chain(up).collect()
}

fn key_event(key: KeyPress, is_up: bool) -> INPUT {
    let up = if is_up { KEYEVENTF_KEYUP } else { KEYBD_EVENT_FLAGS(0) };
    let event = KEYBDINPUT { wVk: key.key, wScan: key.scan, dwFlags: key.flags() | up, ..Default::default() };
    INPUT { r#type: INPUT_KEYBOARD, Anonymous: INPUT_0 { ki: event } }
}

// MARK: 发出

/// 一次交给系统的，中间不会插进用户的输入。
fn send(events: &[INPUT]) -> Result<(), InputError> {
    // SAFETY: 结构的大小照实给出。
    let sent = unsafe { SendInput(events, size_of::<INPUT>() as i32) };
    if sent as usize == events.len() { Ok(()) } else { Err(InputError::Failed) }
}

/// 松开按下的。别的程序可以暂时挡住输入，多试几次。
fn release(events: &[INPUT]) {
    for _ in 0..20 {
        if send(events).is_ok() {
            return;
        }
        sleep(Duration::from_millis(50));
    }
    tracing::error!(target: "device_control", "a key or button may still be pressed");
}

/// 不发出任何输入。
#[cfg(test)]
mod tests {
    use windows::Win32::UI::Input::KeyboardAndMouse::{VK_DELETE, VK_S};

    use super::*;

    /// 系统的换算：`left + value * width / 65536`，舍去小数。
    fn back(value: i32, origin: i32, length: i32) -> i32 {
        origin + (i64::from(value) * i64::from(length) / 65536) as i32
    }

    #[test]
    fn every_pixel_of_every_display_can_be_reached() {
        // 单个显示器；左边、上面还有别的显示器；很宽的组合。
        for (left, top, width, height) in
            [(0, 0, 1920, 1080), (-2560, -300, 6400, 2460), (0, -2160, 11520, 4320), (0, 0, 3840, 2160)]
        {
            let desktop = VirtualDesktop { left, top, width, height };
            for x in left..left + width {
                let y = top + (x - left) % height;
                let (across, down) = desktop.normalized(POINT { x, y });
                assert_eq!((back(across, left, width), back(down, top, height)), (x, y), "{width}×{height}");
                // 换算回来时四舍五入也还是它。
                let rounded = (i64::from(across) * i64::from(width) + 32767) / 65536;
                assert_eq!(rounded as i32 + left, x);
            }
        }
    }

    #[test]
    fn our_own_windows_and_unknown_ones_are_not_clicked() {
        const OWN: u32 = 10;
        let judge = |owners| judge(owners, OWN, |pid| pid == 99);
        assert_eq!(judge([1, 1, 1]), Ok(()));
        // 自己窗口里的网页属于别的进程；下拉菜单是另一个窗口，主人是自己。
        for owners in [[OWN, OWN, OWN], [5, OWN, OWN], [5, 5, OWN], [0, 0, 0], [5, 0, 0]] {
            assert_eq!(judge(owners), Err(InputError::OwnWindow), "{owners:?}");
        }
        assert_eq!(judge([99, 99, 99]), Err(InputError::MorePrivileged));
        assert_eq!(judge([1, 99, 99]), Err(InputError::MorePrivileged));
        // 权限更高的程序开的普通窗口点得到。
        assert_eq!(judge([1, 1, 99]), Ok(()));
        // 屏幕之外没有窗口：查不到就不点。
        let nowhere = Point::new(-900_000.0, -900_000.0);
        assert_eq!(SystemInputPoster.click(nowhere, MouseButton::Left, 1), Err(InputError::OwnWindow));
        assert_eq!(SystemInputPoster.scroll(nowhere, 0, 1), Err(InputError::OwnWindow));
    }

    #[test]
    fn lines_become_whole_notches() {
        assert_eq!([notches(0, 3), notches(1, 3), notches(3, 3), notches(4, 3), notches(100, 1)], [0, 1, 1, 2, 100]);
        assert_eq!(notches(9, u32::MAX), 1);
    }

    fn described(events: &[INPUT]) -> Vec<(u16, u16, bool)> {
        // SAFETY: 都是键盘的。
        let event = |event: &INPUT| unsafe { event.Anonymous.ki };
        events
            .iter()
            .map(event)
            .map(|event| (event.wVk.0, event.wScan, event.dwFlags.contains(KEYEVENTF_KEYUP)))
            .collect()
    }

    #[test]
    fn text_carries_its_characters_and_keys_are_released_in_reverse() {
        let units: Vec<u16> = "a👋".encode_utf16().collect();
        let expected: Vec<_> = units.iter().flat_map(|unit| [(0, *unit, false), (0, *unit, true)]).collect();
        assert_eq!(described(&text_events("a👋")), expected);

        let key = |key| KeyPress { key, scan: 0 };
        let events = described(&key_events(&[key(VK_CONTROL), key(VK_SHIFT)], key(VK_S)));
        let (control, shift, s) = (VK_CONTROL.0, VK_SHIFT.0, VK_S.0);
        let order: Vec<_> = events.iter().map(|(key, _, is_up)| (*key, *is_up)).collect();
        assert_eq!(order, [(control, false), (shift, false), (s, false), (s, true), (shift, true), (control, true)]);
        assert_eq!(described(&key_events(&[], key(VK_DELETE))).len(), 2);
    }
}
