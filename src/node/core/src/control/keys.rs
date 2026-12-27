//! 按键的写法，与要输入的文字怎样拆开。键码由各平台的适配层对应。

use unicode_segmentation::UnicodeSegmentation;

/// 按住的修饰键。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Modifiers {
    pub control: bool,
    /// macOS 的 Option。
    pub alt: bool,
    pub shift: bool,
    /// macOS 的 ⌘，Windows 的 Windows 键。
    pub command: bool,
}

/// 位置固定、不随键盘布局变的键。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NamedKey {
    Return,
    Tab,
    Space,
    Escape,
    Backspace,
    /// 键盘上标着 delete 的那个：macOS 上向前删（与退格相同），Windows 上向后删。
    Delete,
    ForwardDelete,
    Left,
    Right,
    Down,
    Up,
    Home,
    End,
    PageUp,
    PageDown,
    /// F1–F12。
    Function(u8),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Key {
    Named(NamedKey),
    /// 在哪个键上由键盘布局决定。
    Character(char),
}

/// 一次按键或组合键，如 `cmd+s`、`return`、`shift+tab`。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct KeyStroke {
    pub modifiers: Modifiers,
    pub key: Key,
}

impl KeyStroke {
    /// 不分大小写。看不懂时为 `None`。
    pub fn parse(text: &str) -> Option<Self> {
        let text = text.to_lowercase();
        let mut parts: Vec<&str> = text.split('+').map(str::trim).collect();
        // `cmd++`、`+`：最后一个键就是加号。
        if parts.ends_with(&["", ""]) {
            parts.truncate(parts.len() - 2);
            parts.push("+");
        }
        let last = parts.pop().filter(|last| !last.is_empty())?;
        let mut modifiers = Modifiers::default();
        for part in parts {
            match part {
                "ctrl" | "control" => modifiers.control = true,
                "alt" | "option" | "opt" => modifiers.alt = true,
                "shift" => modifiers.shift = true,
                "cmd" | "command" | "meta" | "super" | "win" | "windows" => modifiers.command = true,
                _ => return None,
            }
        }
        let name: String = last.chars().filter(|character| !matches!(character, '_' | '-' | ' ')).collect();
        let mut characters = last.chars();
        let key = match (NamedKey::parse(&name), characters.next(), characters.next()) {
            (Some(named), ..) => Key::Named(named),
            (None, Some(character), None) => Key::Character(character),
            _ => return None,
        };
        Some(Self { modifiers, key })
    }
}

impl NamedKey {
    fn parse(name: &str) -> Option<Self> {
        Some(match name {
            "return" | "enter" => Self::Return,
            "tab" => Self::Tab,
            "space" => Self::Space,
            "escape" | "esc" => Self::Escape,
            "backspace" => Self::Backspace,
            "delete" => Self::Delete,
            "forwarddelete" | "del" => Self::ForwardDelete,
            "left" | "arrowleft" | "leftarrow" => Self::Left,
            "right" | "arrowright" | "rightarrow" => Self::Right,
            "down" | "arrowdown" | "downarrow" => Self::Down,
            "up" | "arrowup" | "uparrow" => Self::Up,
            "home" => Self::Home,
            "end" => Self::End,
            "pageup" => Self::PageUp,
            "pagedown" => Self::PageDown,
            _ => {
                let number: u8 = name.strip_prefix('f')?.parse().ok()?;
                return (1..=12).contains(&number).then_some(Self::Function(number));
            }
        })
    }
}

/// 要输入的文字拆成的一步。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TypingStep {
    Text(String),
    /// 换行与制表用键盘上的键：多数输入框不把字符当作它们。
    Key(NamedKey),
}

impl TypingStep {
    /// 一步里最多这么多 UTF-16 单元：macOS 的一个事件放不下更长的，两步之间也才有机会停下来。
    const CHUNK: usize = 20;

    pub fn steps(text: &str) -> Vec<Self> {
        let mut steps = Vec::new();
        let mut current = String::new();
        let mut units = 0;
        let flush = |steps: &mut Vec<Self>, current: &mut String| {
            if !current.is_empty() {
                steps.push(Self::Text(std::mem::take(current)));
            }
        };
        // 不把一个字符（表情、带声调的字母）拆到两步里。
        for grapheme in text.graphemes(true) {
            let key = match grapheme {
                "\n" | "\r\n" | "\r" => Some(NamedKey::Return),
                "\t" => Some(NamedKey::Tab),
                _ => None,
            };
            let length = grapheme.encode_utf16().count();
            if key.is_some() || units + length > Self::CHUNK {
                flush(&mut steps, &mut current);
                units = 0;
            }
            match key {
                Some(key) => steps.push(Self::Key(key)),
                None => {
                    current.push_str(grapheme);
                    units += length;
                }
            }
        }
        flush(&mut steps, &mut current);
        steps
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const NONE: Modifiers = Modifiers { control: false, alt: false, shift: false, command: false };
    const COMMAND: Modifiers = Modifiers { command: true, ..NONE };

    #[test]
    fn combinations_are_understood() {
        use Key::{Character, Named};
        let cases = [
            ("return", NONE, Named(NamedKey::Return)),
            ("Cmd+S", COMMAND, Character('s')),
            ("cmd + shift + 4", Modifiers { shift: true, ..COMMAND }, Character('4')),
            ("shift+tab", Modifiers { shift: true, ..NONE }, Named(NamedKey::Tab)),
            ("ctrl+alt+Page_Down", Modifiers { control: true, alt: true, ..NONE }, Named(NamedKey::PageDown)),
            ("command++", COMMAND, Character('+')),
            ("+", NONE, Character('+')),
            ("-", NONE, Character('-')),
            ("option+arrow-left", Modifiers { alt: true, ..NONE }, Named(NamedKey::Left)),
            ("meta+/", COMMAND, Character('/')),
            ("win+e", COMMAND, Character('e')),
            ("F5", NONE, Named(NamedKey::Function(5))),
            ("f12", NONE, Named(NamedKey::Function(12))),
            ("f", NONE, Character('f')),
            ("delete", NONE, Named(NamedKey::Delete)),
        ];
        for (text, modifiers, key) in cases {
            assert_eq!(KeyStroke::parse(text), Some(KeyStroke { modifiers, key }), "{text}");
        }
    }

    #[test]
    fn what_is_not_a_key_is_refused() {
        for text in ["", "cmd+", "cmd", "hyper+a", "cmd+save", "a+b", "++a", "cmd+s+shift", "f0", "f13", "f+1", "f+5"] {
            assert_eq!(KeyStroke::parse(text), None, "{text}");
        }
    }

    #[test]
    fn typing_is_split_into_short_pieces_and_line_breaks_are_keys() {
        use TypingStep::{Key, Text};
        let text = |text: &str| Text(text.into());
        assert_eq!(TypingStep::steps(""), []);
        assert_eq!(
            TypingStep::steps("a\tb\r\nc\n"),
            [text("a"), Key(NamedKey::Tab), text("b"), Key(NamedKey::Return), text("c"), Key(NamedKey::Return)]
        );
        let long = "x".repeat(45);
        assert_eq!(TypingStep::steps(&long), [text(&long[..20]), text(&long[..20]), text(&long[..5])]);
        // 一个表情有 11 个 UTF-16 单元：不拆开。
        let family = "👨‍👩‍👧‍👦";
        assert_eq!(TypingStep::steps(&family.repeat(2)), [text(family), text(family)]);
    }
}
