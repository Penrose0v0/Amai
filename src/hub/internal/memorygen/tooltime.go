package memorygen

import (
	"time"
	"unicode"
)

// 工具参数里的时间：解析与 Swift 的 ObservationTools.parse（ObservationTools.swift:24-39）逐值相同。
//
// Swift 先用 ISO8601DateFormatter（默认选项，格式 yyyy-MM-dd'T'HH:mm:ssXXXXX，时区 GMT），再按本地时区依次用
// DateFormatter 的 "yyyy-MM-dd HH:mm:ss"、"yyyy-MM-dd'T'HH:mm:ss"、"yyyy-MM-dd HH:mm"，最后 "yyyy-MM-dd"。
// 两者底层都是 ICU 的 SimpleDateFormat，解析是宽松的。这里按观察到的行为重写（testdata/spec/memorygen/time.jsonl 的 5016 条解析，
// 另外用本机 Foundation 逐条试过各种分隔符、空白、时区写法），规则如下：
//
//   - 数字字段：先跳过空白（Unicode White_Space 与 Pattern_White_Space），可以有一个负号，然后是任意长度的十进制数字
//     （任何文字的数字，如全角、阿拉伯-印度数字）。月份字段也接受英文月名（全称或缩写，不区分大小写）。
//     取值范围：月 1–12，日 1–31，时 0–24，分、秒 0–59；年不限。超出某月天数、24 时等由日历顺延（2 月 30 日 = 3 月 2 日）。
//   - 字段之间的分隔符：与模式里的字符相同时吃掉这一个字符；否则日期字段之间的 "-" 可以换成 [-,./空白] 中的一串、
//     时间字段之间的 ":" 可以换成 [-.:空白] 中的一串；遇到这些集合以外的非数字字符时分隔符可以省略（"2026Jan-05"），
//     遇到数字则失败；"T" 必须原样出现；模式里的空格匹配一个或多个空白。
//   - DateFormatter：解析完之后剩下的只能是 Foundation 的 whitespace 字符（空格、制表符、不换行空格、U+2000–U+200B 等，
//     不含换行）。ISO8601DateFormatter 不检查时区之后的内容。
//   - 时区（只在 ISO 格式里）：Z / z，ISO 8601 偏移（ICU 的 parseOffsetISO8601，含它对 "+9:00"、"+25:00" 这类写法的取舍），
//     或 GMT / UTC / UT（不区分大小写）后面跟可选的偏移。
//   - 日历是 ICU 的公历：1582-10-15 之前按儒略历。
//   - 本地时间换成时刻：夏令时跳过的时间按跳过之前的偏移（落在跳变之后），重复的时间取后一次。
//   - 只给日期且 endOfDay 时加一天（Calendar.date(byAdding: .day)）：取解析出的时刻的本地时间（通常是 0 点；
//     0 点被跳过时是跳变之后的时间），日期加一，时间不变；结果重复时取前一次，被跳过时同上。
//
// 已知不同（见 vectors_time_test.go 的豁免）：Foundation 把 12000–12099 年当成两位年份（12026 解析为 2026 年），这里不模仿。

// FormatToolTime 是给模型看的时间格式：本地时间，到秒。对应 ObservationTools.format（ObservationTools.swift:13-20）。
func FormatToolTime(t time.Time, location *time.Location) string {
	return t.In(location).Format("2006-01-02 15:04:05")
}

// ParseToolTime 解析模型给的时间。endOfDay 为真且只给了日期时取这一天的结束（次日的开始）。
func ParseToolTime(text string, location *time.Location, endOfDay bool) (time.Time, bool) {
	runes := []rune(text)
	if fields, ok := parseICU(runes, isoPattern, false); ok {
		wall := fields.wallSeconds()
		return time.Unix(wall-int64(fields.offset), 0), true
	}
	for _, pattern := range localPatterns {
		if fields, ok := parseICU(runes, pattern, true); ok {
			return time.Unix(localToUnix(fields.wallSeconds(), location, false), 0), true
		}
	}
	fields, ok := parseICU(runes, dateOnlyPattern, true)
	if !ok {
		return time.Time{}, false
	}
	day := localToUnix(fields.wallSeconds(), location, false)
	if !endOfDay {
		return time.Unix(day, 0), true
	}
	// Calendar.date(byAdding: .day, value: 1, to: day)：取 day 的本地时间（0 点被跳过时是跳变之后的时间），
	// 日期加一天，时间不变，再换回时刻（重复时取前一次）。
	_, offset := time.Unix(day, 0).In(location).Zone()
	return time.Unix(localToUnix(day+int64(offset)+86_400, location, true), 0), true
}

// 模式里的一项：一个字段，或一个分隔符。
type icuItem struct {
	field   icuField
	literal rune
}

type icuField int

const (
	icuLiteral icuField = iota
	icuYear
	icuMonth
	icuDay
	icuHour
	icuMinute
	icuSecond
	icuZone
)

func lit(r rune) icuItem     { return icuItem{literal: r} }
func fld(f icuField) icuItem { return icuItem{field: f} }
func dateItems() []icuItem {
	return []icuItem{fld(icuYear), lit('-'), fld(icuMonth), lit('-'), fld(icuDay)}
}
func timeItems(s bool) []icuItem {
	items := []icuItem{fld(icuHour), lit(':'), fld(icuMinute)}
	if s {
		items = append(items, lit(':'), fld(icuSecond))
	}
	return items
}

var (
	isoPattern    = append(append(append(dateItems(), lit('T')), timeItems(true)...), fld(icuZone))
	localPatterns = [][]icuItem{
		append(append(dateItems(), lit(' ')), timeItems(true)...),
		append(append(dateItems(), lit('T')), timeItems(true)...),
		append(append(dateItems(), lit(' ')), timeItems(false)...),
	}
	dateOnlyPattern = dateItems()
)

type icuFields struct {
	year, month, day, hour, minute, second int64
	offset                                 int // 秒，只在 ISO 格式里
}

// wallSeconds 是这些字段表示的本地时间，按 UTC 算出的秒数（日历按 ICU 的公历顺延）。
func (f icuFields) wallSeconds() int64 {
	return (hybridJulianDay(f.year, f.month, f.day)-unixEpochJulianDay)*86_400 + f.hour*3600 + f.minute*60 + f.second
}

// parseICU 按一个模式解析整段文字。checkTrailing 为真时剩下的只能是 Foundation 的 whitespace（DateFormatter.date(from:)）。
func parseICU(text []rune, pattern []icuItem, checkTrailing bool) (icuFields, bool) {
	fields := icuFields{month: 1, day: 1}
	position := 0
	for index, item := range pattern {
		if item.field == icuLiteral {
			next, ok := matchICULiteral(text, position, item.literal, pattern, index)
			if !ok {
				return fields, false
			}
			position = next
			continue
		}
		// 字段之前的空白。
		for position < len(text) && (isUnicodeWhiteSpace(text[position]) || isPatternWhiteSpace(text[position])) {
			position++
		}
		if item.field == icuZone {
			offset, ok := parseICUZone(text, position)
			if !ok {
				return fields, false
			}
			fields.offset = offset
			// ISO8601DateFormatter 不检查时区之后的内容。
			position = len(text)
			continue
		}
		if item.field == icuMonth {
			if month, length := matchMonthName(text[position:]); length > 0 {
				fields.month = int64(month)
				position += length
				continue
			}
		}
		value, next, ok := parseICUInteger(text, position)
		if !ok {
			return fields, false
		}
		position = next
		switch item.field {
		case icuYear:
			fields.year = value
		case icuMonth:
			if value < 1 || value > 12 {
				return fields, false
			}
			fields.month = value
		case icuDay:
			if value < 1 || value > 31 {
				return fields, false
			}
			fields.day = value
		case icuHour:
			if value < 0 || value > 24 {
				return fields, false
			}
			fields.hour = value
		case icuMinute:
			if value < 0 || value > 59 {
				return fields, false
			}
			fields.minute = value
		case icuSecond:
			if value < 0 || value > 59 {
				return fields, false
			}
			fields.second = value
		}
	}
	if checkTrailing {
		for _, r := range text[position:] {
			if !isFoundationWhitespace(r) {
				return fields, false
			}
		}
	}
	return fields, true
}

// matchICULiteral 匹配模式里的一个分隔符，返回之后的位置。
func matchICULiteral(text []rune, position int, literal rune, pattern []icuItem, index int) (int, bool) {
	if literal == ' ' {
		start := position
		for position < len(text) && (isUnicodeWhiteSpace(text[position]) || isPatternWhiteSpace(text[position])) {
			position++
		}
		return position, position > start
	}
	// 双向控制符（U+200E 等）在分隔符的位置上一律跳过。
	for position < len(text) && isBidiControl(text[position]) {
		position++
	}
	if position < len(text) && text[position] == literal {
		return position + 1, true
	}
	ignorable := separatorSet(pattern, index)
	if ignorable == nil || !ignorable(literal) {
		return position, false
	}
	if position >= len(text) {
		return position, true
	}
	if ignorable(text[position]) {
		for position < len(text) && (ignorable(text[position]) || isBidiControl(text[position])) {
			position++
		}
		return position, true
	}
	if unicode.IsDigit(text[position]) {
		return position, false
	}
	// 别的字符：分隔符算作省略，由下一个字段决定能否解析。
	return position, true
}

// separatorSet 是一个分隔符可以换成的字符：日期字段之间是 [-,./空白]，时间字段之间是 [-.:空白]。
func separatorSet(pattern []icuItem, index int) func(rune) bool {
	if index+1 >= len(pattern) {
		return nil
	}
	switch pattern[index+1].field {
	case icuMonth, icuDay:
		return func(r rune) bool {
			return r == '-' || r == ',' || r == '.' || r == '/' || isUnicodeWhiteSpace(r)
		}
	case icuMinute, icuSecond:
		return func(r rune) bool {
			return r == '-' || r == '.' || r == ':' || isUnicodeWhiteSpace(r)
		}
	}
	return nil
}

// parseICUInteger 读一个整数：可以有负号，数字可以是任何文字的十进制数字。超过 9 位视为解析不了。
func parseICUInteger(text []rune, position int) (value int64, next int, ok bool) {
	negative := false
	if position < len(text) && text[position] == '-' {
		negative = true
		position++
	}
	digits := 0
	for position < len(text) {
		digit, isDigit := decimalDigitValue(text[position])
		if !isDigit {
			break
		}
		value = value*10 + int64(digit)
		digits++
		position++
		if digits > 9 {
			return 0, position, false
		}
	}
	if digits == 0 {
		return 0, position, false
	}
	if negative {
		value = -value
	}
	return value, position, true
}

// decimalDigitValue 是一个 Unicode 十进制数字（Nd）的值。
func decimalDigitValue(r rune) (int, bool) {
	if r >= '0' && r <= '9' {
		return int(r - '0'), true
	}
	if !unicode.Is(unicode.Nd, r) {
		return 0, false
	}
	for _, block := range unicode.Nd.R16 {
		if rune(block.Lo) <= r && r <= rune(block.Hi) {
			return int(r-rune(block.Lo)) % 10, true
		}
	}
	for _, block := range unicode.Nd.R32 {
		if rune(block.Lo) <= r && r <= rune(block.Hi) {
			return int(r-rune(block.Lo)) % 10, true
		}
	}
	return 0, false
}

var monthNames = [12][2]string{
	{"january", "jan"}, {"february", "feb"}, {"march", "mar"}, {"april", "apr"}, {"may", "may"}, {"june", "jun"},
	{"july", "jul"}, {"august", "aug"}, {"september", "sep"}, {"october", "oct"}, {"november", "nov"}, {"december", "dec"},
}

// matchMonthName 在开头找英文月名（最长的匹配），返回月份与长度（字符数）；没有时长度为 0。
func matchMonthName(text []rune) (month, length int) {
	for index, names := range monthNames {
		for _, name := range names {
			if len(name) > length && hasFoldedASCIIPrefix(text, name) {
				month, length = index+1, len(name)
			}
		}
	}
	return month, length
}

func hasFoldedASCIIPrefix(text []rune, prefix string) bool {
	if len(text) < len(prefix) {
		return false
	}
	for i := 0; i < len(prefix); i++ {
		if unicode.ToLower(text[i]) != rune(prefix[i]) {
			return false
		}
	}
	return true
}

// parseICUZone 解析时区（ICU 的 TimeZoneFormat，ISO 8601 样式、宽松模式），返回相对 UTC 的偏移（秒）。
func parseICUZone(text []rune, position int) (int, bool) {
	if position >= len(text) {
		return 0, false
	}
	switch first := text[position]; first {
	case 'Z', 'z':
		return 0, true
	case '+', '-':
		offset, ok := parseISOOffset(text, position+1)
		if !ok {
			break
		}
		if first == '-' {
			offset = -offset
		}
		return offset, true
	}
	return parseLocalizedGMT(text, position)
}

const (
	maxOffsetHour   = 23
	maxOffsetMinute = 59
	maxOffsetSecond = 59
)

func asciiDigit(text []rune, index int) int {
	if index < len(text) && text[index] >= '0' && text[index] <= '9' {
		return int(text[index] - '0')
	}
	return -1
}

// parseISOOffset 对应 ICU 的 parseOffsetISO8601（符号之后的部分）：先按带冒号的格式，只读到不超过两个字符时
// 再按不带冒号的格式，取读得更长的那个。
func parseISOOffset(text []rune, start int) (int, bool) {
	offset, length, ok := parseColonOffsetFields(text, start)
	if !ok {
		return 0, false
	}
	if length <= 2 {
		if basic, basicLength, basicOK := parseAbuttingOffsetFields(text, start); basicOK && basicLength > length {
			offset = basic
		}
	}
	return offset, true
}

// parseColonOffsetFields 对应 ICU 的 parseAsciiOffsetFields（分隔符 ':'，至少有小时）。
func parseColonOffsetFields(text []rune, start int) (offset, length int, ok bool) {
	values := [3]int{}
	lengths := [3]int{0, -1, -1}
	field := 0
	for index := start; index < len(text) && field <= 2; index++ {
		c := text[index]
		if c == ':' {
			if field == 0 {
				if lengths[0] == 0 {
					break
				}
				// 一位数的小时：ICU 在这里不移到下一个字段（之后的数字接着算进小时）。
			} else {
				if lengths[field] != -1 {
					break
				}
				lengths[field] = 0
			}
			continue
		} else if lengths[field] == -1 {
			break
		}
		digit := asciiDigit(text, index)
		if digit < 0 {
			break
		}
		values[field] = values[field]*10 + digit
		lengths[field]++
		if lengths[field] >= 2 {
			field++
		}
	}
	if lengths[0] == 0 {
		return 0, 0, false
	}
	if values[0] > maxOffsetHour {
		return (values[0] / 10) * 3600, 1, true
	}
	offset, length = values[0]*3600, lengths[0]
	if lengths[1] != 2 || values[1] > maxOffsetMinute {
		return offset, length, true
	}
	offset += values[1] * 60
	length += 1 + lengths[1]
	if lengths[2] != 2 || values[2] > maxOffsetSecond {
		return offset, length, true
	}
	return offset + values[2], length + 1 + lengths[2], true
}

// parseAbuttingOffsetFields 对应 ICU 的 parseAbuttingAsciiOffsetFields：最多 6 位 ASCII 数字，
// 按 H、HH、Hmm、HHmm、Hmmss、HHmmss 理解，不合法时去掉最后一位再试。
func parseAbuttingOffsetFields(text []rune, start int) (offset, length int, ok bool) {
	var digits []int
	for index := start; index < len(text) && len(digits) < 6; index++ {
		digit := asciiDigit(text, index)
		if digit < 0 {
			break
		}
		digits = append(digits, digit)
	}
	for count := len(digits); count > 0; count-- {
		var hour, minute, second int
		d := digits
		switch count {
		case 1:
			hour = d[0]
		case 2:
			hour = d[0]*10 + d[1]
		case 3:
			hour, minute = d[0], d[1]*10+d[2]
		case 4:
			hour, minute = d[0]*10+d[1], d[2]*10+d[3]
		case 5:
			hour, minute, second = d[0], d[1]*10+d[2], d[3]*10+d[4]
		case 6:
			hour, minute, second = d[0]*10+d[1], d[2]*10+d[3], d[4]*10+d[5]
		}
		if hour <= maxOffsetHour && minute <= maxOffsetMinute && second <= maxOffsetSecond {
			return hour*3600 + minute*60 + second, count, true
		}
	}
	return 0, 0, false
}

// parseLocalizedGMT 对应 ICU 的 parseOffsetDefaultLocalizedGMT：GMT、UTC 或 UT（不区分大小写），
// 后面可以跟符号与按 "H:mm:ss" 读的偏移（"GMT+0930" 是 +9 小时：观察到的 Foundation 行为，不按不带冒号的写法读）。
func parseLocalizedGMT(text []rune, position int) (int, bool) {
	matched := 0
	for _, name := range []string{"gmt", "utc", "ut"} {
		if hasFoldedASCIIPrefix(text[position:], name) {
			matched = len(name)
			break
		}
	}
	if matched == 0 {
		return 0, false
	}
	index := position + matched
	if index+1 >= len(text) {
		return 0, true
	}
	sign := 1
	switch text[index] {
	case '+':
	case '-':
		sign = -1
	default:
		return 0, true
	}
	index++
	offset, _ := parseDefaultOffsetFields(text, index)
	return sign * offset, true
}

// parseDefaultOffsetFields 对应 ICU 的 parseDefaultOffsetFields（分隔符 ':'）。
func parseDefaultOffsetFields(text []rune, start int) (offset, length int) {
	index := start
	hour, hourLength := parseOffsetFieldDigits(text, index, 1, 2, maxOffsetHour)
	if hourLength == 0 {
		return 0, 0
	}
	index += hourLength
	minute, second := 0, 0
	if index+1 < len(text) && text[index] == ':' {
		value, minuteLength := parseOffsetFieldDigits(text, index+1, 2, 2, maxOffsetMinute)
		if minuteLength > 0 {
			minute = value
			index += 1 + minuteLength
			if index+1 < len(text) && text[index] == ':' {
				value, secondLength := parseOffsetFieldDigits(text, index+1, 2, 2, maxOffsetSecond)
				if secondLength > 0 {
					second = value
					index += 1 + secondLength
				}
			}
		}
	}
	return hour*3600 + minute*60 + second, index - start
}

// parseOffsetFieldDigits 对应 ICU 的 parseOffsetFieldWithLocalizedDigits（最小值 0）。
func parseOffsetFieldDigits(text []rune, start, minDigits, maxDigits, maxValue int) (value, length int) {
	count := 0
	index := start
	for index < len(text) && count < maxDigits {
		digit, ok := decimalDigitValue(text[index])
		if !ok || value*10+digit > maxValue {
			break
		}
		value = value*10 + digit
		count++
		index++
	}
	if count < minDigits {
		return 0, 0
	}
	return value, index - start
}

// 儒略日：公历 1582-10-15 是 2299161；1970-01-01 是 2440588。
const (
	gregorianCutoverJulianDay = 2_299_161
	unixEpochJulianDay        = 2_440_588
)

// hybridJulianDay 是 ICU GregorianCalendar 的日期（年按天文纪年，月 1–12，日可以超出当月天数）对应的儒略日：
// 1582 年起按公历，之前按儒略历；1582 年里在改历之前的日期按儒略历（handleComputeJulianDay 的翻转）。
func hybridJulianDay(year, month, day int64) int64 {
	gregorian := year >= 1582
	julianDay := monthStartJulianDay(year, month, gregorian) + day - 1
	if gregorian != (julianDay >= gregorianCutoverJulianDay) {
		julianDay = monthStartJulianDay(year, month, !gregorian) + day - 1
	}
	return julianDay
}

func monthStartJulianDay(year, month int64, gregorian bool) int64 {
	a := (14 - month) / 12
	y := year + 4800 - a
	m := month + 12*a - 3
	days := (153*m+2)/5 + 365*y + floorDiv(y, 4) + 1
	if gregorian {
		return days - floorDiv(y, 100) + floorDiv(y, 400) - 32045
	}
	return days - 32083
}

func floorDiv(a, b int64) int64 {
	q := a / b
	if (a%b != 0) && ((a < 0) != (b < 0)) {
		q--
	}
	return q
}

// localToUnix 把本地时间（按 UTC 算出的秒数）换成时刻。夏令时跳过的时间按跳变之前的偏移（落在跳变之后）；
// 重复的时间取后一次（ICU 的默认），earlierRepeated 为真时取前一次（Foundation 的 Calendar 加减日期）。
func localToUnix(wall int64, location *time.Location, earlierRepeated bool) int64 {
	offsetAt := func(instant int64) int64 {
		_, offset := time.Unix(instant, 0).In(location).Zone()
		return int64(offset)
	}
	var candidates []int64
	for _, probe := range []int64{wall - 2*86_400, wall, wall + 2*86_400} {
		offset := offsetAt(probe)
		seen := false
		for _, c := range candidates {
			seen = seen || c == offset
		}
		if !seen {
			candidates = append(candidates, offset)
		}
	}
	var valid []int64
	for _, offset := range candidates {
		if offsetAt(wall-offset) == offset {
			valid = append(valid, wall-offset)
		}
	}
	pick := func(instants []int64, earliest bool) int64 {
		best := instants[0]
		for _, instant := range instants[1:] {
			if (earliest && instant < best) || (!earliest && instant > best) {
				best = instant
			}
		}
		return best
	}
	if len(valid) > 0 {
		return pick(valid, earlierRepeated)
	}
	// 跳过的时间：按跳变之前的偏移（较小的那个），结果落在跳变之后。
	all := make([]int64, len(candidates))
	for i, offset := range candidates {
		all[i] = wall - offset
	}
	return pick(all, false)
}

// isUnicodeWhiteSpace 是 Unicode 的 White_Space 属性。
func isUnicodeWhiteSpace(r rune) bool {
	switch {
	case r >= 0x09 && r <= 0x0D, r == 0x20, r == 0x85, r == 0xA0, r == 0x1680,
		r >= 0x2000 && r <= 0x200A, r == 0x2028, r == 0x2029, r == 0x202F, r == 0x205F, r == 0x3000:
		return true
	}
	return false
}

// isPatternWhiteSpace 是 Unicode 的 Pattern_White_Space 属性。
func isPatternWhiteSpace(r rune) bool {
	switch {
	case r >= 0x09 && r <= 0x0D, r == 0x20, r == 0x85, r == 0x200E, r == 0x200F, r == 0x2028, r == 0x2029:
		return true
	}
	return false
}

// isBidiControl 是 Unicode 的 Bidi_Control 属性。
func isBidiControl(r rune) bool {
	return r == 0x061C || r == 0x200E || r == 0x200F || (r >= 0x202A && r <= 0x202E) || (r >= 0x2066 && r <= 0x2069)
}
