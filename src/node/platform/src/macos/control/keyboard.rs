//! 键盘布局与输入法。
//!
//! 合成的按键会先经过当前的输入法，中文、日文输入法会把它们当作拼写：输入期间换成 ASCII 键盘，之后换回来。
//! 这些系统接口只能在主线程上用。

use std::ffi::c_void;
use std::ptr::NonNull;
use std::thread::sleep;
use std::time::Duration;

use amai_node_core::platform::InputError;
use objc2::rc::autoreleasepool;
use objc2_core_foundation::{CFData, CFRetained, CFString, CFType};

use crate::macos::main_loop;

/// 应用按顺序处理事件，换回来太早，最后几个字会落进输入法。
const SETTLE: Duration = Duration::from_millis(150);
/// 主线程忙着的时候最多等这么久。
const LIMIT: Duration = Duration::from_secs(3);

/// 输入期间换成 ASCII 键盘；释放时换回来。
pub(super) struct AsciiKeyboard(Option<InputSource>);

struct InputSource(CFRetained<CFType>);

// SAFETY: 输入法对象本身不可变，引用计数是线程安全的；用到它的系统函数都在主线程上调用。
unsafe impl Send for InputSource {}

impl AsciiKeyboard {
    /// 当前已经是普通的键盘布局时什么也不做。换不了时不能输入：会变成拼写。
    pub fn select() -> Result<Self, InputError> {
        let switched = main_loop::run(LIMIT, |_| {
            autoreleasepool(|_| {
                let current = copied(system::TISCopyCurrentKeyboardInputSource)?;
                if is_plain_layout(&current) {
                    return Some(None);
                }
                let ascii = copied(system::TISCopyCurrentASCIICapableKeyboardLayoutInputSource)?;
                select(&ascii).then_some(Some(current))
            })
        });
        let replaced = switched.flatten().ok_or(InputError::Failed)?;
        if replaced.is_some() {
            sleep(SETTLE);
        }
        Ok(Self(replaced))
    }
}

impl Drop for AsciiKeyboard {
    fn drop(&mut self) {
        let Some(previous) = self.0.take() else { return };
        sleep(SETTLE);
        if main_loop::run(LIMIT, move |_| autoreleasepool(|_| select(&previous))) != Some(true) {
            tracing::warn!(target: "device_control", "the input method could not be restored");
        }
    }
}

/// 一个字符在 ASCII 键盘布局的哪个键上，要不要按着 Shift。键盘上没有时为 `None`。
pub fn layout_key(character: char) -> Result<Option<(u16, bool)>, InputError> {
    let found = main_loop::run(LIMIT, move |_| {
        autoreleasepool(|_| {
            let layout = copied(system::TISCopyCurrentASCIICapableKeyboardLayoutInputSource)?;
            // SAFETY: 系统提供的常量。
            let data = property::<CFData>(&layout, unsafe { system::kTISPropertyUnicodeKeyLayoutData })?;
            let keys = [false, true].into_iter().flat_map(|shift| (0..128).map(move |code| (code, shift)));
            Some(keys.into_iter().find(|(code, shift)| translate(&data, *code, *shift) == Some(character)))
        })
    });
    found.flatten().ok_or(InputError::Failed)
}

fn copied(copy: unsafe extern "C-unwind" fn() -> Option<NonNull<CFType>>) -> Option<InputSource> {
    // SAFETY: 在主线程上（只从 `main_loop::run` 里调用）；名字里带 Copy 的函数把引用交给调用方。
    unsafe { copy().map(|source| InputSource(CFRetained::from_raw(source))) }
}

fn select(source: &InputSource) -> bool {
    // SAFETY: 在主线程上；`source` 是输入法。
    unsafe { system::TISSelectInputSource(&source.0) == 0 }
}

fn is_plain_layout(source: &InputSource) -> bool {
    // SAFETY: 系统提供的常量。
    let (kind, layout) = unsafe { (system::kTISPropertyInputSourceType, system::kTISTypeKeyboardLayout) };
    property::<CFString>(source, kind).is_some_and(|kind| *kind == *layout)
}

fn property<T: objc2_core_foundation::ConcreteType>(source: &InputSource, key: &CFString) -> Option<CFRetained<T>> {
    // SAFETY: 在主线程上；返回的值由输入法持有，这里多留一份引用。
    let value = unsafe {
        let value = NonNull::new(system::TISGetInputSourceProperty(&source.0, key).cast::<CFType>())?;
        CFRetained::retain(value)
    };
    value.downcast::<T>().ok()
}

/// 按下这个键得到的一个字符。得到不止一个、或什么也没有时为 `None`。
fn translate(layout: &CFData, code: u16, shift: bool) -> Option<char> {
    const KEY_DOWN: u16 = 0;
    const NO_DEAD_KEYS: u32 = 1;
    /// `shiftKey >> 8`。
    const SHIFT: u32 = 2;
    let (mut dead, mut length, mut characters) = (0, 0, [0u16; 4]);
    // SAFETY: `layout` 是系统给出的键盘布局，内容在调用期间不变；输出的指针都可写，长度相符。
    let status = unsafe {
        system::UCKeyTranslate(
            layout.byte_ptr().cast(),
            code,
            KEY_DOWN,
            if shift { SHIFT } else { 0 },
            system::LMGetKbdType().into(),
            NO_DEAD_KEYS,
            &raw mut dead,
            characters.len(),
            &raw mut length,
            characters.as_mut_ptr(),
        )
    };
    if status != 0 {
        return None;
    }
    let text = String::from_utf16(characters.get(..length)?).ok()?;
    let mut characters = text.chars();
    characters.next().filter(|_| characters.next().is_none())
}

#[allow(non_snake_case, non_upper_case_globals, reason = "系统的名称")]
mod system {
    use super::*;

    #[link(name = "Carbon", kind = "framework")]
    unsafe extern "C-unwind" {
        pub static kTISPropertyInputSourceType: &'static CFString;
        pub static kTISPropertyUnicodeKeyLayoutData: &'static CFString;
        pub static kTISTypeKeyboardLayout: &'static CFString;

        pub fn TISCopyCurrentKeyboardInputSource() -> Option<NonNull<CFType>>;
        pub fn TISCopyCurrentASCIICapableKeyboardLayoutInputSource() -> Option<NonNull<CFType>>;
        pub fn TISSelectInputSource(source: &CFType) -> i32;
        pub fn TISGetInputSourceProperty(source: &CFType, key: &CFString) -> *mut c_void;
        pub fn LMGetKbdType() -> u8;
        pub fn UCKeyTranslate(
            layout: *const c_void,
            code: u16,
            action: u16,
            modifiers: u32,
            keyboard: u32,
            options: u32,
            dead_keys: *mut u32,
            capacity: usize,
            length: *mut usize,
            characters: *mut u16,
        ) -> i32;
    }
}
