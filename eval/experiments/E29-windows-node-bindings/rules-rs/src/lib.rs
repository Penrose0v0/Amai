//! 凭据脱敏与 L4 文字规则：照 src/hub/internal/textrules/redact.go 移植（同样的"锚定主体 + 前后守卫"写法）。
use regex::Regex;
use std::sync::LazyLock;
use unicode_properties::{GeneralCategory, UnicodeGeneralCategory};

const PLACEHOLDER: &str = "[已脱敏]";
const WS: &str = r"\t\n\f\r\p{Z}";
const DASH: &str = r"[\-\x{2010}-\x{2015}\x{2212}]";
const BODY: &str = r"[A-Za-z0-9_\-\x{2010}-\x{2015}\x{2212}]";

fn alnum(c: char) -> bool { c.is_ascii_alphanumeric() }
fn alnum_fold(c: char) -> bool { alnum(c) || c == '\u{17f}' || c == '\u{212a}' }
fn body(c: char) -> bool { alnum(c) || c == '_' || c == '-' || ('\u{2010}'..='\u{2015}').contains(&c) || c == '\u{2212}' }

type Guard = fn(char) -> bool;
enum Matcher { Re(Regex), Sk }
struct Rule { matcher: Matcher, start: Option<Guard>, end: Option<Guard>, keep: &'static [usize], keep_after: &'static [usize] }

fn rule(p: &str, ci: bool, start: bool) -> Rule {
    let flags = if ci { "(?i)" } else { "" };
    Rule { matcher: Matcher::Re(Regex::new(&format!("^{flags}(?:{p})")).unwrap()), start: start.then_some(if ci { alnum_fold } else { alnum } as Guard), end: None, keep: &[], keep_after: &[] }
}

static SK_PREFIX: LazyLock<Regex> = LazyLock::new(|| Regex::new(&format!("^[sS]k{DASH}")).unwrap());
static PROJ_PREFIX: LazyLock<Regex> = LazyLock::new(|| Regex::new(&format!("^proj{DASH}")).unwrap());

fn sk_match(s: &str) -> Option<usize> {
    let p = SK_PREFIX.find(s)?.end();
    let attempt = |p: usize| -> Option<usize> {
        let tail = &s[p..];
        let next = tail.char_indices().enumerate().find(|(n, (_, c))| *n == 256 || !body(*c) || c.is_ascii_digit()).map(|(_, (_, c))| c)?;
        if !next.is_ascii_digit() { return None; }
        let (mut n, mut q) = (0, p);
        for c in tail.chars().take_while(|c| body(*c)) { n += 1; q += c.len_utf8(); }
        (n >= 20).then_some(q)
    };
    if let Some(m) = PROJ_PREFIX.find(&s[p..]) && let Some(e) = attempt(p + m.end()) { return Some(e); }
    attempt(p)
}

static RULES: LazyLock<Vec<Rule>> = LazyLock::new(|| {
    let r = rule;
    vec![
        r(&format!(r"-----BEGIN [A-Z ]*PRIVATE KEY-----(?:[{WS}]*?\n[ \t]*(?:[A-Za-z0-9+/=]{{16,}}|[A-Za-z][A-Za-z\-]*:[^\n]*))*(?:[{WS}]*?\n[ \t]*-----END [A-Z ]*PRIVATE KEY-----)?"), true, false),
        r(&format!("[sS5][kK]{DASH}[aA@][nN][tT]{DASH}{BODY}{{16,}}"), false, true),
        Rule { matcher: Matcher::Sk, start: Some(alnum), end: None, keep: &[], keep_after: &[] },
        r("[sSrR]k_(?:live|test)_[A-Za-z0-9]{16,}", false, true),
        r("[gG]h[pousr]_[A-Za-z0-9]{20,}", false, true),
        r("github_pat_[A-Za-z0-9_]{20,}", true, true),
        r(r"glpat-[A-Za-z0-9_\-]{20,}", false, true),
        r("hf_[A-Za-z0-9]{30,}", false, true),
        Rule { end: Some(alnum), ..r("npm_[A-Za-z0-9]{36}", false, true) },
        r("AK[I1l|]A[0-9A-Z]{16}", false, true),
        Rule { end: Some(|c| alnum_fold(c) || c == '/' || c == '+'), keep: &[1, 2], ..r(&format!(r#"((?:aws_?)?secret_?access_?key|aws_?secret_?key)(["']?[{WS}]*[:=][{WS}]*["']?)[A-Za-z0-9/+]{{40}}"#), true, false) },
        r(&format!(r"[xX]ox[abprs]{DASH}[A-Za-z0-9\-\x{{2010}}-\x{{2015}}\x{{2212}}]{{10,}}"), false, true),
        r(r"hooks\.slack\.com/services/T[A-Za-z0-9]+/B[A-Za-z0-9]+/[A-Za-z0-9]{16,}", false, false),
        r(r"A[I1l|]za[0-9A-Za-z_\-]{35}", false, true),
        r(r"[eE]y[Jj][A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}", false, true),
        Rule { keep: &[1], keep_after: &[2], ..r(&format!(r"([A-Za-z][A-Za-z0-9+.\-]{{0,31}}://[^{WS}:/@]+:)[^{WS}/@]+(@)"), false, true) },
    ]
});

fn apply(r: &Rule, s: &str) -> Option<(String, usize)> {
    let (mut out, mut count, mut last) = (String::new(), 0, 0);
    let (mut prev, mut i): (Option<char>, usize) = (None, 0);
    while let Some(cur) = s[i..].chars().next() {
        if !matches!((r.start, prev), (Some(g), Some(p)) if g(p)) {
            let mut caps = None;
            let mut end = match &r.matcher {
                Matcher::Sk => sk_match(&s[i..]).map(|e| i + e),
                Matcher::Re(re) => { caps = re.captures(&s[i..]); caps.as_ref().map(|c| i + c[0].len()).filter(|e| *e > i) }
            };
            if let (Some(e), Some(g)) = (end, r.end) && s[e..].chars().next().is_some_and(g) { end = None; }
            if let Some(e) = end {
                out += &s[last..i];
                for g in r.keep { out += &caps.as_ref().unwrap()[*g]; }
                out += PLACEHOLDER;
                for g in r.keep_after { out += &caps.as_ref().unwrap()[*g]; }
                count += 1;
                last = e;
                prev = s[..e].chars().next_back();
                i = e;
                continue;
            }
        }
        prev = Some(cur);
        i += cur.len_utf8();
    }
    (count > 0).then(|| { out += &s[last..]; (out, count) })
}

fn digit(c: char) -> bool { c.is_ascii_digit() || (c >= '\u{80}' && c.general_category() == GeneralCategory::DecimalNumber) }

/// Nd 的十进制数字每 10 个连续：向前数同一段里的个数即得数值。
fn digit_value(c: char) -> u32 {
    if let Some(d) = c.to_digit(10) { return d; }
    let mut start = c as u32;
    while let Some(p) = char::from_u32(start - 1) && digit(p) { start -= 1; }
    (c as u32 - start) % 10
}

fn card(rs: &[char], p: usize, reps: usize) -> Option<usize> {
    let is_digit = |i: usize| rs.get(i).is_some_and(|c| digit(*c));
    if reps < 18 && is_digit(p) {
        if matches!(rs.get(p + 1), Some(' ' | '-')) && let Some(e) = card(rs, p + 2, reps + 1) { return Some(e); }
        if let Some(e) = card(rs, p + 1, reps + 1) { return Some(e); }
    }
    (reps >= 12 && is_digit(p) && !rs.get(p + 1).is_some_and(|c| alnum(*c))).then_some(p + 1)
}

fn luhn(d: &[u32]) -> bool {
    d.iter().rev().enumerate().map(|(i, v)| if i % 2 == 1 { let w = v * 2; if w > 9 { w - 9 } else { w } } else { *v }).sum::<u32>() % 10 == 0
}

pub fn redact(text: &str) -> (String, usize) {
    let (mut s, mut count) = (text.to_string(), 0);
    for r in RULES.iter() {
        if let Some((out, n)) = apply(r, &s) { s = out; count += n; }
    }
    let rs: Vec<char> = s.chars().collect();
    let (mut out, mut last, mut i, mut hits) = (String::new(), 0, 0, 0);
    while i < rs.len() {
        if (i == 0 || !alnum(rs[i - 1])) && let Some(e) = card(&rs, i, 0) {
            let digits: Vec<u32> = rs[i..e].iter().filter(|c| digit(**c)).map(|c| digit_value(*c)).collect();
            if digits.len() >= 13 && luhn(&digits) {
                out.extend(&rs[last..i]);
                out += PLACEHOLDER;
                last = e;
                hits += 1;
            }
            i = e;
        } else { i += 1; }
    }
    if hits == 0 { return (s, count); }
    out.extend(&rs[last..]);
    (out, count + hits)
}

static CJK: LazyLock<Regex> = LazyLock::new(|| Regex::new("密码|口令|验证码|校验码|动态码|助记词|私钥|パスワード|暗証番号|認証コード|秘密鍵").unwrap());
static EN: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^(?i)(?:pass(?:word|wd|phrase|code)|pwd|otp|2fa|one[- ]time (?:code|password)|verification code|security code|recovery (?:code|key|phrase)|seed phrase|private[_ ]key|secret[_ ]key|api[_ -]?key|access[_ -]?token|client[_ -]?secret|cvv|cvc)").unwrap());

pub fn is_credential_text(s: &str) -> bool {
    if CJK.is_match(s) { return true; }
    let mut prev: Option<char> = None;
    for (i, c) in s.char_indices() {
        if !prev.is_some_and(alnum_fold) && let Some(m) = EN.find(&s[i..]) && !s[i + m.end()..].chars().next().is_some_and(alnum_fold) { return true; }
        prev = Some(c);
    }
    false
}

/// 供 Swift 直接链接的 C 接口：返回替换次数。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn amai_redact_count(p: *const u8, n: usize) -> u32 {
    let s = unsafe { std::str::from_utf8_unchecked(std::slice::from_raw_parts(p, n)) };
    redact(s).1 as u32
}
