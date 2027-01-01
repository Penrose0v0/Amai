//! 形态明确的凭据：在文字里找出它们，换成占位符。
//!
//! 输入多半来自文字识别，规则要容忍常见的识别错误，否则一个字符认错就整段漏出去：
//!
//! - 大小写：行首或单词首字母常被认成大写（`sk-ant-` → `Sk-ant-`）。
//! - 连字符：被认成 en dash、em dash、减号等（`sk–ant–`）。
//! - 形近字符：`I` / `l` / `1` / `|`（`AKIA`、`AIza`），`s` / `5`（`sk-ant-`）。
//! - 末尾几个字符丢失：主体长度下限留有余量。
//!
//! 容忍范围只放在前缀这类形态固定的部分，主体仍要求足够长的连续字符，普通文字不会因此被替换。
//!
//! 耗时必须与文字长度成线性：屏幕上可以有任何内容，包括几十 KB 的长串。所以每条规则先找**开头**、
//! 看它前面是什么，再从那里往后匹配；大量相似的开头不会各自扫到末尾。

use std::borrow::Cow;
use std::ops::Range;
use std::sync::LazyLock;

use regex::Regex;
use unicode_properties::{GeneralCategory, UnicodeGeneralCategory};

use super::exact::ExactSecrets;
use super::misread;

/// 凭据被换成的文字。
pub const PLACEHOLDER: &str = "[已脱敏]";

/// 识别时 `-` 会被认成的各种横线。
const DASH: &str = r"[\-\x{2010}-\x{2015}\x{2212}]";
/// 凭据主体允许的字符（含被认错的横线）。
const BODY: &str = r"[A-Za-z0-9_\-\x{2010}-\x{2015}\x{2212}]";

/// `sk-` 之后要在这么多个主体字符之内出现数字。已知最长的 `sk-` 密钥主体约 160 个字符，都在范围内；
/// 有了上界，每个开头的检查才是有界的。
const SK_DIGIT_WINDOW: usize = 256;
/// 连接串的 scheme 最长这么多个字符（`postgresql`、`mongodb+srv` 都很短）。
const SCHEME_MAX_LENGTH: usize = 32;

/// 脱敏的结果。没有命中时直接借用原文。
#[derive(Clone, PartialEq)]
pub struct Redaction<'t> {
    pub text: Cow<'t, str>,
    /// 替换了几处。
    pub count: u32,
}

/// 只有数量：原文可能还含有规则认不出的内容。
impl std::fmt::Debug for Redaction<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Redaction({} bytes, {} replaced)", self.text.len(), self.count)
    }
}

/// 把文字里的凭据换成 [`PLACEHOLDER`]。规则依次作用在上一条的结果上。
pub fn redact(text: &str) -> Redaction<'_> {
    let mut result = Cow::Borrowed(text);
    let mut count = 0;
    for rule in RULES.iter() {
        if let Some((replaced, hits)) = rule.replace(&result) {
            result = Cow::Owned(replaced);
            count += hits;
        }
    }
    Redaction { text: result, count }
}

/// 原文里会被换掉的范围（字节），从前到后、互不重叠。规则保留的键名、用户名、主机不在其中。
///
/// 每条规则都在原文上独立匹配，用来把文字上的命中对应回图像上的位置。
pub(super) fn secret_ranges(text: &str) -> Vec<Range<usize>> {
    merged(RULES.iter().flat_map(|rule| rule.hits(text).map(|hit| hit.secret)).collect())
}

/// 从前到后排好，重叠或相接的并成一段。
fn merged(mut found: Vec<Range<usize>>) -> Vec<Range<usize>> {
    found.sort_by_key(|range| range.start);
    let mut merged: Vec<Range<usize>> = Vec::with_capacity(found.len());
    for range in found {
        match merged.last_mut() {
            Some(last) if range.start <= last.end => last.end = last.end.max(range.end),
            _ => merged.push(range),
        }
    }
    merged
}

/// 识别出的文字里会被换掉的范围：[`secret_ranges`]，与读错之后规则认不出的部分（[`misread`]）。
///
/// 后者没有时为 `None`：结果与 [`redact`] 完全相同。
pub(super) fn recognized_ranges(text: &str, exact: &ExactSecrets) -> Option<Vec<Range<usize>>> {
    let mut found = secret_ranges(text);
    let missed = misread::ranges(text, &found, exact);
    (!missed.is_empty()).then(|| {
        found.extend(missed);
        merged(found)
    })
}

/// 识别出的文字：在 [`redact`] 之外，再换掉读错之后规则认不出的凭据，与同一个窗口的控件树里的凭据残缺的部分。
pub fn redact_recognized<'t>(text: &'t str, exact: &ExactSecrets) -> Redaction<'t> {
    redact_recognized_with(redact, text, exact)
}

pub(super) fn redact_recognized_with<'t>(
    redact: fn(&str) -> Redaction<'_>,
    text: &'t str,
    exact: &ExactSecrets,
) -> Redaction<'t> {
    let Some(ranges) = recognized_ranges(text, exact) else { return redact(text) };
    let mut out = String::with_capacity(text.len());
    let mut copied = 0;
    for range in &ranges {
        out.push_str(&text[copied..range.start]);
        // 跨行的一处逐行换掉：行数不变，其余的行仍知道自己在画面上的位置。
        let lines = text[range.clone()].split('\n');
        for (index, line) in lines.enumerate() {
            if index > 0 {
                out.push('\n');
            }
            if !line.trim().is_empty() {
                out.push_str(PLACEHOLDER);
            }
        }
        copied = range.end;
    }
    out.push_str(&text[copied..]);
    // 换掉一处之后，规则可能又认出了别的：Hub 复检这段文字时，不应当再有发现。
    let Redaction { text: rest, count } = redact(&out);
    let count = count + ranges.len() as u32;
    Redaction { text: Cow::Owned(rest.into_owned()), count }
}

/// 一处命中：整段匹配，与其中要换掉的秘密。两者的差别是留下的上下文（连的是哪台主机仍有用）。
struct Hit {
    whole: Range<usize>,
    secret: Range<usize>,
}

impl Hit {
    fn all_secret(whole: Range<usize>) -> Self {
        Self { secret: whole.clone(), whole }
    }
}

/// 紧贴在命中前后就不算数的字符。`desk-…`、`task-…` 里的 `sk-` 不是密钥的开头。
///
/// 不用 `\b`：汉字、假名也算单词字符，紧跟在中日文后面的凭据与前一个字之间没有单词边界，会整条漏掉。
type Edge = fn(char) -> bool;

struct Rule {
    head: Regex,
    /// 开头前面不能是这类字符。
    before: Option<Edge>,
    tail: Tail,
}

enum Tail {
    /// 紧接着开头继续匹配。有名为 `secret` 的组时只有它是秘密，否则整段都是。
    Pattern {
        regex: Regex,
        after: Option<Edge>,
    },
    Code(fn(&Attempt<'_>) -> Result<Hit, Resume>),
}

/// 找到的一个开头。
struct Attempt<'t> {
    text: &'t str,
    head: Range<usize>,
    /// 上一处命中结束的位置：这一处不能伸到它前面。
    floor: usize,
}

/// 没有匹配：从这个位置起再找下一个开头。它之前的开头已经确定都不会成功。
struct Resume(usize);

impl Attempt<'_> {
    fn next_char(&self) -> Resume {
        let width = self.text[self.head.start..].chars().next().map_or(1, char::len_utf8);
        Resume(self.head.start + width)
    }
}

impl Rule {
    fn next(&self, text: &str, floor: usize) -> Option<Hit> {
        let mut from = floor;
        while let Some(head) = self.head.find_at(text, from) {
            let attempt = Attempt { text, head: head.range(), floor };
            let result = if self.before.is_some_and(|edge| ends_with(text, head.start(), edge)) {
                Err(attempt.next_char())
            } else {
                self.tail.complete(&attempt)
            };
            match result {
                Ok(hit) => return Some(hit),
                Err(Resume(next)) => from = next,
            }
        }
        None
    }

    fn hits<'a>(&'a self, text: &'a str) -> impl Iterator<Item = Hit> + 'a {
        let mut floor = 0;
        std::iter::from_fn(move || {
            let hit = self.next(text, floor)?;
            floor = hit.whole.end;
            Some(hit)
        })
    }

    /// 没有命中时返回 `None`。
    fn replace(&self, text: &str) -> Option<(String, u32)> {
        let mut out = String::new();
        let (mut copied, mut count) = (0, 0);
        for hit in self.hits(text) {
            out.push_str(&text[copied..hit.secret.start]);
            out.push_str(PLACEHOLDER);
            copied = hit.secret.end;
            count += 1;
        }
        (count > 0).then(|| {
            out.push_str(&text[copied..]);
            (out, count)
        })
    }
}

impl Tail {
    fn complete(&self, attempt: &Attempt<'_>) -> Result<Hit, Resume> {
        let (regex, after) = match self {
            Self::Code(code) => return code(attempt),
            Self::Pattern { regex, after } => (regex, after),
        };
        let base = attempt.head.end;
        let rest = &attempt.text[base..];
        let Some(found) = regex.find(rest) else { return Err(attempt.next_char()) };
        let end = base + found.end();
        if after.is_some_and(|edge| starts_with(attempt.text, end, edge)) {
            return Err(attempt.next_char());
        }
        let whole = attempt.head.start..end;
        if regex.captures_len() == 1 {
            return Ok(Hit::all_secret(whole));
        }
        let secret = regex.captures(rest).and_then(|groups| groups.name("secret").map(|group| group.range()));
        Ok(match secret {
            Some(secret) => Hit { secret: base + secret.start..base + secret.end, whole },
            None => Hit::all_secret(whole),
        })
    }
}

fn ends_with(text: &str, at: usize, edge: Edge) -> bool {
    text[..at].chars().next_back().is_some_and(edge)
}

fn starts_with(text: &str, at: usize, edge: Edge) -> bool {
    text[at..].chars().next().is_some_and(edge)
}

/// 从 `at` 起连续满足 `allowed` 的一段在哪里结束。
fn run_end(text: &str, at: usize, allowed: Edge) -> usize {
    text[at..].find(|c| !allowed(c)).map_or(text.len(), |length| at + length)
}

fn is_alnum(c: char) -> bool {
    c.is_ascii_alphanumeric()
}

/// 不分大小写的规则里，`[A-Za-z0-9]` 也包括折叠到 ASCII 字母的 ſ（U+017F）与 K（U+212A）。
pub(super) fn is_alnum_fold(c: char) -> bool {
    is_alnum(c) || matches!(c, '\u{17f}' | '\u{212a}')
}

/// 与 [`DASH`] 一致。
fn is_dash(c: char) -> bool {
    matches!(c, '-' | '\u{2010}'..='\u{2015}' | '\u{2212}')
}

/// 与 [`BODY`] 一致。
pub(super) fn is_body(c: char) -> bool {
    is_alnum(c) || c == '_' || is_dash(c)
}

/// 任何文字的十进制数字（全角、阿拉伯文等），与正则的 `\d` 相同。
fn is_digit(c: char) -> bool {
    c.is_ascii_digit() || (c.is_numeric() && c.general_category() == GeneralCategory::DecimalNumber)
}

// MARK: 规则

fn regex(pattern: &str) -> Regex {
    Regex::new(pattern).expect("credential patterns are constants covered by tests")
}

/// 开头 `head` 紧接着主体 `tail`；可以出现在任何文字后面。
fn anywhere(head: &str, tail: &str) -> Rule {
    let regex_tail = regex(&format!("^(?:{tail})"));
    Rule { head: regex(head), before: None, tail: Tail::Pattern { regex: regex_tail, after: None } }
}

/// 同 [`anywhere`]，但开头前面不能紧贴字母或数字。
fn word(head: &str, tail: &str) -> Rule {
    Rule { before: Some(is_alnum), ..anywhere(head, tail) }
}

/// 主体由代码匹配：需要前瞻、往回找，或正则写不出线性的耗时。
fn coded(head: &str, before: Option<Edge>, code: fn(&Attempt<'_>) -> Result<Hit, Resume>) -> Rule {
    Rule { head: regex(head), before, tail: Tail::Code(code) }
}

impl Rule {
    /// 匹配之后不能紧贴这类字符。
    fn not_followed_by(mut self, edge: Edge) -> Self {
        if let Tail::Pattern { after, .. } = &mut self.tail {
            *after = Some(edge);
        }
        self
    }
}

static RULES: LazyLock<Vec<Rule>> = LazyLock::new(|| {
    vec![
        // PEM 私钥：开始行、随后的头部行（Proc-Type 等）与 base64 正文，以及结束行。正文才是秘密，不能只换掉开始行。
        // 屏幕上常常只露出一部分（滚动、窗口裁切），没有结束行时到 base64 行结束为止。
        anywhere(
            "(?i)-----BEGIN [A-Z ]*PRIVATE KEY-----",
            r"(?i)(?:\s*?\n[ \t]*(?:[A-Za-z0-9+/=]{16,}|[A-Za-z][A-Za-z\-]*:[^\n]*))*(?:\s*?\n[ \t]*-----END [A-Z ]*PRIVATE KEY-----)?",
        ),
        // Anthropic：前缀很特殊，大小写与横线都放宽。
        word(&format!("[sS5][kK]{DASH}[aA@][nN][tT]{DASH}"), &format!("{BODY}{{16,}}")),
        coded(&format!("[sS]k{DASH}"), Some(is_alnum), sk_key),
        // Stripe 的 secret / restricted key（publishable key `pk_` 本来就公开，不处理）。
        word("[sSrR]k_(?:live|test)_", "[A-Za-z0-9]{16,}"),
        word("[gG]h[pousr]_", "[A-Za-z0-9]{20,}"),
        Rule { before: Some(is_alnum_fold), ..anywhere("(?i)github_pat_", "(?i)[A-Za-z0-9_]{20,}") },
        word("glpat-", r"[A-Za-z0-9_\-]{20,}"),
        // Hugging Face：主体不含下划线，`hf_hub_download` 之类的标识符不会被当成 token。
        word("hf_", "[A-Za-z0-9]{30,}"),
        word("npm_", "[A-Za-z0-9]{36}").not_followed_by(is_alnum),
        word("AK[I1l|]A", "[0-9A-Z]{16}"),
        // AWS Secret Access Key 没有固定前缀，单独出现时与普通的 40 位 base64 无法区分，只在跟着键名时替换值。
        anywhere(
            "(?i)(?:aws_?)?secret_?access_?key|aws_?secret_?key",
            r#"(?i)["']?\s*[:=]\s*["']?(?<secret>[A-Za-z0-9/+]{40})"#,
        )
        .not_followed_by(|c| is_alnum_fold(c) || matches!(c, '/' | '+')),
        word(&format!("[xX]ox[abprs]{DASH}"), r"[A-Za-z0-9\-\x{2010}-\x{2015}\x{2212}]{10,}"),
        // Slack Incoming Webhook：URL 本身就是凭据。
        anywhere(r"hooks\.slack\.com/services/T", "[A-Za-z0-9]+/B[A-Za-z0-9]+/[A-Za-z0-9]{16,}"),
        word("A[I1l|]za", r"[0-9A-Za-z_\-]{35}"),
        coded("[eE]y[Jj]", Some(is_alnum), json_web_token),
        coded("://", None, connection_string),
        coded(r"\d(?:[ \-]?\d){12}", Some(is_alnum), payment_card),
    ]
});

/// OpenAI 等 `sk-` 开头的密钥。主体里要有数字，避免把长的连字符单词当成密钥。
fn sk_key(attempt: &Attempt<'_>) -> Result<Hit, Resume> {
    let Attempt { text, head, .. } = attempt;
    let body_end = |start: usize| {
        let stop =
            text[start..].chars().enumerate().find(|&(n, c)| n == SK_DIGIT_WINDOW || c.is_ascii_digit() || !is_body(c));
        if !stop.is_some_and(|(_, c)| c.is_ascii_digit()) {
            return None;
        }
        let end = run_end(text, start, is_body);
        (text[start..end].chars().take(20).count() == 20).then_some(end)
    };
    // `proj-` 算前缀还是算主体，决定主体够不够长、数字在不在范围内：两种读法有一种成立即可。
    let after_project = text[head.end..].strip_prefix("proj").and_then(|rest| {
        let dash = rest.chars().next().filter(|&c| is_dash(c))?;
        Some(head.end + "proj".len() + dash.len_utf8())
    });
    match after_project.and_then(body_end).or_else(|| body_end(head.end)) {
        Some(end) => Ok(Hit::all_secret(head.start..end)),
        None => Err(attempt.next_char()),
    }
}

/// JWT：`eyJ` 开头、以点分隔的三段，每段至少 10 个字符。
fn json_web_token(attempt: &Attempt<'_>) -> Result<Hit, Resume> {
    const SEGMENT_MIN: usize = 10;
    let allowed: Edge = |c| is_alnum(c) || matches!(c, '_' | '-');
    let text = attempt.text;
    let mut start = attempt.head.end;
    let first_end = run_end(text, start, allowed);
    let mut end = first_end;
    for segment in 0..3 {
        if segment > 0 {
            if !text[end..].starts_with('.') {
                // 这一段里的其他 `eyJ` 后面是同样的内容，不会成功；逐个去试的话耗时随长度平方增长。
                return Err(Resume(first_end));
            }
            start = end + 1;
            end = run_end(text, start, allowed);
        }
        if end - start < SEGMENT_MIN {
            return Err(Resume(first_end));
        }
    }
    Ok(Hit::all_secret(attempt.head.start..end))
}

/// 连接串里的密码 `scheme://user:password@host`：只换密码，用户名与主机留下。
fn connection_string(attempt: &Attempt<'_>) -> Result<Hit, Resume> {
    let Attempt { text, head, floor } = attempt;
    let missed = Err(Resume(head.end));
    // 从 `://` 往回找 scheme 的开头：最靠前的一个字母，它前面不是字母或数字，到 `://` 之间都是 scheme 允许的字符。
    // 这些字符全是 ASCII，可以逐字节看。
    let bytes = text.as_bytes();
    let lowest = head.start.saturating_sub(SCHEME_MAX_LENGTH).max(*floor);
    let run = bytes[lowest..head.start]
        .iter()
        .rposition(|b| !(b.is_ascii_alphanumeric() || matches!(b, b'+' | b'.' | b'-')))
        .map_or(lowest, |index| lowest + index + 1);
    let is_start = |&at: &usize| {
        bytes[at].is_ascii_alphabetic()
            && !at.checked_sub(1).is_some_and(|before| bytes[before].is_ascii_alphanumeric())
    };
    let Some(start) = (run..head.start).find(is_start) else { return missed };

    let user_end = run_end(text, head.end, |c| !c.is_whitespace() && !matches!(c, ':' | '/' | '@'));
    if user_end == head.end || !text[user_end..].starts_with(':') {
        return missed;
    }
    let password = user_end + 1..run_end(text, user_end + 1, |c| !c.is_whitespace() && !matches!(c, '/' | '@'));
    if password.is_empty() || !text[password.end..].starts_with('@') {
        return missed;
    }
    Ok(Hit { whole: start..password.end + 1, secret: password })
}

/// 银行卡号：13–19 位数字，之间可以有单个空格或连字符，并且通过 Luhn 校验。
fn payment_card(attempt: &Attempt<'_>) -> Result<Hit, Resume> {
    let text = attempt.text;
    let mut digits: Vec<u32> = Vec::with_capacity(19);
    let mut candidate = None;
    let mut at = attempt.head.start;
    while let Some(c) = text[at..].chars().next().filter(|&c| is_digit(c)) {
        digits.push(digit_value(c));
        at += c.len_utf8();
        if digits.len() >= 13 && !starts_with(text, at, is_alnum) {
            candidate = Some((at, digits.len()));
        }
        if digits.len() == 19 {
            break;
        }
        if text[at..].starts_with([' ', '-']) {
            at += 1;
        }
    }
    match candidate {
        Some((end, length)) if passes_luhn(&digits[..length]) => Ok(Hit::all_secret(attempt.head.start..end)),
        // 一串数字只看作一个卡号，不在它内部再挑一段碰巧通过校验的。
        Some((end, _)) => Err(Resume(end)),
        None => Err(attempt.next_char()),
    }
}

/// 每种文字的十进制数字都是连续的十个码位，从零开始：往前数到这一段的起点即得数值。
fn digit_value(c: char) -> u32 {
    if let Some(value) = c.to_digit(10) {
        return value;
    }
    let before = (1..).map_while(|back| char::from_u32(c as u32 - back)).take_while(|&c| is_digit(c)).count();
    before as u32 % 10
}

fn passes_luhn(digits: &[u32]) -> bool {
    let sum: u32 = digits
        .iter()
        .rev()
        .enumerate()
        .map(|(index, &digit)| match index % 2 {
            1 if digit > 4 => digit * 2 - 9,
            1 => digit * 2,
            _ => digit,
        })
        .sum();
    sum.is_multiple_of(10)
}
