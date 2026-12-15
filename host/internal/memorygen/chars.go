package memorygen

import (
	"sort"
	"strings"
	"unicode/utf8"

	"github.com/rivo/uniseg"
)

// Swift 的 String 按 Character（字形簇）计数、截取与过滤；这里给出与它一致的切分与字符属性。
//
// 切分：uniseg v0.4.7 实现的是 Unicode 15.0 的规则，Swift 6.4 是 Unicode 17.0。在 uniseg 的结果上补上差异：
//   - 15.1 加入的 GB9c（印度系文字的合字），码位表 conjunct*Ranges 从 Swift 实测得到（chartables.go，与
//     host/internal/agent 的同名表相同）；
//   - 16.0、17.0 新分配或改动的 Extend / SpacingMark / Prepend，以及 Swift 的 GB11 不当作 Extended_Pictographic
//     的码位（下面的表与常量）。
// 这些表与规则由逐码位的探测核对：testdata/graphemes.swift 在 Swift 里把每个码位放进十九种上下文求 String.count，
// 结果存为 testdata/graphemes.txt，TestGraphemeClustersMatchSwift 用同样的上下文逐一比较。
//
// 字符属性（isLetter、isNumber、isWhitespace、lowercased() 等）一律查 texttables.go 的实测表，不用 Go 的 unicode 包。

type runeRange struct{ lo, hi rune }

func inRanges(r rune, ranges []runeRange) bool {
	i := sort.Search(len(ranges), func(i int) bool { return ranges[i].hi >= r })
	return i < len(ranges) && ranges[i].lo <= r
}

// Unicode 16.0 / 17.0 新加的 Grapheme_Cluster_Break=Extend（uniseg 不认识，当作普通字符）。逐码位探测得到。
var newGraphemeExtendRanges = []runeRange{
	{0x897, 0x897}, {0x1ACF, 0x1ADD}, {0x1AE0, 0x1AEB}, {0x10D69, 0x10D6D}, {0x10EFA, 0x10EFC},
	{0x113B8, 0x113B8}, {0x113BB, 0x113C0}, {0x113C2, 0x113C2}, {0x113C5, 0x113C5}, {0x113C7, 0x113C9},
	{0x113CE, 0x113D0}, {0x113D2, 0x113D2}, {0x113E1, 0x113E2}, {0x11B60, 0x11B60}, {0x11B62, 0x11B64},
	{0x11B66, 0x11B66}, {0x11F5A, 0x11F5A}, {0x1611E, 0x16129}, {0x1612D, 0x1612F}, {0x1E5EE, 0x1E5EF},
	{0x1E6E3, 0x1E6E3}, {0x1E6E6, 0x1E6E6}, {0x1E6EE, 0x1E6EF}, {0x1E6F5, 0x1E6F5},
}

// Unicode 16.0 / 17.0 新加的 Grapheme_Cluster_Break=SpacingMark（与 Extend 的差别只在 GB11 的 Extend* 里不算）。
var newSpacingMarkRanges = []runeRange{
	{0x113B9, 0x113BA}, {0x113CA, 0x113CA}, {0x113CC, 0x113CD}, {0x11B61, 0x11B61}, {0x11B65, 0x11B65},
	{0x11B67, 0x11B67}, {0x1612A, 0x1612C},
}

// Unicode 16.0 起由 SpacingMark 改为 Extend 的码位（只影响 GB11 的 Extend*；GB9c 另有 conjunctExtendRanges）。
var spacingMarkNowExtendRanges = []runeRange{
	{0xCC0, 0xCC0}, {0xCC7, 0xCC8}, {0xCCA, 0xCCB}, {0x1715, 0x1715}, {0x1734, 0x1734}, {0x1B3B, 0x1B3B},
	{0x1B3D, 0x1B3D}, {0x1B43, 0x1B44}, {0x1BAA, 0x1BAA}, {0x1BF2, 0x1BF3}, {0xA953, 0xA953}, {0xA9C0, 0xA9C0},
	{0x111C0, 0x111C0}, {0x11235, 0x11235}, {0x1134D, 0x1134D}, {0x116B6, 0x116B6}, {0x1193D, 0x1193D}, {0x11F41, 0x11F41},
	{0x16FF0, 0x16FF1}, {0x1D166, 0x1D166}, {0x1D16D, 0x1D16D},
}

// uniseg 当作 Extended_Pictographic、Swift 的 GB11 却不当作的码位（GB11 两侧都不算）。逐码位探测得到；
// 它们都是没有 Emoji 属性的 Extended_Pictographic（例如 U+2605 ★、麻将牌），原因在 Swift 运行时的数据，以实测为准。
var notExtendedPictographicRanges = []runeRange{
	{0x2388, 0x2388}, {0x2605, 0x2605}, {0x2607, 0x260D}, {0x260F, 0x2610}, {0x2612, 0x2612}, {0x2616, 0x2617},
	{0x2619, 0x261C}, {0x261E, 0x261F}, {0x2621, 0x2621}, {0x2624, 0x2625}, {0x2627, 0x2629}, {0x262B, 0x262D},
	{0x2630, 0x2637}, {0x263B, 0x263F}, {0x2641, 0x2641}, {0x2643, 0x2647}, {0x2654, 0x265E}, {0x2661, 0x2662},
	{0x2664, 0x2664}, {0x2667, 0x2667}, {0x2669, 0x267A}, {0x267C, 0x267D}, {0x2680, 0x2685}, {0x2690, 0x2691},
	{0x2698, 0x2698}, {0x269A, 0x269A}, {0x269D, 0x269F}, {0x26A2, 0x26A6}, {0x26A8, 0x26A9}, {0x26AC, 0x26AF},
	{0x26B2, 0x26BC}, {0x26BF, 0x26C3}, {0x26C6, 0x26C7}, {0x26C9, 0x26CD}, {0x26D0, 0x26D0}, {0x26D2, 0x26D2},
	{0x26D5, 0x26E8}, {0x26EB, 0x26EF}, {0x26F6, 0x26F6}, {0x26FB, 0x26FC}, {0x26FE, 0x2701}, {0x2703, 0x2704},
	{0x270E, 0x270E}, {0x2710, 0x2711}, {0x2765, 0x2767}, {0x1F000, 0x1F003}, {0x1F005, 0x1F02B}, {0x1F030, 0x1F093},
	{0x1F0A0, 0x1F0AE}, {0x1F0B1, 0x1F0BF}, {0x1F0C1, 0x1F0CE}, {0x1F0D1, 0x1F0F5}, {0x1F10D, 0x1F10F}, {0x1F12F, 0x1F12F},
	{0x1F16C, 0x1F16F}, {0x1F1AD, 0x1F1AD}, {0x1F260, 0x1F265}, {0x1F322, 0x1F323}, {0x1F394, 0x1F395}, {0x1F398, 0x1F398},
	{0x1F39C, 0x1F39D}, {0x1F3F1, 0x1F3F2}, {0x1F3F6, 0x1F3F6}, {0x1F4FE, 0x1F4FE}, {0x1F546, 0x1F548}, {0x1F54F, 0x1F54F},
	{0x1F568, 0x1F56E}, {0x1F571, 0x1F572}, {0x1F57B, 0x1F586}, {0x1F588, 0x1F589}, {0x1F58E, 0x1F58F}, {0x1F591, 0x1F594},
	{0x1F597, 0x1F5A3}, {0x1F5A6, 0x1F5A7}, {0x1F5A9, 0x1F5B0}, {0x1F5B3, 0x1F5BB}, {0x1F5BD, 0x1F5C1}, {0x1F5C5, 0x1F5D0},
	{0x1F5D4, 0x1F5DB}, {0x1F5DF, 0x1F5E0}, {0x1F5E2, 0x1F5E2}, {0x1F5E4, 0x1F5E7}, {0x1F5E9, 0x1F5EE}, {0x1F5F0, 0x1F5F2},
	{0x1F5F4, 0x1F5F9}, {0x1F6C6, 0x1F6CA}, {0x1F6D3, 0x1F6D4}, {0x1F6E6, 0x1F6E8}, {0x1F6EA, 0x1F6EA}, {0x1F6F1, 0x1F6F2},
	{0x1F774, 0x1F77F}, {0x1F7D5, 0x1F7D9}, {0x1F8B0, 0x1F8BB}, {0x1F8C0, 0x1F8C1}, {0x1F8D0, 0x1F8D8}, {0x1FA00, 0x1FA57},
	{0x1FA60, 0x1FA6D},
}

const (
	// Unicode 16.0 新加的 Prepend（TULU-TIGALARI REPHA）。
	newPrepend = 0x113D1
	// Unicode 16.0 起不再是 Prepend 的码位（ZANABAZAR SQUARE CLUSTER-INITIAL LETTER RA），uniseg 仍当作 Prepend。
	formerPrepend = 0x11A3A
	// Unicode 16.0 起由 Extend 改为 SpacingMark 的码位（AHOM CONSONANT SIGN MEDIAL RA）。
	extendNowSpacingMark = 0x1171E
	zeroWidthJoiner      = 0x200D
)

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

// 下面几个判断借 uniseg 自己的切分结果得到它对旧码位的属性（uniseg 不导出属性表），再按 Swift 的差异修正。
// 只在少见的路径上用（下一个字符是新码位，或簇里有 ZWJ）。

// isGraphemeControl：r 是 CR、LF 或 Control（GB4、GB5）。只有它们与后面的 Extend 之间会断开。
func isGraphemeControl(r rune) bool {
	first, _, _, _ := uniseg.FirstGraphemeClusterInString(string(r)+"\U00000301", -1)
	return len(first) == utf8.RuneLen(r)
}

// isGraphemeAttaching：r 在 Swift 里是 Extend、SpacingMark 或 ZWJ（接在前一个字符上，GB9、GB9a）。
func isGraphemeAttaching(r rune) bool {
	if inRanges(r, newGraphemeExtendRanges) || inRanges(r, newSpacingMarkRanges) {
		return true
	}
	first, _, _, _ := uniseg.FirstGraphemeClusterInString("a"+string(r), -1)
	return len(first) > 1
}

// isGraphemeExtend：r 在 Swift 里是 Extend（GB11 的 Extend*）。
func isGraphemeExtend(r rune) bool {
	switch {
	case inRanges(r, newGraphemeExtendRanges), inRanges(r, spacingMarkNowExtendRanges):
		return true
	case inRanges(r, newSpacingMarkRanges), r == extendNowSpacingMark:
		return false
	}
	probe := "\U0001F44D" + string(r) + "\U0000200D\U0001F44D"
	first, _, _, _ := uniseg.FirstGraphemeClusterInString(probe, -1)
	return len(first) == len(probe)
}

// isExtendedPictographic：r 在 Swift 的 GB11 里算 Extended_Pictographic。
func isExtendedPictographic(r rune) bool {
	// 探测串里 ZWJ 之后的字符被连上，也可能是因为它本身接在前一个字符上（Extend、SpacingMark），这类不算。
	if inRanges(r, notExtendedPictographicRanges) || isGraphemeAttaching(r) {
		return false
	}
	probe := "\U0001F44D\U0000200D" + string(r)
	first, _, _, _ := uniseg.FirstGraphemeClusterInString(probe, -1)
	return len(first) == len(probe)
}

// endsWithEmojiJoiner 报告 cluster 是否以"Extended_Pictographic Extend* ZWJ"结尾（GB11 的左边，按 Swift 的属性）。
func endsWithEmojiJoiner(cluster string) bool {
	last, size := utf8.DecodeLastRuneInString(cluster)
	if last != zeroWidthJoiner {
		return false
	}
	cluster = cluster[:len(cluster)-size]
	for len(cluster) > 0 {
		r, size := utf8.DecodeLastRuneInString(cluster)
		cluster = cluster[:len(cluster)-size]
		if !isGraphemeExtend(r) {
			return isExtendedPictographic(r)
		}
	}
	return false
}

// unisegCluster 是 uniseg 切出的下一个字形簇，按 Swift 的属性修正 uniseg 多连上的两种情形（断开之后从头开始，
// state 传 -1）：
//   - U+11A3A：Swift 里它不是 Prepend，后面跟的不是 Extend、SpacingMark、ZWJ 时在它之后断开；
//   - GB11：ZWJ 之后连上的 Extended_Pictographic，按 Swift 的属性（notExtendedPictographicRanges、
//     U+1171E 不是 Extend）不成立时在 ZWJ 之后断开。
func unisegCluster(s string, state int) (cluster, rest string, newState int) {
	cluster, rest, _, newState = uniseg.FirstGraphemeClusterInString(s, state)
	if cut := unisegOverjoined(cluster); cut > 0 {
		return s[:cut], s[cut:], -1
	}
	return cluster, rest, newState
}

// unisegOverjoined 返回 cluster 里第一个按 Swift 应当断开的位置；没有时返回 0。
func unisegOverjoined(cluster string) int {
	if !strings.ContainsRune(cluster, formerPrepend) && !strings.ContainsRune(cluster, zeroWidthJoiner) {
		return 0
	}
	for i, r := range cluster {
		end := i + utf8.RuneLen(r)
		if end == len(cluster) {
			break
		}
		next, _ := utf8.DecodeRuneInString(cluster[end:])
		switch r {
		case formerPrepend:
			if !isGraphemeAttaching(next) {
				return end
			}
		case zeroWidthJoiner:
			if !isGraphemeAttaching(next) && !(isExtendedPictographic(next) && endsWithEmojiJoiner(cluster[:end])) {
				return end
			}
		}
	}
	return 0
}

// firstCharacter 取出 s 开头的一个字形簇。state 初次调用传 -1，之后传上一次返回的值。
func firstCharacter(s string, state int) (character, rest string, newState int) {
	character, rest, state = unisegCluster(s, state)
	for rest != "" {
		next, _ := utf8.DecodeRuneInString(rest)
		last, _ := utf8.DecodeLastRuneInString(character)
		var join bool
		switch {
		case inRanges(next, newGraphemeExtendRanges) || inRanges(next, newSpacingMarkRanges):
			join = !isGraphemeControl(last) // GB9、GB9a（GB4 优先）
		case last == newPrepend:
			join = !isGraphemeControl(next) // GB9b（GB5 优先）
		case inRanges(next, conjunctConsonantRanges):
			join = endsWithLinkedConsonant(character) // GB9c
		case last == zeroWidthJoiner:
			join = endsWithEmojiJoiner(character) && isExtendedPictographic(next) // GB11
		}
		if !join {
			break
		}
		var more string
		more, rest, state = unisegCluster(rest, state)
		character = s[:len(character)+len(more)]
	}
	return character, rest, state
}

// CharacterCount 对应 Swift 的 String.count：字形簇的个数。写入校验的全部长度上限按它计。
func CharacterCount(s string) int {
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

func firstScalar(character string) rune {
	r, _ := utf8.DecodeRuneInString(character)
	return r
}

// characterIsLetter 对应 Character.isLetter：看第一个标量（实测表 letterRanges）。
func characterIsLetter(character string) bool {
	return inRanges(firstScalar(character), letterRanges)
}

// characterIsNumber 对应 Character.isNumber：看第一个标量的 Numeric_Type（实测表 numberRanges）。
func characterIsNumber(character string) bool {
	return inRanges(firstScalar(character), numberRanges)
}

// characterIsWhitespace 对应 Character.isWhitespace：看第一个标量的 White_Space（实测表 whitespaceRanges）。
func characterIsWhitespace(character string) bool {
	return inRanges(firstScalar(character), whitespaceRanges)
}

// characterIsASCII 对应 Character.isASCII：单个 ASCII 标量（"\r\n" 也算，它的 asciiValue 是 "\n"）。
func characterIsASCII(character string) bool {
	return (len(character) == 1 && character[0] < 0x80) || character == "\r\n"
}

// swiftLowercased 对应 String.lowercased()：逐标量取完整的小写映射，不看上下文（Σ 总是变成 σ，İ 变成 "i̇"）。
// 映射表是 Swift 实测的（texttables.go 的 lowercaseMapping）。
func swiftLowercased(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	for _, r := range s {
		if lowered, ok := lowercaseMapping[r]; ok {
			b.WriteString(lowered)
		} else {
			b.WriteRune(r)
		}
	}
	return b.String()
}
