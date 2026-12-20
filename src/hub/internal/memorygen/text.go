package memorygen

import (
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/Penrose0v0/Amai/host/internal/textrules"
)

// 写入校验用到的文字度量与措辞模式。纯函数，不读数据库。对应 MemoryText（MemoryText.swift）。
//
// 正则：Swift 的 NSRegularExpression 与 replacingOccurrences(of:with:options: .regularExpression) 用的是 ICU。
// Go 的 regexp 没有前瞻，`\b`、`\d`、`\s`、`\w` 也只认 ASCII，不分大小写时也只按简单折叠比较，
// 所以模式的原文保持与 Swift 逐字相同（下面的 xxxSource 常量），再由 icuToGo 机械地换成等价的 Go 写法：
//   - `\d`、`\s`、`\w`、`.` → 实测的 ICU 字符类（texttables.go）；
//   - `\b` → 消耗字符的守卫（"前面是开头或非词字符" / "后面是结尾或非词字符"，并照 ICU 的做法跳过 Grapheme_Extend
//     与格式控制字符）。这些模式里 `\b` 的另一侧总是拉丁字母，所以守卫与 ICU 的词边界等价；判断"有没有匹配"时
//     消耗掉守卫字符不影响结果；
//   - `(?!民)` → `(?:$|[^民])`，同样只用于判断有没有匹配；
//   - 不分大小写的字面串按 ICU 的完整大小写折叠展开（ß 对上 ss、ﬁ 对上 fi 等），见 expandFolds。
// 需要匹配位置的只有 framingPattern（替换），它的守卫单独处理，见 stripFraming。
// 做法与 host/internal/textrules/redact.go 的"锚定主体加守卫"相同。
//
// 例外：isDate 用的 String.range(of:options: .regularExpression) 在当前的 Foundation 上按字形簇匹配
// （`\d` 是 Character.isNumber），不是 ICU，见 IsDateText。
//
// 字符串相等：Swift 的 String ==、Set<String> 按规范等价比较，这里比较前先换成 NFD（swiftStringEqual、canonicalKey）。

// MARK: - 清理

// FlattenText 把模型给的文字变成单行：换行与制表符变成空格（连续的空白合成一个），去掉首尾空白与开头的列表符号。
// 对应 MemoryText.flatten（MemoryText.swift:13-29）。末尾的 trimmingCharacters(in: .whitespaces) 含 U+200B。
func FlattenText(raw string) string {
	var b strings.Builder
	b.Grow(len(raw))
	pendingSpace := false
	for _, r := range raw {
		if r == '\n' || r == '\r' || r == '\t' || r == ' ' {
			pendingSpace = true
			continue
		}
		if pendingSpace && b.Len() > 0 {
			b.WriteByte(' ')
		}
		pendingSpace = false
		b.WriteRune(r)
	}
	text := b.String()
	// Swift 的 hasPrefix("- ") 按 Character 比较：空格后面紧跟组合符号时，它们是同一个字符，不算这个前缀。
	if strings.HasPrefix(text, "- ") {
		first, rest, state := firstCharacter(text, -1)
		second, _, _ := firstCharacter(rest, state)
		if first == "-" && second == " " {
			text = text[2:]
		}
	}
	return trimWhitespace(text)
}

// HasForbiddenCharacters 报告文字里有没有不该出现在一条记录里的字符：控制字符、行分隔符与段分隔符、
// 改变文字显示方向的控制符。对应 MemoryText.hasForbiddenCharacters（MemoryText.swift:33-40）。
func HasForbiddenCharacters(text string) bool {
	for _, r := range text {
		switch {
		case r >= 0x202A && r <= 0x202E, r >= 0x2066 && r <= 0x2069, r == 0x2028, r == 0x2029:
			return true
		case inRanges(r, controlRanges):
			return true
		}
	}
	return false
}

// ContainsSecret 报告文字里有没有形态明确的凭据（密码、令牌、卡号）。对应 MemoryText.containsSecret（MemoryText.swift:44-46）。
func ContainsSecret(text string) bool {
	_, count := textrules.Redact(text)
	return count > 0
}

// MARK: - 相似度（沿用）

// NormalizeText 是比较用的规范化：只留字母与数字，转小写。对应 MemoryText.normalize（MemoryText.swift:51-53）。
// 按字形簇过滤：看每个字符的第一个标量，保留整个字符。返回的是新字符串，调用方要按它重新切分字形簇
// （与 Swift 的 String.filter 返回 String 一致：删掉一些字符之后，相邻的字符可能连成一个）。
func NormalizeText(text string) string {
	var b strings.Builder
	for _, character := range characters(swiftLowercased(text)) {
		if characterIsLetter(character) || characterIsNumber(character) {
			b.WriteString(character)
		}
	}
	return b.String()
}

// framingSource 与 MemoryText.framingPattern（MemoryText.swift:56）逐字相同：日期与"用户表示"这类转述框架
// 不构成新的说法，计算覆盖率前去掉。
const framingSource = `\d{4}\s*[-年./]\s*\d{1,2}\s*(月|[-./])?\s*(\d{1,2}\s*日?)?(中旬|上旬|下旬)?(那一周|那周|当天)?|用户(本人)?(自述|表示|提到|称|说)?|自述|据用户|(?i:\bthe user (said|says|stated|states|mentioned|mentions|reported|reports)( that)?\b|\baccording to the user\b)|ユーザー(本人)?(によると|は|が)?(述べた|言った|話した)?`

// textUnits 是计算覆盖率的单位：连续的 ASCII 字母 / 数字算一个单位（整个词），其他文字逐字。
// 对应 MemoryText.units（MemoryText.swift:60-76）。
func textUnits(text string) []string {
	var result []string
	var word strings.Builder
	for _, character := range characters(NormalizeText(text)) {
		if characterIsASCII(character) {
			word.WriteString(character)
			continue
		}
		if word.Len() > 0 {
			result = append(result, word.String())
			word.Reset()
		}
		result = append(result, character)
	}
	if word.Len() > 0 {
		result = append(result, word.String())
	}
	return result
}

// TextCoverage 是 text 的相邻单位二元组里，有多大比例出现在 source 里。对应 MemoryText.coverage（MemoryText.swift:79-91）。
func TextCoverage(text, source string) float64 {
	a := textUnits(stripFraming(text))
	b := textUnits(source)
	if len(a) < 2 {
		if len(a) == 0 {
			return 0
		}
		// b.contains(a[0])：String 的 == 是规范等价比较。
		for _, unit := range b {
			if swiftStringEqual(unit, a[0]) {
				return 1
			}
		}
		return 0
	}
	// Set<String> 同样按规范等价：键先换成 NFD。
	sourceGrams := make(map[string]struct{})
	for i := 0; i+1 < len(b); i++ {
		sourceGrams[canonicalKey(b[i]+"|"+b[i+1])] = struct{}{}
	}
	hit := 0
	for i := 0; i+1 < len(a); i++ {
		if _, ok := sourceGrams[canonicalKey(a[i]+"|"+a[i+1])]; ok {
			hit++
		}
	}
	return float64(hit) / float64(len(a)-1)
}

// NearlySameText 报告两段文字是否"几乎是同一句话"：互相覆盖都达到阈值。对应 MemoryText.nearlySame（MemoryText.swift:94-96）。
func NearlySameText(a, b string, threshold float64) bool {
	return TextCoverage(a, b) >= threshold && TextCoverage(b, a) >= threshold
}

// MARK: - 照抄判定（新定）

// verbatimSourceBudget 是参与照抄判定的证据原文总量上限（字符）（MemoryText.swift:101）。
const verbatimSourceBudget = 200_000

// compactCharacters 对应 verbatimFraction 里的 compact：Array(value.lowercased().filter { !$0.isWhitespace })。
// filter 返回新的 String，Array 按新字符串重新切分字形簇（去掉空白之后，两边的字符可能连成一个，例如两个区旗字母）。
func compactCharacters(value string) []string {
	var b strings.Builder
	for _, character := range characters(swiftLowercased(value)) {
		if !characterIsWhitespace(character) {
			b.WriteString(character)
		}
	}
	return characters(b.String())
}

// VerbatimFraction 是 text 里有多大比例落在"与某段证据原文逐字相同、连续不少于 runLength 个字符"的片段里。
// 对应 MemoryText.verbatimFraction（MemoryText.swift:107-128）。
func VerbatimFraction(text string, sources []string, runLength int) float64 {
	target := compactCharacters(text)
	if runLength <= 0 || len(target) < runLength {
		return 0
	}
	grams := make(map[string]struct{})
	budget := verbatimSourceBudget
	for _, source := range sources {
		if budget <= 0 {
			break
		}
		chars := compactCharacters(characterPrefix(source, budget))
		budget -= len(chars)
		if len(chars) < runLength {
			continue
		}
		for start := 0; start+runLength <= len(chars); start++ {
			grams[canonicalKey(strings.Join(chars[start:start+runLength], ""))] = struct{}{}
		}
	}
	if len(grams) == 0 {
		return 0
	}
	covered := make([]bool, len(target))
	for start := 0; start+runLength <= len(target); start++ {
		if _, ok := grams[canonicalKey(strings.Join(target[start:start+runLength], ""))]; ok {
			for i := start; i < start+runLength; i++ {
				covered[i] = true
			}
		}
	}
	count := 0
	for _, c := range covered {
		if c {
			count++
		}
	}
	return float64(count) / float64(len(target))
}

// MARK: - Health / Finance（沿用）

// diagnosisSource 与 MemoryText.diagnosisPattern（MemoryText.swift:134）逐字相同（不分大小写）。
const diagnosisSource = `确诊|诊断为|诊断出|被诊断|患有|罹患|得了.{0,6}(病|症|炎|癌)|diagnosed|\bsuffers? from\b|\bhas (a |an )?(disease|disorder|syndrome)|診断され|と診断|を患|罹患|にかかって`

// moneySource 与 MemoryText.moneyPattern（MemoryText.swift:140）逐字相同（不分大小写）。
const moneySource = `\d[\d,，.]*\s*(万|千|亿|億|k|m)?\s*(元|円|日元|美元|人民币|欧元|英镑|块|ドル|ユーロ|ポンド|yen|dollars?|euros?|pounds?|JPY|CNY|USD|EUR|GBP)|[¥￥$€£]\s*\d`

var (
	diagnosisPattern = regexp.MustCompile(icuToGo(diagnosisSource, true))
	moneyPattern     = regexp.MustCompile(icuToGo(moneySource, true))
)

// HasDiagnosisWording 报告文字里有没有诊断性措辞（只能出现在 Health 的"医学诊断"小节）。
func HasDiagnosisWording(text string) bool { return diagnosisPattern.MatchString(text) }

// MentionsMoney 报告文字里有没有提到金额。
func MentionsMoney(text string) bool { return moneyPattern.MatchString(text) }

// ParseAmount 是金额的数值：去掉千位分隔符后必须是一个有限的数；返回清理后的写法。
// 对应 MemoryText.amount（MemoryText.swift:149-154）。trimmingCharacters(in: .whitespaces) 含 U+200B，不含换行。
func ParseAmount(raw string) (string, bool) {
	cleaned := strings.ReplaceAll(strings.ReplaceAll(raw, ",", ""), "，", "")
	cleaned = trimWhitespace(cleaned)
	if cleaned == "" || !isSwiftFiniteDouble(cleaned) {
		return "", false
	}
	return cleaned, true
}

// isSwiftFiniteDouble 报告 Swift 的 Double(text) 是否给出一个有限的数（MemoryText.swift:152 的 Double(cleaned)、isFinite）。
// Swift 接受十进制与十六进制浮点数的写法（可带符号与指数），不接受首尾空白与下划线；十六进制只认小写的 "0x"
// （"0X1A" 是 nil，以参照向量为准）；"inf"、"nan" 不是有限的数。
func isSwiftFiniteDouble(text string) bool {
	if strings.ContainsAny(text, "_") || strings.Contains(text, "0X") {
		return false
	}
	body := strings.TrimLeft(text, "+-")
	if len(text)-len(body) > 1 || body == "" {
		return false
	}
	// 只放行数字开头或小数点开头的写法：排除 inf / infinity / nan。
	if c := body[0]; !(c >= '0' && c <= '9') && c != '.' {
		return false
	}
	if len(body) > 1 && body[0] == '0' && (body[1] == 'x' || body[1] == 'X') {
		// 十六进制：Swift 不要求有 p 指数，Go 要求。没有时补上 p0 再解析。
		if !strings.ContainsAny(body, "pP") {
			text += "p0"
		}
	}
	value, err := strconv.ParseFloat(text, 64)
	if err != nil {
		return false
	}
	return value == value && value-value == 0
}

// IsCurrencyCode 报告 code 是不是 ISO 货币代码的形状：三个大写拉丁字母。对应 MemoryText.isCurrency（MemoryText.swift:157-159）。
func IsCurrencyCode(code string) bool {
	if len(code) != 3 {
		return false
	}
	for i := 0; i < 3; i++ {
		if code[i] < 'A' || code[i] > 'Z' {
			return false
		}
	}
	return true
}

// IsDateText 报告 text 是不是 YYYY-MM-DD。对应 MemoryText.isDate（MemoryText.swift:162-164）：
// text.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression)。
//
// 参照向量表明这里不是 ICU，而是按字形簇匹配：`\d` 匹配一个 Character.isNumber 的字符（"①"、"Ⅳ"、"½"、
// "0" 加组合符号都算），`-` 匹配恰好是 "-" 的字符，`$` 只在真正的结尾（结尾的换行之前不算）。
// 所以等价于：正好十个字符，第 5、8 个是 "-"，其余是数字。
func IsDateText(text string) bool {
	chars := characters(text)
	if len(chars) != 10 {
		return false
	}
	for i, character := range chars {
		if i == 4 || i == 7 {
			if character != "-" {
				return false
			}
		} else if !characterIsNumber(character) {
			return false
		}
	}
	return true
}

// IsAttributeKey 报告 key 是不是结构化字段的键：小写拉丁字母与下划线。对应 MemoryText.isAttributeKey（MemoryText.swift:169-171）。
func IsAttributeKey(key string) bool {
	if key == "" {
		return false
	}
	for i := 0; i < len(key); i++ {
		if c := key[i]; !(c >= 'a' && c <= 'z') && c != '_' {
			return false
		}
	}
	return true
}

// MARK: - Social（新定，初值，待评测）

// SocialJudgement 是 Social 分区不接受的四类判断（MemoryText.swift:176-181）。值是给模型看的名称。
type SocialJudgement string

const (
	JudgementPersonality SocialJudgement = "性格"
	JudgementMotive      SocialJudgement = "动机"
	JudgementEmotion     SocialJudgement = "情绪"
	JudgementRapport     SocialJudgement = "关系好坏"
)

// 与 MemoryText.socialSources（MemoryText.swift:186-190）逐字相同（不分大小写）。
const (
	personalitySource = `性格|脾气|人品|为人(?!民)|内向|外向|自私|小气|固执|虚伪|傲慢|强势|难相处|好相处|情商|不靠谱|靠不住|斤斤计较|控制欲|\b(personality|temperament|introvert(ed)?|extrovert(ed)?|selfish|arrogant|stubborn|lazy|manipulative|narcissis\w+|passive[- ]aggressive|controlling|two[- ]faced|insecure)\b|人柄|内向的|外向的|わがまま|頑固|傲慢|自己中心`
	motiveSource      = `动机|别有用心|居心|故意|存心|其实是(为了|想)|无非是(为了|想)|想讨好|想利用|在利用|\b(ulterior motives?|motives?|on purpose|deliberately|secretly|just wants? to|is trying to (impress|manipulate|use))\b|動機|わざと|下心|魂胆`
	emotionSource     = `生气|愤怒|恼火|不高兴|不开心|不满|失望|嫉妒|吃醋|焦虑|沮丧|难过|伤心|很开心|心情(不好|很好|低落)|情绪(低落|激动|不稳定)|不耐烦|有怨气|记恨|\b(angry|upset|annoyed|jealous|resentful|disappointed|frustrated|furious|irritated|unhappy|anxious|depressed|bitter)\b|怒って|怒り|不機嫌|嫉妬|落ち込|がっかり|イライラ`
	rapportSource     = `关系(很|非常|比较|不太|不)?(好|差|紧张|亲密|疏远|融洽|恶化|僵|一般)|合不来|不和|有矛盾|闹翻|闹僵|讨厌|看不惯|看不起|不喜欢|喜欢上|暗恋|好感|反感|敌意|不信任|\b(gets? along|getting along|on (good|bad) terms|dislikes?|hates?|resents?|distrusts?|has a crush|fell out|falling out|tension between|strained relationship)\b|仲が(良|いい|悪)|不仲|嫌って|嫌い|険悪|好意|気まずい`
)

var socialPatterns = []struct {
	judgement SocialJudgement
	pattern   *regexp.Regexp
}{
	{JudgementPersonality, regexp.MustCompile(icuToGo(personalitySource, true))},
	{JudgementMotive, regexp.MustCompile(icuToGo(motiveSource, true))},
	{JudgementEmotion, regexp.MustCompile(icuToGo(emotionSource, true))},
	{JudgementRapport, regexp.MustCompile(icuToGo(rapportSource, true))},
}

// quotedPattern 与 MemoryText.quotedPattern（MemoryText.swift:195）相同：引号里的内容视为引述，不参与匹配。
var quotedPattern = regexp.MustCompile(`“[^”]*”|"[^"]*"|「[^」]*」|『[^』]*』`)

// SocialJudgements 是文字里直接说出的、Social 分区不接受的判断；没有时为空。
// 对应 MemoryText.socialJudgements（MemoryText.swift:198-203）。
func SocialJudgements(text string) []SocialJudgement {
	unquoted := quotedPattern.ReplaceAllLiteralString(text, " ")
	var result []SocialJudgement
	for _, entry := range socialPatterns {
		if entry.pattern.MatchString(unquoted) {
			result = append(result, entry.judgement)
		}
	}
	return result
}

// MARK: - ICU 正则的等价改写

// classOfRanges 把一张区间表写成方括号里的码位区间列表。
func classOfRanges(ranges []runeRange) string {
	var b strings.Builder
	for _, r := range ranges {
		if r.lo == r.hi {
			fmt.Fprintf(&b, `\x{%X}`, r.lo)
		} else {
			fmt.Fprintf(&b, `\x{%X}-\x{%X}`, r.lo, r.hi)
		}
	}
	return b.String()
}

// ICU 的几个字符类，全部取自实测表（texttables.go）。
var (
	// `\w`：[\p{Alphabetic}\p{Mark}\p{Decimal_Number}\p{Connector_Punctuation}\u200c\u200d]（按 ICU 的 Unicode 版本）。
	icuWordClass = classOfRanges(icuWordRanges)
	// 判断 `\b` 时跳过的字符：Grapheme_Extend 与格式控制字符（Cf）。当前位置上是这类字符时不是边界；
	// 往回找"前一个字符"时跳过它们（ICU RegexMatcher::isWordBoundary）。
	icuSkipClass = classOfRanges(icuBoundarySkipRanges)
	// `\d`：Unicode 的 Nd。
	icuDigitClass = `[` + classOfRanges(icuDigitRanges) + `]`
	// `\s`：White_Space（含 U+000B、U+0085）。
	icuSpaceClass = `[` + classOfRanges(icuSpaceRanges) + `]`
	// `.`：除行结束符（U+000A–U+000D、U+0085、U+2028、U+2029）以外的任意码位。
	icuDotClass = `[` + classOfRanges(icuDotRanges) + `]`
)

// isICUWordScalar 报告 r 是不是 ICU 的词字符（`\w`）。
func isICUWordScalar(r rune) bool { return inRanges(r, icuWordRanges) }

// isICUSkipScalar 报告 r 是不是 ICU 判断词边界时跳过的字符（见 icuSkipClass）。
func isICUSkipScalar(r rune) bool { return inRanges(r, icuBoundarySkipRanges) }

// icuBoundaryBefore 报告 text[:start] 之后、一个词字符之前是不是 ICU 的词边界：
// 往回跳过 Grapheme_Extend 与 Cf，找到的字符不是词字符（或已经到开头）。
func icuBoundaryBefore(text string, start int) bool {
	for start > 0 {
		previous, size := utf8.DecodeLastRuneInString(text[:start])
		if !isICUSkipScalar(previous) {
			return !isICUWordScalar(previous)
		}
		start -= size
	}
	return true
}

// icuTrailingGuard 是词尾边界：后面是结尾，或者一个既不是词字符、也不是被跳过的字符。
var icuTrailingGuard = `(?:$|[^` + icuWordClass + icuSkipClass + `])`

// icuLeadingGuard 是词首边界：前面是开头，或者一个既不是词字符、也不是被跳过的字符，再跟任意个被跳过的字符。
var icuLeadingGuard = `(?:^|[^` + icuWordClass + icuSkipClass + `])[` + icuSkipClass + `]*`

// ICU 在不分大小写时，多个字面字符连成的字符串（URX_STRING_I）按**完整**大小写折叠比较：输入里的一个字符
// 折叠成几个字符时，可以对上模式里连续的几个字母，但必须整个对上（不能只对上前一半或后一半）。
// 折叠结果全是拉丁字母的只有下面九个（CaseFolding.txt 的 F 项）；单个字面字符（URX_ONECHAR_I，例如量词前的
// 最后一个字母）只按简单折叠比较，与 Go 的 (?i) 相同（K→k、ſ→s 两边都有）。
var multiCharFolds = []struct {
	scalar rune
	folded string
}{
	{0x00DF, "ss"}, {0x1E9E, "ss"}, {0xFB00, "ff"}, {0xFB01, "fi"}, {0xFB02, "fl"},
	{0xFB03, "ffi"}, {0xFB04, "ffl"}, {0xFB05, "st"}, {0xFB06, "st"},
}

// expandFolds 把一段字面字母改写成"同时接受折叠成这几个字母的单个字符"的正则：在每个能对上某个折叠结果的位置
// 分出一支。模式里的字面串都很短，分支数有界。
func expandFolds(run string) string {
	lower := strings.ToLower(run)
	var from func(i int) string
	from = func(i int) string {
		var b strings.Builder
		for ; i < len(run); i++ {
			var alternatives []string
			for _, fold := range multiCharFolds {
				if strings.HasPrefix(lower[i:], fold.folded) {
					alternatives = append(alternatives, string(fold.scalar)+from(i+len(fold.folded)))
				}
			}
			if len(alternatives) > 0 {
				b.WriteString(`(?:` + run[i:i+1] + from(i+1))
				for _, alternative := range alternatives {
					b.WriteString(`|` + alternative)
				}
				b.WriteString(`)`)
				return b.String()
			}
			b.WriteByte(run[i])
		}
		return b.String()
	}
	return from(0)
}

func isASCIILetter(c byte) bool { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') }

// icuToGo 把下面这些 ICU 模式的原文换成等价的 Go 正则（只用于判断有没有匹配）。insensitive 对应
// NSRegularExpression 的 .caseInsensitive。
func icuToGo(source string, insensitive bool) string {
	pattern := icuToGoWithGuards(source, insensitive,
		func(int) string { return icuLeadingGuard },
		func(int) string { return icuTrailingGuard })
	if insensitive {
		return `(?i)` + pattern
	}
	return pattern
}

// icuToGoWithGuards 逐字改写 ICU 模式。只处理这些模式里实际出现的写法：
//   - `\d`、`\s`、`\w`、`.` 换成实测的字符类；
//   - `\b` 在开头、`|`、`(`、`:` 之后是词首边界，其余是词尾边界，由调用方给出改写；
//   - `(?!民)` 换成 `(?:$|[^民])`（只用于判断有没有匹配）；
//   - 不分大小写的范围里（整个模式，或 `(?i:…)` 之内），连续的字面字母按 ICU 的完整折叠展开（expandFolds）。
//     ICU 把量词前的最后一个字面字符单独拿出来（URX_ONECHAR_I），这里同样不把它算进字面串。
func icuToGoWithGuards(source string, insensitive bool, leading, trailing func(index int) string) string {
	var b strings.Builder
	inClass := false
	depth, insensitiveUntil := 0, -1
	leadingCount, trailingCount := 0, 0
	for i := 0; i < len(source); {
		switch {
		case inClass && source[i] == ']':
			inClass = false
			b.WriteByte(']')
			i++
		case inClass && strings.HasPrefix(source[i:], `\d`):
			b.WriteString(classOfRanges(icuDigitRanges))
			i += 2
		case inClass:
			_, size := utf8.DecodeRuneInString(source[i:])
			b.WriteString(source[i : i+size])
			i += size
		case strings.HasPrefix(source[i:], `(?!民)`):
			b.WriteString(`(?:$|[^民])`)
			i += len(`(?!民)`)
		case strings.HasPrefix(source[i:], `(?i:`):
			depth++
			if !insensitive {
				insensitive, insensitiveUntil = true, depth
			}
			b.WriteString(`(?i:`)
			i += len(`(?i:`)
		case source[i] == '(':
			depth++
			b.WriteByte('(')
			i++
		case source[i] == ')':
			if depth == insensitiveUntil {
				insensitive, insensitiveUntil = false, -1
			}
			depth--
			b.WriteByte(')')
			i++
		case strings.HasPrefix(source[i:], `\d`):
			b.WriteString(icuDigitClass)
			i += 2
		case strings.HasPrefix(source[i:], `\s`):
			b.WriteString(icuSpaceClass)
			i += 2
		case strings.HasPrefix(source[i:], `\w`):
			b.WriteString(`[` + icuWordClass + `]`)
			i += 2
		case strings.HasPrefix(source[i:], `\b`):
			atWordStart := i == 0 || source[i-1] == '|' || source[i-1] == '(' || source[i-1] == ':'
			if atWordStart {
				b.WriteString(leading(leadingCount))
				leadingCount++
			} else {
				b.WriteString(trailing(trailingCount))
				trailingCount++
			}
			i += 2
		case source[i] == '[':
			inClass = true
			b.WriteByte('[')
			i++
		case source[i] == '.':
			b.WriteString(icuDotClass)
			i++
		case isASCIILetter(source[i]):
			end := i
			for end < len(source) && isASCIILetter(source[end]) {
				end++
			}
			run := source[i:end]
			if end < len(source) && strings.ContainsRune("?*+{", rune(source[end])) && len(run) > 1 {
				// 量词只作用于最后一个字符：它是单独的 URX_ONECHAR_I。
				run = run[:len(run)-1]
			}
			if insensitive {
				b.WriteString(expandFolds(run))
			} else {
				b.WriteString(run)
			}
			i += len(run)
		default:
			_, size := utf8.DecodeRuneInString(source[i:])
			b.WriteString(source[i : i+size])
			i += size
		}
	}
	return b.String()
}

// framingPattern 是 framingSource 的 Go 写法。词首的 `\b` 换成空的具名组（l0、l1：标出命中的是英文的那两个分支，
// 边界由 stripFraming 对着原文检查）；词尾的 `\b` 换成具名组（t0、t1）里的守卫，匹配的实际结尾是守卫的起点。
var framingPattern = regexp.MustCompile(icuToGoWithGuards(framingSource, false,
	func(i int) string { return fmt.Sprintf(`(?P<l%d>)`, i) },
	func(i int) string { return fmt.Sprintf(`(?P<t%d>%s)`, i, icuTrailingGuard) }))

var (
	framingLeadGroups  = []int{framingPattern.SubexpIndex("l0"), framingPattern.SubexpIndex("l1")}
	framingTrailGroups = []int{framingPattern.SubexpIndex("t0"), framingPattern.SubexpIndex("t1")}
)

// stripFraming 对应 text.replacingOccurrences(of: framingPattern, with: "", options: .regularExpression)：
// 从左到右找不重叠的匹配并删掉。
//
// 英文的两个分支带词边界。词尾的边界写在正则里（守卫消耗的那个字符不算在匹配内）；词首的边界要看匹配起点
// 之前的那个字符，它可能已经被上一次匹配吃掉，所以对着原文检查：不成立时 ICU 会从下一个位置继续找
// （同一个起点上不会有别的分支匹配：各分支的首字符互不相同）。
func stripFraming(text string) string {
	var b strings.Builder
	emitted, search := 0, 0
	for search <= len(text) {
		loc := framingPattern.FindStringSubmatchIndex(text[search:])
		if loc == nil {
			break
		}
		start, end := search+loc[0], search+loc[1]
		english := false
		for k, group := range framingLeadGroups {
			if loc[2*group] < 0 {
				continue
			}
			english = true
			end = search + loc[2*framingTrailGroups[k]]
		}
		if english && !icuBoundaryBefore(text, start) {
			_, size := utf8.DecodeRuneInString(text[start:])
			search = start + size
			continue
		}
		b.WriteString(text[emitted:start])
		emitted, search = end, end
		if end == start {
			// 空匹配（这些分支都至少有一个字面字符，不会发生）：照 ICU 的做法前进一个字符，避免死循环。
			_, size := utf8.DecodeRuneInString(text[start:])
			if size == 0 {
				break
			}
			search = start + size
		}
	}
	b.WriteString(text[emitted:])
	return b.String()
}
