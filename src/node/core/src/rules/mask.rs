//! 图像上哪些行要整行涂黑。

use std::collections::BTreeSet;
use std::ops::Range;

use unicode_segmentation::UnicodeSegmentation;

use super::exact::ExactSecrets;
use super::redact::{recognized_ranges, secret_ranges};

/// 图像永久脱敏时需要整行涂黑的行（下标对应 `lines`）。比文本脱敏更宽：
///
/// - 规则命中的行（跨行的密钥涉及的每一行）；
/// - 命中一直延伸到行尾、下一行的开头又像密钥的后半截时，连同下一行（窗口里折行的密钥）；
/// - 含有"像随机串"的行：密钥的前缀被识别错之后规则认不出来，但图像里它仍然完整可读。
///
/// 整行而不是只遮命中的那一段：识别结果在密钥中间多出空格或认错字符时，只遮一段会把另一半留在外面（E5）。
pub fn lines_to_mask<S: AsRef<str>>(lines: &[S]) -> BTreeSet<usize> {
    let (joined, spans) = join(lines);
    let mut masked = BTreeSet::new();
    for secret in secret_ranges(&joined) {
        let first = spans.partition_point(|line| line.end <= secret.start);
        for (index, line) in spans.iter().enumerate().skip(first).take_while(|(_, line)| line.start < secret.end) {
            masked.insert(index);
            // 不加"下一行像后半截"这个条件时，被牵连的行大多是普通句子（E5 第二轮：235 行里只有 45 行真的含密钥）。
            if secret.end <= line.end
                && is_blank(&joined[secret.end..line.end])
                && lines.get(index + 1).is_some_and(|next| looks_like_continuation(next.as_ref()))
            {
                masked.insert(index + 1);
            }
        }
    }
    for (index, line) in lines.iter().enumerate() {
        if !masked.contains(&index) && contains_random_looking(line.as_ref()) {
            masked.insert(index);
        }
    }
    masked
}

/// 同 [`lines_to_mask`]，再加上 [`redact_recognized`](super::redact_recognized) 多认出的凭据所在的行。
pub fn recognized_lines_to_mask<S: AsRef<str>>(lines: &[S], exact: &ExactSecrets) -> BTreeSet<usize> {
    let mut masked = lines_to_mask(lines);
    let (joined, spans) = join(lines);
    for secret in recognized_ranges(&joined, exact).unwrap_or_default() {
        let first = spans.partition_point(|line| line.end <= secret.start);
        masked.extend((first..spans.len()).take_while(|&index| spans[index].start < secret.end));
    }
    masked
}

/// 用换行拼成一段，并给出每一行在其中的位置。行内的换行符换成空格：一行不能被拆成两行，否则后面的位置全错。
fn join<S: AsRef<str>>(lines: &[S]) -> (String, Vec<Range<usize>>) {
    let mut joined = String::new();
    let mut spans = Vec::with_capacity(lines.len());
    for (index, line) in lines.iter().enumerate() {
        if index > 0 {
            joined.push('\n');
        }
        let start = joined.len();
        joined.extend(line.as_ref().chars().map(|c| if matches!(c, '\r' | '\n') { ' ' } else { c }));
        spans.push(start..joined.len());
    }
    (joined, spans)
}

fn is_blank(text: &str) -> bool {
    text.graphemes(true).all(is_whitespace)
}

/// 字素簇是不是空白，看它的第一个字符。
fn is_whitespace(grapheme: &str) -> bool {
    grapheme.chars().next().is_some_and(char::is_whitespace)
}

/// 这一行的开头像是上一行密钥折下来的后半截：连续 6 个以上的密钥字符，并且含数字或大小写混排。
fn looks_like_continuation(line: &str) -> bool {
    // 按字素簇看：带组合符号的字母是另一个字，不是密钥字符。
    let head: Vec<u8> = line
        .graphemes(true)
        .skip_while(|grapheme| is_whitespace(grapheme))
        .map_while(|grapheme| match *grapheme.as_bytes() {
            [byte] if byte.is_ascii_alphanumeric() || b"_-+=/.".contains(&byte) => Some(byte),
            _ => None,
        })
        .collect();
    head.len() >= 6
        && (head.iter().any(u8::is_ascii_digit)
            || (head.iter().any(u8::is_ascii_lowercase) && head.iter().any(u8::is_ascii_uppercase)))
}

/// 含有像是随机生成的长串：连续 20 个以上的字母数字（含 `_ - + =`），字母与数字都不少于 3 个，
/// 并且大小写混排或长度达到 32。
///
/// 哈希、UUID、Base64 片段也会命中——只用于决定图像上要不要遮，不用于改写文字。
fn contains_random_looking(line: &str) -> bool {
    line.as_bytes()
        .split(|byte| !(byte.is_ascii_alphanumeric() || b"_-+=".contains(byte)))
        .any(|token| token.len() >= 20 && looks_random(token))
}

fn looks_random(token: &[u8]) -> bool {
    let count = |matches: fn(&u8) -> bool| token.iter().filter(|&byte| matches(byte)).count();
    let (digits, lower, upper) =
        (count(u8::is_ascii_digit), count(u8::is_ascii_lowercase), count(u8::is_ascii_uppercase));
    digits >= 3 && lower + upper >= 3 && ((lower >= 2 && upper >= 2) || token.len() >= 32)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn masked(lines: &[&str]) -> Vec<usize> {
        lines_to_mask(lines).into_iter().collect()
    }

    #[test]
    fn a_wrapped_key_masks_the_next_line_only_when_it_looks_like_the_rest() {
        let key = "sk-ant-api03-AbCdEfGh1234567890abcd";
        assert_eq!(masked(&[key, "XyZ9876543210", "普通的一行"]), [0, 1]);
        assert_eq!(masked(&[key, "The next sentence is ordinary"]), [0]);
        assert_eq!(masked(&[key, "这一行没有密钥"]), [0]);
        // 命中之后还有别的文字：密钥在这一行里就结束了。
        assert_eq!(masked(&[&format!("{key} done"), "XyZ9876543210"]), [0]);
    }

    #[test]
    fn a_multi_line_private_key_masks_every_line_it_covers() {
        let lines = [
            "cat id_rsa",
            "-----BEGIN RSA PRIVATE KEY-----",
            "MIIEpAIBAAKCAQEA0Z3VS5JJcds3xf",
            "",
            "-----END RSA PRIVATE KEY-----",
            "exit",
        ];
        assert_eq!(masked(&lines), [1, 2, 3, 4]);
    }

    #[test]
    fn long_random_strings_are_masked_even_without_a_known_prefix() {
        // 前缀 `AKIA` 被认错之后，主体仍然可读。
        assert_eq!(masked(&["x9Qw7Er5Ty3Ui1Op9As7D"]), [0]);
        assert_eq!(masked(&["0123456789abcdef0123456789abcdef"]), [0]);
        assert_eq!(masked(&["antidisestablishmentarianism", "2026-12-26-2026-12-26-2026"]), Vec::<usize>::new());
    }

    #[test]
    fn a_line_break_inside_a_line_does_not_shift_the_others() {
        assert_eq!(masked(&["第一行\r\n还是第一行", "token ghp_abcdefghijklmnopqrstuvwxyz012345", "末行"]), [1]);
        assert_eq!(masked(&["行尾有回车\r", "ghp_abcdefghijklmnopqrstuvwxyz012345", "末行"]), [1]);
    }

    #[test]
    fn nothing_to_mask() {
        assert!(lines_to_mask::<&str>(&[]).is_empty());
        assert_eq!(masked(&["", "  ", "会议纪要"]), Vec::<usize>::new());
    }
}
