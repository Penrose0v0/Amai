//! 读错之后仍然认得出的凭据。只用在文字识别的结果上。
//!
//! [`redact`](super::redact) 的规则认的是读对了、或只在前缀上错一两个常见字符的凭据，与 Hub、Swift 版逐条相同。
//! 屏幕上的小字常常错得更多：秘密中间多出一个空格、`l` 读成 `］`、`rk_live_` 读成 `rk-Iive-`。规则于是断在中间，
//! 或者根本不成立，剩下的部分原样留在文字里——E5 的页面上，完整可见的凭据有四分之一如此。这里补上：
//!
//! 1. 命中之后，隔着读错的字符、多余的空格或换行，仍像凭据的部分（[`Page::after`]）；
//! 2. 前缀读错的凭据：形近的字符归成一个、去掉分隔符之后再比（[`Page::led`]、[`LEADS`]）；
//! 3. 连接串里的密码，与私钥的正文。它们各有自己的形状；
//! 4. 与控件树里的凭据有一段相同的（[`Page::pieces_of`]）。
//!
//! 前缀放得宽，就要看主体像不像随机生成的（[`Shape`]）。普通的单词、日期、版本号、驼峰写法的标识符不像，所以留得下来：
//! 在约 1.4 GB 公开的源码与文档（cargo、Go、npm 的依赖）上，只有这里才换掉的约一千处，除了几十处 base64 与编码表，
//! 都是测试用的私钥与令牌。
//!
//! 左边被切掉、看不到前缀，控件树里又没有的，认不出来：只凭主体，它与散列值、编码过的数据分不开。
//!
//! 与 `redact` 一样，耗时与文字长度成线性：决定一个开头算不算时只看有限的几十个字符，算了才读到头，再从那之后接着找。

use std::ops::Range;
use std::sync::LazyLock;

use regex::Regex;

use super::exact::{ExactSecrets, PIECE};
use super::redact::is_body;

/// 判断一个开头是不是凭据时，主体至多看这么多个字符。
const DECISION_WINDOW: usize = 64;
/// 私钥的首尾标记旁边至多看这么多行。4096 位的 RSA 私钥是 50 行。
const KEY_LINES: usize = 80;
/// 私钥的一行至多这么长（标准是 64 或 76）。
const KEY_LINE_LENGTH: usize = 160;
/// 私钥的正文里夹着几行别的内容（屏幕上并排的另一栏）时，仍接着往下看。
const KEY_LINE_BREAKS: usize = 3;

/// `text` 里现有规则留下的凭据（字节范围，可能重叠）。`known` 是规则已经命中的，从前到后、互不重叠；`exact` 是同一个
/// 窗口的控件树里的凭据。
pub(super) fn ranges(text: &str, known: &[Range<usize>], exact: &ExactSecrets) -> Vec<Range<usize>> {
    let page = Page::new(text);
    let mut found = page.after(known);
    found.extend(page.led());
    found.extend(page.passwords());
    found.extend(page.private_keys());
    found.extend(page.pieces_of(exact));
    let is_known = |range: &Range<usize>| {
        let next = known.partition_point(|known| known.end < range.end);
        known.get(next).is_some_and(|known| known.start <= range.start)
    };
    let found = found.into_iter().map(|range| page.byte(range.start)..page.byte(range.end));
    found.filter(|range| !is_known(range)).collect()
}

// MARK: 前缀

/// 一种凭据的开头，与它的主体至少要多像凭据。
struct Lead {
    /// 在骨架（[`fold`]）上匹配：没有分隔符，`i`、`l`、`1` 都是 `l`，`0` 是 `o`，`5` 是 `s`，`8` 是 `b`，`@` 是 `a`。
    prefix: Regex,
    least: Least,
    alphabet: Alphabet,
    /// 前缀与主体之间要有分隔符。
    separated: bool,
    /// 前面可不可以紧贴着字母或数字。
    before: Before,
    /// 主体全是大写字母与数字，至多有几个读错的。
    uppercase: bool,
    /// 前缀是取值的名字，不是秘密的一部分。
    names_the_value: bool,
}

/// 前缀紧贴着前面的字母或数字时怎么办。识别会把中文的最后一个字读成一两个字母，贴在前缀前面。
#[derive(Clone, Copy)]
enum Before {
    /// 前缀足够特殊，照样算。
    Anything,
    /// 主体很像随机串（[`STRONG`]）才算：`task-…`、`disk-…` 后面可以是 UUID。
    Doubtful,
    /// 不算。
    Nothing,
}

/// 单凭主体就很像凭据：还要大小写都有，UUID 与散列值没有。
const STRONG: Least = Least::new(24, 8).digits(2);

/// 前缀是常见的词、又可能直接接着标识符（`NPM.RewriteImportPath`、`SecretAccessKey: aws.String`）的，主体要有数字。
static LEADS: LazyLock<Vec<Lead>> = LazyLock::new(|| {
    let lead = |prefix, least| Lead {
        prefix: regex(prefix),
        least,
        alphabet: is_body,
        separated: true,
        before: Before::Doubtful,
        uppercase: false,
        names_the_value: false,
    };
    let special = |prefix, least| Lead { before: Before::Anything, ..lead(prefix, least) };
    vec![
        // sk-ant-api03-…、sk-proj-…
        special("skant", Least::new(12, 3)),
        special("skpro[jl]", Least::new(8, 3)),
        lead("sk", Least::new(16, 6).digits(2)),
        // sk_live_、rk_test_。`_l` 常常合成一个 `」`，`li` 合成一个 `U`。
        lead("[sr]k(?:[lut]{1,3}ve|test)", Least::new(8, 2).digits(1)),
        special("[gq9]lthubpat", Least::new(8, 3)),
        lead("[gq9]h[pousr]", Least::new(10, 4).digits(1)),
        special("[gq9][lt]pat", Least::new(8, 3)),
        Lead { before: Before::Nothing, ..lead("hf", Least::new(12, 5).digits(1)) },
        Lead { before: Before::Nothing, ..lead("[hn][ft]", Least::new(28, 8).digits(2)) },
        lead("npm", Least::new(12, 4).digits(1)),
        // xoxb-：前两段各是十几位数字。
        special("xox[abprs]", Least::new(10, 0).digits(8)),
        // AIza、AKIA：主体直接跟在后面。
        Lead { separated: false, ..lead("alza", Least::new(10, 4).digits(1)) },
        Lead { separated: false, uppercase: true, ..lead("akla", Least::new(8, 1).digits(1)) },
        // 以 {"alg": 开头的 JWT。
        Lead { separated: false, ..special("ey[jl]hbg", Least::new(16, 5)) },
        // hooks.slack.com/services/
        Lead {
            separated: false,
            alphabet: is_base64,
            ..special("hookss[lt]ack.{0,3}(?:m|rn)/{0,2}.{4,9}s[/l]", Least::new(16, 3))
        },
        Lead {
            separated: false,
            alphabet: is_base64,
            names_the_value: true,
            ..special("(?:secretaccesskey|awssecretkey)[:=]?", Least::new(8, 3).digits(1))
        },
    ]
});

/// 数据库等连接串的开头。`https://` 不在里面：没有 `@` 时，`主机:端口` 与 `用户名:密码` 无法区分。
static SCHEME: LazyLock<Regex> = LazyLock::new(|| {
    regex(concat!(
        "(?:postgres(?:[gq]l)?|mysql?|marladb|mongodb(?:[+t]?srv)?|redlss?|amqps?|mssql|sqlserver|cllckhouse",
        "|s?ftps?|ldaps?|smtps?)(?::?/[/l]{0,2}|:l[/l])",
    ))
});

static KEY_MARKER: LazyLock<Regex> = LazyLock::new(|| regex("(?:begln|end)[a-z0-9]{0,10}prlvate"));

fn regex(pattern: &str) -> Regex {
    Regex::new(pattern).expect("credential patterns are constants covered by tests")
}

/// 用来比前缀的骨架：形近的字符归成一个，全是 ASCII。`None`：骨架里没有它——识别会把分隔符读错、读丢，也会在单词
/// 中间多出空格。
fn fold(c: char) -> Option<char> {
    // 全角的 ASCII。
    let c = if matches!(c, '！'..='～') { char::from_u32(c as u32 - 0xFEE0).unwrap_or(c) } else { c };
    Some(match c {
        '\n' => c,
        ',' | '"' | '\'' | '。' | '、' => return None,
        c if c.is_whitespace() || is_separator(c) && !matches!(c, '」' | '』' | ']' | '〕') => return None,
        'I' | 'i' | 'L' | 'l' | '1' | '|' | '!' | '[' | ']' | '「' | '」' | '『' | '』' | '〔' | '〕' => 'l',
        'O' | 'o' | '0' | '〇' => 'o',
        'S' | 's' | '5' | '$' => 's',
        'A' | 'a' | '@' => 'a',
        'B' | 'b' | '8' => 'b',
        '×' => 'x',
        ';' | '∶' => ':',
        'ニ' | '二' => '=',
        '〃' | '\\' => '/',
        c if c.is_ascii() => c.to_ascii_lowercase(),
        _ => '?',
    })
}

/// 前缀里的分隔符 `-`、`_`，与它们会被读成的字符。
fn is_separator(c: char) -> bool {
    (is_body(c) && !c.is_ascii_alphanumeric())
        || matches!(c, '~' | '.' | '·' | '•' | '・' | '一' | 'ー' | '」' | '』' | ']' | '］' | '〕')
}

// MARK: 主体

/// 主体由哪些字符组成。
type Alphabet = fn(char) -> bool;

fn is_base64(c: char) -> bool {
    is_body(c) || matches!(c, '/' | '+')
}

/// 一段字符有多像随机生成的。
#[derive(Clone, Copy, Default)]
struct Shape {
    length: usize,
    digits: usize,
    lower: usize,
    upper: usize,
    /// 大小写、字母与数字之间转换了几次；单词开头的大写不算，分隔符两边不比。
    ///
    /// 普通单词一次都没有，`macOS`、`step1` 有一次；大小写字母与数字混成的随机串平均每三个字符两次。
    turns: usize,
}

impl Shape {
    /// 单独一段也像随机串，前面不必有别的依据。
    fn is_random(self) -> bool {
        self.length >= 4 && (self.turns >= 3 || (self.turns >= 2 && self.digits > 0))
    }

    /// 长长的一段里几乎没有转换：连字符连起来的单词。
    fn is_wordy(self) -> bool {
        self.length > 8 && self.turns * 8 < self.length && self.digits * 2 < self.length
    }

    fn plus(self, other: Self) -> Self {
        Self {
            length: self.length + other.length,
            digits: self.digits + other.digits,
            lower: self.lower + other.lower,
            upper: self.upper + other.upper,
            turns: self.turns + other.turns,
        }
    }
}

/// 主体至少要多像凭据。
#[derive(Clone, Copy)]
struct Least {
    length: usize,
    turns: usize,
    digits: usize,
}

impl Least {
    const fn new(length: usize, turns: usize) -> Self {
        Self { length, turns, digits: 0 }
    }

    const fn digits(self, digits: usize) -> Self {
        Self { digits, ..self }
    }

    fn is_met_by(self, shape: Shape) -> bool {
        shape.length >= self.length && shape.turns >= self.turns && shape.digits >= self.digits && !shape.is_wordy()
    }
}

/// 一段结束之后，隔着什么又有主体的字符。
#[derive(Clone, Copy, PartialEq)]
enum Gap {
    /// 一两个读错的字符。
    Misread,
    /// 还有一个空格。
    Space,
    /// 换行：窗口里折行的凭据。
    LineBreak,
}

/// 逐字符拆开的一页文字，与它的骨架。除非说明，位置都是第几个字符。
pub(super) struct Page<'t> {
    text: &'t str,
    /// 每个字符的字节位置与它自己。
    chars: Vec<(usize, char)>,
    skeleton: String,
    /// 骨架的每个字节来自第几个字符。
    origin: Vec<usize>,
}

impl<'t> Page<'t> {
    pub(super) fn new(text: &'t str) -> Self {
        let chars: Vec<_> = text.char_indices().collect();
        let folded = chars.iter().enumerate().filter_map(|(index, &(_, c))| Some((fold(c)?, index)));
        let (skeleton, origin) = folded.unzip();
        Self { text, chars, skeleton, origin }
    }

    fn at(&self, index: usize) -> Option<char> {
        self.chars.get(index).map(|&(_, c)| c)
    }

    fn byte(&self, index: usize) -> usize {
        self.chars.get(index).map_or(self.text.len(), |&(byte, _)| byte)
    }

    /// 骨架上与第 `index` 个字符对应的位置。
    fn on_skeleton(&self, index: usize) -> usize {
        self.origin.partition_point(|&origin| origin < index)
    }

    /// 从 `start` 起连续满足 `allowed` 的一段在哪里结束，至多看 `limit` 个字符。
    fn run(&self, start: usize, limit: usize, allowed: Alphabet) -> usize {
        let rest = self.chars[start.min(self.chars.len())..].iter().take(limit);
        start + rest.take_while(|&&(_, c)| allowed(c)).count()
    }

    /// 前面没有紧贴着字母或数字。
    fn is_alone(&self, start: usize) -> bool {
        !start.checked_sub(1).and_then(|before| self.at(before)).is_some_and(|c| c.is_ascii_alphanumeric())
    }

    fn shape(&self, range: Range<usize>) -> Shape {
        #[derive(Clone, Copy, PartialEq)]
        enum Class {
            Digit,
            Lower,
            Upper,
        }
        let mut shape = Shape::default();
        // 上一个字符，与它是不是一个单词的开头。
        let mut previous: Option<(Class, bool)> = None;
        for &(_, c) in &self.chars[range] {
            shape.length += 1;
            let (class, count) = match c {
                '0'..='9' => (Class::Digit, &mut shape.digits),
                'a'..='z' => (Class::Lower, &mut shape.lower),
                'A'..='Z' => (Class::Upper, &mut shape.upper),
                _ => {
                    previous = None;
                    continue;
                }
            };
            *count += 1;
            if let Some((before, is_first)) = previous {
                let is_capital = is_first && before == Class::Upper && class == Class::Lower;
                shape.turns += usize::from(before != class && !is_capital);
            }
            previous = Some((class, previous.is_none()));
        }
        shape
    }

    /// `end` 之后隔着什么又有主体的字符，从哪里开始。
    fn gap(&self, end: usize, alphabet: Alphabet) -> Option<(Gap, usize)> {
        let is_blank = |c: char| c.is_whitespace() && c != '\n';
        // 窗口的边框常常读成行尾的一个 `|`。
        let line_end = self.run(end, KEY_LINE_LENGTH, |c| c.is_whitespace() && c != '\n' || matches!(c, '|' | '｜'));
        if self.at(line_end)? == '\n' {
            let start = self.run(line_end + 1, KEY_LINE_LENGTH, is_blank);
            return self.at(start).filter(|&c| alphabet(c)).map(|_| (Gap::LineBreak, start));
        }
        let is_between = |c: char| !alphabet(c) && !matches!(c, '\n' | '=' | ':');
        let start = (end..end + 2).find(|&index| !self.at(index).is_some_and(is_between)).unwrap_or(end + 2);
        let between = &self.chars[end..start];
        let spaces = between.iter().filter(|(_, c)| c.is_whitespace()).count();
        // 一个汉字可能是读错的字符，两个就是文字了。
        let is_text = between.len() > 1 && between.iter().any(|(_, c)| c.is_alphabetic());
        if between.is_empty() || spaces > 1 || is_text || !self.at(start).is_some_and(alphabet) {
            return None;
        }
        Some((if spaces == 0 { Gap::Misread } else { Gap::Space }, start))
    }

    /// `end` 之后仍是同一条凭据的下一段，返回它的结尾。
    fn next_piece(&self, end: usize, alphabet: Alphabet) -> Option<Range<usize>> {
        let mut from = end;
        for _ in 0..3 {
            let (gap, start) = self.gap(from, alphabet)?;
            let stop = self.run(start, usize::MAX, alphabet);
            let shape = self.shape(start..stop);
            if gap == Gap::LineBreak && self.is_another_item(start, stop) {
                return None;
            }
            // `xoxb-` 的主体里有整段的数字。
            let is_number = shape.digits == shape.length && shape.length >= 10;
            if is_number || (shape.is_random() && !self.is_date(start)) {
                return Some(start..stop);
            }
            // 这一段自己说明不了什么（`dtZ`、`1pnst`）：后面还有一段像随机串的才算。
            let may_be_part = shape.turns >= 2
                || match gap {
                    Gap::Misread => shape.length <= 8,
                    Gap::Space | Gap::LineBreak => match shape.length {
                        1 => true,
                        2..=3 => shape.digits > 0 || shape.turns > 0,
                        4..=6 => shape.turns > 0,
                        _ => false,
                    },
                };
            if !may_be_part {
                return None;
            }
            from = stop;
        }
        None
    }

    /// `2026-12-27T08:20`：凭据旁边常有的日期。
    fn is_date(&self, start: usize) -> bool {
        self.run(start, 5, |c| c.is_ascii_digit()) == start + 4 && self.at(start + 4) == Some('-')
    }

    /// 下一行开头的 `start..stop` 是另一项，不是上一行折下来的：`NAME=…`、`name: …`，或者有自己的前缀（`pk_live_…`）。
    fn is_another_item(&self, start: usize, stop: usize) -> bool {
        let after = self.run(stop, 2, |c| c == ' ');
        let is_name = matches!(self.at(after), Some('=' | ':')) && self.at(after + 1) != Some('=');
        let is_labelled =
            [|c: char| c.is_ascii_lowercase(), |c: char| c.is_ascii_uppercase()].into_iter().any(|case| {
                let end = self.run(start, 12, case);
                end >= start + 2 && self.at(end).is_some_and(|c| is_body(c) && !c.is_ascii_alphanumeric())
            });
        is_name || is_labelled
    }

    /// 凭据在 `end` 之后还延伸到哪里，不越过 `limit`。
    fn extended(&self, mut end: usize, limit: usize, alphabet: Alphabet) -> usize {
        end = self.run(end, limit - end, alphabet);
        while end < limit
            && let Some(piece) = self.next_piece(end, alphabet)
        {
            end = piece.end;
        }
        end.min(limit)
    }

    /// 从 `start` 起的主体够不够像凭据，只看开头的一部分。返回看到了哪里，与那一部分的样子。
    fn opening(&self, start: usize, least: Least, alphabet: Alphabet) -> Option<(usize, Shape)> {
        let mut end = self.run(start, DECISION_WINDOW, alphabet);
        let mut shape = self.shape(start..end);
        if shape.length == 0 || (shape.length > 3 && shape.turns == 0 && shape.digits == 0) {
            return None;
        }
        while !least.is_met_by(shape) {
            if shape.length >= DECISION_WINDOW || shape.is_wordy() {
                return None;
            }
            let piece = self.next_piece(end, alphabet)?;
            end = piece.end;
            shape = shape.plus(self.shape(piece));
        }
        Some((end, shape))
    }

    // MARK: 控件树里的凭据

    /// 骨架上连着的每一段，只要那些不会出现在别处的：全是数字（卡号），或者大小写、字母与数字来回变。`sk-ant-api` 不算。
    pub(super) fn distinctive_pieces(&self) -> impl Iterator<Item = [u8; PIECE]> {
        self.skeleton.as_bytes().windows(PIECE).enumerate().filter_map(|(start, piece)| {
            let shape = self.shape(self.origin[start]..self.origin[start + PIECE - 1] + 1);
            let is_distinctive = shape.turns >= 2 || shape.digits == PIECE;
            (is_distinctive && !piece.contains(&b'\n')).then(|| piece.try_into().expect("a window of this length"))
        })
    }

    /// 与控件树里的凭据有一段相同的，连同紧挨着的字符：它们是同一条，只是读错了。
    fn pieces_of(&self, exact: &ExactSecrets) -> Vec<Range<usize>> {
        let mut found = Vec::new();
        let mut from = 0;
        while !exact.is_empty()
            && let Some(piece) = self.skeleton.as_bytes().get(from..from + PIECE)
        {
            if !exact.contain(piece) {
                from += 1;
                continue;
            }
            let first = self.origin[from];
            let start = first - self.chars[..first].iter().rev().take_while(|&&(_, c)| is_body(c)).count();
            let end = self.extended(self.origin[from + PIECE - 1] + 1, self.chars.len(), is_body);
            from = self.on_skeleton(end).max(from + 1);
            found.push(start..end);
        }
        found
    }

    // MARK: 来源

    /// 现有规则命中之后剩下的半截。
    fn after(&self, known: &[Range<usize>]) -> Vec<Range<usize>> {
        let index = |byte: usize| self.chars.partition_point(|&(at, _)| at < byte);
        let mut found = Vec::new();
        for (number, range) in known.iter().enumerate() {
            let (start, end) = (index(range.start), index(range.end));
            // 卡号是完整的；连接串里的密码后面是主机；私钥到标记为止，正文另有办法（`private_keys`）。它们后面都没有后半截。
            let is_number = !self.text[range.clone()].contains(|c: char| c.is_alphabetic());
            let is_key = self.text[range.clone()].starts_with("-----");
            let before = &self.text[self.byte(start.saturating_sub(DECISION_WINDOW))..range.start];
            let is_password = matches!(self.at(end), Some('@' | '＠')) && before.contains("//");
            if is_number || is_key || is_password {
                continue;
            }
            let limit = known.get(number + 1).map_or(self.chars.len(), |next| index(next.start));
            let extended = self.extended(end, limit, is_body);
            if extended > end {
                found.push(end..extended);
            }
        }
        found
    }

    /// 前缀读错的凭据。
    fn led(&self) -> Vec<Range<usize>> {
        let mut found = Vec::new();
        for lead in LEADS.iter() {
            let mut from = 0;
            while let Some(prefix) = lead.prefix.find_at(&self.skeleton, from) {
                from = prefix.start() + 1;
                let (start, last) = (self.origin[prefix.start()], self.origin[prefix.end() - 1]);
                if let Some(range) = self.credential(lead, start, last + 1) {
                    from = self.on_skeleton(range.end).max(from);
                    found.push(range);
                }
            }
        }
        found
    }

    /// 从 `start` 到 `prefix_end` 是 `lead` 的前缀，后面跟着的够不够像它的主体。
    fn credential(&self, lead: &Lead, start: usize, prefix_end: usize) -> Option<Range<usize>> {
        let body = if lead.names_the_value {
            // 名字与取值有时被读成两行。
            self.run(prefix_end, 4, |c| !is_base64(c))
        } else {
            self.run(prefix_end, 4, |c| !c.is_ascii_alphanumeric() && c != '\n')
        };
        let (opening, shape) = self.opening(body, lead.least, lead.alphabet)?;
        if lead.uppercase && shape.lower * 4 > shape.length {
            return None;
        }
        let is_strong = || {
            let strong = self.opening(body, STRONG, lead.alphabet);
            strong.is_some_and(|(_, shape)| shape.lower > 0 && shape.upper > 0)
        };
        let between = &self.chars[prefix_end..body];
        let is_separated = !lead.separated || between.iter().any(|&(_, c)| is_separator(c));
        let is_alone = self.is_alone(start);
        let is_only_separated = is_separated && between.iter().all(|&(_, c)| is_separator(c) || c == ' ');
        let is_credential = match lead.before {
            // 贴着前面的字母，中间又不只是分隔符：`mask: [0xFF…`、`Task UInt16…`、`pTask->pKey2`。
            _ if !is_alone && !is_only_separated => false,
            Before::Nothing if !is_alone => false,
            Before::Doubtful if !is_alone => is_strong(),
            _ => is_separated || (!between.is_empty() && is_strong()),
        };
        is_credential.then(|| {
            let end = self.extended(opening, self.chars.len(), lead.alphabet);
            if lead.names_the_value { body..end } else { start..end }
        })
    }

    /// 连接串里的密码：`://` 或 `@` 读错之后，规则认不出来。
    fn passwords(&self) -> Vec<Range<usize>> {
        let mut found = Vec::new();
        let mut from = 0;
        while let Some(scheme) = SCHEME.find_at(&self.skeleton, from) {
            from = scheme.start() + 1;
            if !self.is_alone(self.origin[scheme.start()]) {
                continue;
            }
            if let Some(password) = self.password(self.origin[scheme.end() - 1] + 1) {
                from = self.on_skeleton(password.end).max(from);
                found.push(password);
            }
        }
        found
    }

    /// `user` 是用户名开始的位置。用户名与冒号之后，到 `@` 为止是密码。
    fn password(&self, user: usize) -> Option<Range<usize>> {
        const LONGEST: usize = 4 * DECISION_WINDOW;
        let is_password = |c: char| !c.is_whitespace() && !matches!(c, '/' | '@' | '＠');
        let is_at_sign = |index: usize| matches!(self.at(index), Some('@' | '＠'));
        let user = self.run(user, 3, |c| matches!(c, '/' | '／' | ' '));
        let colon = self.run(user, DECISION_WINDOW, |c| !c.is_whitespace() && !matches!(c, ':' | '：' | '/' | '@'));
        if colon == user || !matches!(self.at(colon), Some(':' | '：')) {
            return None;
        }
        let start = self.run(colon + 1, 1, |c| c == ' ');
        let mut end = self.run(start, LONGEST, is_password);
        while self.at(end) == Some(' ') && end < start + LONGEST {
            // 密码中间多出的空格：后一段像随机串，或者接着就是 `@`。
            let next = self.run(end + 1, LONGEST, is_password);
            if next == end + 1 || !(self.shape(end + 1..next).is_random() || is_at_sign(next)) {
                break;
            }
            end = next;
        }
        // `@` 读没了时，这里可能是密码连着主机，也可能是端口（`localhost:5432`）。
        let digits = self.run(start, 6, |c| c.is_ascii_digit());
        let is_port = (start + 2..start + 6).contains(&digits) && !self.at(digits).is_some_and(char::is_alphanumeric);
        let is_password = is_at_sign(end) || (!is_port && self.shape(start..end).turns >= 3);
        (end > start && is_password).then_some(start..end)
    }

    /// 私钥的正文：首尾标记之间，或紧挨着其中一个的几十行。只露出一个标记，或正文里夹着别的栏的文字时，也逐行认得出。
    fn private_keys(&self) -> Vec<Range<usize>> {
        let markers: Vec<_> = KEY_MARKER.find_iter(&self.skeleton).filter(|found| self.is_key_marker(found)).collect();
        if markers.is_empty() {
            return Vec::new();
        }
        let breaks = (0..self.chars.len()).filter(|&index| self.chars[index].1 == '\n');
        let ends: Vec<usize> = breaks.chain([self.chars.len()]).collect();
        let line = |number: usize| number.checked_sub(1).map_or(0, |before| ends[before] + 1)..ends[number];
        let marked: Vec<(usize, bool)> = markers
            .iter()
            .map(|marker| {
                let start = self.origin[marker.start()];
                (ends.partition_point(|&end| end < start), marker.as_str().starts_with('b'))
            })
            .collect();
        let mut found = Vec::new();
        for (index, &(number, is_begin)) in marked.iter().enumerate() {
            let previous = index.checked_sub(1).map(|before| marked[before]);
            if is_begin {
                let end = marked.get(index + 1).map_or(ends.len(), |next| next.0);
                self.key_lines((number + 1..end).map(line), &mut found);
            } else if !previous.is_some_and(|(_, is_begin)| is_begin) {
                let start = previous.map_or(0, |(before, _)| before + 1);
                self.key_lines((start..number).rev().map(line), &mut found);
            }
        }
        found
    }

    /// 标记全是大写："Send private message" 不是。
    fn is_key_marker(&self, found: &regex::Match<'_>) -> bool {
        let (start, end) = (self.origin[found.start()], self.origin[found.end() - 1]);
        let is_lower = |c: char| c.is_ascii_lowercase() && !matches!(c, 'l' | 'i' | 'o');
        self.is_alone(start) && !self.chars[start..=end].iter().any(|&(_, c)| is_lower(c))
    }

    /// 从标记旁边的一行开始，往远处逐行看，直到正文结束。
    fn key_lines(&self, lines: impl Iterator<Item = Range<usize>>, found: &mut Vec<Range<usize>>) {
        let mut breaks = 0;
        for line in lines.take(KEY_LINES) {
            match self.key_line(line) {
                Some(key) => {
                    found.push(key);
                    breaks = 0;
                }
                None => breaks += 1,
            }
            if breaks > KEY_LINE_BREAKS {
                return;
            }
        }
    }

    /// 从行首（至多隔着行号）起的 base64，中间可以有多出的空格与读错的字符。
    fn key_line(&self, line: Range<usize>) -> Option<Range<usize>> {
        let skip = |from: usize| self.run(from, KEY_LINE_LENGTH, |c| !is_body(c) && c != '\n');
        let mut start = skip(line.start);
        let number = self.run(start, 4, |c| c.is_ascii_digit());
        if self.at(number).is_some_and(char::is_whitespace) {
            start = skip(number);
        }
        let (mut end, mut from, mut shape) = (start, start, Shape::default());
        while shape.length < KEY_LINE_LENGTH {
            let stop = self.run(from, KEY_LINE_LENGTH, is_base64);
            let piece = self.shape(from..stop);
            let is_word = piece.length > 2 && piece.turns == 0 && piece.digits == 0 && piece.lower > 0;
            if is_word {
                break;
            }
            (end, shape) = (stop, shape.plus(piece));
            match self.gap(stop, is_base64) {
                Some((Gap::Misread | Gap::Space, next)) => from = next,
                _ => break,
            }
        }
        Least::new(8, 3).is_met_by(shape).then_some(start..end)
    }
}
