package memorygen

import (
	"strconv"

	"github.com/Penrose0v0/Amai/src/hub/internal/overview"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// `get_observation` 里与"谁写的、是否已提交"有关的标记：输入框、焦点、输入时序。只用通用的结构信息
// （标准角色、几何、时间），不针对任何应用。对应 AttributionMarks（ObservationTools.swift:199-258）。
// 规则本身在 DraftGeometry（Sources/AmaiStore/DraftGeometry.swift），Go 侧是 internal/overview 的
// DraftKind、InputBoxes、IsDraft：概览、这里的标记与写入约束 evidence_draft 共用同一份。

// attributionLegend 对应 AttributionMarks.legend（ObservationTools.swift:203-204）。
const attributionLegend = "〔输入框〕里的文字是尚未发送 / 提交的草稿，不是已发出的消息或用户的最终意见；〔编辑区〕是文档、终端等大块可编辑区域，" +
	"其中的文字不一定是用户键入的；·焦点 是键盘输入进入的位置"

// overviewBox 把存储层的位置换成 overview 包的类型（字段相同）。
func overviewBox(box *store.Box) *overview.Box {
	if box == nil {
		return nil
	}
	return &overview.Box{X: box.X, Y: box.Y, Width: box.Width, Height: box.Height}
}

// elementBlock 把读出的内容块换成 overview 包算标注用的类型。
func elementBlock(block *store.ObservationBlock) overview.ElementBlock {
	return overview.ElementBlock{ID: block.ID, Text: block.Text, Role: block.Role, Box: overviewBox(block.Box)}
}

// observationInputBoxes 是这条感知数据里（可见的）输入框的范围：可编辑、且不是大块编辑区。
// 对应 AttributionMarks.inputBoxes(in:)（ObservationTools.swift:217）。
func observationInputBoxes(detail *store.ObservationDetail) []overview.Box {
	elements := make([]overview.ElementBlock, len(detail.AXBlocks))
	for i := range detail.AXBlocks {
		elements[i] = elementBlock(&detail.AXBlocks[i])
	}
	return overview.InputBoxes(elements)
}

// boxesContainCenter：行的中心落在某个范围里（两者的坐标都相对窗口的完整范围）。
// 对应 DraftGeometry.contains(_:centerOf:)（DraftGeometry.swift:30-33）。
func boxesContainCenter(boxes []overview.Box, box *store.Box) bool {
	x, y := box.X+box.Width/2, box.Y+box.Height/2
	for i := range boxes {
		b := &boxes[i]
		if x >= b.X && x <= b.X+b.Width && y >= b.Y && y <= b.Y+b.Height {
			return true
		}
	}
	return false
}

// isDraftBlock：这个内容块在这条感知数据里是输入框里的草稿——辅助功能的输入框本身，或者识别出的、落在输入框里的一行。
// 对应 AttributionMarks.isDraft(_:in:)（ObservationTools.swift:222-224）。detail 必须是带着访问主体读出来的
// （输入框的范围只取这个主体可见的辅助功能块）。
func isDraftBlock(block *store.ObservationBlock, detail *store.ObservationDetail) bool {
	element := elementBlock(block)
	return overview.IsDraft(&element, observationInputBoxes(detail))
}

// attributionMarks 给一条感知数据的每个内容块算标记。对应 AttributionMarks 的实例部分（ObservationTools.swift:206-238）。
type attributionMarks struct {
	editableBoxes []overview.Box
	// 有焦点的内容块；这条感知数据不在前台、或焦点元素不可见 / 没有文字时为 nil。
	focusedBlock *int64
	// 出现过需要图例解释的标记。
	used bool
}

func newAttributionMarks(detail *store.ObservationDetail) attributionMarks {
	marks := attributionMarks{editableBoxes: observationInputBoxes(detail)}
	if detail.IsFocused && detail.AXFocus != nil {
		marks.focusedBlock = detail.AXFocus.BlockID
	}
	for i := range detail.AXBlocks {
		if detail.AXBlocks[i].IsEditable() {
			marks.used = true
			break
		}
	}
	return marks
}

// ax 是辅助功能内容块的标记（ObservationTools.swift:228-231）。
func (m *attributionMarks) ax(block *store.ObservationBlock) string {
	if !block.IsEditable() || block.Role == nil {
		return "〔AX〕"
	}
	mark := "〔AX·" + overview.DraftKind(*block.Role, overviewBox(block.Box))
	if m.focusedBlock != nil && block.ID == *m.focusedBlock {
		mark += "·焦点"
	}
	return mark + "〕"
}

// ocr 是识别出的一行的标记：落在某个输入框里（行的中心在输入框范围内）时标出（ObservationTools.swift:234-238）。
func (m *attributionMarks) ocr(block *store.ObservationBlock) string {
	if block.Box == nil || !boxesContainCenter(m.editableBoxes, block.Box) {
		return ""
	}
	m.used = true
	return "〔输入框〕"
}

// attributionFocus 是"焦点："一行的内容（ObservationTools.swift:240-245）。
func attributionFocus(focus *store.ObservationFocus, blocks []store.ObservationBlock) string {
	var box *store.Box
	if focus.BlockID != nil {
		for i := range blocks {
			if blocks[i].ID == *focus.BlockID {
				box = blocks[i].Box
				break
			}
		}
	}
	kind := overview.DraftKind(focus.Role, overviewBox(box))
	if focus.BlockID != nil {
		return kind + " [b:" + strconv.FormatInt(*focus.BlockID, 10) + "]"
	}
	if focus.IsEmpty {
		return kind + "（空）"
	}
	return kind
}

// attributionInput 是"最近输入："一行的内容（key：距上次键盘输入，pointer：距上次键鼠输入）；两个时间都没有时 ok 为 false（ObservationTools.swift:247-257）。
// Swift 的 Int(Double) 向零取整，Go 的 int(float64) 相同。
func attributionInput(key, pointer *float64) (text string, ok bool) {
	span := func(seconds float64) string {
		switch {
		case seconds < 60:
			return strconv.Itoa(int(seconds)) + " 秒前"
		case seconds < 3600:
			return strconv.Itoa(int(seconds/60)) + " 分钟前"
		default:
			return "1 小时以上"
		}
	}
	switch {
	case key != nil && pointer != nil:
		return "键盘 " + span(*key) + "，键鼠 " + span(*pointer), true
	case key != nil:
		return "键盘 " + span(*key), true
	case pointer != nil:
		return "键鼠 " + span(*pointer), true
	default:
		return "", false
	}
}
