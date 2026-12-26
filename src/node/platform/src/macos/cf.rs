//! Core Foundation 的取值。系统给的字典里什么类型都可能有：只在类型确实对上时给出结果。

use objc2_core_foundation::{CFDictionary, CFNumber, CFRetained, CFString, CFType, ConcreteType};

/// 以字符串为键的字典里的一项。没有这一项、或类型不符时为 `None`。
pub(super) fn entry<T: ConcreteType>(dictionary: &CFDictionary, key: &CFString) -> Option<CFRetained<T>> {
    // SAFETY: 系统返回的字典都以 CF 对象为键和值；值的具体类型由下面的 `downcast` 检查。
    let dictionary = unsafe { dictionary.cast_unchecked::<CFString, CFType>() };
    dictionary.get(key)?.downcast::<T>().ok()
}

pub(super) fn integer(dictionary: &CFDictionary, key: &CFString) -> Option<i64> {
    entry::<CFNumber>(dictionary, key)?.as_i64()
}

pub(super) fn string(dictionary: &CFDictionary, key: &CFString) -> Option<String> {
    Some(entry::<CFString>(dictionary, key)?.to_string())
}
