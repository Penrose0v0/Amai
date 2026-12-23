package store

import (
	"database/sql"
	"strconv"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 同一信息的等级统一（ADR-0024 决定二）：同一条感知数据的识别文字与辅助功能文字、同一窗口里换了位置的同一句话，
// 等级取最高；互不相关的内容不受影响。全部是合成数据。

type placed struct {
	text string
	// y、h：屏幕位置（相对）；x 与宽度固定。
	y, h float64
}

func placedBlocks(kind string, items []placed) []BlockWrite {
	var out []BlockWrite
	for _, item := range items {
		out = append(out, BlockWrite{Kind: kind, Text: item.text, Box: &Box{X: 0.1, Y: item.y, Width: 0.6, Height: item.h}, CloudCheck: "test"})
	}
	return out
}

// dualCapture 是一次窗口级的感知：识别文字与辅助功能各一份内容。
func dualCapture(t float64, ocr, ax []placed, opts ...captureOption) SealedBatch {
	batch := capture(t, append([]captureOption{withTitle("聊天")}, opts...)...)
	o := &batch.Capture.Observations[0]
	o.Blocks, o.OCRState = placedBlocks("", ocr), "fresh"
	o.AXBlocks, o.AXState = placedBlocks("ax_node", ax), "fresh"
	return batch
}

// levelByText 读出全部内容块的等级，按"种类:文字"索引（未分类是 -1）。
func levelByText(t *testing.T, s *Store) map[string]int {
	t.Helper()
	rows, err := s.readDB.Query("SELECT kind || ':' || text, COALESCE(privacy_level, -1) FROM block")
	noError(t, err)
	defer rows.Close()
	out := map[string]int{}
	for rows.Next() {
		var key string
		var level int
		noError(t, rows.Scan(&key, &level))
		out[key] = level
	}
	noError(t, rows.Err())
	return out
}

func blockID(t *testing.T, s *Store, kind, text string) int64 {
	t.Helper()
	var id int64
	noError(t, s.readDB.QueryRow("SELECT id FROM block WHERE kind = ? AND text = ? ORDER BY id LIMIT 1", kind, text).Scan(&id))
	return id
}

func expectLevels(t *testing.T, s *Store, want map[string]int) {
	t.Helper()
	got := levelByText(t, s)
	for key, level := range want {
		found, ok := got[key]
		if !ok {
			t.Fatalf("no block %q", key)
		}
		if found != level {
			t.Errorf("%q = L%d, want L%d", key, found, level)
		}
	}
	if t.Failed() {
		t.FailNow()
	}
}

const (
	salaryLine = "本月工资到账 23,500 元，已转入储蓄"
	menuLine   = "周三食堂供应番茄炒蛋"
)

func TestSameInformation_BothRepresentationsTakeTheHighestLevel(t *testing.T) {
	for _, order := range [][2]string{{"ocr_line", "ax_node"}, {"ax_node", "ocr_line"}} {
		s := openStore(t)
		lines := []placed{{salaryLine, 0.1, 0.03}, {menuLine, 0.2, 0.03}}
		mustWrite(t, s, dualCapture(0, lines, lines))
		setBlock(t, s, blockID(t, s, order[0], salaryLine), l2, testModel)
		// 只分了一份，另一份随之有了等级（不必再分类）；无关的一行仍未分类。
		expectLevels(t, s, map[string]int{"ocr_line:" + salaryLine: 2, "ax_node:" + salaryLine: 2, "ocr_line:" + menuLine: -1, "ax_node:" + menuLine: -1})
		// 另一份之后得到更低的等级：不变。更高的：一起升高。
		setBlock(t, s, blockID(t, s, order[1], salaryLine), l1, testModel)
		expectLevels(t, s, map[string]int{"ocr_line:" + salaryLine: 2, "ax_node:" + salaryLine: 2})
		setBlock(t, s, blockID(t, s, order[1], salaryLine), l3, testModel)
		expectLevels(t, s, map[string]int{"ocr_line:" + salaryLine: 3, "ax_node:" + salaryLine: 3, "ocr_line:" + menuLine: -1})
	}
}

// 识别文字有个别错字、空格与标点不同，仍是同一信息；数字不同则不是。
func TestSameInformation_ToleratesRecognitionNoiseButNotDifferentNumbers(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, dualCapture(0,
		[]placed{{"本月工资到账23,500元,巳转入储蓄", 0.1, 0.03}, {"会议室 301 的预订已经确认", 0.2, 0.03}},
		[]placed{{salaryLine, 0.1, 0.03}, {"会议室 307 的预订已经确认", 0.2, 0.03}}))
	setBlock(t, s, blockID(t, s, "ax_node", salaryLine), l3, testModel)
	setBlock(t, s, blockID(t, s, "ax_node", "会议室 307 的预订已经确认"), l3, testModel)
	expectLevels(t, s, map[string]int{"ocr_line:本月工资到账23,500元,巳转入储蓄": 3, "ocr_line:会议室 301 的预订已经确认": -1})
}

// 文字相同、但在屏幕上不是同一处的短文字，不是同一信息。
func TestSameInformation_UnrelatedContentIsNotRaised(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, dualCapture(0,
		[]placed{{"确定", 0.1, 0.03}, {menuLine, 0.2, 0.03}},
		[]placed{{"确定", 0.8, 0.03}, {salaryLine, 0.3, 0.03}}))
	setBlock(t, s, blockID(t, s, "ax_node", "确定"), l3, testModel)
	setBlock(t, s, blockID(t, s, "ax_node", salaryLine), l3, testModel)
	expectLevels(t, s, map[string]int{"ocr_line:确定": -1, "ocr_line:" + menuLine: -1})
}

// 滚动之后同一句话换了位置，是另一个内容块，但仍是同一信息；另一个窗口里的同一句话各自判断（不变式 18）。
func TestSameInformation_FollowsScrollingWithinAWindowOnly(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText(salaryLine+"\n"+menuLine+"\n确定"), withTitle("甲")))
	first := requireObservation(t, s, owner, "o-c-0.0")
	setBlock(t, s, first.Blocks[0].ID, l3, testModel)
	setBlock(t, s, first.Blocks[2].ID, l3, testModel)
	mustWrite(t, s, capture(10, withText("上一行内容占位\n"+salaryLine+"\n"+menuLine+"\n另一行内容占位\n确定"), withTitle("甲")))
	mustWrite(t, s, capture(20, withText(salaryLine), withTitle("乙")))
	equalSlices(t, "after scrolling", levelsOf(requireObservation(t, s, owner, "o-c-10.0").Blocks), []int{-1, 3, -1, -1, -1})
	equalSlices(t, "other window", levelsOf(requireObservation(t, s, owner, "o-c-20.0").Blocks), []int{-1})
}

func paragraph(repeat int) (string, []placed) {
	lines := []placed{
		{"王芳说她上周确诊了甲状腺结节", 0.10, 0.03},
		{"需要每三个月复查一次超声检查", 0.13, 0.03},
		{"另外周五的聚餐改到了七点钟", 0.16, 0.03},
	}
	text := lines[0].text + lines[1].text + lines[2].text
	return text + strings.Repeat("这一句只是用来把段落写长的说明文字。", repeat), lines
}

// 一段话与折行后的各行：整段不超过分类器的上限时双向取高；更长的只从行传到整段。
func TestSameInformation_ParagraphsAndTheirLines(t *testing.T) {
	short, lines := paragraph(0)
	t.Run("short paragraph", func(t *testing.T) {
		s := openStore(t)
		mustWrite(t, s, dualCapture(0, lines, []placed{{short, 0.10, 0.09}}))
		setBlock(t, s, blockID(t, s, "ax_node", short), l3, testModel)
		expectLevels(t, s, map[string]int{"ocr_line:" + lines[0].text: 3, "ocr_line:" + lines[2].text: 3})
	})
	t.Run("lines do not raise each other", func(t *testing.T) {
		s := openStore(t)
		mustWrite(t, s, dualCapture(0, lines, []placed{{short, 0.10, 0.09}}))
		setBlock(t, s, blockID(t, s, "ocr_line", lines[0].text), l3, testModel)
		// 只看过一行：整段还没有等级，仍要分类；其余的行也不因此升高。
		expectLevels(t, s, map[string]int{"ax_node:" + short: -1, "ocr_line:" + lines[2].text: -1})
		setBlock(t, s, blockID(t, s, "ax_node", short), l1, testModel)
		expectLevels(t, s, map[string]int{"ax_node:" + short: 3, "ocr_line:" + lines[0].text: 3, "ocr_line:" + lines[2].text: 1})
	})
	t.Run("long paragraph", func(t *testing.T) {
		s := openStore(t)
		long, lines := paragraph(20)
		mustWrite(t, s, dualCapture(0, lines, []placed{{long, 0.10, 0.60}}))
		setBlock(t, s, blockID(t, s, "ax_node", long), l2, testModel)
		expectLevels(t, s, map[string]int{"ocr_line:" + lines[0].text: -1})
		setBlock(t, s, blockID(t, s, "ocr_line", lines[0].text), l3, testModel)
		expectLevels(t, s, map[string]int{"ax_node:" + long: 3, "ocr_line:" + lines[2].text: -1})
	})
}

// L4 双向传递：含有 L4 的整段即使还没有分类，也不能发给云端模型。
func TestSameInformation_L4ReachesEveryRepresentation(t *testing.T) {
	short, lines := paragraph(0)
	s := openStore(t)
	mustWrite(t, s, dualCapture(0, lines, []placed{{short, 0.10, 0.09}}))
	_, err := s.ApplyCloudCheck(ctxBg, []int64{blockID(t, s, "ocr_line", lines[1].text)}, nil, "rules-9")
	noError(t, err)
	expectLevels(t, s, map[string]int{"ax_node:" + short: 4, "ocr_line:" + lines[1].text: 4, "ocr_line:" + lines[0].text: -1})
	// 本地检测撤回之后，两份一起撤回。
	_, err = s.ApplyCloudCheck(ctxBg, nil, []int64{blockID(t, s, "ocr_line", lines[1].text)}, "rules-10")
	noError(t, err)
	expectLevels(t, s, map[string]int{"ax_node:" + short: -1, "ocr_line:" + lines[1].text: -1})
}

// 用户的设定作用于同一信息的全部表示，之后的模型定级不能改动；本地检测的 L4 仍然有效。
func TestSameInformation_TheUserDecidesForAllRepresentations(t *testing.T) {
	s := openStore(t)
	lines := []placed{{salaryLine, 0.1, 0.03}}
	mustWrite(t, s, dualCapture(0, lines, lines))
	ocr, ax := blockID(t, s, "ocr_line", salaryLine), blockID(t, s, "ax_node", salaryLine)
	setBlock(t, s, ocr, l3, testModel)
	setBlock(t, s, ax, l1, domain.BasisUser)
	expectLevels(t, s, map[string]int{"ocr_line:" + salaryLine: 1, "ax_node:" + salaryLine: 1})
	setBlock(t, s, ocr, l3, testModel)
	expectLevels(t, s, map[string]int{"ocr_line:" + salaryLine: 1, "ax_node:" + salaryLine: 1})
	// 之后滚动出现的同一句话沿用用户的设定。
	mustWrite(t, s, capture(10, withText("上一行内容占位\n"+salaryLine), withTitle("聊天")))
	equalSlices(t, "scrolled", levelsOf(requireObservation(t, s, owner, "o-c-10.0").Blocks), []int{-1, 1})
}

// 事后补上的识别文字，与已经分过类的辅助功能文字对应上。
func TestSameInformation_LateRecognitionTakesTheLevel(t *testing.T) {
	s := openStore(t)
	batch := dualCapture(0, nil, []placed{{salaryLine, 0.1, 0.03}})
	o := &batch.Capture.Observations[0]
	o.OCRState, o.Deferred = "deferred", &DeferredOCRWrite{Reason: "deferred", RawRef: "raw", Region: Box{Width: 1, Height: 1}, Coverage: Rect{Width: 100, Height: 100}}
	mustWrite(t, s, batch)
	setBlock(t, s, blockID(t, s, "ax_node", salaryLine), l3, testModel)
	_, err := s.CompleteDeferredRecognition(ctxBg, []DeferredTextWrite{{
		ObservationID: o.ID, OCRState: "fresh", Blocks: placedBlocks("", []placed{{"本月工资到账23,500元,巳转入储蓄", 0.1, 0.03}}),
	}}, StreamRef{}, at(5))
	noError(t, err)
	expectLevels(t, s, map[string]int{"ocr_line:本月工资到账23,500元,巳转入储蓄": 3})
}

// 一份表示被删除之后，留下的那份保持此刻的等级。
func TestSameInformation_DeletingOneRepresentationKeepsTheLevel(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText(salaryLine), withTitle("甲")))
	setBlock(t, s, requireObservation(t, s, owner, "o-c-0.0").Blocks[0].ID, l3, testModel)
	mustWrite(t, s, capture(100, withText("上一行内容占位\n"+salaryLine), withTitle("甲")))
	_, err := s.Erase(ctxBg, at(-1), at(50), at(200))
	noError(t, err)
	kept := requireObservation(t, s, owner, "o-c-100.0")
	equalSlices(t, "kept", levelsOf(kept.Blocks), []int{-1, 3})
	// 之后的重算也不会降低。
	setBlock(t, s, kept.Blocks[1].ID, l1, testModel)
	equalSlices(t, "after a lower rating", levelsOf(requireObservation(t, s, owner, "o-c-100.0").Blocks), []int{-1, 3})
}

// 等级传播到派生数据：引用识别文字的记忆，随辅助功能文字的定级升高。
func TestSameInformation_RaisesDerivedData(t *testing.T) {
	s := openStore(t)
	lines := []placed{{salaryLine, 0.1, 0.03}}
	mustWrite(t, s, dualCapture(0, lines, lines))
	id := addMemory(t, s, memoryWrite("工资已到账"), []LinkWrite{KeyLink(BlockTarget(blockID(t, s, "ocr_line", salaryLine)))}, agent)
	setBlock(t, s, blockID(t, s, "ax_node", salaryLine), l3, testModel)
	record, err := s.Memory(ctxBg, owner, id)
	noError(t, err)
	equal(t, "memory level", levelInt(record.PrivacyLevel), 3)
}

// 按需分类只交一份：没有交的那些随它得到等级。
func TestSameInformation_IsClassifiedOnce(t *testing.T) {
	short, lines := paragraph(0)
	s := openStore(t)
	ocr := append([]placed{{salaryLine, 0.4, 0.03}, {menuLine, 0.5, 0.03}}, lines...)
	mustWrite(t, s, dualCapture(0, ocr, []placed{{salaryLine, 0.4, 0.03}, {short, 0.10, 0.09}}))
	contexts, err := s.UnclassifiedContextIDsForObservations(ctxBg, []string{"o-c-0.0"})
	noError(t, err)
	window, err := s.PrivacyClassificationWindow(ctxBg, local, contexts[0], 2, 0, PrivacyBlockRestriction{})
	noError(t, err)
	equal(t, "over the limit", window.RemainingPending, 1)
	window, err = s.PrivacyClassificationWindow(ctxBg, local, contexts[0], 100, 0, PrivacyBlockRestriction{})
	noError(t, err)
	var texts []string
	for _, b := range window.Blocks {
		texts = append(texts, b.Text)
	}
	equalSlices(t, "to classify", texts, []string{salaryLine, menuLine, short})
	for _, id := range window.PendingBlockIDs() {
		setBlock(t, s, id, l1, testModel)
	}
	equal(t, "left", count(t, s, "SELECT COUNT(*) FROM block WHERE privacy_level IS NULL"), 0)
	// 只限定到其中一行时，整段不在范围里：这一行照常分类。
	s = openStore(t)
	mustWrite(t, s, dualCapture(0, ocr, []placed{{short, 0.10, 0.09}}))
	line := blockID(t, s, "ocr_line", lines[0].text)
	contexts, err = s.UnclassifiedContextIDsForBlocks(ctxBg, []int64{line})
	noError(t, err)
	window, err = s.PrivacyClassificationWindow(ctxBg, local, contexts[0], 100, 0, RestrictToBlocks([]int64{line}))
	noError(t, err)
	equalSlices(t, "restricted", window.PendingBlockIDs(), []int64{line})
}

// 一行所在的整段有几种写法、长短正好在上限两侧时，是不是双向取高与先读到哪一种无关。
func TestSameInformation_AWholeOnBothSidesOfTheLimitStillReachesItsLine(t *testing.T) {
	texts := []string{"第一种写法的整段内容", "第二种写法的整段内容", "其中的一行文字内容"}
	for mutual := range 2 {
		s := openStore(t)
		mustWrite(t, s, capture(0, withText(strings.Join(texts, "\n"))))
		var ids []int64
		for _, text := range texts {
			ids = append(ids, blockID(t, s, "ocr_line", text))
		}
		for _, statement := range []struct {
			sql  string
			args []any
		}{
			{"UPDATE block SET same_group = ?1 WHERE id IN (?1, ?2)", []any{ids[0], ids[1]}},
			{"INSERT INTO block_part VALUES (?, ?, ?)", []any{ids[2], ids[0], 1 - mutual}},
			{"INSERT INTO block_part VALUES (?, ?, ?)", []any{ids[2], ids[1], mutual}},
		} {
			_, err := s.writeDB.Exec(statement.sql, statement.args...)
			noError(t, err)
		}
		setBlock(t, s, ids[0], l2, testModel)
		equalSlices(t, "levels", levelsOf(requireObservation(t, s, owner, "o-c-0.0").Blocks), []int{2, 2, 2})
	}
}

// 一次改很多行（分批写回）时，每一行得到的是自己的等级。
func TestSameInformation_ManyLinesKeepTheirOwnLevels(t *testing.T) {
	s := openStore(t)
	var lines []placed
	const n = 700
	for i := range n {
		lines = append(lines, placed{"编号 " + strconv.Itoa(1000+i) + " 的一行记录内容", float64(i) / n, 0.001})
	}
	mustWrite(t, s, dualCapture(0, lines, lines))
	noError(t, s.write(ctxBg, func(tx *sql.Tx) error {
		if _, err := tx.Exec("UPDATE block SET own_level = id % 4, own_basis = 'auto:llm:t' WHERE kind = 'ax_node'"); err != nil {
			return err
		}
		ids, err := queryInt64s(tx, "SELECT id FROM block WHERE kind = 'ax_node'")
		if err != nil {
			return err
		}
		changes, err := refreshBlockLevels(tx, ids)
		equal(t, "changes", len(changes), 2*n)
		return err
	}))
	equal(t, "wrong levels", count(t, s, `SELECT COUNT(*) FROM block b WHERE b.privacy_level IS NOT
		(SELECT a.own_level FROM block a WHERE a.kind = 'ax_node' AND a.same_group = b.same_group) OR b.privacy_basis IS NOT 'auto:llm:t'`), 0)
}
