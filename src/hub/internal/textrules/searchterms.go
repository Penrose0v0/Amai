// Package textrules 实现 Host 与 Client 必须一致的确定性文本规则：检索分词、凭据脱敏、L4 规则判定。
// 参照实现是 Swift 的 AmaiCore；一致性由 src/proto/conformance/textrules 下的向量测试保证。本包不依赖任何其他内部包。
package textrules

import (
	"sort"
	"strings"
	"unicode"

	"github.com/rivo/uniseg"
	"golang.org/x/text/unicode/norm"
)

type script int

const (
	separator script = iota
	word
	han
	hiragana
	katakana
)

// Alphabetic = L* + Nl + Other_Alphabetic（Unicode 派生属性）。
func isAlphabetic(r rune) bool {
	return unicode.IsLetter(r) || unicode.Is(unicode.Nl, r) || unicode.Is(unicode.Other_Alphabetic, r)
}

// Swift 的 numericType != nil。Go 标准库没有 Numeric_Type 表，这里用一般类别 N 近似（差异由差分测试给出）。
func isNumeric(r rune) bool { return unicode.IsNumber(r) }

func classify(r rune) script {
	switch {
	case r >= 0x3400 && r <= 0x4DBF, r >= 0x4E00 && r <= 0x9FFF, r >= 0xF900 && r <= 0xFAFF, r >= 0x20000 && r <= 0x2A6DF:
		return han
	case r >= 0x3041 && r <= 0x3096, r >= 0x309D && r <= 0x309F:
		return hiragana
	case r >= 0x30A1 && r <= 0x30FA, r >= 0x30FC && r <= 0x30FF, r >= 0x31F0 && r <= 0x31FF:
		return katakana
	}
	if r == '_' || isAlphabetic(r) || isNumeric(r) {
		return word
	}
	return separator
}

func lower(s string) string {
	var b strings.Builder
	for _, r := range s {
		if r == 0x130 {
			b.WriteString("i̇")
			continue
		}
		b.WriteRune(unicode.ToLower(r))
	}
	return b.String()
}

func normalize(s string) string { return lower(norm.NFC.String(norm.NFKC.String(s))) }

type run struct {
	kind script
	text []rune
}

func runs(text string) []run {
	var out []run
	var cur []rune
	kind := separator
	flush := func() {
		if kind != separator && len(cur) > 0 {
			out = append(out, run{kind, cur})
		}
		cur = nil
	}
	for _, r := range normalize(text) {
		next := classify(r)
		if next != kind {
			flush()
			kind = next
		}
		if next != separator {
			cur = append(cur, r)
		}
	}
	flush()
	return out
}

func bigrams(r []rune) []string {
	if len(r) <= 1 {
		return []string{string(r)}
	}
	out := make([]string, 0, len(r)-1)
	for i := 0; i+1 < len(r); i++ {
		out = append(out, string(r[i:i+2]))
	}
	return out
}

func IndexTerms(text string) []string {
	out := []string{}
	for _, r := range runs(text) {
		switch r.kind {
		case word, katakana:
			out = append(out, string(r.text))
		case han, hiragana:
			out = append(out, bigrams(r.text)...)
		}
	}
	return out
}

var hanStop = func() [][]rune {
	l := []string{"为什么", "有没有", "是不是", "能不能", "什么", "怎么", "怎样", "如何", "多少", "哪些", "哪个", "哪里",
		"是否", "一下", "一个", "一些", "时候", "关于", "告诉", "可以", "我们", "你们", "他们", "这个", "那个",
		"这些", "那些", "主要", "的", "了", "吗", "呢", "吧", "啊", "呀", "是", "在", "我", "你", "他", "她",
		"它", "有", "和", "与", "及", "或", "也", "都", "就", "还", "很", "把", "被", "给", "对", "从", "到",
		"向", "这", "那", "哪", "谁", "几", "过", "着", "要", "会", "能", "请", "帮", "做", "没", "不"}
	out := make([][]rune, len(l))
	for i, s := range l {
		out[i] = []rune(s)
	}
	sort.SliceStable(out, func(i, j int) bool { return len(out[i]) > len(out[j]) })
	return out
}()

var latinStop = func() map[string]bool {
	m := map[string]bool{}
	for _, s := range strings.Fields(`the an and or of to in on at for with by from about as
		is are was were be been am do does did have has had it its
		this that these those my me we you your he she they them
		what when where which who whom why how can could would should
		will any some there not no so if than then tell please much many`) {
		m[s] = true
	}
	return m
}()

func hasPrefix(r, p []rune) bool {
	if len(p) > len(r) {
		return false
	}
	for i := range p {
		if r[i] != p[i] {
			return false
		}
	}
	return true
}

func splitAtStopWords(r []rune) [][]rune {
	var pieces [][]rune
	var cur []rune
	rest := r
outer:
	for len(rest) > 0 {
		for _, stop := range hanStop {
			if hasPrefix(rest, stop) {
				if len(cur) > 1 {
					pieces = append(pieces, cur)
				}
				cur = nil
				rest = rest[len(stop):]
				continue outer
			}
		}
		cur = append(cur, rest[0])
		rest = rest[1:]
	}
	if len(cur) > 1 {
		pieces = append(pieces, cur)
	}
	if len(pieces) == 0 && len(r) <= 2 {
		return [][]rune{r}
	}
	return pieces
}

// graphemeCount 对应 Swift 的 String.count（扩展字形簇个数，UAX #29）。只用于"长度是否小于 2 / 3"的判断。
func graphemeCount(r []rune) int { return uniseg.GraphemeClusterCount(string(r)) }

func skipWord(r []rune) bool {
	allNum := true
	for _, c := range r {
		if !isNumeric(c) {
			allNum = false
			break
		}
	}
	n := graphemeCount(r)
	return n < 2 || (allNum && n < 3) || latinStop[string(r)]
}

func QueryTerms(text string) []string {
	terms := []string{}
	for _, r := range runs(text) {
		switch r.kind {
		case word:
			if !skipWord(r.text) {
				terms = append(terms, string(r.text))
			}
		case katakana:
			terms = append(terms, string(r.text))
		case han:
			for _, p := range splitAtStopWords(r.text) {
				terms = append(terms, bigrams(p)...)
			}
		}
	}
	seen := map[string]bool{}
	out := []string{}
	for _, t := range terms {
		if !seen[t] {
			seen[t] = true
			out = append(out, t)
		}
	}
	return out
}

func QueryPhrases(text string) [][]string {
	phrases := [][]string{}
	hira := [][]string{}
	for _, r := range runs(text) {
		switch r.kind {
		case word:
			if !skipWord(r.text) {
				phrases = append(phrases, []string{string(r.text)})
			}
		case katakana:
			phrases = append(phrases, []string{string(r.text)})
		case han:
			for _, p := range splitAtStopWords(r.text) {
				phrases = append(phrases, bigrams(p))
			}
		case hiragana:
			hira = append(hira, bigrams(r.text))
		}
	}
	if len(phrases) == 0 {
		phrases = hira
	}
	seen := map[string]bool{}
	out := [][]string{}
	for _, p := range phrases {
		k := strings.Join(p, "\x00")
		if !seen[k] {
			seen[k] = true
			out = append(out, p)
		}
	}
	return out
}
