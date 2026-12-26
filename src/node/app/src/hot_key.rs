//! 打开助手的全局快捷键：可选的组合与它们的写法。登记到系统在各平台的 `hot_key` 里。
//!
//! 不提供任意录制：少数几个不与系统冲突的组合足够，也不会误设成常用按键。

use amai_contract::node as pb;

/// 一个可选的组合。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HotKeyPreset {
    /// 保存与比较用的写法。
    pub id: &'static str,
    /// 按平台习惯显示的写法。
    pub title: &'static str,
    /// macOS 是 Carbon 的键码与修饰键，配置文件里存的就是这两个数；Windows 是虚拟键码与 `HOT_KEY_MODIFIERS`。
    pub key_code: u32,
    pub modifiers: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum HotKeyError {
    /// 被其他应用（或系统）占用。
    #[error("the hot key is taken by another app")]
    Taken,
    #[error("not one of the presets")]
    Unknown,
    /// 系统给出的错误码。
    #[error("the system refused to register the hot key ({0})")]
    Refused(i32),
}

#[cfg(not(windows))]
mod presets {
    use super::HotKeyPreset;

    const COMMAND: u32 = 1 << 8;
    const SHIFT: u32 = 1 << 9;
    const OPTION: u32 = 1 << 11;
    const CONTROL: u32 = 1 << 12;

    const fn preset(id: &'static str, title: &'static str, key_code: u32, modifiers: u32) -> HotKeyPreset {
        HotKeyPreset { id, title, key_code, modifiers }
    }

    pub const ALL: [HotKeyPreset; 6] = [
        preset("command+shift+space", "⇧⌘Space", 49, COMMAND | SHIFT),
        preset("option+shift+space", "⌥⇧Space", 49, OPTION | SHIFT),
        preset("control+option+space", "⌃⌥Space", 49, CONTROL | OPTION),
        preset("control+option+a", "⌃⌥A", 0, CONTROL | OPTION),
        preset("control+option+e", "⌃⌥E", 14, CONTROL | OPTION),
        preset("control+option+t", "⌃⌥T", 17, CONTROL | OPTION),
    ];
}

/// Windows 上避开了 `Ctrl+Alt+E`（许多欧洲键盘布局的 €）与归输入法切换用的 `Win+Space`。
#[cfg(windows)]
mod presets {
    use super::HotKeyPreset;

    const ALT: u32 = 1;
    const CONTROL: u32 = 2;
    const SHIFT: u32 = 4;
    const SPACE: u32 = 0x20;

    const fn preset(id: &'static str, title: &'static str, key_code: u32, modifiers: u32) -> HotKeyPreset {
        HotKeyPreset { id, title, key_code, modifiers }
    }

    pub const ALL: [HotKeyPreset; 6] = [
        preset("ctrl+shift+space", "Ctrl+Shift+Space", SPACE, CONTROL | SHIFT),
        preset("alt+shift+space", "Alt+Shift+Space", SPACE, ALT | SHIFT),
        preset("ctrl+alt+space", "Ctrl+Alt+Space", SPACE, CONTROL | ALT),
        preset("ctrl+alt+a", "Ctrl+Alt+A", b'A' as u32, CONTROL | ALT),
        preset("ctrl+alt+k", "Ctrl+Alt+K", b'K' as u32, CONTROL | ALT),
        preset("ctrl+alt+t", "Ctrl+Alt+T", b'T' as u32, CONTROL | ALT),
    ];
}

impl HotKeyPreset {
    pub const ALL: [Self; 6] = presets::ALL;

    /// 没有选过时用的组合。开发变体用另一个，与正式安装同时运行时不抢同一个快捷键。
    pub const fn default_for(development: bool) -> &'static Self {
        const ALL: &[HotKeyPreset; 6] = &HotKeyPreset::ALL;
        if development { &ALL[2] } else { &ALL[0] }
    }

    pub fn find(id: &str) -> Option<&'static Self> {
        const ALL: &[HotKeyPreset; 6] = &HotKeyPreset::ALL;
        ALL.iter().find(|preset| preset.id == id)
    }

    /// 配置文件里存的键码与修饰键对应的组合。
    pub fn from_codes(key_code: u32, modifiers: u32) -> Option<&'static Self> {
        const ALL: &[HotKeyPreset; 6] = &HotKeyPreset::ALL;
        ALL.iter().find(|preset| (preset.key_code, preset.modifiers) == (key_code, modifiers))
    }

    pub fn message(&self) -> pb::HotKey {
        pb::HotKey { id: self.id.into(), title: self.title.into(), ..Default::default() }
    }
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;

    use super::*;

    #[test]
    fn presets_are_distinct_and_can_be_found_again() {
        let ids: BTreeSet<_> = HotKeyPreset::ALL.iter().map(|preset| preset.id).collect();
        let titles: BTreeSet<_> = HotKeyPreset::ALL.iter().map(|preset| preset.title).collect();
        assert_eq!((ids.len(), titles.len()), (6, 6));
        for preset in &HotKeyPreset::ALL {
            assert_eq!(HotKeyPreset::find(preset.id), Some(preset));
            assert_eq!(HotKeyPreset::from_codes(preset.key_code, preset.modifiers), Some(preset));
        }
        assert_eq!(HotKeyPreset::find("command+q"), None);
        assert_ne!(HotKeyPreset::default_for(true), HotKeyPreset::default_for(false));
    }
}
