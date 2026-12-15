package assistant

import (
	"sort"
	"unicode/utf8"

	"github.com/rivo/uniseg"
)

// Swift 的 String 按 Character（字形簇）计数与截取；这里给出与它一致的切分。
//
// uniseg v0.4.7 实现的是 Unicode 15.0 的规则，没有 15.1 加入的 GB9c（印度系文字的合字：辅音 + 连接符 + 辅音不断开），
// 而 Swift 有。印地语等文字里合字很常见，所以在 uniseg 的结果上补上这一条，用到的码位表从 Swift 实测得到
// （chartables.go）。更晚才分配的码位上两边的属性仍可能不同，那是被接受的差异。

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

// characterCount 对应 Swift 的 String.count：字形簇的个数。
func characterCount(s string) int {
	count, state := 0, -1
	for s != "" {
		_, s, state = firstCharacter(s, state)
		count++
	}
	return count
}

// characterPrefix 对应 Swift 的 String.prefix(n)：前 n 个字形簇。
func characterPrefix(s string, n int) string {
	rest, state := s, -1
	for ; n > 0 && rest != ""; n-- {
		_, rest, state = firstCharacter(rest, state)
	}
	return s[:len(s)-len(rest)]
}

// characters 把 s 切成字形簇。
func characters(s string) []string {
	var result []string
	state := -1
	for s != "" {
		var character string
		character, s, state = firstCharacter(s, state)
		result = append(result, character)
	}
	return result
}
