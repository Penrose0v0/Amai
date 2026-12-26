package overview

import (
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/rivo/uniseg"
	"golang.org/x/text/unicode/norm"
)

// Box 是一个内容块在窗口里的位置，归一化到 0–1，原点在左上角。对应 Swift 的 `OCRBox`（AmaiCore/TextRecognition.swift）。
type Box struct {
	X      float64 `json:"x"`
	Y      float64 `json:"y"`
	Width  float64 `json:"width"`
	Height float64 `json:"height"`
}

// ElementBlock 是算标注（草稿、标签）时用到的一个内容块：识别出的一行（Role 为 nil）或一个辅助功能节点（Role 不为 nil）。
// 对应 Swift 的 `ObservationBlock` 里这两种标注用到的字段（StoreModels.swift:357）。
type ElementBlock struct {
	ID   int64  `json:"id"`
	Text string `json:"text"`
	// Role 是辅助功能节点的角色（block.role）；识别文字为 nil。
	Role *string `json:"role,omitempty"`
	// Box 没有位置时为 nil。
	Box *Box `json:"box,omitempty"`
}

// editableRoles 是可编辑的文字控件的角色：macOS 的标准角色名，与契约里平台无关的可编辑角色（AccessibilityBlock.role）。
var editableRoles = map[string]bool{
	"AXTextField": true, "AXTextArea": true, "AXComboBox": true, "AXSearchField": true,
	"text_field": true, "text_area": true, "combo_box": true, "search_field": true,
}

// IsEditableRole 报告一个保存下来的角色是不是可编辑的文字控件（输入框、文本区）。
func IsEditableRole(role string) bool { return editableRoles[role] }

// IsEditable：可编辑的文字角色（输入框、文本区）。对应 `ObservationBlock.isEditable`。
func (b *ElementBlock) IsEditable() bool { return b.Role != nil && IsEditableRole(*b.Role) }

// ---- 输入框草稿。对应 Swift 的 `DraftGeometry`（DraftGeometry.swift）。 ----

// EditingAreaHeight：可编辑元素的高度占窗口的比例不小于它时算"编辑区"（文档、代码、终端缓冲区），而不是输入框。
const EditingAreaHeight = 0.35

// DraftKind 是可编辑角色的种类：输入框或编辑区；其余角色返回去掉平台前缀（AX、UIA.）的角色名。对应 `DraftGeometry.kind(role:box:)`。
func DraftKind(role string, box *Box) string {
	if !IsEditableRole(role) {
		return strings.TrimPrefix(strings.TrimPrefix(role, "UIA."), "AX")
	}
	height := 0.0
	if box != nil {
		height = box.Height
	}
	if height >= EditingAreaHeight {
		return "编辑区"
	}
	return "输入框"
}

// InputBoxes 是输入框的范围：可编辑、有位置、且不是大块编辑区。传入的应当是访问主体可见的辅助功能块。
// 对应 `DraftGeometry.inputBoxes(in:)`。
func InputBoxes(axBlocks []ElementBlock) []Box {
	var boxes []Box
	for i := range axBlocks {
		block := &axBlocks[i]
		if block.IsEditable() && block.Box != nil && block.Box.Height < EditingAreaHeight {
			boxes = append(boxes, *block.Box)
		}
	}
	return boxes
}

// boxesContainCenter：行的中心落在某个范围里。对应 `DraftGeometry.contains(_:centerOf:)`。
func boxesContainCenter(boxes []Box, box *Box) bool {
	x, y := box.X+box.Width/2, box.Y+box.Height/2
	for i := range boxes {
		b := &boxes[i]
		if x >= b.X && x <= b.X+b.Width && y >= b.Y && y <= b.Y+b.Height {
			return true
		}
	}
	return false
}

// IsDraft：这个内容块是草稿——辅助功能的输入框本身，或者识别出的、落在输入框里的一行。对应 `DraftGeometry.isDraft(_:inputBoxes:)`。
func IsDraft(block *ElementBlock, inputBoxes []Box) bool {
	if block.IsEditable() {
		return DraftKind(*block.Role, block.Box) == "输入框"
	}
	if block.Role != nil || block.Box == nil {
		return false
	}
	return boxesContainCenter(inputBoxes, block.Box)
}

// ---- 界面元素标签。对应 Swift 的 `ElementLabels`（ElementLabels.swift）。 ----

const (
	// LabelMaxExtraScalars：标签比这一行最多多出多少个字符（比较的是去掉空白之后的文字）。
	LabelMaxExtraScalars = 24
	// LabelMaxExtraRatio：标签多出的部分最多是这一行长度的多少倍。
	LabelMaxExtraRatio = 2.0
	// LabelMaxHeightMultiple：元素的高度最多是这一行的多少倍。
	LabelMaxHeightMultiple = 6.0
)

// ElementLabels 给出识别出的行（lines）→ 它的标签（elements 里的一个辅助功能块）。传入的都应当是访问主体可见的块。
// 对应 `ElementLabels.labels(for:among:maxExtraScalars:maxHeightMultiple:)`。
// 满足条件的有多个时取范围最小的（并列取文字最短的，再并列取标识最小的），结果确定。
func ElementLabels(lines, elements []ElementBlock, maxExtraScalars int, maxHeightMultiple float64) map[int64]ElementBlock {
	result := map[int64]ElementBlock{}
	if maxExtraScalars <= 0 {
		return result
	}
	var candidates []*ElementBlock
	for i := range elements {
		element := &elements[i]
		if element.Role != nil && !element.IsEditable() && element.Box != nil && element.Text != "" {
			candidates = append(candidates, element)
		}
	}
	if len(candidates) == 0 {
		return result
	}
	// 规范化只在几何上对得上时才做，每个元素至多一次。
	normalized := make([]*string, len(candidates))
	for i := range lines {
		line := &lines[i]
		if line.Role != nil || line.Box == nil || !(line.Box.Height > 0) {
			continue
		}
		box := line.Box
		x, y := box.X+box.Width/2, box.Y+box.Height/2
		var needle *string
		needleCount := 0
		type entry struct {
			area   float64
			length int
			index  int
		}
		var best *entry
		for index, element := range candidates {
			frame := element.Box
			if !(x >= frame.X && x <= frame.X+frame.Width && y >= frame.Y && y <= frame.Y+frame.Height &&
				frame.Height <= box.Height*maxHeightMultiple) {
				continue
			}
			if needle == nil {
				text := normalizeLabelText(line.Text)
				needle = &text
				needleCount = utf8.RuneCountInString(text)
			}
			if *needle == "" {
				break
			}
			if normalized[index] == nil {
				text := normalizeLabelText(element.Text)
				normalized[index] = &text
			}
			text := *normalized[index]
			length := utf8.RuneCountInString(text)
			extra := length - needleCount
			if !(extra > 0 && extra <= maxExtraScalars && float64(extra) <= float64(needleCount)*LabelMaxExtraRatio &&
				containsCharacters(text, *needle)) {
				continue
			}
			candidate := entry{frame.Width * frame.Height, length, index}
			if best == nil || labelEntryLess(candidate.area, candidate.length, element.ID, best.area, best.length, candidates[best.index].ID) {
				best = &candidate
			}
		}
		if best != nil {
			result[line.ID] = *candidates[best.index]
		}
	}
	return result
}

// labelEntryLess 是 Swift 的元组比较 `(area, length, id) < (area, length, id)`（字典序）。
func labelEntryLess(area float64, length int, id int64, otherArea float64, otherLength int, otherID int64) bool {
	if area != otherArea {
		return area < otherArea
	}
	if length != otherLength {
		return length < otherLength
	}
	return id < otherID
}

// normalizeLabelText 是比较用的文字：兼容等价归一（全角与半角、连字）、小写、去掉空白。对应 `ElementLabels.normalize`：
// `text.precomposedStringWithCompatibilityMapping.lowercased()` 去掉 `isWhitespace` 的标量。
//
//   - `precomposedStringWithCompatibilityMapping` 是 NFKC。
//   - Swift 的 `String.lowercased()` 逐个标量套用完整的小写映射，不看上下文（Σ 一律变 σ）。
//     与逐个 rune 的 unicode.ToLower 的差别只有 U+0130（İ → i + U+0307），这里单独处理。
//   - `isWhitespace` 是 Unicode 的 White_Space 属性。
func normalizeLabelText(text string) string {
	var b strings.Builder
	for _, r := range foundationNFKC(text) {
		if r == 0x0130 {
			b.WriteString("i\u0307")
			continue
		}
		r = unicode.ToLower(r)
		if unicode.Is(unicode.White_Space, r) {
			continue
		}
		b.WriteRune(r)
	}
	return b.String()
}

// containsCharacters 对应 Swift 的 `text.contains(needle)`（两边都是 String）：按 `Character`（扩展字形簇）比较，
// 不是按字节或标量找子串——"abcq" 不在 "abcq\u0301" 里，因为 "q\u0301" 是一个字符。字符相等按规范等价（这里比较 NFC 之后的字节）。
// 字形簇的切分用 rivo/uniseg（Unicode 15.0），Swift 标准库用更新的 Unicode 版本：两者在个别序列上的切分不同（见包文档）。
func containsCharacters(text, needle string) bool {
	if needle == "" {
		return true
	}
	// 两边都没有需要与前一个标量结合的东西时（绝大多数的中文、英文），字形簇就是标量，按字节找子串等价。
	if isSimpleText(text) && isSimpleText(needle) {
		return strings.Contains(text, needle)
	}
	hay, pin := characters(text), characters(needle)
	for start := 0; start+len(pin) <= len(hay); start++ {
		match := true
		for offset := range pin {
			if hay[start+offset] != pin[offset] {
				match = false
				break
			}
		}
		if match {
			return true
		}
	}
	return false
}

// isSimpleText：每个标量各自成一个字形簇、且已经是规范形式的文字。只认 ASCII 可见字符与基本的中日文区段，其余走完整的切分。
func isSimpleText(text string) bool {
	for _, r := range text {
		switch {
		case r >= 0x20 && r < 0x7F:
		case r >= 0x3041 && r <= 0x3096: // 平假名（不含浊点等结合用的标量）
		case r >= 0x30A1 && r <= 0x30FA: // 片假名
		case r >= 0x4E00 && r <= 0x9FFF: // 中日韩统一表意文字
		case r >= 0x3001 && r <= 0x3029: // 中日文标点
		case r >= 0xFF01 && r <= 0xFF5E: // 全角 ASCII（规范化之后不会出现，保守起见列出）
		default:
			return false
		}
	}
	return true
}

// characters 把文字切成字形簇，每个簇取 NFC 形式。
func characters(text string) []string {
	var out []string
	state := -1
	rest := text
	for len(rest) > 0 {
		var cluster string
		cluster, rest, _, state = uniseg.FirstGraphemeClusterInString(rest, state)
		out = append(out, norm.NFC.String(cluster))
	}
	return out
}

// Annotation 是一对（辅助功能内容，文字内容）算出的两种标注。对应 `AmaiDatabase.overviewAnnotations` 里的 `Computed`
// （AmaiDatabase+Overview.swift:323）。同一对内容的结果相同，取数层可以按这一对缓存。
type Annotation struct {
	// Drafts 是落在输入框里的内容块（尚未发送的草稿）的标识。
	Drafts map[int64]struct{}
	// Labels 是识别行的块标识 → 摘录时代替它的标签。
	Labels map[int64]Label
}

// Annotate 算一条感知数据的标注。ax 是它的辅助功能内容里访问主体可见的块，text 是它的文字内容里可见的块（没有文字内容时为空）。
// 对应 `AmaiDatabase.overviewAnnotations`（AmaiDatabase+Overview.swift:329-349）里与数据库无关的部分。
func Annotate(ax, text []ElementBlock, budget Budget, p Parameters) Annotation {
	var result Annotation
	wantsLabels := p.LabelExtraScalars > 0 && len(text) > 0 && len(ax) > 0
	hasInput := false
	for i := range ax {
		if ax[i].IsEditable() {
			hasInput = true
			break
		}
	}
	if hasInput {
		boxes := InputBoxes(ax)
		for _, blocks := range [][]ElementBlock{ax, text} {
			for i := range blocks {
				if IsDraft(&blocks[i], boxes) {
					if result.Drafts == nil {
						result.Drafts = map[int64]struct{}{}
					}
					result.Drafts[blocks[i].ID] = struct{}{}
				}
			}
		}
	}
	if wantsLabels {
		for line, element := range ElementLabels(text, ax, p.LabelExtraScalars, p.LabelHeightMultiple) {
			_, units := Measure(element.Text, p.MaxLineScalars, budget)
			if result.Labels == nil {
				result.Labels = map[int64]Label{}
			}
			result.Labels[line] = Label{ID: element.ID, Units: clampInt32(units)}
		}
	}
	return result
}

// foundationNFKC 模仿 Foundation 的 `precomposedStringWithCompatibilityMapping`（CoreFoundation 的 `CFStringNormalize`，
// 形式 KC）。它**不是**标准的 NFKC：逐个"基字符 + 紧跟其后的结合用标量"处理，各段之间不再重新组合。
// 与标准 NFKC（golang.org/x/text 的 norm.NFKC）的差别，按对照参照实现的实测（见 E21 的 README）：
//
//   - 兼容映射得到的结合用标量不与前面的字符组合：半角片假名加半角浊点 "ｶﾞ" 得到 カ + U+3099（两个标量），不是 ガ；
//     兼容谚文字母 "ㄱㅏ" 得到 ᄀ + ᅡ，不组合成 가。
//   - 组合用谚文字母只做"初声 + 中声（+ 终声）"的组合，已经成字的 LV 音节后面跟终声不再组合；
//     范围判断各多含一个码位（初声到 U+1113、中声到 U+1176、终声从 U+11A7 到 U+11C3）。
//     这些是 CoreFoundation 的实现细节，照做。
//   - 一段之内结合用标量的先后可能不是规范顺序。这里不模仿：结果与参照实现规范等价、标量数相同，
//     而调用方只用到标量数与按规范等价的比较（Swift 的 String 比较），所以观察不到。
func foundationNFKC(text string) string {
	runes := []rune(text)
	var b strings.Builder
	for i := 0; i < len(runes); {
		j := i + 1
		if l := runes[i]; l >= 0x1100 && l <= 0x1113 && j < len(runes) {
			v := runes[j]
			if v > 0xFFFF && norm.NFD.PropertiesString(string(v)).CCC() != 0 {
				v &= 0xFFFF
			}
			if v >= 0x1161 && v <= 0x1176 {
				syllable := 0xAC00 + ((l-0x1100)*21+(v-0x1161))*28
				j++
				if j < len(runes) {
					if t := runes[j]; t >= 0x11A7 && t <= 0x11C3 {
						syllable += t - 0x11A7
						j++
					}
				}
				// 越界的组合会算出 UTF-16 的代理项，在 Swift 的 String 里成了 U+FFFD。
				if syllable >= 0xD800 && syllable <= 0xDFFF {
					syllable = 0xFFFD
				}
				b.WriteRune(syllable)
				i = j
				continue
			}
		}
		for j < len(runes) && norm.NFD.PropertiesString(string(runes[j])).CCC() != 0 {
			j++
		}
		for _, r := range norm.NFKC.String(string(runes[i:j])) {
			// Unicode 16 新增的三个有规范分解的标量（基拉特莱文）：参照实现分解之后不再组合。
			switch r {
			case 0x16D68:
				b.WriteString("\U00016D67\U00016D67")
			case 0x16D69:
				b.WriteString("\U00016D63\U00016D67")
			case 0x16D6A:
				b.WriteString("\U00016D63\U00016D67\U00016D67")
			default:
				b.WriteRune(r)
			}
		}
		i = j
	}
	return b.String()
}
