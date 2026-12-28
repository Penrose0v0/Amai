//go:build amai_testcontrol

package assistant

import (
	"regexp"
	"sort"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

// 从问题里认出提到的日期（"昨天""11 月 6 日""上周"），供记忆检索直接取那几天的时间线。
// 对应 Sources/AmaiAssistant/DateMentions.swift，解析结果与它相同（testdata/spec/assistant/dates.jsonl）。
//
// 日期不出现在记忆条目的正文里，靠关键词或语义都搜不到"某一天做了什么"；这类问题又很常见，
// 所以由后端用规则解析，不依赖模型去调用工具。只认明确的写法，认不出就不取。
//
// Swift 用 NSRegularExpression（ICU），Go 的 regexp 是 RE2，有三处要对齐：
//   - `\d` 与 `\s` 在 ICU 里是 Unicode 的（\p{Nd}、[\t\n\f\r\p{Z}]），这里写成显式的字符类；
//     取数用的 Int(...) 只认 ASCII 数字，全角数字匹配得上但取不出数——照做；
//   - `\b` 在 ICU 里按 Unicode 的 \w 判断，RE2 的只认 ASCII：带 `\b` 的英文写法在一份"影子文本"上匹配，
//     影子文本把非 ASCII 的 \w 字符换成 `_`（UTF-16 长度不变），于是 ASCII 的 `\b` 给出与 ICU 相同的边界；
//   - RE2 没有后行断言：`(?<![\d年])` 用逐个起点的锚定匹配实现。
//
// 位置的单位照 Swift：正则命中的位置是 UTF-16 码元的偏移，相对日期词的位置是字形簇的个数（两者混在一起排序）。

// DateMentions 是解析结果。对应 DateMentions.Result。
type DateMentions struct {
	// Days 是明确提到的单独几天（当天 00:00），按出现顺序，最多 maxMentionedDays 个。
	Days []time.Time
	// 提到的一段时间（"这周""过去 5 天"），起止都是当天 00:00。HasRange 为 false 时没有。
	HasRange  bool
	RangeFrom time.Time
	RangeTo   time.Time
}

// IsEmpty 对应 Result.isEmpty。
func (d DateMentions) IsEmpty() bool { return len(d.Days) == 0 && !d.HasRange }

const (
	maxMentionedDays = 3
	maxRangeDays     = 14
)

const (
	reSpace = `[\t\n\f\r\p{Z}]`
	reDigit = `\p{Nd}`
	reMonth = `(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.?`
)

var (
	reFullDate   = regexp.MustCompile(`(?i)(` + reDigit + `{4})` + reSpace + `*[-/年.]` + reSpace + `*(` + reDigit + `{1,2})` + reSpace + `*[-/月.]` + reSpace + `*(` + reDigit + `{1,2})`)
	reMonthDay   = regexp.MustCompile(`^(?:(` + reDigit + `{1,2})` + reSpace + `*月` + reSpace + `*(` + reDigit + `{1,2})` + reSpace + `*[日号]?)`)
	reMonthFirst = regexp.MustCompile(`(?i)\b` + reMonth + reSpace + `+(` + reDigit + `{1,2})(?:st|nd|rd|th)?\b(?:,?` + reSpace + `*(` + reDigit + `{4}))?`)
	reDayFirst   = regexp.MustCompile(`(?i)\b(` + reDigit + `{1,2})(?:st|nd|rd|th)?` + reSpace + `+(?:of` + reSpace + `+)?` + reMonth + `(?:,?` + reSpace + `*(` + reDigit + `{4}))?`)
	reDaysAgo    = regexp.MustCompile(`(?i)(` + reDigit + `{1,2})` + reSpace + `*(?:天(?:之)?前|days?` + reSpace + `+ago|日前)`)
	reChineseDay = regexp.MustCompile(`(上上|上|这|本)?(?:周|星期|礼拜)([一二三四五六日天])`)
	reJapanDay   = regexp.MustCompile(`(先々週|先週|今週)?の?([月火水木金土日])曜`)
	reEnglishDay = regexp.MustCompile(`(?i)\b(?:(last|this|on)` + reSpace + `+)?(sunday|monday|tuesday|wednesday|thursday|friday|saturday)\b`)
	reAnyWeekday = regexp.MustCompile(`(?:周|星期|礼拜)[一二三四五六日天]`)
	reDayCount   = regexp.MustCompile(`(?i)(?:过去|最近|近|这|前)` + reSpace + `*(` + reDigit + `{1,2})` + reSpace + `*天|(?:last|past)` + reSpace + `+(` + reDigit + `{1,2})` + reSpace + `+days|(?:この|過去)` + reSpace + `*(` + reDigit + `{1,2})` + reSpace + `*日間`)
)

var monthNames = []string{"jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"}

// 相对的某一天。长的写法在前（"大前天"包含"前天"）。
var relativeDays = []struct {
	word string
	days int
}{
	{"大前天", -3}, {"前天", -2}, {"一昨日", -2}, {"おととい", -2}, {"day before yesterday", -2},
	{"昨天", -1}, {"昨日", -1}, {"昨晚", -1}, {"yesterday", -1}, {"last night", -1},
	{"今天", 0}, {"今日", 0}, {"今早", 0}, {"今晚", 0}, {"today", 0}, {"this morning", 0}, {"tonight", 0},
}

var (
	chineseWeekdays  = map[string]int{"一": 2, "二": 3, "三": 4, "四": 5, "五": 6, "六": 7, "日": 1, "天": 1}
	japaneseWeekdays = map[string]int{"月": 2, "火": 3, "水": 4, "木": 5, "金": 6, "土": 7, "日": 1}
	englishWeekdays  = map[string]int{"sunday": 1, "monday": 2, "tuesday": 3, "wednesday": 4, "thursday": 5, "friday": 6, "saturday": 7}
	japaneseModifier = map[string]string{"先々週": "lastlast", "先週": "last", "今週": "this"}
)

type regexMatch struct {
	position int
	groups   []string
}

// findAll 给出全部不重叠的匹配：位置是 positions 里的 UTF-16 偏移，没有参与匹配的分组是空字符串。
// text 是实际匹配的文本；positions 是用来计算位置的文本（两者的 UTF-16 偏移一一对应）。
func findAll(re *regexp.Regexp, text string) []regexMatch {
	var out []regexMatch
	for _, loc := range re.FindAllStringSubmatchIndex(text, -1) {
		out = append(out, regexMatch{position: utf16Length(text[:loc[0]]), groups: submatches(text, loc)})
	}
	return out
}

// findAllShadow 在影子文本上匹配（为了 `\b`），但分组的文字从 lower 里按同样的 UTF-16 范围取：
// 影子把 U+017F（ſ）换成了 s，而 Swift 的分组是原文——"ſep" 匹配得上，但 months.firstIndex(of: "ſep") 找不到。
func findAllShadow(re *regexp.Regexp, shadow, lower string) []regexMatch {
	// 影子的字节偏移 → UTF-16 偏移 → lower 的字节偏移。
	shadowUnits := make([]int, len(shadow)+1)
	units := 0
	for i, r := range shadow {
		shadowUnits[i] = units
		units += utf16Units(r)
	}
	shadowUnits[len(shadow)] = units
	lowerBytes := make(map[int]int, len(lower)+1)
	units = 0
	for i, r := range lower {
		lowerBytes[units] = i
		units += utf16Units(r)
	}
	lowerBytes[units] = len(lower)
	var out []regexMatch
	for _, loc := range re.FindAllStringSubmatchIndex(shadow, -1) {
		mapped := make([]int, len(loc))
		for i, b := range loc {
			if b < 0 {
				mapped[i] = -1
				continue
			}
			mapped[i] = lowerBytes[shadowUnits[b]]
		}
		out = append(out, regexMatch{position: shadowUnits[loc[0]], groups: submatches(lower, mapped)})
	}
	return out
}

func utf16Units(r rune) int {
	if r >= 0x10000 {
		return 2
	}
	return 1
}

func submatches(text string, loc []int) []string {
	groups := make([]string, len(loc)/2)
	for i := range groups {
		if loc[2*i] >= 0 {
			groups[i] = text[loc[2*i]:loc[2*i+1]]
		}
	}
	return groups
}

// swiftInt 对应 Int(String)：只认 ASCII 数字（分组里不会有符号）。
func swiftInt(s string) (int, bool) {
	if s == "" || len(s) > 18 {
		return 0, false
	}
	n := 0
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return 0, false
		}
		n = n*10 + int(s[i]-'0')
	}
	return n, true
}

// boundaryShadow 给出用于 `\b` 的影子文本：非 ASCII 的 \w 字符换成 `_`（辅助平面的换成两个，UTF-16 长度不变），
// U+017F（长 s，ICU 的忽略大小写匹配把它当作 s）换成 s，其余不变。
func boundaryShadow(lower string) string {
	var b strings.Builder
	b.Grow(len(lower))
	for _, r := range lower {
		switch {
		case r < utf8.RuneSelf:
			b.WriteRune(r)
		case r == 0x17F:
			b.WriteByte('s')
		case isRegexWord(r):
			b.WriteByte('_')
			if r >= 0x10000 {
				b.WriteByte('_')
			}
		default:
			b.WriteRune(r)
		}
	}
	return b.String()
}

func startOfDay(t time.Time, loc *time.Location) time.Time {
	y, m, d := t.In(loc).Date()
	return time.Date(y, m, d, 0, 0, 0, 0, loc)
}

// ParseDateMentions 对应 DateMentions.parse。
func ParseDateMentions(text string, now time.Time, loc *time.Location) DateMentions {
	today := startOfDay(now, loc)
	lower := swiftLower(text)
	shadow := boundaryShadow(lower)
	var result DateMentions
	type foundDay struct {
		position int
		day      time.Time
	}
	var found []foundDay

	add := func(day time.Time, ok bool, position int) {
		if !ok || day.After(today) {
			return
		}
		for _, f := range found {
			if f.day.Equal(day) {
				return
			}
		}
		found = append(found, foundDay{position, day})
	}
	offset := func(days int) time.Time { return today.AddDate(0, 0, days) }
	date := func(year int, hasYear bool, month, day int) (time.Time, bool) {
		if month < 1 || month > 12 || day < 1 || day > 31 {
			return time.Time{}, false
		}
		currentYear := today.Year()
		y := currentYear
		if hasYear {
			y = year
		}
		d := time.Date(y, time.Month(month), day, 0, 0, 0, 0, loc)
		if d.Day() != day {
			return time.Time{}, false
		}
		// 没写年份而日期在将来：指的是去年。
		if !hasYear && d.After(today) {
			d = time.Date(currentYear-1, time.Month(month), day, 0, 0, 0, 0, loc)
		}
		return d, true
	}
	number := func(s string) int {
		n, _ := swiftInt(s)
		return n
	}

	// 完整日期：2026-11-06、2026/11/6、2026年11月6日。
	for _, match := range findAll(reFullDate, lower) {
		year, hasYear := swiftInt(match.groups[1])
		day, ok := date(year, hasYear, number(match.groups[2]), number(match.groups[3]))
		add(day, ok, match.position)
	}
	// 月日：11月6日、11 月 6 号。前面不能紧跟数字或"年"（上一条已经处理）。
	for i, previous := 0, rune(-1); i < len(lower); {
		r, size := utf8.DecodeRuneInString(lower[i:])
		if previous >= 0 && (unicode.Is(unicode.Nd, previous) || previous == '年') {
			previous, i = r, i+size
			continue
		}
		loc := reMonthDay.FindStringSubmatchIndex(lower[i:])
		if loc == nil {
			previous, i = r, i+size
			continue
		}
		groups := submatches(lower[i:], loc)
		day, ok := date(0, false, number(groups[1]), number(groups[2]))
		add(day, ok, utf16Length(lower[:i]))
		previous, _ = utf8.DecodeLastRuneInString(lower[:i+loc[1]])
		i += loc[1]
	}
	// 英文月份：November 11th、Nov 11, 2026、11 November、the 11th of November。
	monthIndex := func(name string) int {
		for i, m := range monthNames {
			if m == name {
				return i + 1
			}
		}
		return 0
	}
	for _, match := range findAllShadow(reMonthFirst, shadow, lower) {
		month := monthIndex(match.groups[1])
		if month == 0 {
			continue
		}
		year, hasYear := swiftInt(match.groups[3])
		day, ok := date(year, hasYear, month, number(match.groups[2]))
		add(day, ok, match.position)
	}
	for _, match := range findAllShadow(reDayFirst, shadow, lower) {
		month := monthIndex(match.groups[2])
		if month == 0 {
			continue
		}
		year, hasYear := swiftInt(match.groups[3])
		day, ok := date(year, hasYear, month, number(match.groups[1]))
		add(day, ok, match.position)
	}
	// N 天前：3 天前、3天之前、3 days ago、3日前。
	for _, match := range findAll(reDaysAgo, lower) {
		if n, ok := swiftInt(match.groups[1]); ok && n > 0 {
			add(offset(-n), true, match.position)
		}
	}
	// 相对的某一天。
	type span struct{ start, end int }
	var covered []span
	for _, relative := range relativeDays {
		search := 0
		for {
			index := strings.Index(lower[search:], relative.word)
			if index < 0 {
				break
			}
			start := search + index
			end := start + len(relative.word)
			search = end
			overlaps := false
			for _, c := range covered {
				if start < c.end && c.start < end {
					overlaps = true
					break
				}
			}
			if overlaps {
				continue
			}
			covered = append(covered, span{start, end})
			add(offset(relative.days), true, characterCount(lower[:start]))
		}
	}
	// 星期几：周三、上周五、星期天。没有"上"时取最近的那一个（含今天）。
	current := int(today.Weekday()) + 1
	for _, match := range findAll(reChineseDay, lower) {
		weekday, ok := chineseWeekdays[match.groups[2]]
		if !ok {
			continue
		}
		back := (current - weekday + 7) % 7
		if match.groups[1] == "上" || match.groups[1] == "上上" {
			// 上周的那一天：先回到本周一，再往前数。
			sinceMonday := (current + 5) % 7
			targetFromMonday := (weekday + 5) % 7
			back = sinceMonday + 7 - targetFromMonday
			if match.groups[1] == "上上" {
				back += 7
			}
		}
		add(offset(-back), true, match.position)
	}
	// 日文与英文的星期几：先週の金曜日、今週の水曜、金曜日；last Friday、this Wednesday、on Monday。
	// "上 / 先週 / last"指上一个自然周的那一天，"这 / 今週 / this"指本周的那一天，没有修饰时取最近的那一个（含今天）。
	weekdayOffset := func(weekday int, modifier string) int {
		sinceMonday := (current + 5) % 7
		targetFromMonday := (weekday + 5) % 7
		switch modifier {
		case "last":
			return -(sinceMonday + 7 - targetFromMonday)
		case "lastlast":
			return -(sinceMonday + 14 - targetFromMonday)
		case "this":
			return targetFromMonday - sinceMonday
		default:
			return -((current - weekday + 7) % 7)
		}
	}
	namedWeekday := false
	for _, match := range findAll(reJapanDay, lower) {
		weekday, ok := japaneseWeekdays[match.groups[2]]
		if !ok {
			continue
		}
		namedWeekday = true
		add(offset(weekdayOffset(weekday, japaneseModifier[match.groups[1]])), true, match.position)
	}
	for _, match := range findAllShadow(reEnglishDay, shadow, lower) {
		weekday, ok := englishWeekdays[match.groups[2]]
		if !ok {
			continue
		}
		namedWeekday = true
		modifier := match.groups[1]
		if modifier == "on" {
			modifier = ""
		}
		add(offset(weekdayOffset(weekday, modifier)), true, match.position)
	}
	if reAnyWeekday.MatchString(lower) {
		namedWeekday = true
	}
	sort.SliceStable(found, func(i, j int) bool { return found[i].position < found[j].position })
	for i := 0; i < len(found) && i < maxMentionedDays; i++ {
		result.Days = append(result.Days, found[i].day)
	}

	// 一段时间。
	weekStart := today.AddDate(0, 0, -((current + 5) % 7))
	containsAny := func(words ...string) bool {
		for _, word := range words {
			if strings.Contains(lower, word) {
				return true
			}
		}
		return false
	}
	count, hasCount := 0, false
	if loc := reDayCount.FindStringSubmatchIndex(lower); loc != nil {
		for _, group := range submatches(lower, loc)[1:] {
			if n, ok := swiftInt(group); ok {
				count, hasCount = n, true
				break
			}
		}
	}
	switch {
	case hasCount && count > 0:
		result.HasRange, result.RangeFrom, result.RangeTo = true, offset(-(min(count, maxRangeDays) - 1)), today
	case !namedWeekday && containsAny("这周", "本周", "这星期", "这个星期", "this week", "今週"):
		from := weekStart
		if today.Before(from) {
			from = today
		}
		result.HasRange, result.RangeFrom, result.RangeTo = true, from, today
	case !namedWeekday && containsAny("上周", "上星期", "上个星期", "last week", "先週"):
		lastWeek := weekStart.AddDate(0, 0, -7)
		result.HasRange, result.RangeFrom, result.RangeTo = true, lastWeek, lastWeek.AddDate(0, 0, 6)
	case containsAny("这几天", "最近几天", "前几天", "过去几天", "past few days", "last few days", "ここ数日"):
		result.HasRange, result.RangeFrom, result.RangeTo = true, offset(-4), today
	}
	return result
}

// dayName 对应 MemoryDirectory.dayName：按给定时区取 YYYY-MM-DD。
func dayName(t time.Time, loc *time.Location) string { return t.In(loc).Format("2006-01-02") }

// parseDay 把 YYYY-MM-DD 换成当天 00:00（给定时区）。对应 MemoryDirectory.day(ofDailyFile:) 对文件名的解析：
// 按 "-" 切开（丢掉空段），恰好三个整数。
func parseDay(name string, loc *time.Location) (time.Time, bool) {
	var parts []int
	for _, part := range strings.Split(name, "-") {
		if part == "" {
			continue
		}
		n, ok := swiftInt(part)
		if !ok {
			continue
		}
		parts = append(parts, n)
	}
	if len(parts) != 3 {
		return time.Time{}, false
	}
	return time.Date(parts[0], time.Month(parts[1]), parts[2], 0, 0, 0, 0, loc), true
}
