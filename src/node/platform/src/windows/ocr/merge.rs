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

/// 各引擎的输出：每个引擎若干行，每行若干词，一行里的词在同一高度上（见 [`levels`]）。没有运行的引擎为空。
#[derive(Clone, Default)]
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

/// 引擎的一行按高度拆开，通常只有一份。日文引擎认得竖排，会把上下排列的几个短标签（菜单、侧栏）当成竖着的一行；
/// 照它的分法，几行文字会混在一起。
pub(super) fn levels(words: Vec<Word>) -> Vec<Vec<Word>> {
    let mut levels: Vec<(Word, Vec<Word>)> = Vec::new();
    for word in words.into_iter().filter(|word| !word.text.trim().is_empty()) {
        let same = levels.iter_mut().find(|(bounds, _)| {
            word.bottom.min(bounds.bottom) - word.top.max(bounds.top) >= 0.3 * word.height().min(bounds.height())
        });
        match same {
            Some((bounds, words)) => {
                (bounds.top, bounds.bottom) = (bounds.top.min(word.top), bounds.bottom.max(word.bottom));
                words.push(word);
            }
            None => levels.push((word.clone(), vec![word])),
        }
    }
    levels.into_iter().map(|(_, words)| words).collect()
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

/// 中文引擎读出的一行里有没有中日文字。
pub(super) fn has_east_asian(line: &[Word]) -> bool {
    line.iter().any(Word::is_east_asian)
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
        let words = if (japanese && !row.is_latin() && !row.japanese.is_empty()) || row.chinese.is_empty() {
            compose(&row.japanese, &row.latin, &[])
        } else {
            compose(&row.chinese, &row.latin, &row.japanese)
        };
        let monospaced = is_monospaced(row, &rows);
        lines.extend(split(words).iter().filter_map(|words| Line::new(words, monospaced)));
    }
    in_reading_order(lines)
}

/// 图中的同一行文字，各引擎读出的词分别从左到右排列。
#[derive(Default)]
struct Row {
    latin: Vec<Word>,
    chinese: Vec<Word>,
    japanese: Vec<Word>,
    left: f32,
    top: f32,
    right: f32,
    bottom: f32,
}

impl Row {
    /// 左右方向上有没有重叠：并排的两栏不算。
    fn overlaps(&self, other: &Row) -> bool {
        self.left < other.right && other.left < self.right
    }

    fn distance(&self, other: &Row) -> f32 {
        ((self.top + self.bottom) - (other.top + other.bottom)).abs()
    }

    /// 整行都是拉丁字母与数字。日文引擎会把长串的代码读成假名；中文引擎遇到真的假名，给出的是汉字与笔画。
    fn is_latin(&self) -> bool {
        self.chinese.iter().map(Word::len).sum::<usize>() >= 4 && !self.chinese.iter().any(Word::is_east_asian)
    }

    /// 这一行是不是日文；看不出时为 `None`。
    fn is_japanese(&self) -> Option<bool> {
        if self.is_latin() {
            return None;
        }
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

/// 各引擎的行里，上下大半重合、左右有重叠或者紧挨着的是同一行。
fn rows(readings: Readings) -> Vec<Row> {
    let mut segments: Vec<(usize, Vec<Word>, Word)> = Vec::new();
    for (engine, lines) in [readings.latin, readings.chinese, readings.japanese].into_iter().enumerate() {
        for words in lines {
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
            let (gap, height) = (a.left.max(b.left) - a.right.min(b.right), a.height().min(b.height()));
            let vertical = a.bottom.min(b.bottom) - a.top.max(b.top);
            // 引擎会把一行长的文字分成几段，各段之间只隔一个空格。
            if (gap < 0.0 && vertical >= 0.5 * height) || (gap <= height && vertical >= 0.7 * height) {
                let (i, j) = (root(&mut group, i), root(&mut group, j));
                group[i] = j;
            }
        }
    }

    let mut rows: Vec<Option<Row>> = Vec::new();
    rows.resize_with(segments.len(), || None);
    for (i, (engine, words, bounds)) in segments.into_iter().enumerate() {
        let Word { left, top, right, bottom, .. } = bounds;
        let row = rows[root(&mut group, i)].get_or_insert_with(|| Row { left, top, right, bottom, ..Row::default() });
        (row.left, row.top) = (row.left.min(left), row.top.min(top));
        (row.right, row.bottom) = (row.right.max(right), row.bottom.max(bottom));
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

/// 这一行是不是等宽字体。等宽字体的词里，两个字符之间最多能空出大半个字符（`j`、`.` 的两侧），比例字体的空格也只有这么宽：
/// 不先分清，前者的长串会被切成几段，或者后者的词会连在一起。
///
/// 依据是这一行与它上下的几行：等宽字体里每个词的平均字宽都一样，空格至少有一个字符宽。两样都符合才算，看不出时当作比例字体。
fn is_monospaced(row: &Row, rows: &[Row]) -> bool {
    /// 看够这么多个词与间隔就下结论。
    const ENOUGH: usize = 8;
    let mut near: Vec<&Row> = rows.iter().filter(|other| other.overlaps(row)).collect();
    near.sort_by(|a, b| row.distance(a).total_cmp(&row.distance(b)));
    let (mut pitches, mut gaps) = (Vec::new(), Vec::new());
    for row in near {
        let words: Vec<&Word> = row.latin.iter().filter(|word| word.is_printable_ascii()).collect();
        // 比例字体里的数字通常也一样宽，只看字母多的词。宽度比字符数乘字宽少一点：首尾两侧的空白不在里面。
        let letters = |word: &Word| word.text.chars().filter(char::is_ascii_alphabetic).count();
        let long = words.iter().filter(|word| word.len() >= 4 && letters(word) * 2 >= word.len());
        pitches.extend(long.map(|word| word.width() / (word.len() as f32 - 0.35)));
        let advance = advance(&words).unwrap_or(1.0);
        let gap = |pair: &[&Word]| (pair[1].left - pair[0].right) / advance;
        gaps.extend(words.windows(2).map(gap).filter(|gap| (0.42..1.8).contains(gap)));
        if pitches.len() >= ENOUGH && gaps.len() >= ENOUGH {
            break;
        }
    }
    let (Some(pitch), Some(gap)) = (median(&mut pitches), median(&mut gaps)) else { return false };
    let even = pitches.iter().filter(|other| (*other / pitch - 1.0).abs() <= 0.05).count();
    pitches.len() >= 3 && even as f32 >= 0.6 * pitches.len() as f32 && gap >= 0.95
}

/// 平均一个字符有多宽。
fn advance(words: &[&Word]) -> Option<f32> {
    let count: usize = words.iter().map(|word| word.len()).sum();
    (count > 0).then(|| words.iter().map(|word| word.width()).sum::<f32>() / count as f32)
}

fn median(values: &mut [f32]) -> Option<f32> {
    values.sort_by(f32::total_cmp);
    values.get(values.len() / 2).copied()
}

/// 一行里取哪些词。`east` 是这一行所用语言的引擎，`latin` 是英文引擎，`spare` 是另一个中日文引擎。
fn compose(east: &[Word], latin: &[Word], spare: &[Word]) -> Vec<Word> {
    let mut words = match longest_run(east, latin) {
        0 | 1 => latin_row(latin.to_vec(), east),
        _ => mixed_row(east, latin, spare),
    };
    sort_by_left(&mut words);
    words
}

/// 最长的一串连续的中日文字有几个。拉丁字母偶尔会被读成单个汉字，连着两个以上才说明这一行真有中日文。
fn longest_run(east: &[Word], latin: &[Word]) -> usize {
    let east_asian: Vec<&Word> = east.iter().filter(|word| word.is_east_asian()).collect();
    let size = east_asian.iter().map(|word| word.height()).fold(1.0, f32::max);
    // 落在一个读得像样的长词里面的，是把词里的几个字母读成了汉字。连着三个以上的则是英文引擎把它们与后面的词连在了一起。
    let inside_a_word = |word: &Word| {
        latin.iter().any(|other| {
            word.shared(other) >= 0.5 * word.width()
                && other.len() >= 4
                && other.is_printable_ascii()
                && other.covered(east_asian.iter().copied()) < 0.5
        })
    };
    let (mut longest, mut run, mut outside, mut previous) = (0, 0, 0, None::<&Word>);
    for word in east {
        if !word.is_east_asian() {
            previous = None;
            continue;
        }
        if !previous.is_some_and(|previous| word.left - previous.right < 0.6 * size) {
            (run, outside) = (0, 0);
        }
        let count = word.text.chars().filter(|&c| is_east_asian(c)).count();
        run += count;
        outside += if inside_a_word(word) { 0 } else { count };
        longest = longest.max(if run >= 3 { run } else { outside });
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
            || (read > 0 && !(word.text.chars().all(is_code) && word.len() > read))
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
        if let Some(word) = trimmed(word, &mut words, &narrow) {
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
        // 英文引擎只认出这一串里的一部分时，用整串的。
        let inside = |other: &Word| other.is_printable_ascii() && other.shared(&word) >= 0.5 * other.width();
        let read: usize = words.iter().filter(|other| inside(other)).map(Word::len).sum();
        if read > 0 && read * 4 < word.len() * 3 {
            words.retain(|other| !inside(other));
        }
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

/// 英文引擎的词两端常连着旁边的中日文字（读成别的符号）：去掉那几个字符。
/// 整个落在词中间的汉字则是另一个引擎读错了，从 `east` 里去掉。没有剩下可用的内容时返回 `None`。
///
/// 去掉几个先按宽度估计，再与另一个引擎对这一段的读法（`narrow`）对一对：它把中日文字与拉丁字母分得很清楚。
fn trimmed(word: &Word, east: &mut Vec<Word>, narrow: &[Word]) -> Option<Word> {
    let advance = word.width() / word.len().max(1) as f32;
    let mut text: Vec<char> = word.text.chars().collect();
    let (mut left, mut right) = (word.left, word.right);
    let inside = |other: &Word| other.shared(word) >= 0.5 * other.width();
    for other in east.iter().filter(|other| inside(other)) {
        if other.left <= left + 0.8 * advance && other.right < right {
            left = other.right;
        }
    }
    for other in east.iter().rev().filter(|other| inside(other)) {
        if other.right >= right - 0.8 * advance && other.left > left {
            right = other.left;
        }
    }
    let rest = Word { left, right, ..word.clone() };
    let reading: Vec<char> = narrow
        .iter()
        .filter(|other| other.shared(&rest) >= 0.5 * other.width())
        .flat_map(|other| other.text.chars())
        .collect();
    if left > word.left {
        let count = ((left - word.left) / advance).round().max(1.0) as usize;
        text.drain(..aligned(&text, count, &reading));
    }
    if right < word.right {
        let count = ((word.right - right) / advance).round().max(1.0) as usize;
        text.reverse();
        text.drain(..aligned(&text, count, &reading.into_iter().rev().collect::<Vec<_>>()));
        text.reverse();
    }
    east.retain(|other| !(inside(other) && other.left >= left && other.right <= right));
    // 带重音的字母、`±` 之类几乎都来自读不出的中日文字；`Ø` 是带斜线的零。
    if text.is_empty() || text.iter().any(|&c| !is_slashed_zero(c) && matches!(c, '±' | 'À'..='ÿ')) {
        return None;
    }
    Some(Word { text: text.into_iter().collect(), left, right, ..word.clone() })
}

/// 去掉 `text` 开头的几个字符，剩下的才与 `reading` 从头对得上（六个字符里最多差一处）。
/// 都对不上时用按宽度估计的 `estimate`：中日文字比拉丁字母宽，这个估计往往偏多。
fn aligned(text: &[char], estimate: usize, reading: &[char]) -> usize {
    const HEAD: usize = 6;
    let estimate = estimate.min(text.len());
    let head = HEAD.min(reading.len());
    if head < 2 {
        return estimate;
    }
    let candidates = (1..=(estimate + 2).min(text.len().saturating_sub(head)))
        .map(|count| (differences(&text[count..count + head], reading), count.abs_diff(estimate), count));
    candidates.min().filter(|(differences, ..)| *differences <= head / HEAD).map_or(estimate, |(.., count)| count)
}

/// `head` 要改几处（换、多、少一个字符）才能与 `text` 的开头相同，不分大小写。
fn differences(head: &[char], text: &[char]) -> usize {
    let mut row: Vec<usize> = (0..=text.len().min(2 * head.len())).collect();
    for (i, a) in head.iter().enumerate() {
        let mut diagonal = std::mem::replace(&mut row[0], i + 1);
        for (j, b) in text.iter().take(2 * head.len()).enumerate() {
            let changed = diagonal + usize::from(!a.eq_ignore_ascii_case(b));
            diagonal = row[j + 1];
            row[j + 1] = changed.min(diagonal + 1).min(row[j] + 1);
        }
    }
    row.into_iter().min().unwrap_or(0)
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
    fn new(words: &[Word], monospaced: bool) -> Option<Self> {
        let bounds = union(words)?;
        let text = tidy(&join(words, bounds.height(), monospaced));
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
fn join(words: &[Word], height: f32, monospaced: bool) -> String {
    let ascii: Vec<&Word> = words.iter().filter(|word| word.text.is_ascii()).collect();
    let advance = advance(&ascii).unwrap_or(0.5 * height);
    let mut text = String::new();
    let mut previous: Option<(&Word, char)> = None;
    for word in words {
        let (Some(first), Some(last)) = (word.text.chars().next(), word.text.chars().last()) else { continue };
        if let Some((previous, end)) = previous {
            let threshold = match (is_full_width(end), is_full_width(first)) {
                (true, true) => f32::INFINITY,
                (false, false) if monospaced => 0.85 * advance,
                (false, false) if end.is_alphanumeric() && first.is_alphanumeric() => 0.36 * advance,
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

/// 拉丁字母与数字中间，读错的符号改回来：
/// - 全角标点（`3．12`、`4．8％`）是中文引擎加上去的；
/// - 连字符会读成破折号、长音或“一”，`x` 会读成乘号；
/// - 等宽字体里带斜线的零会读成 `Ø`；
/// - 全是大写的词里，`I` 会读成 `l`。
///
/// 破折号、乘号与 `Ø` 在普通文字里也有，只改编号与代码里的。
fn tidy(text: &str) -> String {
    let mut chars: Vec<char> = text.chars().collect();
    for run in chars.chunk_by_mut(|&a, &b| is_code(a) && is_code(b)) {
        let mut letters = run.iter().filter(|c| c.is_ascii_alphabetic() && **c != 'l');
        if letters.clone().count() >= 2 && letters.all(char::is_ascii_uppercase) {
            run.iter_mut().filter(|c| **c == 'l').for_each(|c| *c = 'I');
        }
        let looks_like_code = run.iter().any(|c| c.is_ascii_digit() || *c == '_')
            || run.windows(2).any(|pair| pair[0].is_ascii_lowercase() && pair[1].is_ascii_uppercase())
            // 单独的零，例如 `Ø`、`(Ø,Ø)`。
            || !run.iter().any(|c| c.is_ascii_alphabetic() || DASHES.contains(*c));
        if !looks_like_code {
            continue;
        }
        run.iter_mut().filter(|c| is_slashed_zero(**c)).for_each(|c| *c = '0');
        for i in 0..run.len() {
            let near = |i: Option<usize>, fits: fn(&char) -> bool| i.and_then(|i| run.get(i)).is_some_and(fits);
            let (before, after) = (i.checked_sub(1), Some(i + 1));
            let both = near(before, char::is_ascii_alphanumeric) && near(after, char::is_ascii_alphanumeric);
            let letter = near(before, char::is_ascii_alphabetic) || near(after, char::is_ascii_alphabetic);
            match run[i] {
                c if both && DASHES.contains(c) => run[i] = '-',
                '×' if letter || run[..i] == ['0'] => run[i] = 'x',
                _ => {}
            }
        }
    }
    let ascii = |i: Option<usize>| i.and_then(|i| chars.get(i)).is_some_and(char::is_ascii_alphanumeric);
    let digit = |i: Option<usize>| i.and_then(|i| chars.get(i)).is_some_and(char::is_ascii_digit);
    let fixed = chars.iter().enumerate().map(|(i, &c)| {
        let (before, after) = (i.checked_sub(1), Some(i + 1));
        let between = ascii(before) && ascii(after);
        if ('！'..='～').contains(&c) && (between || (c == '％' && digit(before))) { half_width(c) } else { c }
    });
    fixed.collect()
}

/// 编号与代码里会有的字符，连同它们会被读成的样子。
fn is_code(c: char) -> bool {
    c.is_ascii_graphic() || is_slashed_zero(c) || c == '×' || DASHES.contains(c)
}

fn is_slashed_zero(c: char) -> bool {
    matches!(c, 'Ø' | 'ø')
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

/// 连字符与会被它读成的字符。
const DASHES: &str = "—–―−ー一";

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
    fn long_strings_in_a_monospaced_font_stay_in_one_piece() {
        // 等宽字体每个字符占 10，`j` 两侧的空隙有大半个字符宽；空格处的间隔是它的两倍。
        let line = "let@0-26 token@40-86 value@100-146 AKIAj@160-206 9f2QxRjT@213-286 done@300-336";
        let expected = "let token value AKIAj9f2QxRjT done";
        assert_eq!(texts(&[(0.0, line)], &[], &[]), [expected]);
        // 这一行自己看不出来时，看上下几行。
        let short = "AKIAj@160-206 9f2QxRjT@213-286";
        assert_eq!(texts(&[(0.0, line), (15.0, short)], &[], &[]), [expected, "AKIAj9f2QxRjT"]);
        // 比例字体：同样宽的间隔就是空格。
        let prose = "While@0-30 minimal@36-78 tokens@84-122 AKIAj@128-164 9f2QxRjT@170-226 will@232-248";
        assert_eq!(texts(&[(0.0, prose)], &[], &[]), ["While minimal tokens AKIAj 9f2QxRjT will"]);
    }

    #[test]
    fn symbols_misread_inside_codes_are_restored() {
        for (read, expected) in [
            // 斜线零、连字符、`x`、大写词里的 `I`。
            ("xoxb-24419ø-01Ø9ー762一77A—1b", "xoxb-244190-0109-762-77A-1b"),
            ("×oxb-1234 (Ø,Ø) 0×1F", "xoxb-1234 (0,0) 0x1F"),
            ("AKlA9NHKL4KW", "AKIA9NHKL4KW"),
            // 普通文字里的照旧。
            ("smørrebrød Øresund", "smørrebrød Øresund"),
            ("one—two well–known 3 × 4 2×3", "one—two well–known 3 × 4 2×3"),
            ("All will", "All will"),
            // 全角标点只在拉丁字母与数字之间改。
            ("第一，3．12 与 4．8％", "第一，3.12 与 4.8%"),
        ] {
            assert_eq!(tidy(read), expected);
        }
    }

    #[test]
    fn the_cut_follows_the_other_engines_reading() {
        // 中文字比拉丁字母宽一倍，按宽度算会多切掉几个字符。
        let latin = "eumeÄü7AKlA07DDERL30GRRlRFR@37-436";
        let chinese =
            "配@37-55 置@57-74 项@76-94 的@96-113 值改@115-153 成@155-173 了@176-191 AKIA07DDERL30GRRIRFR@194-436";
        assert_eq!(texts(&[(0.0, latin)], &[(0.0, chinese)], &[]), ["配置项的值改成了AKIA07DDERL30GRRIRFR"]);
        // 另一个引擎把中间的连字符读成了别的，也对得上。
        let latin = "emmfiRü75442-8017-0573-2200@37-479";
        let chinese = "配@37-59 置@60-81 项@84-105 的@107-127 值@130-151 改@153-174 成@176-198 了@201-219 5442@223-279 \
                       一@281-290 801@292-329 在@332-354 0573@356-410 ．@413-421 2200@424-479";
        assert_eq!(texts(&[(0.0, latin)], &[(0.0, chinese)], &[]), ["配置项的值改成了5442-8017-0573-2200"]);
        // 整段读成了可以打印的字符。
        let latin = "*BRAKIAHU6G6KNTIWCAXKH8@38-469";
        let chinese = "密@38-63 钥@66-92 是@95-121 AKIAHU6G6KNTIWCAXKH8@123-469";
        assert_eq!(texts(&[(0.0, latin)], &[(0.0, chinese)], &[]), ["密钥是AKIAHU6G6KNTIWCAXKH8"]);
        // 末尾带着斜线零的不当成读坏的。
        let latin = "æü7xoxa-9564237Ø4228@20-240";
        let chinese = "值@20-39 是@40-59 xoxa@61-101 一@103-112 95642370@114-190 4228@195-240";
        assert_eq!(texts(&[(0.0, latin)], &[(0.0, chinese)], &[]), ["值是xoxa-956423704228"]);
    }

    #[test]
    fn a_string_the_latin_engine_read_only_in_part_comes_whole_from_the_other() {
        let latin = "rW1w10mZ4jp@612-762";
        let chinese = "内@132-152 容@155-175 为@178-198 npm_271dD7gHX14Vtzj@202-463 12FqxtQjXUrWIw10mZ4jp@465-762";
        assert_eq!(texts(&[(0.0, latin)], &[(0.0, chinese)], &[]), ["内容为npm_271dD7gHX14Vtzj12FqxtQjXUrWIw10mZ4jp"]);
        // 没有中文的行也一样，中间的连字符读成了破折号也不要紧。
        let latin = "admin@263-331 :@334-338 11kDYNJ@342-442 r.@759-778";
        let chinese = "admin@263-331 ：@334-338 11kDYNJyoy8NpfnWTedw@db—q01nj@342-750 r@759-769 .@773-778";
        assert_eq!(texts(&[(0.0, latin)], &[(0.0, chinese)], &[]), ["admin:11kDYNJyoy8NpfnWTedw@db-q01nj r."]);
    }

    #[test]
    fn code_the_japanese_engine_reads_as_kana_is_not_japanese() {
        let chinese = "mysql://app@36-140 :3NOVVBzSa85@144-300 ezllfwDyn@db@304-440";
        let japanese = "mysqい@36-80 「@82-87 app@90-140 :3NOVV8ZS@144-280 ににw@304-360 んれ@370-440";
        assert_eq!(texts(&[], &[(0.0, chinese)], &[(0.0, japanese)]), ["mysql://app:3NOVVBzSa85ezllfwDyn@db"]);
        // 旁边的短标签仍按附近看得出语言的行判断。
        let label = [(0.0, "横@0-20 索@20-40"), (30.0, chinese)];
        let known =
            [(0.0, "検@0-20 索@20-40"), (30.0, japanese), (60.0, "設@0-20 定@20-40 を@40-60 え@60-80 る@80-100")];
        let known_chinese = [label[0], label[1], (60.0, "設@0-20 定@20-40 〈@60-80")];
        assert_eq!(texts(&[], &known_chinese, &known)[0], "検索");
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
    fn stacked_labels_read_as_one_vertical_line_are_kept_apart() {
        // 日文引擎把上下排列的三个标签当成竖着的一行。
        let vertical: Vec<Word> = [(0.0, "検@0-10 索@10-20"), (15.0, "設@0-10 定@10-20"), (30.0, "戻@0-10 る@10-20")]
            .iter()
            .flat_map(|(top, words)| row(*top, words))
            .collect();
        let sentence = row(45.0, "変@0-10 更@10-20 を@20-30 保@30-40 存@40-50 し@50-60 ま@60-70 す@70-80");
        let japanese = [vertical, sentence].into_iter().flat_map(levels).collect();
        let readings = Readings { japanese, ..Readings::default() };
        let texts: Vec<String> = merge(readings).into_iter().map(|line| line.text).collect();
        assert_eq!(texts, ["検索", "設定", "戻る", "変更を保存します"]);
    }

    #[test]
    fn a_line_read_in_pieces_is_one_line() {
        // 中文引擎把一行分成两段，英文引擎只认出后一段。
        let chinese = [(0.0, "打@0-10 开@10-20 设@20-30 置@30-40"), (1.0, "Settings@44-90 page@95-120")];
        assert_eq!(texts(&[(0.0, "Settings@44-90 page@95-120")], &chinese, &[]), ["打开设置 Settings page"]);
        // 上下错开的不是同一行。
        let chinese = [(0.0, "打@0-10 开@10-20"), (6.0, "设@24-34 置@34-44")];
        assert_eq!(texts(&[], &chinese, &[]).len(), 2);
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
