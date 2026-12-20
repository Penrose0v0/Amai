package assistant

import (
	"strings"
	"unicode"
	"unicode/utf8"
)

// Swift 字符串操作的对应物。进入模型上下文的字符串要与 Swift 逐字节一致，所以这些细节照 Swift 的语义实现，
// 并由 testdata/spec/assistant 的参照向量核对。字形簇工具（characters.go、chartables.go）复制自 internal/toolloop。

// swiftLower 对应 String.lowercased()：逐码位的小写映射，U+0130 映射成两个码位。
// （与 internal/textrules 的 lower 相同。）
func swiftLower(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	for _, r := range s {
		if r == 0x130 {
			b.WriteString("i̇")
			continue
		}
		b.WriteRune(unicode.ToLower(r))
	}
	return b.String()
}

// trimWhitespace 对应 trimmingCharacters(in: .whitespacesAndNewlines)。
func trimWhitespace(s string) string {
	return strings.TrimFunc(s, func(r rune) bool { return inRanges(r, trimRanges) })
}

// isAlphabetic 是 Unicode 的 Alphabetic 派生属性：L* + Nl + Other_Alphabetic。
func isAlphabetic(r rune) bool {
	return unicode.IsLetter(r) || unicode.Is(unicode.Nl, r) || unicode.Is(unicode.Other_Alphabetic, r)
}

// isRegexWord 是 ICU 正则的 \w：[\p{Alphabetic}\p{Mark}\p{Decimal_Number}\p{Connector_Punctuation}‌‍]。
func isRegexWord(r rune) bool {
	return isAlphabetic(r) || unicode.IsMark(r) || unicode.Is(unicode.Nd, r) || unicode.Is(unicode.Pc, r) || r == 0x200C || r == 0x200D
}

func firstRune(s string) rune {
	r, _ := utf8.DecodeRuneInString(s)
	return r
}

// isNewlineCharacter 对应 Character.isNewline：首个码位是 U+000A–U+000D、U+0085、U+2028 或 U+2029。
func isNewlineCharacter(character string) bool {
	switch r := firstRune(character); {
	case r >= 0x0A && r <= 0x0D, r == 0x85, r == 0x2028, r == 0x2029:
		return true
	}
	return false
}

// isWhitespaceCharacter 对应 Character.isWhitespace：首个码位有 White_Space 属性。
func isWhitespaceCharacter(character string) bool {
	return inRanges(firstRune(character), whiteSpaceRanges)
}

// splitCharacters 对应 `split(whereSeparator:)`（omittingEmptySubsequences 为 true）：按字形簇判断分隔符，丢掉空段。
func splitCharacters(s string, isSeparator func(character string) bool) []string {
	var parts []string
	start, offset, state := -1, 0, -1
	rest := s
	for rest != "" {
		var character string
		character, rest, state = firstCharacter(rest, state)
		if isSeparator(character) {
			if start >= 0 {
				parts = append(parts, s[start:offset])
				start = -1
			}
		} else if start < 0 {
			start = offset
		}
		offset += len(character)
	}
	if start >= 0 {
		parts = append(parts, s[start:])
	}
	return parts
}

// splitNewline 对应 `split(separator: "\n")`：按字形簇比较，"\r\n" 是一个字形簇、不等于 "\n"。丢掉空段。
func splitNewline(s string) []string {
	return splitCharacters(s, func(character string) bool { return character == "\n" })
}

// normalizeForMatching 对应 MemoryHybridText.normalize：去重与匹配用的归一化，只保留字母与数字，转小写。
// Character.isLetter 看首个码位的 Alphabetic 属性，Character.isNumber 看首个码位有没有数值类型
// （这里与 internal/textrules 一样用一般类别 N 近似）；保留的是整个字形簇。
func normalizeForMatching(text string) string {
	var b strings.Builder
	lowered := swiftLower(text)
	state := -1
	for lowered != "" {
		var character string
		character, lowered, state = firstCharacter(lowered, state)
		if r := firstRune(character); isAlphabetic(r) || unicode.IsNumber(r) {
			b.WriteString(character)
		}
	}
	return b.String()
}

// clip 对应 ContextBuilder.clip：超过 limit 个字形簇时截断并加上 " […]"。
func clip(text string, limit int) string {
	if characterCount(text) > limit {
		return characterPrefix(text, limit) + " […]"
	}
	return text
}

// utf16Length 是 s 的 UTF-16 码元数（NSString 的长度与 NSRange 的位置用它计）。
func utf16Length(s string) int {
	n := 0
	for _, r := range s {
		if r >= 0x10000 {
			n += 2
		} else {
			n++
		}
	}
	return n
}

// MARK: 屏幕文字的相似度

// SameScreenThreshold 对应 ScreenTextSimilarity.sameScreenThreshold。
const SameScreenThreshold = 0.9

// screenLines 对应 ScreenTextSimilarity.lines：行内空白折叠后比较，单字符的行（多半是图标被识别成的字符）不计入。
func screenLines(text string) map[string]bool {
	lines := map[string]bool{}
	for _, line := range splitCharacters(text, isNewlineCharacter) {
		collapsed := strings.Join(splitCharacters(line, isWhitespaceCharacter), " ")
		if characterCount(collapsed) > 1 {
			lines[collapsed] = true
		}
	}
	return lines
}

// ScreenTextSimilarity 是两段屏幕文字按行集合的 Jaccard 相似度。对应 Sources/AmaiCore/ScreenFingerprint.swift
// 的 ScreenTextSimilarity.similarity（与感知层共用的定义）。
func ScreenTextSimilarity(a, b string) float64 {
	la, lb := screenLines(a), screenLines(b)
	if len(la) == 0 && len(lb) == 0 {
		return 1
	}
	shared := 0
	for line := range la {
		if lb[line] {
			shared++
		}
	}
	union := len(la) + len(lb) - shared
	if union == 0 {
		return 0
	}
	return float64(shared) / float64(union)
}

// IsSameScreenText 报告两段屏幕文字是否基本相同。对应 ContextBuilder.isSameScreenText。
func IsSameScreenText(a, b string, threshold float64) bool {
	return ScreenTextSimilarity(a, b) >= threshold
}
