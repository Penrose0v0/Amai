package overview

import "unicode"

// CueCount 数一行文字里"像是安排或请求"的通用线索，供概览挑摘录时参考：时间、请求与约定两类各算一分（0–2）。
// 只看字面，不针对任何应用，不理解语义。对应 Swift 的 `OverviewCues.count(in:)`（PerceptionOverviewCues.swift:17）。
//
// 一律按 Unicode 标量（rune）处理；小写只处理 ASCII。
func CueCount(text string) int {
	s := make([]rune, 0, len(text))
	for _, r := range text {
		if r >= 0x41 && r <= 0x5A {
			r += 0x20
		}
		s = append(s, r)
	}
	covered := make([]bool, len(s))
	when := hasNumericTime(s)
	ask := endsWithQuestion(s) || hasDeadlineSuffix(s)
	for index := range s {
		for _, candidate := range cueBuckets[s[index]] {
			if !cueMatches(candidate.word, s, index) {
				continue
			}
			if candidate.isTime {
				when = true
				for offset := range candidate.word {
					covered[index+offset] = true
				}
			} else {
				ask = true
			}
		}
	}
	if !when {
		when = hasMonthAbbreviation(s)
	}
	if !when && !ask {
		return 0
	}
	others := 0
	for index, r := range s {
		if !covered[index] && isAlphabetic(r) && !cueUnits[r] {
			others++
		}
	}
	if others < cueMinimumOtherScalars {
		return 0
	}
	count := 0
	if when {
		count++
	}
	if ask {
		count++
	}
	return count
}

// 只有时间、没有别的文字的行（菜单栏的时钟、表格里的日期列）不算：
// 去掉数字、标点与时间词之后至少还要有这么多个字母或汉字。
const cueMinimumOtherScalars = 4

// isAlphabetic 对应 `Unicode.Scalar.properties.isAlphabetic`（Unicode 的 Alphabetic 属性）：
// Alphabetic = Lu + Ll + Lt + Lm + Lo + Nl + Other_Alphabetic。与 internal/textrules 里的写法相同（本包不依赖其他内部包）。
//
// 另外，Apple 平台的 Swift 标准库把私用区里的 35 个码位（Apple 自己的字符）也算作字母：
// U+F882、F89A–F89E、F8A2–F8A7、F8B8、F8C1–F8D6。这是对全部 Unicode 标量逐个对照参照实现得到的（E21），照做。
func isAlphabetic(r rune) bool {
	if r >= 0xF882 && r <= 0xF8D6 {
		return r == 0xF882 || (r >= 0xF89A && r <= 0xF89E) || (r >= 0xF8A2 && r <= 0xF8A7) || r == 0xF8B8 || r >= 0xF8C1
	}
	return unicode.IsLetter(r) || unicode.Is(unicode.Nl, r) || unicode.Is(unicode.Other_Alphabetic, r)
}

var cueUnits = map[rune]bool{'周': true, '曜': true, '年': true, '月': true, '日': true, '号': true, '时': true, '時': true, '点': true}

type cueWord struct {
	word   []rune
	isTime bool
}

var cueTimeWords = []string{
	"周一", "周二", "周三", "周四", "周五", "周六", "周日", "星期", "礼拜", "明天", "后天", "今晚", "明早", "下周", "下个月", "月底", "上午", "下午", "晚上",
	"月曜", "火曜", "水曜", "木曜", "金曜", "土曜", "日曜", "来週", "明日", "明後日", "今夜", "午前", "午後",
	"monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", "tomorrow", "tonight", "next week",
	"january", "february", "march", "april", "june", "july", "august", "september", "october", "november", "december",
}

var cueAskWords = []string{
	"截止", "之前", "以前", "记得", "别忘", "请", "麻烦", "能不能", "可以吗", "提醒", "约好", "答应", "务必",
	"まで", "締め切り", "締切", "お願い", "忘れず", "リマインド", "参加",
	"deadline", "due ", "due:", " by ", "eod", "please", "remind", "can you", "could you", "don't forget", "i'll", "will send", "rsvp",
}

var cueMonths = func() [][]rune {
	var out [][]rune
	for _, month := range []string{"jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"} {
		out = append(out, []rune(month))
	}
	return out
}()

// cueBuckets 把关键词按首字符分桶。
var cueBuckets = func() map[rune][]cueWord {
	result := map[rune][]cueWord{}
	add := func(words []string, isTime bool) {
		for _, word := range words {
			scalars := []rune(word)
			result[scalars[0]] = append(result[scalars[0]], cueWord{scalars, isTime})
		}
	}
	add(cueTimeWords, true)
	add(cueAskWords, false)
	return result
}()

// cueMatches 对应 `OverviewCues.matches`：首字符由调用方保证相同（分桶），这里只比后面的。
func cueMatches(word []rune, s []rune, index int) bool {
	if index+len(word) > len(s) {
		return false
	}
	for offset := 1; offset < len(word); offset++ {
		if s[index+offset] != word[offset] {
			return false
		}
	}
	return true
}

func isDigit(r rune) bool { return r >= 0x30 && r <= 0x39 }

// hasNumericTime：`12/1`、`15:00`、`12 月`、`1 日`、`3 点`、`19時`、`3pm`：一到两位数字，后面（可隔一个空格）跟着分隔符或时间单位。
// 三位以上的数字、前面是"第"的（"第 5 点"）不算。对应 `OverviewCues.hasNumericTime`。
func hasNumericTime(s []rune) bool {
	index := 0
	for index < len(s) {
		if !isDigit(s[index]) {
			index++
			continue
		}
		begin := index
		for index < len(s) && isDigit(s[index]) {
			index++
		}
		length := index - begin
		if length > 2 {
			continue
		}
		if begin > 0 && (s[begin-1] == '第' || (begin > 1 && s[begin-1] == ' ' && s[begin-2] == '第')) {
			continue
		}
		// 前面紧挨着字母或小数点的数字是标识或版本号（`b12`、`0.33`）。
		if begin > 0 && ((isAlphabetic(s[begin-1]) && s[begin-1] < 0x80) || s[begin-1] == '.') {
			continue
		}
		next := index
		if next < len(s) && s[next] == ' ' {
			next++
		}
		if next >= len(s) {
			continue
		}
		unit := s[next]
		if unit == '月' || unit == '日' || unit == '号' || unit == '時' || unit == '时' || unit == '点' {
			return true
		}
		if (unit == '/' || unit == ':') && next == index && next+1 < len(s) && isDigit(s[next+1]) {
			// `12/1`、`15:00`；三段以上的 `a/b/c` 是路径或分数，也照样算。
			return true
		}
		if next+1 < len(s) && (unit == 'a' || unit == 'p') && s[next+1] == 'm' &&
			(next+2 >= len(s) || !isAlphabetic(s[next+2])) {
			return true
		}
	}
	return false
}

// hasMonthAbbreviation：`dec 4`、`dec. 4`：英文月份缩写后跟数字（前面不是字母）。对应 `OverviewCues.hasMonthAbbreviation`。
func hasMonthAbbreviation(s []rune) bool {
	for index := range s {
		if s[index] < 0x61 || s[index] > 0x7A {
			continue
		}
		if index > 0 && isAlphabetic(s[index-1]) {
			continue
		}
		for _, month := range cueMonths {
			if !cueMatches(month, s, index) || s[index] != month[0] {
				continue
			}
			next := index + 3
			if next < len(s) && s[next] == '.' {
				next++
			}
			if next < len(s) && s[next] == ' ' {
				next++
			}
			if next < len(s) && isDigit(s[next]) {
				return true
			}
		}
	}
	return false
}

var cueDeadlineBefore = map[rune]bool{
	'点': true, '时': true, '時': true, '日': true, '号': true, '一': true, '二': true, '三': true, '四': true, '五': true, '六': true, '末': true, '底': true,
}

func isWeekdayNumeral(r rune) bool {
	return r == '一' || r == '二' || r == '三' || r == '四' || r == '五' || r == '六'
}

// hasDeadlineSuffix：中文的"时间 + 前"：`10 点前`、`12 月 4 日前`、`周三前`、`月底前`。`三天前`、`两周前` 不算。
// 对应 `OverviewCues.hasDeadlineSuffix`。
func hasDeadlineSuffix(s []rune) bool {
	for index := range s {
		if s[index] != '前' || index == 0 {
			continue
		}
		previous := index - 1
		if s[previous] == ' ' && previous > 0 {
			previous--
		}
		scalar := s[previous]
		if isDigit(scalar) {
			return true
		}
		if !cueDeadlineBefore[scalar] {
			continue
		}
		// 周一……周六（星期几）之后才算；单独的"三前"之类不算。
		if isWeekdayNumeral(scalar) {
			if previous > 0 && (s[previous-1] == '周' || s[previous-1] == '期') {
				return true
			}
			continue
		}
		return true
	}
	return false
}

// endsWithQuestion：句中的问号也算，但代码里的 `?.`、`??`、`?)`、`a ? b : c` 不算。对应 `OverviewCues.endsWithQuestion`。
func endsWithQuestion(s []rune) bool {
	for index, scalar := range s {
		if scalar != '？' && scalar != '?' {
			continue
		}
		if scalar == '？' {
			return true
		}
		next, previous := ' ', ' '
		if index+1 < len(s) {
			next = s[index+1]
		}
		if index > 0 {
			previous = s[index-1]
		}
		if previous != '?' && previous != ' ' && (next == ' ' || next >= 0x2E80) {
			return true
		}
	}
	return false
}
