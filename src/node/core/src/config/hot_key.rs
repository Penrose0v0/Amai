//! 打开聊天面板的全局快捷键。

use amai_contract::node as pb;
use serde::{Deserialize, Serialize};

use crate::instance::{Instance, Os};

const COMMAND: u32 = 0x0100;
const SHIFT: u32 = 0x0200;
const OPTION: u32 = 0x0800;
const CONTROL: u32 = 0x1000;

const SPACE: u32 = 49;

/// macOS 虚拟键码对应的键。只列有名字可写的；其余的写成 `#键码`。
const KEYS: &[(u32, &str)] = &[
    (SPACE, "Space"),
    (0, "A"),
    (1, "S"),
    (2, "D"),
    (3, "F"),
    (4, "H"),
    (5, "G"),
    (6, "Z"),
    (7, "X"),
    (8, "C"),
    (9, "V"),
    (11, "B"),
    (12, "Q"),
    (13, "W"),
    (14, "E"),
    (15, "R"),
    (16, "Y"),
    (17, "T"),
    (18, "1"),
    (19, "2"),
    (20, "3"),
    (21, "4"),
    (22, "6"),
    (23, "5"),
    (25, "9"),
    (26, "7"),
    (28, "8"),
    (29, "0"),
    (31, "O"),
    (32, "U"),
    (34, "I"),
    (35, "P"),
    (37, "L"),
    (38, "J"),
    (40, "K"),
    (45, "N"),
    (46, "M"),
];

/// 一个全局快捷键。
///
/// 字段是 macOS 的虚拟键码与修饰键位掩码：用户的 `config.json` 里存的就是这种写法，Windows 上也沿用。
/// 对外用 [`Self::id`]（注册、比较）与 [`Self::title`]（显示）。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HotKey {
    key_code: u32,
    modifiers: u32,
}

impl HotKey {
    const fn new(modifiers: u32, key_code: u32) -> Self {
        Self { key_code, modifiers }
    }

    /// 没有设置过时的快捷键。正式安装以外的实例用另一个：两个实例同时运行时，后注册的那个会失败。
    pub fn chat_default(instance: &Instance, os: Os) -> Self {
        match os {
            _ if !instance.is_official() => Self::new(CONTROL | OPTION, SPACE),
            Os::MacOs => Self::new(COMMAND | SHIFT, SPACE),
            Os::Windows => Self::new(CONTROL | SHIFT, SPACE),
        }
    }

    /// 设置里可以选的。不提供任意录制：少数几个不与系统冲突的组合足够，也不会误设成常用的按键。
    pub fn presets(os: Os) -> &'static [Self] {
        const MACOS: &[HotKey] = &[
            HotKey::new(COMMAND | SHIFT, SPACE),
            HotKey::new(OPTION | SHIFT, SPACE),
            HotKey::new(CONTROL | OPTION, SPACE),
            HotKey::new(CONTROL | OPTION, 0),
            HotKey::new(CONTROL | OPTION, 14),
            HotKey::new(CONTROL | OPTION, 17),
        ];
        // Alt+Shift 是系统切换输入语言的组合；Ctrl+Alt 等于很多键盘布局的 AltGr，占用 E 会打不出 €；
        // Ctrl+Alt+A 是 QQ 截图的缺省快捷键。
        const WINDOWS: &[HotKey] = &[
            HotKey::new(CONTROL | SHIFT, SPACE),
            HotKey::new(CONTROL | OPTION, SPACE),
            HotKey::new(CONTROL | OPTION, 40),
            HotKey::new(CONTROL | OPTION, 17),
        ];
        match os {
            Os::MacOs => MACOS,
            Os::Windows => WINDOWS,
        }
    }

    /// 可以选的里面写法是 `id` 的那个。
    pub fn preset(id: &str, os: Os) -> Option<Self> {
        Self::presets(os).iter().copied().find(|preset| preset.id() == id)
    }

    /// 稳定的写法，如 `command+shift+space`。两个平台相同；修饰键按固定的顺序。
    pub fn id(&self) -> String {
        let modifiers = [(COMMAND, "command"), (CONTROL, "control"), (OPTION, "option"), (SHIFT, "shift")];
        self.join(&modifiers, "+").to_ascii_lowercase()
    }

    /// 按平台习惯显示的写法：`⌘⇧Space`、`Ctrl+Shift+Space`。
    pub fn title(&self, os: Os) -> String {
        match os {
            Os::MacOs => self.join(&[(CONTROL, "⌃"), (OPTION, "⌥"), (SHIFT, "⇧"), (COMMAND, "⌘")], ""),
            Os::Windows => self.join(&[(COMMAND, "Win"), (CONTROL, "Ctrl"), (OPTION, "Alt"), (SHIFT, "Shift")], "+"),
        }
    }

    pub fn to_message(&self, os: Os) -> pb::HotKey {
        pb::HotKey { id: self.id(), title: self.title(os), ..Default::default() }
    }

    fn join(&self, names: &[(u32, &str)], separator: &str) -> String {
        let key = KEYS
            .iter()
            .find(|(code, _)| *code == self.key_code)
            .map_or_else(|| format!("#{}", self.key_code), |(_, name)| (*name).to_owned());
        let held = names.iter().filter(|(mask, _)| self.modifiers & mask != 0).map(|(_, name)| *name);
        held.chain([key.as_str()]).collect::<Vec<_>>().join(separator)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stored_form_is_the_one_already_in_configuration_files() {
        let hot_key: HotKey = serde_json::from_str(r#"{"keyCode": 49, "modifiers": 768}"#).unwrap();
        assert_eq!(hot_key, HotKey::chat_default(&Instance::official(), Os::MacOs));
        assert_eq!(serde_json::to_string(&hot_key).unwrap(), r#"{"keyCode":49,"modifiers":768}"#);
    }

    #[test]
    fn every_platform_has_its_own_defaults_and_titles() {
        let official = |os| HotKey::chat_default(&Instance::official(), os);
        assert_eq!(official(Os::MacOs).title(Os::MacOs), "⇧⌘Space");
        assert_eq!(official(Os::MacOs).id(), "command+shift+space");
        assert_eq!(official(Os::Windows).title(Os::Windows), "Ctrl+Shift+Space");
        assert_eq!(official(Os::Windows).id(), "control+shift+space");
        for os in [Os::MacOs, Os::Windows] {
            let dev = HotKey::chat_default(&Instance::dev(), os);
            assert_ne!(dev, official(os));
            assert_eq!(dev.id(), "control+option+space");
            assert_eq!(HotKey::chat_default(&Instance::test("x").unwrap(), os), dev);
        }
        assert_eq!(HotKey::chat_default(&Instance::dev(), Os::MacOs).title(Os::MacOs), "⌃⌥Space");
        assert_eq!(HotKey::chat_default(&Instance::dev(), Os::Windows).title(Os::Windows), "Ctrl+Alt+Space");
    }

    #[test]
    fn presets_are_distinct_and_found_by_their_id() {
        for os in [Os::MacOs, Os::Windows] {
            let presets = HotKey::presets(os);
            for (index, preset) in presets.iter().enumerate() {
                assert_eq!(HotKey::preset(&preset.id(), os), Some(*preset));
                assert!(!presets[..index].contains(preset));
                assert!(!preset.id().contains('#') && !preset.title(os).contains('#'));
            }
            for instance in [Instance::official(), Instance::dev()] {
                assert!(presets.contains(&HotKey::chat_default(&instance, os)));
            }
        }
        assert_eq!(HotKey::preset("command+shift+space", Os::Windows), None);
        assert_eq!(HotKey::preset("command+q", Os::MacOs), None);
    }

    #[test]
    fn keys_without_a_name_stay_distinguishable() {
        assert_eq!(HotKey::new(CONTROL, 111).title(Os::MacOs), "⌃#111");
        assert_eq!(HotKey::new(CONTROL, 111).id(), "control+#111");
        assert_eq!(HotKey::new(CONTROL | OPTION, 40).id(), "control+option+k");
    }
}
