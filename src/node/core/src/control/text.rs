//! 用户批准的是他看到的内容，看到的必须就是会执行的：带着看不见的字符的一律不做。
//!
//! Hub 在请用户批准之前已经按同一条规则（`src/hub/internal/mcpserver` 的 `plain`）拒绝过，这里再查一遍。

use unicode_properties::{GeneralCategory, UnicodeGeneralCategory};

use super::failure::Failure;

/// 只是让表情符号显示成彩色，很常见。
const EMOJI_STYLE: char = '\u{FE0F}';
/// 连接表情符号里的几个部分（如一家人），在要输入的文字里是正常的。
const ZERO_WIDTH_JOINER: char = '\u{200D}';

/// 命令、路径、网址、按键与应用的名字。
pub(super) fn require_plain(text: &str) -> Result<(), Failure> {
    if text.chars().any(is_hidden) { Err(refusal()) } else { Ok(()) }
}

/// 要输入的文字。
pub(super) fn require_plain_typing(text: &str) -> Result<(), Failure> {
    let hides = |character| character != ZERO_WIDTH_JOINER && is_hidden(character);
    if text.chars().any(hides) { Err(refusal()) } else { Ok(()) }
}

fn refusal() -> Failure {
    Failure::blocked("The request contains control or invisible characters, so the user could not see all of it.")
}

/// 控制字符（换行与制表除外）、改变书写方向的、不占位置的，以及改变别的字符怎么显示的。
fn is_hidden(character: char) -> bool {
    if matches!(character, '\n' | '\t' | EMOJI_STYLE) {
        return false;
    }
    let category = character.general_category();
    let is_control = matches!(
        category,
        GeneralCategory::Control
            | GeneralCategory::Format
            | GeneralCategory::LineSeparator
            | GeneralCategory::ParagraphSeparator
    );
    is_control || is_ignorable(character)
}

/// Unicode 的 `Other_Default_Ignorable_Code_Point` 与 `Variation_Selector`：标签字符与变体选择符能把任意内容藏进一条命令。
fn is_ignorable(character: char) -> bool {
    matches!(
        character,
        '\u{034F}'
            | '\u{115F}'..='\u{1160}'
            | '\u{17B4}'..='\u{17B5}'
            | '\u{180B}'..='\u{180F}'
            | '\u{2065}'
            | '\u{3164}'
            | '\u{FE00}'..='\u{FE0F}'
            | '\u{FFA0}'
            | '\u{FFF0}'..='\u{FFF8}'
            | '\u{E0000}'..='\u{E0FFF}'
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ordinary_text_in_any_language_is_fine() {
        for text in ["", "ls -la ~/\"My Files\"\n\tcat 报告.txt", "Привет, こんにちは", "❤️ ok", "e\u{301}", "नमस्ते"]
        {
            assert_eq!(require_plain(text), Ok(()), "{text}");
        }
        assert_eq!(require_plain_typing("👨‍👩‍👧‍👦"), Ok(()));
        assert!(require_plain("👨‍👩‍👧‍👦").is_err());
    }

    #[test]
    fn hidden_characters_are_refused_wherever_they_are() {
        let hidden = [
            '\0',
            '\r',
            '\u{1B}',
            '\u{7F}',
            '\u{85}',
            '\u{AD}',
            '\u{200B}',
            '\u{200E}',
            '\u{202E}',
            '\u{2028}',
            '\u{2029}',
            '\u{2060}',
            '\u{2066}',
            '\u{3164}',
            '\u{FE01}',
            '\u{FEFF}',
            '\u{E0041}',
            '\u{E0100}',
        ];
        for character in hidden {
            let text = format!("echo a{character}b");
            assert!(require_plain(&text).is_err() && require_plain_typing(&text).is_err(), "{character:?}");
        }
    }
}
