package memorygen

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

// TestVectorsCharClasses：texttables.go 的每张表与 testdata/spec/memorygen/charclasses.json（Swift 逐码位实测）逐码位一致，
// 并且本包的字符属性函数用的就是这些表。
func TestVectorsCharClasses(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join(vecDirectory, "charclasses.json"))
	if err != nil {
		t.Fatal(err)
	}
	var reference map[string]json.RawMessage
	if err := json.Unmarshal(raw, &reference); err != nil {
		t.Fatal(err)
	}
	member := func(key string) func(rune) bool {
		var ranges [][2]rune
		if err := json.Unmarshal(reference[key], &ranges); err != nil {
			t.Fatal(err)
		}
		table := make([]runeRange, len(ranges))
		for i, r := range ranges {
			table[i] = runeRange{r[0], r[1]}
		}
		return func(r rune) bool { return inRanges(r, table) }
	}
	checks := []struct {
		key string
		got func(rune) bool
	}{
		{"letter", func(r rune) bool { return characterIsLetter(string(r)) }},
		{"number", func(r rune) bool { return characterIsNumber(string(r)) }},
		{"whitespace", func(r rune) bool { return characterIsWhitespace(string(r)) }},
		{"uppercase", func(r rune) bool { return inRanges(r, uppercaseRanges) }},
		{"lowercase", func(r rune) bool { return inRanges(r, lowercaseRanges) }},
		{"control", func(r rune) bool { return inRanges(r, controlRanges) }},
		{"trimWhitespaces", isFoundationWhitespace},
		{"trimWhitespacesAndNewlines", isFoundationWhitespaceOrNewline},
		{"icuWord", isICUWordScalar},
		{"icuDigit", func(r rune) bool { return inRanges(r, icuDigitRanges) }},
		{"icuSpace", func(r rune) bool { return inRanges(r, icuSpaceRanges) }},
		{"icuDot", func(r rune) bool { return inRanges(r, icuDotRanges) }},
		// 参照里的 U+0061 是探测方法的副产物（见 gen_texttables.go）。
		{"icuBoundarySkip", func(r rune) bool { return isICUSkipScalar(r) || r == 'a' }},
	}
	lowered := map[rune]string{}
	{
		var pairs [][2]json.RawMessage
		if err := json.Unmarshal(reference["lowercased"], &pairs); err != nil {
			t.Fatal(err)
		}
		for _, pair := range pairs {
			var from rune
			var to []rune
			if err := json.Unmarshal(pair[0], &from); err != nil {
				t.Fatal(err)
			}
			if err := json.Unmarshal(pair[1], &to); err != nil {
				t.Fatal(err)
			}
			lowered[from] = string(to)
		}
	}
	failures := vecFailures{t: t}
	total := 0
	for _, check := range checks {
		want := member(check.key)
		for r := rune(0); r <= 0x10FFFF; r++ {
			if r >= 0xD800 && r <= 0xDFFF {
				continue
			}
			total++
			if check.got(r) != want(r) {
				failures.add("%s(U+%04X) = %v, want %v", check.key, r, check.got(r), want(r))
			}
		}
	}
	for r := rune(0); r <= 0x10FFFF; r++ {
		if r >= 0xD800 && r <= 0xDFFF {
			continue
		}
		total++
		want, ok := lowered[r]
		if !ok {
			want = string(r)
		}
		if got := swiftLowercased(string(r)); got != want {
			failures.add("lowercased(U+%04X) = %+q, want %+q", r, got, want)
		}
	}
	failures.done(total)
}

// TestGraphemeClustersMatchSwift：字形簇切分与 Swift 的 String.count 一致。testdata/graphemes.txt 是
// testdata/graphemes.swift 的输出：每个码位 X 放进十九种上下文（与下面的 contexts 相同）的字符数，按结果相同的
// 连续码位合并成区间。这里对每个区间的两端与区间内每隔 graphemeStride 个码位逐一比较（全部码位要几秒，-race 下更久）。
func TestGraphemeClustersMatchSwift(t *testing.T) {
	contexts := [][2]string{
		{"a", ""}, {"", "a"}, {"👍", "👍"}, {"X", ""}, {"क\U0000094D", ""}, {"ᄀ", ""},
		{"👍", "\U0000200D👍"}, {"\U000113D1", ""}, {"", "\U00011B60"}, {"\U00011A3A", ""}, {"\r", ""}, {"", "\r"},
		{"क\U0000094D", "क"}, {"\U0001F1EF", "\U0001F1F5"}, {"a\U00011B60\U0000200D", ""},
		{"👍\U0000200D", ""}, {"", "\U0000200D👍"}, {"★\U0000200D", ""}, {"👍\U00000CC0\U0000200D", ""},
	}
	signature := func(r rune) string {
		x := string(r)
		var b strings.Builder
		for _, c := range contexts {
			text := c[0] + x + c[1]
			if c[0] == "X" {
				text = x + x
			}
			b.WriteString(strconv.Itoa(CharacterCount(text)))
		}
		return b.String()
	}
	file, err := os.Open("testdata/graphemes.txt")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	failures := vecFailures{t: t}
	checked, ranges := 0, 0
	scanner := bufio.NewScanner(file)
	for scanner.Scan() {
		var lo, hi rune
		var want string
		if _, err := fmt.Sscanf(scanner.Text(), "%X %X %s", &lo, &hi, &want); err != nil {
			t.Fatalf("graphemes.txt: %q: %v", scanner.Text(), err)
		}
		ranges++
		for r := lo; r <= hi; r++ {
			if r != lo && r != hi && (r-lo)%graphemeStride != 0 {
				continue
			}
			checked++
			if got := signature(r); got != want {
				failures.add("U+%04X: counts %s, want %s", r, got, want)
			}
		}
	}
	if err := scanner.Err(); err != nil {
		t.Fatal(err)
	}
	failures.done(checked)
	if ranges < 1000 {
		t.Fatalf("graphemes.txt has only %d ranges", ranges)
	}
	t.Logf("graphemes: %d ranges, %d code points checked", ranges, checked)
}

// graphemeStride：区间内每隔几个码位比较一次。设置环境变量 AMAI_FULL_GRAPHEMES 时逐码位比较全部码位。
var graphemeStride rune = 7

func init() {
	if os.Getenv("AMAI_FULL_GRAPHEMES") != "" {
		graphemeStride = 1
	}
}
