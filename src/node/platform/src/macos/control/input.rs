//! 合成鼠标与键盘的事件（需要辅助功能权限）。
//!
//! 事件来自自己的状态源并写明修饰键：用户这时按着的键不会混进去。一套动作的事件先全部建好再发，不会按下了却没有松开。

use std::thread::sleep;
use std::time::Duration;

use amai_node_core::control::keys::{Key, KeyStroke, Modifiers, NamedKey, TypingStep};
use amai_node_core::geometry::Point;
use amai_node_core::platform::{InputError, InputPoster, MouseButton};
use objc2::rc::autoreleasepool;
use objc2_app_kit::NSWindow;
use objc2_core_foundation::{CFRetained, CGPoint};
use objc2_core_graphics::{
    CGDisplayBounds, CGEvent, CGEventField, CGEventFlags, CGEventSource, CGEventSourceStateID, CGEventTapLocation,
    CGEventType, CGMainDisplayID, CGMouseButton, CGScrollEventUnit,
};
use objc2_foundation::NSPoint;

use super::keyboard::{AsciiKeyboard, layout_key};
use crate::macos::{main_loop, windows::owner_of};

/// 指针移到位置之后、按下之前，留给应用反应的时间（悬停效果、窗口归属）。
const HOVER: Duration = Duration::from_millis(40);
const HOLD: Duration = Duration::from_millis(25);
const BETWEEN: Duration = Duration::from_millis(60);
/// 两段文字之间的间隔。再快，有的应用会丢字。
const TYPING: Duration = Duration::from_millis(12);

#[derive(Clone, Copy, Debug, Default)]
pub struct SystemInputPoster;

impl InputPoster for SystemInputPoster {
    fn click(&self, at: Point, button: MouseButton, count: u32) -> Result<(), InputError> {
        autoreleasepool(|_| {
            let (button, down, up) = match button {
                MouseButton::Left => (CGMouseButton::Left, CGEventType::LeftMouseDown, CGEventType::LeftMouseUp),
                MouseButton::Right => (CGMouseButton::Right, CGEventType::RightMouseDown, CGEventType::RightMouseUp),
            };
            let source = source()?;
            let moved = moved(&source, at)?;
            let mut events = Vec::new();
            for number in 1..=count.max(1) {
                for (kind, pause) in [(down, HOLD), (up, BETWEEN)] {
                    let event = mouse(&source, kind, at, button)?;
                    CGEvent::set_integer_value_field(Some(&event), CGEventField::MouseEventClickState, number.into());
                    events.push((event, pause));
                }
            }
            post([(moved, HOVER)]);
            check_target(at)?;
            post(events);
            Ok(())
        })
    }

    fn scroll(&self, at: Point, right: i32, down: i32) -> Result<(), InputError> {
        autoreleasepool(|_| {
            let source = source()?;
            let moved = moved(&source, at)?;
            // 系统的正数是向上、向左。
            let wheel = CGEvent::new_scroll_wheel_event2(
                Some(&source),
                CGScrollEventUnit::Line,
                2,
                down.saturating_neg(),
                right.saturating_neg(),
                0,
            )
            .ok_or(InputError::Failed)?;
            CGEvent::set_location(Some(&wheel), point(at));
            CGEvent::set_flags(Some(&wheel), CGEventFlags::empty());
            post([(moved, HOVER)]);
            check_target(at)?;
            post([(wheel, BETWEEN)]);
            Ok(())
        })
    }

    fn type_text(&self, _: u32, steps: &[TypingStep], may_continue: &dyn Fn() -> bool) -> Result<(), InputError> {
        let source = source()?;
        let _keyboard = AsciiKeyboard::select()?;
        for step in steps {
            if !may_continue() {
                return Err(InputError::Interrupted);
            }
            autoreleasepool(|_| {
                let events = match step {
                    TypingStep::Text(text) => text_events(&source, text)?,
                    TypingStep::Key(key) => key_events(&source, key_code(*key), Modifiers::default())?,
                };
                post(events);
                sleep(TYPING);
                Ok(())
            })?;
        }
        Ok(())
    }

    fn press(&self, _: u32, stroke: &KeyStroke) -> Result<(), InputError> {
        let mut modifiers = stroke.modifiers;
        let code = match stroke.key {
            Key::Named(key) => key_code(key),
            Key::Character(character) => {
                let (code, shift) = layout_key(character)?.ok_or(InputError::NoSuchKey)?;
                modifiers.shift |= shift;
                code
            }
        };
        autoreleasepool(|_| {
            let events = key_events(&*source()?, code, modifiers)?;
            let _keyboard = AsciiKeyboard::select()?;
            post(events);
            Ok(())
        })
    }
}

/// 问系统这时按下鼠标会按到谁，它知道哪些窗口让鼠标穿过。
fn check_target(at: Point) -> Result<(), InputError> {
    const LIMIT: Duration = Duration::from_secs(3);
    let hit = main_loop::run(LIMIT, move |main| {
        // AppKit 的原点在主屏左下。
        let height = CGDisplayBounds(CGMainDisplayID()).size.height;
        let at = NSPoint::new(at.x, height - at.y);
        NSWindow::windowNumberAtPoint_belowWindowWithWindowNumber(at, 0, main)
    });
    let owner = hit.and_then(|window| owner_of(u32::try_from(window).ok()?));
    if owner.is_some_and(|pid| pid != std::process::id()) { Ok(()) } else { Err(InputError::OwnWindow) }
}

type Event = CFRetained<CGEvent>;

fn source() -> Result<CFRetained<CGEventSource>, InputError> {
    CGEventSource::new(CGEventSourceStateID::Private).ok_or(InputError::Failed)
}

fn point(at: Point) -> CGPoint {
    CGPoint::new(at.x, at.y)
}

fn moved(source: &CGEventSource, at: Point) -> Result<Event, InputError> {
    mouse(source, CGEventType::MouseMoved, at, CGMouseButton::Left)
}

fn mouse(source: &CGEventSource, kind: CGEventType, at: Point, button: CGMouseButton) -> Result<Event, InputError> {
    let event = CGEvent::new_mouse_event(Some(source), kind, point(at), button).ok_or(InputError::Failed)?;
    CGEvent::set_flags(Some(&event), CGEventFlags::empty());
    Ok(event)
}

/// 每个事件连同发出之后的停顿。
fn post(events: impl IntoIterator<Item = (Event, Duration)>) {
    for (event, pause) in events {
        CGEvent::post(CGEventTapLocation::HIDEventTap, Some(&event));
        if !pause.is_zero() {
            sleep(pause);
        }
    }
}

fn text_events(source: &CGEventSource, text: &str) -> Result<Vec<(Event, Duration)>, InputError> {
    let units: Vec<u16> = text.encode_utf16().collect();
    [true, false]
        .into_iter()
        .map(|is_down| {
            let event = CGEvent::new_keyboard_event(Some(source), 0, is_down).ok_or(InputError::Failed)?;
            // SAFETY: 指针与长度来自同一个数组，系统复制它的内容。
            unsafe { CGEvent::keyboard_set_unicode_string(Some(&event), units.len() as _, units.as_ptr()) };
            CGEvent::set_flags(Some(&event), CGEventFlags::empty());
            Ok((event, Duration::ZERO))
        })
        .collect()
}

/// 修饰键本身也要有按下与松开：⌘Tab 这类快捷键看的是它们。
fn key_events(source: &CGEventSource, code: u16, modifiers: Modifiers) -> Result<Vec<(Event, Duration)>, InputError> {
    let held: Vec<(CGEventFlags, u16)> = [
        (modifiers.control, CGEventFlags::MaskControl, 59),
        (modifiers.alt, CGEventFlags::MaskAlternate, 58),
        (modifiers.shift, CGEventFlags::MaskShift, 56),
        (modifiers.command, CGEventFlags::MaskCommand, 55),
    ]
    .into_iter()
    .filter_map(|(is_held, flag, code)| is_held.then_some((flag, code)))
    .collect();

    let mut events = Vec::new();
    let mut add = |code: u16, is_down: bool, flags: CGEventFlags| {
        let event = CGEvent::new_keyboard_event(Some(source), code, is_down).ok_or(InputError::Failed)?;
        // 方向键、功能键自带的标志由系统按键码填好，这里只加不减。
        CGEvent::set_flags(Some(&event), CGEvent::flags(Some(&event)) | flags);
        events.push((event, Duration::ZERO));
        Ok(())
    };
    let mut flags = CGEventFlags::empty();
    for (flag, code) in &held {
        flags |= *flag;
        add(*code, true, flags)?;
    }
    add(code, true, flags)?;
    add(code, false, flags)?;
    for (flag, code) in held.iter().rev() {
        flags &= !*flag;
        add(*code, false, flags)?;
    }
    Ok(events)
}

/// 键码（`kVK_*`）与键盘布局无关。
fn key_code(key: NamedKey) -> u16 {
    const FUNCTION: [u16; 12] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111];
    match key {
        NamedKey::Return => 36,
        NamedKey::Tab => 48,
        NamedKey::Space => 49,
        NamedKey::Escape => 53,
        NamedKey::Backspace | NamedKey::Delete => 51,
        NamedKey::ForwardDelete => 117,
        NamedKey::Left => 123,
        NamedKey::Right => 124,
        NamedKey::Down => 125,
        NamedKey::Up => 126,
        NamedKey::Home => 115,
        NamedKey::End => 119,
        NamedKey::PageUp => 116,
        NamedKey::PageDown => 121,
        NamedKey::Function(number) => FUNCTION[usize::from(number.clamp(1, 12)) - 1],
    }
}

/// 只建立事件，不发出去。
#[cfg(test)]
mod tests {
    use super::*;

    fn described(events: Vec<(Event, Duration)>) -> Vec<(i64, bool, CGEventFlags)> {
        let describe = |event: &Event| {
            let code = CGEvent::integer_value_field(Some(event), CGEventField::KeyboardEventKeycode);
            let ours = CGEventFlags::MaskControl
                | CGEventFlags::MaskAlternate
                | CGEventFlags::MaskShift
                | CGEventFlags::MaskCommand;
            let is_up = CGEvent::r#type(Some(event)) == CGEventType::KeyUp;
            (code, !is_up, CGEvent::flags(Some(event)) & ours)
        };
        events.iter().map(|(event, _)| describe(event)).collect()
    }

    #[test]
    fn modifiers_are_pressed_and_released_around_the_key() {
        let modifiers = Modifiers { shift: true, command: true, ..Modifiers::default() };
        let events = described(key_events(&source().unwrap(), key_code(NamedKey::Left), modifiers).unwrap());
        let (none, shift) = (CGEventFlags::empty(), CGEventFlags::MaskShift);
        let both = shift | CGEventFlags::MaskCommand;
        // 修饰键的事件是"标志变了"，不分按下与松开。
        let codes: Vec<_> = events.iter().map(|(code, _, flags)| (*code, *flags)).collect();
        assert_eq!(codes, [(56, shift), (55, both), (123, both), (123, both), (55, shift), (56, none)]);
        assert_eq!((events[2].1, events[3].1), (true, false));
    }

    #[test]
    fn text_is_carried_whole_and_without_modifiers() {
        let events = text_events(&source().unwrap(), "你好👋").unwrap();
        assert_eq!(events.len(), 2);
        for (event, _) in &events {
            let (mut length, mut units) = (0, [0u16; 20]);
            // SAFETY: 两个指针都可写，长度相符。
            unsafe { CGEvent::keyboard_get_unicode_string(Some(event), 20, &raw mut length, units.as_mut_ptr()) };
            assert_eq!(String::from_utf16(&units[..length as usize]).unwrap(), "你好👋");
            assert_eq!(CGEvent::flags(Some(event)), CGEventFlags::empty());
        }
    }
}
