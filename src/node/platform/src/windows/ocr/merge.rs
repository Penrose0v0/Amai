//! 把几种语言的引擎对同一张图的输出合成一份。
//!
//! 每个引擎只认一种语言。英文引擎在中日文字处没有输出或给出乱码；中日文引擎读拉丁字母与数字时常出错
//! （`Pull` 读成 `PuII`、`1,250.75` 读成 `25075`），还会把字母读成汉字。所以按行合并：中日文字取自这一行所用语言的引擎，
//! 拉丁字母与数字取自英文引擎，一方漏掉的位置用另一方的补上。
//!
//! 引擎不给置信度，取舍只能依据位置与字符的种类；各处的数值由合成图上的字符错误率选定。

use windows::Win32::Globalization::{WC_NO_BEST_FIT_CHARS, WideCharToMultiByte};
use windows::core::{BOOL, PCSTR};

/// 引擎给出的一个词（中日文是单个字）与它在图中的位置，单位像素。
#[derive(Clone, PartialEq)]
pub(super) struct Word {
    pub text: String,
    pub left: f32,
    pub top: f32,
    pub right: f32,
    pub bottom: f32,
}

/// 各引擎的输出：每个引擎若干行，每行若干词。没有运行的引擎为空。
#[derive(Default)]
pub(super) struct Readings {
    pub latin: Vec<Vec<Word>>,
    pub chinese: Vec<Vec<Word>>,
    pub japanese: Vec<Vec<Word>>,
}

/// 合成之后的一行。
pub(super) struct Line {
    pub text: String,
    pub left: f32,
    pub top: f32,
    pub right: f32,
    pub bottom: f32,
}

/// 中文引擎读出的一行像是日文：据此决定要不要再用日文引擎读一遍（它占整个识别三分之一以上的计算）。
pub(super) fn looks_japanese(line: &[Word]) -> bool {
    let (mut simplified, mut other, mut shards, mut han) = (0, 0, 0, 0);
    for c in chars(line) {
        shards += usize::from(SHARDS.contains(c));
        if is_han(c) {
            han += 1;
            match variant(c) {
                Some(Variant::Simplified) => simplified += 1,
                Some(Variant::Other) => other += 1,
                None => {}
            }
        }
    }
    (other > 0 && other >= simplified) || (shards >= 2 && shards * 5 >= han + shards)
}

pub(super) fn merge(readings: Readings) -> Vec<Line> {
    let rows = rows(readings);
    let verdicts: Vec<Option<bool>> = rows.iter().map(Row::is_japanese).collect();
    let mut lines = Vec::new();
    for (row, verdict) in rows.iter().zip(&verdicts) {
        // 只有几个汉字的行看不出语言：与离它最近的、看得出的行相同。
        let japanese = verdict.unwrap_or_else(|| {
            let known = rows.iter().zip(&verdicts).filter_map(|(other, verdict)| Some((other, (*verdict)?)));
            let nearest = known.min_by(|(a, _), (b, _)| row.distance(a).total_cmp(&row.distance(b)));
            nearest.is_some_and(|(_, japanese)| japanese)
        });
        let words = if (japanese && !row.japanese.is_empty()) || row.chinese.is_empty() {
            compose(&row.japanese, &row.latin, &[])
        } else {
            compose(&row.chinese, &row.latin, &row.japanese)
        };
        lines.extend(split(words).iter().filter_map(|words| Line::new(words)));
    }
    in_reading_order(lines)
}

/// 图中的同一行文字，各引擎读出的词分别从左到右排列。
#[derive(Default)]
struct Row {
    latin: Vec<Word>,
    chinese: Vec<Word>,
    japanese: Vec<Word>,
    top: f32,
    bottom: f32,
}

impl Row {
    fn distance(&self, other: &Row) -> f32 {
        ((self.top + self.bottom) - (other.top + other.bottom)).abs()
    }

    /// 这一行是不是日文；看不出时为 `None`。
    fn is_japanese(&self) -> Option<bool> {
        let (mut kana, mut han, mut distinct) = (0, 0, 0);
        for c in chars(&self.japanese) {
            kana += usize::from(is_kana(c));
            han += usize::from(is_han(c));
            distinct += usize::from(is_kana(c) && !KANA_LIKE_STROKES.contains(c));
        }
        let share = kana as f32 / (kana + han).max(1) as f32;
        if (distinct >= 2 && share >= 0.2) || (distinct >= 1 && kana >= 2 && share >= 0.6) {
            return Some(true);
        }
        let (mut simplified, mut other) = (0, 0);
        for c in chars(&self.chinese) {
            match variant(c) {
                Some(Variant::Simplified) => simplified += 1,
                Some(Variant::Other) => other += 1,
                None => {}
            }
        }
        (simplified > other).then_some(false)
    }
}

/// 各引擎的行里，左右有重叠、上下大半重合的是同一行。
fn rows(readings: Readings) -> Vec<Row> {
    let mut segments: Vec<(usize, Vec<Word>, Word)> = Vec::new();
    for (engine, lines) in [readings.latin, readings.chinese, readings.japanese].into_iter().enumerate() {
        for mut words in lines {
            words.retain(|word| !word.text.trim().is_empty());
            if let Some(bounds) = union(&words) {
                segments.push((engine, words, bounds));
            }
        }
    }

    let mut group: Vec<usize> = (0..segments.len()).collect();
    fn root(group: &mut [usize], mut i: usize) -> usize {
        while group[i] != i {
            group[i] = group[group[i]];
            i = group[i];
        }
        i
    }
    for i in 0..segments.len() {
        for j in 0..i {
            let (a, b) = (&segments[i].2, &segments[j].2);
            let vertical = a.bottom.min(b.bottom) - a.top.max(b.top);
            if a.shared(b) > 0.0 && vertical >= 0.5 * a.height().min(b.height()) {
                let (i, j) = (root(&mut group, i), root(&mut group, j));
                group[i] = j;
            }
        }
    }

    let mut rows: Vec<Option<Row>> = Vec::new();
    rows.resize_with(segments.len(), || None);
    for (i, (engine, words, bounds)) in segments.into_iter().enumerate() {
        let row = rows[root(&mut group, i)].get_or_insert_with(|| Row {
            top: bounds.top,
            bottom: bounds.bottom,
            ..Row::default()
        });
        row.top = row.top.min(bounds.top);
        row.bottom = row.bottom.max(bounds.bottom);
        [&mut row.latin, &mut row.chinese, &mut row.japanese][engine].extend(words);
    }
    let mut rows: Vec<Row> = rows.into_iter().flatten().collect();
    for row in &mut rows {
        for words in [&mut row.latin, &mut row.chinese, &mut row.japanese] {
            sort_by_left(words);
        }
    }
    rows
}

/// 一行里取哪些词。`east` 是这一行所用语言的引擎，`latin` 是英文引擎，`spare` 是另一个中日文引擎。
fn compose(east: &[Word], latin: &[Word], spare: &[Word]) -> Vec<Word> {
    // 等宽字体里带斜线的零会被读成 Ø。
    let latin: Vec<Word> = latin
        .iter()
        .map(|word| match word.text.contains('Ø') && word.text.contains(|c: char| c.is_ascii_digit()) {
            true => Word { text: word.text.replace('Ø', "0"), ..word.clone() },
            false => word.clone(),
        })
        .collect();
    let mut words = match longest_run(east, &latin) {
        0 | 1 => latin_row(latin, east),
        _ => mixed_row(east, &latin, spare),
    };
    sort_by_left(&mut words);
    words
}

/// 最长的一串连续的中日文字有几个。拉丁字母偶尔会被读成单个汉字，连着两个以上才说明这一行真有中日文。
fn longest_run(east: &[Word], latin: &[Word]) -> usize {
    let east_asian: Vec<&Word> = east.iter().filter(|word| word.is_east_asian()).collect();
    let size = east_asian.iter().map(|word| word.height()).fold(1.0, f32::max);
    // 落在一个读得像样的长词里面的，是把词里的几个字母读成了汉字。
    let inside_a_word = |word: &Word| {
        latin.iter().any(|other| {
            word.shared(other) >= 0.5 * word.width()
                && other.len() >= 4
                && other.is_printable_ascii()
                && other.covered(east_asian.iter().copied()) < 0.5
        })
    };
    let (mut longest, mut run, mut previous) = (0, 0, None::<&Word>);
    for word in east {
        if !word.is_east_asian() || inside_a_word(word) {
            previous = None;
            continue;
        }
        let count = word.text.chars().filter(|&c| is_east_asian(c)).count();
        let continues = previous.is_some_and(|previous| word.left - previous.right < 0.6 * size);
        run = if continues { run + count } else { count };
        longest = longest.max(run);
        previous = Some(word);
    }
    longest
}

/// 没有中日文的行：以英文引擎为准，另一个引擎只补它漏掉的。
fn latin_row(latin: Vec<Word>, east: &[Word]) -> Vec<Word> {
    let mut words = latin;
    for word in east {
        if word.covered(&words) >= 0.5 {
            continue;
        }
        // 英文引擎有时只认出一长串代码里的零星几段：另一个引擎读出整串时用整串的。
        let (inside, outside): (Vec<_>, Vec<_>) =
            words.iter().partition(|other| other.shared(word) >= 0.5 * other.width());
        let read: usize = inside.iter().map(|other| other.len()).sum();
        if outside.iter().any(|other| other.shared(word) > 0.2 * other.width())
            || (read > 0 && !(word.is_printable_ascii() && word.len() > read))
        {
            continue;
        }
        let text: String = word.text.chars().map(as_symbol).collect();
        let mut single = text.chars();
        if !words.is_empty() && single.next().is_some_and(|c| SHARDS.contains(c)) && single.next().is_none() {
            continue;
        }
        words.retain(|other| other.shared(word) < 0.5 * other.width());
        words.push(Word { text, ..word.clone() });
    }
    words
}

/// 有中日文的行：中日文字与标点取自 `east`，其间的拉丁字母与数字取自英文引擎。
fn mixed_row(east: &[Word], latin: &[Word], spare: &[Word]) -> Vec<Word> {
    let size = east.iter().filter(|word| word.is_east_asian()).map(Word::height).fold(1.0, f32::max);
    let (mut words, narrow): (Vec<Word>, Vec<Word>) =
        east.iter().cloned().partition(|word| word.is_east_asian() || (word.is_punctuation() && !word.is_dot()));

    let mut kept: Vec<Word> = Vec::new();
    for word in latin {
        // 大半盖在中日文字上的是乱码。
        if word.covered(words.iter().filter(|other| other.is_east_asian())) >= 0.5 {
            continue;
        }
        if let Some(word) = trimmed(word, &mut words) {
            kept.push(word);
        }
    }

    for word in kept {
        let same: Vec<&Word> = narrow.iter().filter(|other| other.shared(&word) >= 0.6 * other.width()).collect();
        let reading: String = same.iter().flat_map(|other| other.text.chars()).map(half_width).collect();
        let agrees = word.covered(same.iter().copied()) >= 0.6;
        // 英文引擎把数字读成形近的字母（`11.4` → `IIA`）、把 `℃` 读成 `0C` 时，以另一个引擎的数字为准。
        if agrees && (is_number(&reading) && word.text.chars().all(looks_like_digit) || is_temperature(&reading)) {
            words.extend(same.into_iter().cloned());
            continue;
        }
        // `%` 读成 `0/0`。
        let percent = ["0/00", "0/0"].iter().find_map(|tail| word.text.strip_suffix(tail));
        words.push(match percent.filter(|_| agrees && reading.contains('%')) {
            Some(number) => Word { text: format!("{number}%"), ..word.clone() },
            None => word,
        });
    }

    for word in narrow {
        if word.covered(&words) >= 0.5 {
            continue;
        }
        if word.is_dot() {
            let before = words.iter().filter(|other| other.right <= word.left + 1.0);
            let before = before.max_by(|a, b| a.right.total_cmp(&b.right));
            let after = words.iter().map(|other| other.left).filter(|&left| left >= word.right - 1.0);
            let after = after.min_by(f32::total_cmp);
            // 笔画断开时会在两个字之间冒出一个点；真正的标点自己占一个字的宽度。
            if after.is_some_and(|after| before.is_none_or(|before| after - before.right < 0.6 * size)) {
                continue;
            }
            if before.is_some_and(Word::is_east_asian) {
                words.push(Word { text: "。".into(), ..word });
                continue;
            }
        }
        words.push(word);
    }

    for word in spare {
        if (word.is_east_asian() || word.is_punctuation())
            && word.covered(&words) < 0.3
            && words.iter().all(|other| other.shared(word) < 0.3 * other.width())
        {
            words.push(word.clone());
        }
    }
    words
}

/// 英文引擎的词两端常连着旁边的中日文字（读成别的符号）：按位置去掉那几个字符。
/// 整个落在词中间的汉字则是另一个引擎读错了，从 `east` 里去掉。没有剩下可用的内容时返回 `None`。
fn trimmed(word: &Word, east: &mut Vec<Word>) -> Option<Word> {
    let advance = word.width() / word.len().max(1) as f32;
    let mut text: Vec<char> = word.text.chars().collect();
    let (mut left, mut right) = (word.left, word.right);
    let inside = |other: &Word| other.shared(word) >= 0.5 * other.width();
    for other in east.iter().filter(|other| inside(other)) {
        if other.left <= left + 0.8 * advance && other.right < right {
            let count = ((other.right - left) / advance).round().max(1.0) as usize;
            text.drain(..count.min(text.len()));
            left = other.right;
        }
    }
    for other in east.iter().rev().filter(|other| inside(other)) {
        if other.right >= right - 0.8 * advance && other.left > left {
            let count = ((right - other.left) / advance).round().max(1.0) as usize;
            text.truncate(text.len().saturating_sub(count));
            right = other.left;
        }
    }
    east.retain(|other| !(inside(other) && other.left >= left && other.right <= right));
    // 带重音的字母、`±` 之类几乎都来自读不出的中日文字。
    if text.is_empty() || text.iter().any(|c| matches!(c, '±' | 'À'..='ÿ')) {
        return None;
    }
    Some(Word { text: text.into_iter().collect(), left, right, ..word.clone() })
}

/// 相隔很远的几段（表格的列、界面两侧）各成一行。
fn split(words: Vec<Word>) -> Vec<Vec<Word>> {
    let Some(bounds) = union(&words) else { return Vec::new() };
    let gap = 2.5 * bounds.height();
    let mut parts: Vec<Vec<Word>> = Vec::new();
    let mut right = f32::NEG_INFINITY;
    for word in words {
        match parts.last_mut().filter(|_| word.left - right <= gap) {
            Some(part) => {
                right = right.max(word.right);
                part.push(word);
            }
            None => {
                right = word.right;
                parts.push(vec![word]);
            }
        }
    }
    parts
}

impl Line {
    fn new(words: &[Word]) -> Option<Self> {
        let bounds = union(words)?;
        let text = tidy(&join(words, bounds.height()));
        let text = text.trim();
        (!text.is_empty()).then(|| Self {
            text: text.to_owned(),
            left: bounds.left,
            top: bounds.top,
            right: bounds.right,
            bottom: bounds.bottom,
        })
    }
}

/// 引擎按词返回，丢掉了词之间有没有空格：由间距判断。标点（尤其是等宽字体里的）两侧本来就空，门槛要高一些。
///
/// 中日文字之间一律没有空格，排版特意拉开的（`密　码`）也一样：按关键词认出凭据与敏感内容的规则，以没有空格的文字为准。
fn join(words: &[Word], height: f32) -> String {
    let (width, count) = words
        .iter()
        .filter(|word| word.text.is_ascii())
        .fold((0.0, 0), |(width, count), word| (width + word.width(), count + word.len()));
    let advance = if count > 0 { width / count as f32 } else { 0.5 * height };
    let mut text = String::new();
    let mut previous: Option<(&Word, char)> = None;
    for word in words {
        let (Some(first), Some(last)) = (word.text.chars().next(), word.text.chars().last()) else { continue };
        if let Some((previous, end)) = previous {
            let threshold = match (is_full_width(end), is_full_width(first)) {
                (true, true) => f32::INFINITY,
                (false, false) if end.is_alphanumeric() && first.is_alphanumeric() => 0.3 * advance,
                (false, false) => 0.52 * advance,
                _ => 0.45 * advance,
            };
            if word.left - previous.right > threshold {
                text.push(' ');
            }
        }
        text.push_str(&word.text);
        previous = Some((word, last));
    }
    text
}

/// 数字与字母中间的全角标点改回半角（`3．12`、`4．8％`）：全角是中文引擎加上去的。
fn tidy(text: &str) -> String {
    let chars: Vec<char> = text.chars().collect();
    let ascii = |i: Option<usize>| i.and_then(|i| chars.get(i)).is_some_and(char::is_ascii_alphanumeric);
    let digit = |i: Option<usize>| i.and_then(|i| chars.get(i)).is_some_and(char::is_ascii_digit);
    let fixed = chars.iter().enumerate().map(|(i, &c)| {
        let (before, after) = (i.checked_sub(1), Some(i + 1));
        let between = ascii(before) && ascii(after);
        if ('！'..='～').contains(&c) && (between || (c == '％' && digit(before))) { half_width(c) } else { c }
    });
    fixed.collect()
}

/// 从上到下、从左到右。中线相差不多的算同一高度。
fn in_reading_order(mut lines: Vec<Line>) -> Vec<Line> {
    let middle = |line: &Line| line.top + line.bottom;
    lines.sort_by(|a, b| middle(a).total_cmp(&middle(b)));
    let mut start = 0;
    while start < lines.len() {
        let first = &lines[start];
        let limit = middle(first) + 0.5 * (first.bottom - first.top);
        let end = start + lines[start..].iter().take_while(|line| middle(line) <= limit).count();
        lines[start..end].sort_by(|a, b| a.left.total_cmp(&b.left));
        start = end;
    }
    lines
}

impl Word {
    /// 至少一点宽度，可以放心地作除数。
    fn width(&self) -> f32 {
        (self.right - self.left).max(0.1)
    }

    fn height(&self) -> f32 {
        self.bottom - self.top
    }

    fn len(&self) -> usize {
        self.text.chars().count()
    }

    /// 左右方向上与 `other` 重叠的宽度。
    fn shared(&self, other: &Word) -> f32 {
        (self.right.min(other.right) - self.left.max(other.left)).max(0.0)
    }

    /// 被 `others` 盖住的比例。
    fn covered<'a>(&self, others: impl IntoIterator<Item = &'a Word>) -> f32 {
        others.into_iter().map(|other| self.shared(other)).sum::<f32>() / self.width()
    }

    fn is_east_asian(&self) -> bool {
        self.text.chars().any(is_east_asian)
    }

    fn is_printable_ascii(&self) -> bool {
        self.text.chars().all(|c| c.is_ascii_graphic())
    }

    fn single(&self) -> Option<char> {
        let mut chars = self.text.chars();
        chars.next().filter(|_| chars.next().is_none())
    }

    fn is_punctuation(&self) -> bool {
        self.single().is_some_and(|c| PUNCTUATION.contains(c))
    }

    fn is_dot(&self) -> bool {
        self.single().is_some_and(|c| "．·・.".contains(c))
    }
}

fn chars(words: &[Word]) -> impl Iterator<Item = char> {
    words.iter().flat_map(|word| word.text.chars())
}

fn sort_by_left(words: &mut [Word]) {
    words.sort_by(|a, b| a.left.total_cmp(&b.left));
}

/// 几个词合起来的范围，文字为空。
fn union(words: &[Word]) -> Option<Word> {
    let (first, rest) = words.split_first()?;
    let mut bounds = Word { text: String::new(), ..*first };
    for word in rest {
        bounds.left = bounds.left.min(word.left);
        bounds.top = bounds.top.min(word.top);
        bounds.right = bounds.right.max(word.right);
        bounds.bottom = bounds.bottom.max(word.bottom);
    }
    Some(bounds)
}

/// 中日文字的标点。
const PUNCTUATION: &str = "，。、：；！？（）「」『』【】《》“”‘’…～￥％．·・〔〕［］";

/// 中文引擎读假名、读零碎笔画时给出的字符，正常的中文里很少见。
const SHARDS: &str = "℃〈〉亻冫丿刂亍彐仁匕乜丆丨乂厶亠凵匚冖扌讠氵忄纟钅阝卩卜乚乛丅丈丌兯仈礻朰〖〗";

/// 与笔画、偏旁相近的片假名：日文引擎读中文时会给出它们，不能说明是日文。
const KANA_LIKE_STROKES: &str = "イエオカクケタトニノハヒフヘミメロワー";

fn is_han(c: char) -> bool {
    matches!(c, '\u{3400}'..='\u{4dbf}' | '\u{4e00}'..='\u{9fff}' | '\u{f900}'..='\u{faff}' | '々' | '〇' | '〆')
}

fn is_kana(c: char) -> bool {
    matches!(c, 'ぁ'..='\u{309f}' | 'ァ'..='ヺ' | 'ー')
}

fn is_east_asian(c: char) -> bool {
    is_han(c) || is_kana(c)
}

/// 中日文字，以及它们的标点。
fn is_full_width(c: char) -> bool {
    is_east_asian(c)
        || PUNCTUATION.contains(c)
        || matches!(c, '\u{3001}'..='\u{303f}')
        || (half_width(c) != c && !half_width(c).is_ascii_alphanumeric())
}

/// 没有中日文的行里，单个的笔画状汉字其实是这些符号。
fn as_symbol(c: char) -> char {
    match c {
        '丨' => '|',
        '一' => '-',
        '十' => '+',
        '〉' => '>',
        '〈' | 'く' => '<',
        c => c,
    }
}

fn half_width(c: char) -> char {
    match c {
        '！'..='～' => char::from_u32(u32::from(c) - 0xfee0).unwrap_or(c),
        c => c,
    }
}

fn looks_like_digit(c: char) -> bool {
    "IlOoAS|JtT.,/".contains(c)
}

fn is_number(text: &str) -> bool {
    !text.is_empty() && text.chars().all(|c| c.is_ascii_digit() || ".,:/%".contains(c))
}

fn is_temperature(text: &str) -> bool {
    text.strip_suffix('℃').is_some_and(is_number)
}

#[derive(Clone, Copy, PartialEq)]
enum Variant {
    /// 只在简体中文里用。
    Simplified,
    /// 只在日文与繁体中文里用。
    Other,
}

/// 汉字的字形属于哪一边；两边都用、都不用的为 `None`。
/// 以系统自带的两张代码页为准：GB 2312 只收简体，932 收日文汉字（与繁体大多相同）。
fn variant(c: char) -> Option<Variant> {
    if !is_han(c) {
        return None;
    }
    let simplified = double_byte(c, 936).is_some_and(|[lead, trail]| (0xb0..=0xf7).contains(&lead) && trail >= 0xa1);
    match (simplified, double_byte(c, 932).is_some()) {
        (true, false) => Some(Variant::Simplified),
        (false, true) => Some(Variant::Other),
        _ => None,
    }
}

/// `c` 在一张双字节代码页里的编码。
fn double_byte(c: char, code_page: u32) -> Option<[u8; 2]> {
    let (mut utf16, mut bytes, mut missing) = ([0u16; 2], [0u8; 4], BOOL::default());
    let text = c.encode_utf16(&mut utf16);
    // SAFETY: 传入的指针都指向本函数里的变量。
    let written = unsafe {
        WideCharToMultiByte(
            code_page,
            WC_NO_BEST_FIT_CHARS,
            text,
            Some(&mut bytes),
            PCSTR::null(),
            Some(&raw mut missing),
        )
    };
    (written == 2 && !missing.as_bool()).then_some([bytes[0], bytes[1]])
}

#[cfg(test)]
mod tests {
    use super::*;

    /// `文字@左-右` 以空格分隔，同一高度。
    fn row(top: f32, words: &str) -> Vec<Word> {
        let word = |word: &str| {
            let (text, span) = word.rsplit_once('@').unwrap();
            let (left, right) = span.split_once('-').unwrap();
            let (left, right) = (left.parse().unwrap(), right.parse().unwrap());
            Word { text: text.into(), left, top, right, bottom: top + 10.0 }
        };
        words.split_whitespace().map(word).collect()
    }

    fn texts(latin: &[(f32, &str)], chinese: &[(f32, &str)], japanese: &[(f32, &str)]) -> Vec<String> {
        let rows = |lines: &[(f32, &str)]| lines.iter().map(|(top, words)| row(*top, words)).collect();
        let readings = Readings { latin: rows(latin), chinese: rows(chinese), japanese: rows(japanese) };
        merge(readings).into_iter().map(|line| line.text).collect()
    }

    #[test]
    fn latin_runs_in_a_chinese_row_come_from_the_latin_engine() {
        let latin = "Python@41-76 3.12@80-101 baseline,@140-185 GPU@192-214 12.4@253-274";
        let chinese = "用@27-37 Python@41-77 3@80-85 ．@87-88 12@89-101 跑@104-115 通@115-125 了@126-136 \
                       baseIine,@140-185 GPU@192-214 占@219-228 用@228-238 约@239-249 12@253-264 \
                       ．@266-268 4@268-274 GB@277-292";
        assert_eq!(
            texts(&[(0.0, latin)], &[(0.0, chinese)], &[]),
            ["用 Python 3.12 跑通了 baseline, GPU 占用约 12.4 GB"]
        );
        // 只装了中文：全角的小数点改回来。
        assert_eq!(texts(&[], &[(0.0, chinese)], &[]), ["用 Python 3.12 跑通了 baseIine, GPU 占用约 12.4 GB"]);
    }

    #[test]
    fn letters_misread_as_han_do_not_replace_words() {
        let latin = "Release@41-80 notes@84-112 for@116-131 version@134-171";
        let other = "Release@41-80 notes@84-112 for@116-131 代@134-146 rsion@147-171 0.4.1@175-198";
        assert_eq!(texts(&[(0.0, latin)], &[(0.0, other)], &[]), ["Release notes for version 0.4.1"]);
    }

    #[test]
    fn a_short_row_follows_the_nearest_row_whose_language_is_known() {
        let (chinese_title, japanese_title) = ((0.0, "予@20-30 足@30-40"), (0.0, "予@20-30 定@30-40"));
        let japanese = (15.0, "設@20-30 定@30-40 を@40-50 変@50-60 え@60-70 る@70-80");
        let garbage = (15.0, "設@20-30 定@30-40 变@50-60 〈@60-70");
        assert_eq!(texts(&[], &[chinese_title, garbage], &[japanese_title, japanese]), ["予定", "設定を変える"]);
        let chinese = (15.0, "这@20-30 是@30-40 设@40-50 置@50-60");
        let misread = (15.0, "適@20-30 是@30-40 設@40-50 置@50-60");
        assert_eq!(texts(&[], &[chinese_title, chinese], &[japanese_title, misread]), ["予足", "这是设置"]);
    }

    #[test]
    fn only_text_that_may_be_japanese_asks_for_the_japanese_engine() {
        let line = |words| looks_japanese(&row(0.0, words));
        assert!(line("室@0-10 進@10-20 陟@20-30 報@30-40 告@40-50"));
        assert!(line("丿@0-10 7@10-20 亻@20-30 儿@30-40 黑@40-50 丢@50-60 示@60-70"));
        assert!(!line("本@0-10 周@10-20 完@20-30 成@30-40 了@40-50 离@50-60 线@60-70 同@70-80 步@80-90"));
        assert!(!line("重@0-10 试@10-20 3@22-27 冫@30-35 欠@35-40 后@40-50 成@50-60 功@60-70"));
    }

    #[test]
    fn neighbours_read_into_a_latin_word_are_cut_off() {
        let latin = "VS@51-64 Code,@68-98 ;æCtrl+Shift+P,@105-186 iEä5@200-232";
        let chinese = "打@27-37 开@37-48 VS@51-64 C0de@68-94 ，@96-98 按@105-116 模@200-211 型@211-221 的@222-232";
        assert_eq!(texts(&[(0.0, latin)], &[(0.0, chinese)], &[]), ["打开 VS Code，按Ctrl+Shift+P, 模型的"]);
    }

    #[test]
    fn numbers_the_latin_engine_cannot_read_come_from_the_other() {
        let latin = "IIA@24-44 920C@81-107 96.50/00@130-170";
        let chinese =
            "约@10-20 11.4@24-44 度@48-58 到@58-68 了@67-77 92@81-93 ℃@94-107 率@116-126 96.5%@130-165 。@166-170";
        assert_eq!(texts(&[(0.0, latin)], &[(0.0, chinese)], &[]), ["约 11.4 度到了 92℃ 率 96.5%。"]);
    }

    #[test]
    fn dots_between_characters_are_broken_strokes() {
        let chinese = "层@10-20 ．@20-21 数@21-31 从@31-41 ·@43-45";
        assert_eq!(texts(&[], &[(0.0, chinese)], &[]), ["层数从。"]);
    }

    #[test]
    fn spaces_follow_the_gaps() {
        // 等宽字体：点号两侧空，但不是空格。
        let code = "local@1-38 .@41-43 revision@46-107 >=@116-130 remote@139-184";
        assert_eq!(texts(&[(0.0, code)], &[], &[]), ["local.revision >= remote"]);
    }

    #[test]
    fn chinese_and_japanese_characters_are_never_spaced() {
        // 两端对齐的标签、标点后的空白、长音两侧的空隙都不成为空格；拉丁字母与数字两侧的照旧。
        let chinese = "登@0-10 录@10-20 密@34-44 码@58-68 ：@68-71 请@80-90 在@90-100 24@104-116 小@120-130 时@130-140 \
                       内@140-150 改@150-160 ，@160-163 谢@172-182 谢@182-192";
        assert_eq!(texts(&[(0.0, "24@104-116")], &[(0.0, chinese)], &[]), ["登录密码：请在 24 小时内改，谢谢"]);
        let japanese = "サ@0-10 ー@12-20 バ@24-34 ー@36-44 の@50-60 パ@60-70 ス@70-80 ワ@80-90 ー@92-100 ド@102-112 \
                        、@112-116 「@126-130 設@130-140 定@140-150 」@150-154 で@164-174 3@178-184 回@188-198 〜@208-218 \
                        毎@228-238 日@238-248";
        assert_eq!(
            texts(&[(0.0, "3@178-184")], &[], &[(0.0, japanese)]),
            ["サーバーのパスワード、「設定」で 3 回〜毎日"]
        );
    }

    #[test]
    fn columns_become_separate_lines_in_reading_order() {
        let latin = [(20.0, "Bob@0-20 Mon@200-220"), (0.0, "Alice@0-28 Chen@31-55"), (1.0, "14:32@200-228")];
        assert_eq!(texts(&latin, &[], &[]), ["Alice Chen", "14:32", "Bob", "Mon"]);
    }

    #[test]
    fn slowly_descending_lines_keep_a_consistent_order() {
        let lines: Vec<(f32, String)> =
            (0..200).map(|i| (i as f32 * 1.5, format!("w{i}@{}-{}", i % 7 * 90, i % 7 * 90 + 20))).collect();
        let lines: Vec<(f32, &str)> = lines.iter().map(|(top, words)| (*top, words.as_str())).collect();
        assert_eq!(texts(&lines, &[], &[]).len(), 200);
    }

    #[test]
    fn variants_come_from_the_code_pages() {
        assert!(variant('设') == Some(Variant::Simplified) && variant('設') == Some(Variant::Other));
        assert!(variant('定').is_none() && variant('の').is_none());
    }
}
