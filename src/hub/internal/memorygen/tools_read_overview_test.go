package memorygen

import (
	"fmt"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/overview"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 对应 Tests/AmaiMemoryAgentTests/OverviewAndAccessibilityToolTests.swift（感知概览工具，以及辅助功能内容块在读取与引用中的处理），
// 加上 get_perception_overview 的直接测试。

// oatSeeded 对应那个文件里的 seeded()：同一个窗口的三次采集，第一次带两个辅助功能块（一个 L1，一个 L4）。
func oatSeeded(t testing.TB) *store.Store {
	t.Helper()
	s := fixtureStore(t)
	display, window := uint32(1), uint32(9)
	app, bundle, title := "Xcode", "com.apple.dt.Xcode", "Plan.md"
	idle := 1.0
	confidence := float32(0.9)
	for index, minute := range []float64{10, 11, 12} {
		observation := store.ObservationWrite{
			ID: fmt.Sprintf("obs-%d", index), Scope: "window", DisplayID: &display, WindowID: &window,
			Context: store.ContextWrite{
				AppName: &app, BundleID: &bundle, WindowTitle: &title,
				AppPrivacy: fixtureVerdict(fixtureL1), TitlePrivacy: fixtureVerdict(fixtureL1), CloudCheck: "test",
			},
			IsFocused: true,
			Blocks: []store.BlockWrite{{
				Text: fmt.Sprintf("重构方案 第 %d 节 数据迁移", index+1), Box: fixtureBox(0.1, 0.1, 0.5, 0.03),
				Confidence: &confidence, Privacy: fixtureVerdict(fixtureL1), CloudCheck: "test",
			}},
			OCRState: "fresh", RedactionVersion: 1, AXState: "none",
		}
		if index == 0 {
			observation.AXBlocks = []store.BlockWrite{
				{Text: "侧栏：迁移检查清单", Privacy: fixtureVerdict(fixtureL1), CloudCheck: "test"},
				{Text: "密码 不应外发的节点", Privacy: fixtureVerdict(fixtureL4), CloudCheck: "test"},
			}
			observation.AXState = "fresh"
		}
		fixtureWrite(t, s, store.CaptureWrite{
			ID: fmt.Sprintf("c-%d", index), WallTime: fixtureAt(minute), MonoTime: uint64(minute*60*1e9) + 1,
			TriggerKind: "click", IdleSeconds: &idle, Origin: "test", Observations: []store.ObservationWrite{observation},
		})
	}
	return s
}

// OverviewAndAccessibilityToolTests.theOverviewComesFirstAndItsBlocksCanBeCitedDirectly
func TestOverviewAndAccessibilityTools_TheOverviewComesFirstAndItsBlocksCanBeCitedDirectly(t *testing.T) {
	s := oatSeeded(t)
	session := newTestSession(t, s)
	if names := session.Catalog.Names(); len(names) == 0 || names[0] != "get_perception_overview" {
		t.Errorf("catalog names = %v", names)
	}
	result := session.Call("get_perception_overview", map[string]any{"from": fixtureTime(0), "to": fixtureTime(30)})
	if result.Outcome != toolloop.OutcomeOK {
		t.Fatalf("overview outcome = %v: %s", result.Outcome, result.Text)
	}
	if !strings.Contains(result.Text, "Xcode") || !strings.Contains(result.Text, "重构方案") {
		t.Errorf("overview: %s", result.Text)
	}
	match := regexp.MustCompile(`b:(\d+) `).FindStringSubmatch(result.Text)
	if match == nil {
		t.Fatalf("no block in the overview: %s", result.Text)
	}
	block := match[1]
	// 概览给出的内容块不需要再给出它所在的感知数据。
	if session.WriteToolsReady() {
		session.ExpectAccepted(session.Call("upsert_activity", map[string]any{
			"start": fixtureTime(9), "end": fixtureTime(13), "title": "修改重构方案的数据迁移一节",
			"privacy_level": 1, "evidence": []string{"b:" + block},
		}))
	}
	// 参数校验。
	if outcome := session.Call("get_perception_overview", map[string]any{"from": fixtureTime(30), "to": fixtureTime(0)}).Outcome; outcome != toolloop.OutcomeToolError {
		t.Errorf("to before from: outcome = %v", outcome)
	}
	if outcome := session.Call("get_perception_overview", map[string]any{"from": "2026-10-01", "to": "2026-10-19"}).Outcome; outcome != toolloop.OutcomeToolError {
		t.Errorf("more than seven days: outcome = %v", outcome)
	}
	if outcome := session.Call("get_perception_overview", map[string]any{"from": "上周"}).Outcome; outcome != toolloop.OutcomeInvalidArguments {
		t.Errorf("missing to: outcome = %v", outcome)
	}
	session.SkipUnlessWriteToolsReady()
}

// OverviewAndAccessibilityToolTests.theOverviewWritesIdentifiersExactlyAsTheyAreCited
// 概览里的标识就是引用证据时要写的样子：照抄即可，不需要在 `b12` 与 `b:12` 之间换算（2026-12-07，E17）。
func TestOverviewAndAccessibilityTools_TheOverviewWritesIdentifiersExactlyAsTheyAreCited(t *testing.T) {
	s := oatSeeded(t)
	session := newTestSession(t, s)
	result := session.Call("get_perception_overview", map[string]any{"from": fixtureTime(0), "to": fixtureTime(30)})
	if result.Outcome != toolloop.OutcomeOK {
		t.Fatalf("overview outcome = %v: %s", result.Outcome, result.Text)
	}
	// 每一条摘录以 `时:分 b:数字 ` 开头，感知数据写成 `o:标识`；没有不带冒号的写法。
	var blocks, observations []string
	for _, match := range regexp.MustCompile(`\d\d:\d\d (b:\d+) `).FindAllStringSubmatch(result.Text, -1) {
		blocks = append(blocks, match[1])
	}
	for _, match := range regexp.MustCompile(`观测 ((?:o:[A-Za-z0-9._-]+ ?)+)`).FindAllStringSubmatch(result.Text, -1) {
		observations = append(observations, strings.Fields(match[1])...)
	}
	if len(blocks) == 0 || len(observations) == 0 {
		t.Fatalf("blocks = %v, observations = %v: %s", blocks, observations, result.Text)
	}
	if regexp.MustCompile(`\d\d:\d\d b\d`).MatchString(result.Text) {
		t.Errorf("a block is written without the colon: %s", result.Text)
	}
	for _, reference := range append(append([]string(nil), blocks...), observations...) {
		parsed, ok := ParseEvidenceRef(reference)
		if !ok || parsed.Label() != reference {
			t.Errorf("%q does not parse back to itself (ok = %v, label = %q)", reference, ok, parsed.Label())
		}
	}
	// 原样抄进证据就能写入：内容块与感知数据各一次。
	if session.WriteToolsReady() {
		session.ExpectAccepted(session.Call("upsert_activity", map[string]any{
			"start": fixtureTime(9), "end": fixtureTime(13), "title": "修改重构方案的数据迁移一节",
			"privacy_level": 1, "evidence": []string{blocks[0], observations[0]},
		}))
	}
	session.SkipUnlessWriteToolsReady()
}

// OverviewAndAccessibilityToolTests.accessibilityBlocksAreReadAndCitedLikeRecognizedText
func TestOverviewAndAccessibilityTools_AccessibilityBlocksAreReadAndCitedLikeRecognizedText(t *testing.T) {
	s := oatSeeded(t)
	session := newTestSession(t, s, testSessionOptions{Cloud: true})
	read := session.Call("get_observation", map[string]any{"id": "obs-0"})
	if !strings.Contains(read.Text, "〔AX〕侧栏：迁移检查清单") {
		t.Errorf("the accessibility block is missing: %s", read.Text)
	}
	// L4 的辅助功能节点引擎读不到。
	if strings.Contains(read.Text, "不应外发") {
		t.Errorf("an L4 accessibility node reached the engine: %s", read.Text)
	}
	detail := fixtureDetail(t, s, "obs-0")
	var axVisible, axHidden int64
	for _, block := range detail.AXBlocks {
		switch {
		case block.PrivacyLevel != nil && *block.PrivacyLevel == domain.Personal && axVisible == 0:
			axVisible = block.ID
		case block.PrivacyLevel != nil && *block.PrivacyLevel == domain.CloudProhibited && axHidden == 0:
			axHidden = block.ID
		}
	}
	if axVisible == 0 || axHidden == 0 {
		t.Fatalf("accessibility blocks: %+v", detail.AXBlocks)
	}
	// 整条输出（云端引擎）：识别的行在前，辅助功能的节点在后；有看不到的内容时说明。
	rtExpectText(t, "get_observation", fixtureUnwrap(t, read),
		"时间：2026-10-19 03:10:00\n应用：Xcode\n窗口：Plan.md（前台窗口）\n触发：click\n最近输入：键鼠 1 秒前\n"+
			"注意：这条数据里有你无权读取的内容，下面不是全部。\n"+
			"文字（第 1–2 块，共 2 块；标 〔AX〕 的是辅助功能读到的界面文字，可能包括屏幕上看不到的部分）：\n"+
			fmt.Sprintf("[b:%d] 重构方案 第 1 节 数据迁移\n[b:%d] 〔AX〕侧栏：迁移检查清单", detail.Blocks[0].ID, axVisible))
	if session.WriteToolsReady() {
		session.ExpectAccepted(session.Call("create_memory", map[string]any{
			"category": "work", "section": "Amai", "text": "重构方案里有一份数据迁移的检查清单", "privacy_level": 1,
			"evidence": []string{fmt.Sprintf("b:%d", axVisible)},
		}))
		session.ExpectRejected(session.Call("upsert_activity", map[string]any{
			"start": fixtureTime(9), "end": fixtureTime(13), "title": "查看检查清单",
			"privacy_level": 1, "evidence": []string{"o:obs-0", fmt.Sprintf("b:%d", axHidden)},
		}), "evidence_unverified")
	}
	session.SkipUnlessWriteToolsReady()
}

// ---- 直接测试 ----

// get_perception_overview 的输出就是取数结果渲染出来的文本；长度上限取参数、默认值与结果预算里最小的；
// 摘录记入证据索引与读后分类队列；不记账本（Swift 的 OverviewTools 没有账本）。
func TestGetPerceptionOverview_RendersTheOverviewAndNotesItsExcerpts(t *testing.T) {
	s := tosTimeline(t)
	h := newRTHarness(t, s)
	expect := func(limit int) (string, overview.Overview) {
		t.Helper()
		result, err := s.PerceptionOverview(fixtureContext, domain.OnDevice("tester"), fixtureAt(0), fixtureAt(30), overview.Characters(limit))
		if err != nil {
			t.Fatal(err)
		}
		return result.Render(time.UTC), result
	}
	arguments := map[string]any{"from": fixtureTime(0), "to": fixtureTime(30)}
	text, result := expect(6000)
	rtExpectText(t, "default", h.text("get_perception_overview", arguments), text)
	if !strings.Contains(text, "〔输入框〕我下周可能要请假") || strings.Contains(text, "恢复密钥") {
		t.Errorf("overview text\n%s", text)
	}
	// 摘录里的内容块：证据索引里有它所在的感知数据；读后分类只收到这些内容块（没有感知数据）。
	var shown []int64
	seen := map[int64]bool{}
	for i := range result.Segments {
		for _, excerpt := range result.Segments[i].AllExcerpts() {
			if home, ok := h.Evidence.ObservationContaining(excerpt.BlockID); !ok || home != excerpt.ObservationID {
				t.Errorf("block %d: evidence index = %q %v, want %q", excerpt.BlockID, home, ok, excerpt.ObservationID)
			}
			if !seen[excerpt.BlockID] {
				seen[excerpt.BlockID] = true
				shown = append(shown, excerpt.BlockID)
			}
		}
	}
	// 六条前台的摘录，加后台窗口的一条。
	if len(shown) != 7 {
		t.Errorf("excerpts = %v", shown)
	}
	observations, blocks := h.classified()
	sorted := append([]int64(nil), shown...)
	for i := 1; i < len(sorted); i++ {
		for j := i; j > 0 && sorted[j] < sorted[j-1]; j-- {
			sorted[j], sorted[j-1] = sorted[j-1], sorted[j]
		}
	}
	if len(observations) != 0 || !rtIDsEqual(blocks, sorted) {
		t.Errorf("classified = %v %v, want blocks %v", observations, blocks, sorted)
	}
	rtExpectDisclosure(t, h.Ledger, -1, false, 0)

	// max_characters 生效；结果预算更小时以预算减 200 为准（低于 800 的按 800）。
	small, _ := expect(900)
	arguments["max_characters"] = 900
	rtExpectText(t, "max_characters", h.text("get_perception_overview", arguments), small)
	delete(arguments, "max_characters")
	capped, _ := expect(1100)
	rtExpectText(t, "result budget", fixtureUnwrap(t, h.run(false, 1300, "get_perception_overview", arguments)), capped)

	// 只给日期：from 取这一天的开始，to 取这一天的结束。
	day, err := s.PerceptionOverview(fixtureContext, domain.OnDevice("tester"),
		time.Date(2026, 10, 19, 0, 0, 0, 0, time.UTC), time.Date(2026, 10, 20, 0, 0, 0, 0, time.UTC), overview.Characters(6000))
	if err != nil {
		t.Fatal(err)
	}
	rtExpectText(t, "date only", h.text("get_perception_overview", map[string]any{"from": "2026-10-19", "to": "2026-10-19"}), day.Render(time.UTC))
}

func TestGetPerceptionOverview_Failures(t *testing.T) {
	s := tosTimeline(t)
	h := newRTHarness(t, s)
	rtExpectText(t, "from", h.failure("get_perception_overview", map[string]any{"from": "上周", "to": fixtureTime(30)}), "from 不是可识别的时间。本地时间。")
	rtExpectText(t, "to", h.failure("get_perception_overview", map[string]any{"from": fixtureTime(0), "to": "明天"}), "to 不是可识别的时间。本地时间。")
	rtExpectText(t, "order", h.failure("get_perception_overview", map[string]any{"from": fixtureTime(30), "to": fixtureTime(0)}), "to 必须晚于 from。")
	rtExpectText(t, "same instant", h.failure("get_perception_overview", map[string]any{"from": fixtureTime(0), "to": fixtureTime(0)}), "to 必须晚于 from。")
	rtExpectText(t, "span", h.failure("get_perception_overview", map[string]any{"from": "2026-10-01", "to": "2026-10-19"}), "一次最多看 7 天。把范围缩小后再试。")
	if invocation := h.call("get_perception_overview", map[string]any{"from": fixtureTime(0)}); invocation.Outcome != toolloop.OutcomeInvalidArguments {
		t.Errorf("missing to: outcome = %v", invocation.Outcome)
	}
	// 云端引擎没有授权。
	denied := h.run(true, 12_000, "get_perception_overview", map[string]any{"from": fixtureTime(0), "to": fixtureTime(30)})
	if denied.Outcome != toolloop.OutcomeToolError {
		t.Errorf("unauthorized cloud engine: outcome = %v", denied.Outcome)
	}
	rtExpectText(t, "denied", fixtureUnwrap(t, denied), "当前没有读取感知数据的授权。")
	if observations, blocks := h.classified(); len(observations) != 0 || len(blocks) != 0 {
		t.Errorf("failed calls queued content for classification: %v %v", observations, blocks)
	}
	// 恰好 7 天可以（只给日期时 to 是那一天的结束）。
	if invocation := h.call("get_perception_overview", map[string]any{"from": "2026-10-13", "to": "2026-10-19"}); invocation.Outcome != toolloop.OutcomeOK {
		t.Errorf("exactly seven days: %v %s", invocation.Outcome, invocation.Text)
	}
}
