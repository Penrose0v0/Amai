//! 偏好：用户偏好系统（`defaults`）里指定的一个域。

use std::io;

use objc2_core_foundation::{
    CFArray, CFBoolean, CFNumber, CFPreferencesCopyValue, CFPreferencesSetValue, CFPreferencesSynchronize, CFRetained,
    CFString, CFType, kCFPreferencesAnyHost, kCFPreferencesCurrentUser,
};

/// 一项偏好的值。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Preference {
    Boolean(bool),
    Integer(i64),
    Text(String),
    List(Vec<String>),
}

/// 一个应用的偏好域，与 `UserDefaults.standard` 在那个应用里读写的是同一份。
///
/// 只看这个域自己的内容，不查全局域：系统的语言列表（`AppleLanguages`）总是存在，混进来就分不出"跟随系统"。
/// 用域名直接访问，而不是 `NSUserDefaults(suiteName:)`：后者不接受进程自己的 bundle id。
#[derive(Debug)]
pub struct DefaultsPreferences {
    domain: String,
}

impl DefaultsPreferences {
    /// `domain` 是应用的 bundle id。
    pub fn new(domain: impl Into<String>) -> Self {
        Self { domain: domain.into() }
    }

    /// 没有这一项、或者是别的类型（日期、数据、混合的数组）时为 `None`。
    pub fn get(&self, key: &str) -> Option<Preference> {
        // SAFETY: 读取系统提供的常量。
        let (user, host) = unsafe { (kCFPreferencesCurrentUser, kCFPreferencesAnyHost) };
        let value = CFPreferencesCopyValue(&CFString::from_str(key), &CFString::from_str(&self.domain), user, host)?;
        if let Some(flag) = value.downcast_ref::<CFBoolean>() {
            return Some(Preference::Boolean(flag.as_bool()));
        }
        if let Some(number) = value.downcast_ref::<CFNumber>() {
            return number.as_i64().map(Preference::Integer);
        }
        if let Some(text) = value.downcast_ref::<CFString>() {
            return Some(Preference::Text(text.to_string()));
        }
        strings(&value).map(Preference::List)
    }

    pub fn set(&self, key: &str, value: Preference) -> io::Result<()> {
        match value {
            Preference::Boolean(flag) => self.write(key, Some(CFBoolean::new(flag))),
            Preference::Integer(number) => self.write(key, Some(&*CFNumber::new_i64(number))),
            Preference::Text(text) => self.write(key, Some(&*CFString::from_str(&text))),
            Preference::List(items) => {
                let items: Vec<_> = items.iter().map(|item| CFString::from_str(item)).collect();
                self.write(key, Some(CFArray::from_retained_objects(&items).as_opaque()))
            }
        }
    }

    pub fn remove(&self, key: &str) -> io::Result<()> {
        self.write(key, None)
    }

    fn write(&self, key: &str, value: Option<&CFType>) -> io::Result<()> {
        let domain = CFString::from_str(&self.domain);
        // SAFETY: 读取系统提供的常量。
        let (user, host) = unsafe { (kCFPreferencesCurrentUser, kCFPreferencesAnyHost) };
        // SAFETY: 值是偏好系统接受的类型（布尔、整数、字符串、字符串数组），或为空表示删除。
        unsafe { CFPreferencesSetValue(&CFString::from_str(key), value, &domain, user, host) };
        // 交给系统之后才返回：偏好里有"采集开着还是暂停"，写完就退出时不能丢。
        if CFPreferencesSynchronize(&domain, user, host) {
            Ok(())
        } else {
            Err(io::Error::other("the preferences could not be written"))
        }
    }
}

/// 全部由字符串组成的数组。
fn strings(value: &CFType) -> Option<Vec<String>> {
    let array = value.downcast_ref::<CFArray>()?;
    // SAFETY: 属性列表里的数组只含 CF 对象；每一项的具体类型在下面检查。
    let array = unsafe { array.cast_unchecked::<CFType>() };
    array.iter().map(|item: CFRetained<CFType>| Some(item.downcast::<CFString>().ok()?.to_string())).collect()
}
