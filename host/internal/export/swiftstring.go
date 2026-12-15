package export

import (
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/rivo/uniseg"
	"golang.org/x/text/unicode/norm"
)

// Swift 的字符串操作按"字符"（字素簇）进行，相等按 Unicode 规范等价判断；Foundation 的查找与替换不在组合字符中间断开。
// 导出要与 Swift 逐字节一致，这些差别在少见的输入上（CRLF、组合字符）会改变结果，所以这里把用到的几种操作照原样实现，
// 而不是直接用 Go 的字节操作。每个函数注明它对应的 Swift 写法；swiftstring_test.go 里的期望值是在 Swift 6.4 /
// macOS 27 上实测得到的。

// swiftEqual 对应 Swift 的 String ==：规范等价。
func swiftEqual(a, b string) bool {
	if a == b {
		return true
	}
	if isASCII(a) && isASCII(b) {
		return false
	}
	return norm.NFC.String(a) == norm.NFC.String(b)
}

func isASCII(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] >= utf8.RuneSelf {
			return false
		}
	}
	return true
}

// isGraphemeBoundary 报告字节偏移 at 是不是 s 的一个字素簇边界。
func isGraphemeBoundary(s string, at int) bool {
	if at <= 0 || at >= len(s) {
		return true
	}
	// 两边都是 ASCII 且不是 CRLF：一定是边界。
	if s[at] < utf8.RuneSelf && s[at-1] < utf8.RuneSelf {
		return !(s[at-1] == '\r' && s[at] == '\n')
	}
	position, state, rest := 0, -1, s
	for len(rest) > 0 {
		var cluster string
		cluster, rest, _, state = uniseg.FirstGraphemeClusterInString(rest, state)
		position += len(cluster)
		if position == at {
			return true
		}
		if position > at {
			return false
		}
	}
	return true
}

// swiftHasPrefix 对应 String.hasPrefix：前缀必须结束在字符边界上（"- " 后面紧跟组合字符时不算）。
// 这里用到的前缀都是 ASCII，规范等价不会带来别的差别。
func swiftHasPrefix(s, prefix string) bool {
	return strings.HasPrefix(s, prefix) && isGraphemeBoundary(s, len(prefix))
}

// swiftHasSuffix 对应 String.hasSuffix：后缀必须开始在字符边界上（以 "\r\n" 结尾的字符串不以 "\n" 结尾）。
func swiftHasSuffix(s, suffix string) bool {
	return strings.HasSuffix(s, suffix) && isGraphemeBoundary(s, len(s)-len(suffix))
}

// foundationIndex 对应 String.range(of:)（Foundation，不带选项）：按字面查找，但匹配不能结束在组合字符之前
// （实测："-->\u{301}" 里找不到 "-->"；"\r\n" 里找得到 "\r"）。返回字节偏移，找不到时为 -1。
func foundationIndex(s, needle string) int {
	offset := 0
	for {
		i := strings.Index(s[offset:], needle)
		if i < 0 {
			return -1
		}
		end := offset + i + len(needle)
		if r, _ := utf8.DecodeRuneInString(s[end:]); end >= len(s) || !unicode.Is(unicode.M, r) {
			return offset + i
		}
		offset += i + 1
	}
}

// foundationReplaceAll 对应 String.replacingOccurrences(of:with:)，规则同 foundationIndex。
func foundationReplaceAll(s, needle, replacement string) string {
	if !strings.Contains(s, needle) {
		return s
	}
	var out strings.Builder
	rest := s
	for {
		i := foundationIndex(rest, needle)
		if i < 0 {
			out.WriteString(rest)
			return out.String()
		}
		out.WriteString(rest[:i])
		out.WriteString(replacement)
		rest = rest[i+len(needle):]
	}
}

// isWhitespaceSet 对应 CharacterSet.whitespaces（实测的成员：U+0009、U+0020、U+00A0、U+1680、U+2000–U+200B、
// U+202F、U+205F、U+3000）。
func isWhitespaceSet(r rune) bool {
	switch r {
	case 0x09, 0x20, 0xA0, 0x1680, 0x202F, 0x205F, 0x3000:
		return true
	}
	return r >= 0x2000 && r <= 0x200B
}

// isNewlineSet 对应 CharacterSet.newlines（U+000A–U+000D、U+0085、U+2028、U+2029）。
func isNewlineSet(r rune) bool {
	return (r >= 0x0A && r <= 0x0D) || r == 0x85 || r == 0x2028 || r == 0x2029
}

func isWhitespaceOrNewlineSet(r rune) bool { return isWhitespaceSet(r) || isNewlineSet(r) }

// trimFunc 对应 String.trimmingCharacters(in:)：按 Unicode 标量从两端去掉集合里的字符。
func trimFunc(s string, set func(rune) bool) string { return strings.TrimFunc(s, set) }

// isCharacterWhitespace 对应 Character.isWhitespace 对首个标量的判断（Unicode White_Space）。
func isCharacterWhitespace(r rune) bool {
	switch r {
	case 0x85, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
		return true
	}
	return (r >= 0x09 && r <= 0x0D) || r == 0x20 || (r >= 0x2000 && r <= 0x200A)
}

// graphemes 把字符串切成字素簇（Swift 的 Character）。
func graphemes(s string) []string {
	if isASCII(s) && !strings.Contains(s, "\r\n") {
		out := make([]string, len(s))
		for i := range s {
			out[i] = s[i : i+1]
		}
		return out
	}
	var out []string
	state, rest := -1, s
	for len(rest) > 0 {
		var cluster string
		cluster, rest, _, state = uniseg.FirstGraphemeClusterInString(rest, state)
		out = append(out, cluster)
	}
	return out
}

// splitCharacters 对应 String.split(whereSeparator:)（省略空段）：字符的首个标量满足 separator 时是分隔符。
func splitCharacters(s string, separator func(rune) bool) []string {
	var out []string
	var current strings.Builder
	flush := func() {
		if current.Len() > 0 {
			out = append(out, current.String())
			current.Reset()
		}
	}
	for _, cluster := range graphemes(s) {
		first, _ := utf8.DecodeRuneInString(cluster)
		if separator(first) {
			flush()
			continue
		}
		current.WriteString(cluster)
	}
	flush()
	return out
}

// splitSwiftLines 对应 String.split(separator: "\n", omittingEmptySubsequences: false)：
// "\r\n" 在 Swift 里是一个字符，不是分隔符。
func splitSwiftLines(s string) []string {
	var out []string
	start := 0
	for i := 0; i < len(s); i++ {
		if s[i] == '\n' && (i == 0 || s[i-1] != '\r') {
			out = append(out, s[start:i])
			start = i + 1
		}
	}
	return append(out, s[start:])
}

// lastSwiftNewline 对应 String.lastIndex(of: "\n")：最后一个不属于 "\r\n" 的换行；没有时为 -1。
func lastSwiftNewline(s string) int {
	for i := len(s) - 1; i >= 0; i-- {
		if s[i] == '\n' && (i == 0 || s[i-1] != '\r') {
			return i
		}
	}
	return -1
}

// removingPercentEncoding 对应 String.removingPercentEncoding：有不完整的 %XX、或解码后不是合法 UTF-8 时 ok 为 false。
func removingPercentEncoding(s string) (decoded string, ok bool) {
	if !strings.Contains(s, "%") {
		return s, true
	}
	out := make([]byte, 0, len(s))
	for i := 0; i < len(s); i++ {
		if s[i] != '%' {
			out = append(out, s[i])
			continue
		}
		if i+2 > len(s)-1 {
			return "", false
		}
		high, okHigh := hexValue(s[i+1])
		low, okLow := hexValue(s[i+2])
		if !okHigh || !okLow {
			return "", false
		}
		out = append(out, high<<4|low)
		i += 2
	}
	if !utf8.Valid(out) {
		return "", false
	}
	return string(out), true
}

func hexValue(c byte) (byte, bool) {
	switch {
	case c >= '0' && c <= '9':
		return c - '0', true
	case c >= 'a' && c <= 'f':
		return c - 'a' + 10, true
	case c >= 'A' && c <= 'F':
		return c - 'A' + 10, true
	default:
		return 0, false
	}
}
