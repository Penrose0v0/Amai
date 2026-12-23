package store

import (
	"crypto/sha256"
	"database/sql"
	"encoding/binary"
	"slices"
	"strings"
	"unicode"

	"github.com/rivo/uniseg"
	"golang.org/x/text/unicode/norm"
)

// 同一信息的不同表示（ADR-0024 决定二）：哪两个内容块说的是同一件事。纯函数，不读数据库、不调用模型。
//
// 只比较同一条感知数据里的两份内容（文字识别与辅助功能），要求文字相同或近似、数字逐一相同，**并且**屏幕位置重叠：
// 只看文字会把同屏里结尾相同的几行连在一起。同一窗口里位置变了的同一句话另由 textKey 识别，要求规范化后逐字相同。

const (
	// maxRatedCharacters 是分类器一个条目的字符数上限（字形簇），与 privacy 包的分段共用（MaxRatedCharacters）。
	// 不超过它的一段话与折行后的各行双向取高；更长的文字里，等级只从行传到整段。
	maxRatedCharacters = 300
	// minSentenceRunes：规范化后短于它的文字（"确定"、人名）换了位置时不当作同一句话——它们会出现在互不相关的地方。
	minSentenceRunes = 6
	// minApproximateRunes：短于它的文字不做近似比较，只认完全相同。
	minApproximateRunes = 5
	// 近似的门槛：相邻两字组合的重合比例。一处识别错误在 10 个字里损失 2 组（7/9）。
	wholeSimilarity = 0.8
	partSimilarity  = 0.75
	// partOverlap：一块的面积至少有多少落在另一块的范围里，才算在同一个位置。
	partOverlap = 0.6
)

// MaxRatedCharacters 见 maxRatedCharacters。
const MaxRatedCharacters = maxRatedCharacters

// matchForm 是一段文字用于比较的形式：NFKC、小写，只留文字与数字（空格、标点在两种来源里总有差别）。
type matchForm struct {
	text   string
	runes  int
	digits []string
	grams  map[string]int
}

func matchFormOf(text string) matchForm {
	var f matchForm
	var kept []rune
	var digits []rune
	flush := func() {
		if len(digits) > 0 {
			f.digits = append(f.digits, string(digits))
			digits = nil
		}
	}
	for _, r := range norm.NFKC.String(text) {
		if unicode.IsDigit(r) {
			digits = append(digits, r)
		} else {
			flush()
		}
		if unicode.IsLetter(r) || unicode.IsNumber(r) || unicode.IsMark(r) {
			kept = append(kept, unicode.ToLower(r))
		}
	}
	flush()
	f.text, f.runes = string(kept), len(kept)
	if f.runes >= minApproximateRunes {
		f.grams = make(map[string]int, len(kept))
		for i := 0; i+1 < len(kept); i++ {
			f.grams[string(kept[i:i+2])]++
		}
	}
	return f
}

// textKey 是同一窗口里识别"同一句话"的键（位置不参与）；太短的文字没有键。
func (f matchForm) textKey() (int64, bool) {
	if f.runes < minSentenceRunes {
		return 0, false
	}
	// 去掉标点之后数字的分隔也没有了（"1.5" 与 "15"），所以数字序列单独并进来。
	sum := sha256.Sum256([]byte(f.text + unitSeparator + strings.Join(f.digits, unitSeparator)))
	return int64(binary.BigEndian.Uint64(sum[:8])), true
}

func textKeyOf(text string) sql.NullInt64 {
	key, ok := matchFormOf(text).textKey()
	return sql.NullInt64{Int64: key, Valid: ok}
}

// matchBlock 是参与比较的一个内容块。
type matchBlock struct {
	id   int64
	box  *Box
	form matchForm
	// short：原文不超过分类器一个条目的上限。
	short bool
}

func newMatchBlock(id int64, text string, box *Box) matchBlock {
	return matchBlock{id: id, box: box, form: matchFormOf(text), short: uniseg.GraphemeClusterCount(text) <= maxRatedCharacters}
}

// blockRelation 是两个内容块之间的关系。whole：两者整体对应（same）；否则 part 是 whole 的一部分。
type blockRelation struct {
	part, whole int64
	same        bool
	// mutual：整段不超过分类器一个条目的上限，等级双向取高；否则只从 part 传到 whole。
	mutual bool
}

// relationsBetween 比较同一条感知数据的两份内容。每个块整体对应至多一个块；一行可以同时是几个节点的一部分。
func relationsBetween(lines, nodes []matchBlock) []blockRelation {
	var out []blockRelation
	for _, line := range lines {
		if line.form.runes == 0 {
			continue
		}
		for _, node := range nodes {
			if node.form.runes == 0 || line.id == node.id {
				continue
			}
			inNode, inLine := coverage(line.box, node.box), coverage(node.box, line.box)
			if max(inNode, inLine) < partOverlap {
				continue
			}
			switch {
			case sameForm(line.form, node.form):
				out = append(out, blockRelation{part: line.id, whole: node.id, same: true})
			case inNode >= partOverlap && partOf(line.form, node.form):
				out = append(out, blockRelation{part: line.id, whole: node.id, mutual: node.short})
			case inLine >= partOverlap && partOf(node.form, line.form):
				out = append(out, blockRelation{part: node.id, whole: line.id, mutual: line.short})
			}
		}
	}
	return out
}

// sameForm：两段文字整体相同或近似，数字逐一相同。
func sameForm(a, b matchForm) bool {
	if !slices.Equal(a.digits, b.digits) {
		return false
	}
	if a.text == b.text {
		return true
	}
	if a.grams == nil || b.grams == nil {
		return false
	}
	shared := 0
	for gram, n := range a.grams {
		shared += min(n, b.grams[gram])
	}
	return float64(2*shared) >= wholeSimilarity*float64(a.runes+b.runes-2) &&
		float64(min(a.runes, b.runes)) >= wholeSimilarity*float64(max(a.runes, b.runes))
}

// partOf：part 是 whole 里的一段。part 的每个数字都要在 whole 里出现。
func partOf(part, whole matchForm) bool {
	if part.runes >= whole.runes {
		return false
	}
	for _, d := range part.digits {
		if !slices.Contains(whole.digits, d) {
			return false
		}
	}
	if strings.Contains(whole.text, part.text) {
		return true
	}
	if part.grams == nil || whole.grams == nil {
		return false
	}
	shared, total := 0, 0
	for gram, n := range part.grams {
		shared += min(n, whole.grams[gram])
		total += n
	}
	return float64(shared) >= partSimilarity*float64(total)
}

// coverage 是 a 的面积落在 b 里的比例。缺少坐标时是 0：没有位置就不能确认是同一处。
func coverage(a, b *Box) float64 {
	if a == nil || b == nil || a.Width <= 0 || a.Height <= 0 {
		return 0
	}
	w := min(a.X+a.Width, b.X+b.Width) - max(a.X, b.X)
	h := min(a.Y+a.Height, b.Y+b.Height) - max(a.Y, b.Y)
	if w <= 0 || h <= 0 {
		return 0
	}
	return w * h / (a.Width * a.Height)
}
