package privacy

import (
	"sort"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/rivo/uniseg"
)

// Swift 的 String 按 Character（字形簇）计数、截取与比较；提示词里的截断位置与解析时的括号配对都依赖它。
//
// 这个文件是 internal/toolloop/characters.go 的副本（那边没有导出这些函数；见 chartables.go 的说明）：
// uniseg v0.4.7 实现的是 Unicode 15.0 的规则，没有 15.1 加入的 GB9c（印度系文字的合字），在它的结果上补上这一条。

type runeRange struct{ lo, hi rune }

func inRanges(r rune, ranges []runeRange) bool {
	i := sort.Search(len(ranges), func(i int) bool { return ranges[i].hi >= r })
	return i < len(ranges) && ranges[i].lo <= r
}

// endsWithLinkedConsonant 报告 cluster 是否以"辅音 +（可忽略的附加符号与连接符）*"结尾、其中至少有一个连接符：
// 后面紧跟辅音时，GB9c 不允许在这里断开。
func endsWithLinkedConsonant(cluster string) bool {
	sawLinker := false
	for len(cluster) > 0 {
		r, size := utf8.DecodeLastRuneInString(cluster)
		cluster = cluster[:len(cluster)-size]
		switch {
		case inRanges(r, conjunctLinkerRanges):
			sawLinker = true
		case inRanges(r, conjunctExtendRanges):
		default:
			return sawLinker && inRanges(r, conjunctConsonantRanges)
		}
	}
	return false
}

// firstCharacter 取出 s 开头的一个字形簇。state 初次调用传 -1，之后传上一次返回的值。
func firstCharacter(s string, state int) (character, rest string, newState int) {
	character, rest, _, state = uniseg.FirstGraphemeClusterInString(s, state)
	for rest != "" {
		next, _ := utf8.DecodeRuneInString(rest)
		if !inRanges(next, conjunctConsonantRanges) || !endsWithLinkedConsonant(character) {
			break
		}
		var more string
		more, rest, _, state = uniseg.FirstGraphemeClusterInString(rest, state)
		character = s[:len(character)+len(more)]
	}
	return character, rest, state
}

// characterCountExceeds 报告 s 的字形簇个数是否多于 n（对应 `s.count > n`），不必数完整个字符串。
func characterCountExceeds(s string, n int) bool {
	count, state := 0, -1
	for s != "" {
		_, s, state = firstCharacter(s, state)
		count++
		if count > n {
			return true
		}
	}
	return false
}

// characterPrefix 对应 Swift 的 String.prefix(n)：前 n 个字形簇。
func characterPrefix(s string, n int) string {
	rest, state := s, -1
	for ; n > 0 && rest != ""; n-- {
		_, rest, state = firstCharacter(rest, state)
	}
	return s[:len(s)-len(rest)]
}

// hasCharacterPrefix 对应 Swift 的 String.hasPrefix：prefix（ASCII）之后不能紧跟着与它的最后一个字符合成一个字形簇的码位
// （例如 `{` 后面跟一个组合用的重音符：Swift 眼里那是另一个字符，不是 `{`）。
func hasCharacterPrefix(s, prefix string) bool {
	if !strings.HasPrefix(s, prefix) {
		return false
	}
	return endsAtCharacterBoundary(s, len(prefix))
}

// endsAtCharacterBoundary 报告 s[:end] 的最后一个 ASCII 字节是否自成一个字形簇。
func endsAtCharacterBoundary(s string, end int) bool {
	if end == 0 || end >= len(s) {
		return true
	}
	character, _, _ := firstCharacter(s[end-1:], -1)
	return len(character) == 1
}

// indexOfCharacters 对应 Swift 的 `range(of:)`（ASCII 的 needle）：返回第一处出现的位置，要求匹配的末尾落在字形簇的边界上。
// 没有时返回 -1。
func indexOfCharacters(s, needle string) int {
	offset := 0
	for {
		found := strings.Index(s[offset:], needle)
		if found < 0 {
			return -1
		}
		start := offset + found
		if endsAtCharacterBoundary(s, start+len(needle)) {
			return start
		}
		offset = start + 1
	}
}

// trimWhitespaceAndNewlines 对应 `trimmingCharacters(in: .whitespacesAndNewlines)`。
func trimWhitespaceAndNewlines(s string) string {
	return strings.TrimFunc(s, func(r rune) bool { return inRanges(r, trimRanges) })
}

// trimWhitespace 对应 `trimmingCharacters(in: .whitespaces)`：Unicode 的 Zs 类别与制表符。
func trimWhitespace(s string) string {
	return strings.TrimFunc(s, func(r rune) bool { return r == '\t' || unicode.Is(unicode.Zs, r) })
}
