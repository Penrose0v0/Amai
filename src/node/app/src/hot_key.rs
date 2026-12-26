//! 打开助手的全局快捷键：把核心给出的写法（`command+shift+space`）换成系统的键码，登记到系统里。
//!
//! 有哪些可以选、缺省是哪一个由核心决定（`amai_node_core::config::HotKey`）。登记在主线程上进行，按下时的回调也在主线程上。

#[cfg(target_os = "macos")]
#[path = "hot_key/macos.rs"]
mod system;
#[cfg(windows)]
#[path = "hot_key/windows.rs"]
mod system;

pub use system::HotKeys;

/// 一个组合。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Combination {
    pub modifiers: Modifiers,
    /// 系统的虚拟键码。
    pub key: u32,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Modifiers {
    /// macOS 的 ⌘，Windows 的 Windows 键。
    pub command: bool,
    pub control: bool,
    /// macOS 的 ⌥，Windows 的 Alt。
    pub option: bool,
    pub shift: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum HotKeyError {
    /// 被其他应用（或系统）占用。
    #[error("the hot key is taken")]
    Taken,
    /// 不认识的写法，或者这个键盘上没有这个键。
    #[error("not a hot key this system can register")]
    Unknown,
    /// 系统给出的错误码。
    #[error("the system refused to register the hot key ({0})")]
    Refused(i32),
}

impl Combination {
    /// 从 `HotKey.id` 还原。修饰键之间没有次序。
    pub fn parse(id: &str) -> Option<Self> {
        let (modifiers, key) = id.rsplit_once('+')?;
        let mut held = Modifiers::default();
        for name in modifiers.split('+') {
            *match name {
                "command" => &mut held.command,
                "control" => &mut held.control,
                "option" => &mut held.option,
                "shift" => &mut held.shift,
                _ => return None,
            } = true;
        }
        Some(Self { modifiers: held, key: key_code(key)? })
    }
}

/// macOS 的键码说的是键的位置：第 n 个字符是美式键盘上键码为 n 的键（`_` 是别的键）。没有名字的写成 `#键码`，
/// 用户在配置文件里手写的组合会是这样。
#[cfg(target_os = "macos")]
fn key_code(name: &str) -> Option<u32> {
    const KEYS: &str = "asdfhgzxcv_bqweryt123465_97_80_ou_ip_lj_k____nm";
    const SPACE: u32 = 49;
    if name == "space" {
        return Some(SPACE);
    }
    if let Some(code) = name.strip_prefix('#') {
        return code.parse().ok();
    }
    let [key] = name.as_bytes() else { return None };
    if !key.is_ascii_alphanumeric() {
        return None;
    }
    KEYS.bytes().position(|candidate| candidate == *key).and_then(|code| code.try_into().ok())
}

/// Windows 的虚拟键码：字母与数字就是它们的大写 ASCII，随键盘布局变化。
#[cfg(windows)]
fn key_code(name: &str) -> Option<u32> {
    const VK_SPACE: u32 = 0x20;
    match name.as_bytes() {
        b"space" => Some(VK_SPACE),
        [key] if key.is_ascii_alphanumeric() => Some(key.to_ascii_uppercase().into()),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use amai_node_core::config::HotKey;
    use amai_node_core::instance::Os;

    use super::*;

    #[test]
    fn every_preset_can_be_registered() {
        let mut seen = Vec::new();
        for preset in HotKey::presets(Os::CURRENT) {
            let combination = Combination::parse(&preset.id()).unwrap();
            assert!(!seen.contains(&combination));
            seen.push(combination);
        }
    }

    #[test]
    fn unknown_keys_are_refused() {
        for id in ["", "a", "+a", "command+", "hyper+a", "command+f13", "command++a"] {
            assert_eq!(Combination::parse(id), None, "{id:?}");
        }
    }

    /// 键码与配置文件里存的一致：核心按键码给出写法，这里再还原。
    #[cfg(target_os = "macos")]
    #[test]
    fn key_codes_survive_the_round_trip_through_the_written_form() {
        for code in 0..60 {
            let stored = serde_json::json!({ "keyCode": code, "modifiers": 0x1A00 });
            let hot_key: HotKey = serde_json::from_value(stored).unwrap();
            let modifiers = Modifiers { control: true, option: true, shift: true, command: false };
            assert_eq!(
                Combination::parse(&hot_key.id()),
                Some(Combination { modifiers, key: code }),
                "{}",
                hot_key.id()
            );
        }
    }

    #[cfg(windows)]
    #[test]
    fn letters_are_named_by_the_layout() {
        let key = |id| Combination::parse(id).map(|combination| combination.key);
        assert_eq!(key("control+option+k"), Some(0x4B));
        assert_eq!(key("control+shift+space"), Some(0x20));
        // 从 macOS 带来的键码在这里没有意义。
        assert_eq!(key("control+#111"), None);
    }
}
