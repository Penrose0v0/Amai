//! macOS 的输入法（Text Input Sources）。按键需要辅助功能权限，算在执行检查的终端头上。

use std::ffi::c_void;

use objc2_core_foundation::{CFArray, CFBoolean, CFDictionary, CFRetained, CFString, CFType};

use super::{Key, Language};
use crate::demo::check::{Check, system};

/// 输入法的标识。
#[derive(Clone)]
pub(super) struct Method(String);

pub(super) async fn current(check: &Check) -> Option<Method> {
    // SAFETY: 主线程上调用；按"复制"的约定返回，由我们释放。
    check.on_main(|_| unsafe { id_of(&CFRetained::from_raw(TISCopyCurrentKeyboardInputSource()?)) }).await.map(Method)
}

/// 用户已经在系统设置里加上的那一个。简体拼音，与日文的罗马字输入。
pub(super) async fn enabled(check: &Check, language: Language) -> Option<Method> {
    let id = match language {
        Language::Chinese => "com.apple.inputmethod.SCIM.ITABC",
        Language::Japanese => "com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese",
    };
    check.on_main(move |_| find(id).is_some().then(|| Method(id.into()))).await
}

pub(super) async fn activate(check: &Check, method: Method) -> bool {
    // SAFETY: 主线程上调用，输入法在调用期间有效。
    check.on_main(move |_| find(&method.0).is_some_and(|source| unsafe { TISSelectInputSource(&source) } == 0)).await
}

/// 选中之后就在组字的状态。
pub(super) fn turn_on(_: Language) {}

pub(super) fn press(key: Key) {
    system::press_key(match key {
        // 键码是键的位置，两种输入法都按美式键盘的字母排列。
        Key::Letter(letter) => match letter {
            b'a' => 0,
            b's' => 1,
            b'h' => 4,
            b'g' => 5,
            b'c' => 8,
            b'e' => 14,
            b'o' => 31,
            b'i' => 34,
            b'n' => 45,
            _ => panic!("no key for {letter}"),
        },
        Key::Return => 36,
        Key::Space => 49,
        Key::Escape => 53,
    });
}

/// 已经启用的里面标识是 `id` 的那个。
fn find(id: &str) -> Option<CFRetained<CFType>> {
    // SAFETY: 键与值的类型与系统头文件一致；返回的数组由我们释放，里面是输入法。
    unsafe {
        let wanted = [kTISPropertyInputSourceIsEnabled];
        let filter = CFDictionary::<CFString, CFType>::from_slices(&wanted, &[CFBoolean::new(true).as_ref()]);
        let sources = CFRetained::from_raw(TISCreateInputSourceList(filter.as_opaque(), false)?);
        let sources: &CFArray<CFType> = sources.cast_unchecked();
        sources.iter().find(|source| id_of(source).as_deref() == Some(id))
    }
}

fn id_of(source: &CFType) -> Option<String> {
    // SAFETY: 这一项是字符串，归输入法所有。
    unsafe { TISGetInputSourceProperty(source, kTISPropertyInputSourceID).cast::<CFString>().as_ref() }
        .map(ToString::to_string)
}

type InputSource = std::ptr::NonNull<CFType>;

#[link(name = "Carbon", kind = "framework")]
unsafe extern "C" {
    static kTISPropertyInputSourceID: &'static CFString;
    static kTISPropertyInputSourceIsEnabled: &'static CFString;
    fn TISCopyCurrentKeyboardInputSource() -> Option<InputSource>;
    fn TISCreateInputSourceList(properties: &CFDictionary, include_all: bool) -> Option<std::ptr::NonNull<CFArray>>;
    fn TISGetInputSourceProperty(source: &CFType, key: &CFString) -> *const c_void;
    fn TISSelectInputSource(source: &CFType) -> i32;
}
