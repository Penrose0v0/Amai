package memorygen

import (
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/overview"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 对应 Tests/AmaiMemoryAgentTests/AttributionMarksTests.swift。
// `get_observation` 里与归属有关的标记：输入框（草稿）、编辑区、焦点、前台窗口、最近输入的时间（E12）。

// amBlock 对应那个文件里的 block：有角色时是辅助功能节点，否则是识别出的一行。
func amBlock(text string, box *store.Box, role string, level *domain.PrivacyLevel) store.BlockWrite {
	block := store.BlockWrite{Kind: "ocr_line", Text: text, Box: box, Privacy: fixtureVerdict(level), CloudCheck: "test"}
	if role != "" {
		block.Kind, block.Role = "ax_node", &role
	}
	return block
}

// amComposer 是聊天输入框的位置。
func amComposer() *store.Box { return fixtureBox(0.05, 0.88, 0.82, 0.07) }

// amEditingArea 是一个大块编辑区（文档、终端）的位置。
func amEditingArea() *store.Box { return fixtureBox(0.01, 0.04, 0.98, 0.94) }

type amSeedOptions struct {
	// unfocused：这条感知数据不在前台（Swift 的 focused: false）。
	unfocused bool
	// keyIdle 为 nil 时用 1.5；noKeyIdle 为真时没有键盘输入的时间。
	keyIdle    *float64
	noKeyIdle  bool
	draftLevel *domain.PrivacyLevel
	draftBox   *store.Box
	// noAX：只有文字识别，没有辅助功能内容。
	noAX bool
}

// amSeed 对应那个文件里的 seed：一个聊天窗口——一条消息、输入框里的草稿（焦点）、发送按钮。
func amSeed(t testing.TB, s *store.Store, id string, options amSeedOptions) {
	t.Helper()
	if options.draftLevel == nil {
		options.draftLevel = fixtureL1
	}
	if options.draftBox == nil {
		options.draftBox = amComposer()
	}
	keyIdle := 1.5
	if options.keyIdle != nil {
		keyIdle = *options.keyIdle
	}
	display, window := uint32(1), uint32(3)
	app, bundle, title := "Chat", "example.chat", "王芳"
	idle := 1.5
	observation := store.ObservationWrite{
		ID: id, Scope: "window", DisplayID: &display, WindowID: &window,
		Context: store.ContextWrite{
			AppName: &app, BundleID: &bundle, WindowTitle: &title,
			AppPrivacy: fixtureVerdict(fixtureL1), TitlePrivacy: fixtureVerdict(fixtureL1), CloudCheck: "test",
		},
		IsFocused: !options.unfocused,
		Blocks: []store.BlockWrite{
			amBlock("王芳：下周三能来吗？", fixtureBox(0.06, 0.2, 0.3, 0.03), "", fixtureL1),
			amBlock("我下周可能要请假", fixtureBox(0.07, 0.9, 0.3, 0.03), "", fixtureL1),
		},
		OCRState: "fresh", RedactionVersion: 1, AXState: "none",
	}
	if !options.noAX {
		ordinal := 1
		observation.AXBlocks = []store.BlockWrite{
			amBlock("王芳：下周三能来吗？", fixtureBox(0.06, 0.2, 0.3, 0.03), "AXStaticText", fixtureL1),
			amBlock("我下周可能要请假", options.draftBox, "AXTextArea", options.draftLevel),
			amBlock("发送", fixtureBox(0.89, 0.89, 0.06, 0.05), "AXButton", fixtureL1),
		}
		observation.AXState = "fresh"
		observation.AXFocus = &store.AXFocusWrite{Role: "AXTextArea", BlockOrdinal: &ordinal}
	}
	capture := store.CaptureWrite{
		ID: "c-" + id, WallTime: fixtureAt(10), MonoTime: 1, TriggerKind: "typingPause", IdleSeconds: &idle, Origin: "test",
		Observations: []store.ObservationWrite{observation},
	}
	if !options.noKeyIdle {
		capture.KeyIdleSeconds = &keyIdle
	}
	fixtureWrite(t, s, capture)
}

// amAXBlock 取一条感知数据里某个角色的第一个辅助功能块（用户本人的视角）。
func amAXBlock(t testing.TB, detail *store.ObservationDetail, role string) store.ObservationBlock {
	t.Helper()
	for _, block := range detail.AXBlocks {
		if block.Role != nil && *block.Role == role {
			return block
		}
	}
	t.Fatalf("no %s block in %s", role, detail.ID)
	return store.ObservationBlock{}
}

// AttributionMarksTests.draftsInInputBoxesAreMarkedAndTheFocusIsNamed
func TestAttributionMarks_DraftsInInputBoxesAreMarkedAndTheFocusIsNamed(t *testing.T) {
	s := fixtureStore(t)
	amSeed(t, s, "o1", amSeedOptions{})
	session := newTestSession(t, s, testSessionOptions{Cloud: true})
	invocation := session.Call("get_observation", map[string]any{"id": "o1"})
	text := invocation.Text
	detail := fixtureDetail(t, s, "o1")
	draft := amAXBlock(t, detail, "AXTextArea")
	for _, want := range []string{
		"窗口：王芳（前台窗口）",
		"最近输入：键盘 1 秒前，键鼠 1 秒前",
		fmt.Sprintf("焦点：输入框 [b:%d]", draft.ID),
		fmt.Sprintf("[b:%d] 〔AX·输入框·焦点〕我下周可能要请假", draft.ID),
		// 识别出的同一段字落在输入框里：同样标出来；输入框外的行不标。
		"〔输入框〕我下周可能要请假",
		"〕王芳：下周三能来吗？",
		"〔AX〕发送",
		"草稿",
	} {
		if !strings.Contains(text, want) {
			t.Errorf("missing %q in: %s", want, text)
		}
	}
	if strings.Contains(text, "〔输入框〕王芳") {
		t.Errorf("a line outside the input box is marked as a draft: %s", text)
	}
	// 整条输出逐字节（照 ObservationTools.swift:155-191 与 AttributionMarks）。
	message, button := amAXBlock(t, detail, "AXStaticText"), amAXBlock(t, detail, "AXButton")
	rtExpectText(t, "get_observation", fixtureUnwrap(t, invocation),
		"时间：2026-10-19 03:10:00\n应用：Chat\n窗口：王芳（前台窗口）\n触发：typingPause\n最近输入：键盘 1 秒前，键鼠 1 秒前\n"+
			fmt.Sprintf("焦点：输入框 [b:%d]\n", draft.ID)+
			"文字（第 1–5 块，共 5 块；标 〔AX〕 的是辅助功能读到的界面文字，可能包括屏幕上看不到的部分；"+
			"〔输入框〕里的文字是尚未发送 / 提交的草稿，不是已发出的消息或用户的最终意见；〔编辑区〕是文档、终端等大块可编辑区域，"+
			"其中的文字不一定是用户键入的；·焦点 是键盘输入进入的位置）：\n"+
			fmt.Sprintf("[b:%d] 王芳：下周三能来吗？\n", detail.Blocks[0].ID)+
			fmt.Sprintf("[b:%d] 〔输入框〕我下周可能要请假\n", detail.Blocks[1].ID)+
			fmt.Sprintf("[b:%d] 〔AX〕王芳：下周三能来吗？\n", message.ID)+
			fmt.Sprintf("[b:%d] 〔AX·输入框·焦点〕我下周可能要请假\n", draft.ID)+
			fmt.Sprintf("[b:%d] 〔AX〕发送", button.ID))
}

// AttributionMarksTests.overviewMarksTheSameDraftsAsGetObservation
// 概览与 `get_observation` 用同一份规则（DraftGeometry）：输入框里的草稿在概览里也标 〔输入框〕，输入框外的行不标。
func TestAttributionMarks_OverviewMarksTheSameDraftsAsGetObservation(t *testing.T) {
	s := fixtureStore(t)
	amSeed(t, s, "o1", amSeedOptions{})
	result, err := s.PerceptionOverview(fixtureContext, domain.Owner(), fixtureAt(0), fixtureAt(30), overview.Characters(6000))
	if err != nil {
		t.Fatal(err)
	}
	var excerpts []overview.Excerpt
	for i := range result.Segments {
		excerpts = append(excerpts, result.Segments[i].AllExcerpts()...)
	}
	if len(excerpts) == 0 {
		t.Fatal("no excerpts")
	}
	for _, excerpt := range excerpts {
		if excerpt.IsDraft != strings.Contains(excerpt.Text, "我下周可能要请假") {
			t.Errorf("excerpt %q: isDraft = %v", excerpt.Text, excerpt.IsDraft)
		}
	}
	if rendered := result.Render(time.UTC); strings.Contains(rendered, "〔输入框〕王芳") {
		t.Errorf("a line outside the input box is marked as a draft: %s", rendered)
	}
}

// AttributionMarksTests.largeEditableAreasAreNotInputBoxes
func TestAttributionMarks_LargeEditableAreasAreNotInputBoxes(t *testing.T) {
	s := fixtureStore(t)
	amSeed(t, s, "t1", amSeedOptions{draftBox: amEditingArea()})
	session := newTestSession(t, s, testSessionOptions{Cloud: true})
	text := session.Call("get_observation", map[string]any{"id": "t1"}).Text
	if !strings.Contains(text, "〔AX·编辑区·焦点〕我下周可能要请假") || !strings.Contains(text, "焦点：编辑区") {
		t.Errorf("editing area marks: %s", text)
	}
	// 编辑区（终端缓冲区、文档）里识别出的行不标成输入框。
	if strings.Contains(text, "〔输入框〕我下周") {
		t.Errorf("a line inside an editing area is marked as a draft: %s", text)
	}
	// 有可编辑元素时图例照样给出。
	if !strings.Contains(text, "；"+attributionLegend+"）：\n") {
		t.Errorf("the legend is missing: %s", text)
	}
}

// AttributionMarksTests.backgroundWindowsHaveNoFocusAndHiddenDraftsAreNotPointedAt
func TestAttributionMarks_BackgroundWindowsHaveNoFocusAndHiddenDraftsAreNotPointedAt(t *testing.T) {
	s := fixtureStore(t)
	keyIdle := 600.0
	amSeed(t, s, "bg", amSeedOptions{unfocused: true, keyIdle: &keyIdle})
	session := newTestSession(t, s, testSessionOptions{Cloud: true})
	background := session.Call("get_observation", map[string]any{"id": "bg"}).Text
	if !strings.Contains(background, "（后台窗口）") || strings.Contains(background, "焦点：") {
		t.Errorf("background window: %s", background)
	}
	if strings.Contains(background, "输入框·焦点〕") {
		t.Errorf("a background window has a focused element: %s", background)
	}
	if !strings.Contains(background, "最近输入：键盘 10 分钟前") {
		t.Errorf("input timing: %s", background)
	}
	// 内容块按上下文去重：另开一个库，让输入框里的那一块是 L4。
	other := fixtureStore(t)
	amSeed(t, other, "l4", amSeedOptions{draftLevel: fixtureL4})
	hidden := newTestSession(t, other, testSessionOptions{Cloud: true}).Call("get_observation", map[string]any{"id": "l4"}).Text
	if !strings.Contains(hidden, "焦点：输入框") || strings.Contains(hidden, "焦点：输入框 [b:") || strings.Contains(hidden, "（空）") {
		t.Errorf("hidden focus: %s", hidden)
	}
	if strings.Contains(hidden, "〔AX·输入框") {
		t.Errorf("a hidden draft is listed: %s", hidden)
	}
}

// AttributionMarksTests.recognitionOnlyDataGetsNoStructureMarks
func TestAttributionMarks_RecognitionOnlyDataGetsNoStructureMarks(t *testing.T) {
	s := fixtureStore(t)
	amSeed(t, s, "ocr", amSeedOptions{noKeyIdle: true, noAX: true})
	session := newTestSession(t, s, testSessionOptions{Cloud: true})
	invocation := session.Call("get_observation", map[string]any{"id": "ocr"})
	text := invocation.Text
	if !strings.Contains(text, "最近输入：键鼠 1 秒前") || strings.Contains(text, "键盘") {
		t.Errorf("input timing: %s", text)
	}
	if strings.Contains(text, "〔") || strings.Contains(text, "焦点") || strings.Contains(text, "草稿") {
		t.Errorf("structure marks on recognition-only data: %s", text)
	}
	blocks := fixtureBlocks(t, s, "ocr")
	rtExpectText(t, "get_observation", fixtureUnwrap(t, invocation),
		"时间：2026-10-19 03:10:00\n应用：Chat\n窗口：王芳（前台窗口）\n触发：typingPause\n最近输入：键鼠 1 秒前\n"+
			"文字（第 1–2 块，共 2 块）：\n"+
			fmt.Sprintf("[b:%d] 王芳：下周三能来吗？\n[b:%d] 我下周可能要请假", blocks[0], blocks[1]))
}

// AttributionMarksTests.longTermMemoriesCannotCiteDrafts
func TestAttributionMarks_LongTermMemoriesCannotCiteDrafts(t *testing.T) {
	s := fixtureStore(t)
	amSeed(t, s, "o1", amSeedOptions{})
	amSeed(t, s, "big", amSeedOptions{draftBox: amEditingArea()})
	session := newTestSession(t, s, testSessionOptions{Cloud: true})
	session.Call("get_observation", map[string]any{"id": "o1"})
	detail := fixtureDetail(t, s, "o1")
	axDraft := amAXBlock(t, detail, "AXTextArea").ID
	var ocrDraft, message int64
	for _, block := range detail.Blocks {
		if block.Text == "我下周可能要请假" {
			ocrDraft = block.ID
		}
		if strings.HasPrefix(block.Text, "王芳") {
			message = block.ID
		}
	}
	if ocrDraft == 0 || message == 0 {
		t.Fatalf("blocks: %+v", detail.Blocks)
	}
	// 写入约束用的判断（isDraftBlock）：引擎的视角下，两个草稿块是草稿，对方的消息不是；大块编辑区不是。
	engine, err := s.Observation(fixtureContext, session.Principal(), "o1")
	if err != nil || engine == nil {
		t.Fatalf("observation as the engine: %v", err)
	}
	for _, blocks := range [][]store.ObservationBlock{engine.Blocks, engine.AXBlocks} {
		for i := range blocks {
			want := blocks[i].ID == axDraft || blocks[i].ID == ocrDraft
			if got := isDraftBlock(&blocks[i], engine); got != want {
				t.Errorf("isDraftBlock(%d %q) = %v, want %v", blocks[i].ID, blocks[i].Text, got, want)
			}
		}
	}
	big, err := s.Observation(fixtureContext, session.Principal(), "big")
	if err != nil || big == nil {
		t.Fatalf("observation as the engine: %v", err)
	}
	for _, blocks := range [][]store.ObservationBlock{big.Blocks, big.AXBlocks} {
		for i := range blocks {
			if isDraftBlock(&blocks[i], big) {
				t.Errorf("isDraftBlock(%d %q) in an editing area", blocks[i].ID, blocks[i].Text)
			}
		}
	}
	if session.WriteToolsReady() {
		for _, draft := range []int64{axDraft, ocrDraft} {
			// 草稿之外再引用别的内容（这里是对方的提问）也不行：别的证据只是上下文。
			session.ExpectRejected(session.Call("create_memory", map[string]any{
				"category": "goals", "section": "计划", "text": "用户下周要请假", "privacy_level": 1,
				"evidence": []string{fmt.Sprintf("b:%d", message), fmt.Sprintf("b:%d", draft)},
			}), "evidence_draft")
		}
		// 活动记录可以提到草稿。
		session.ExpectAccepted(session.Call("upsert_activity", map[string]any{
			"start": fixtureTime(9), "end": fixtureTime(11), "title": "回复王芳的评审邀请（写了草稿，没有发出）",
			"privacy_level": 1, "evidence": []string{fmt.Sprintf("b:%d", axDraft)},
		}))
		session.ExpectAccepted(session.Call("create_memory", map[string]any{
			"category": "social", "section": "约定", "text": "王芳邀请用户参加下周三的评审", "privacy_level": 1,
			"evidence": []string{fmt.Sprintf("b:%d", message)},
		}))
		// 大块编辑区（文档、终端）不是草稿：引用不受限制。
		session.Call("get_observation", map[string]any{"id": "big"})
		document := amAXBlock(t, fixtureDetail(t, s, "big"), "AXTextArea").ID
		session.ExpectAccepted(session.Call("create_memory", map[string]any{
			"category": "goals", "section": "计划", "text": "用户在文档里写下了下周请假的打算", "privacy_level": 1,
			"evidence": []string{fmt.Sprintf("b:%d", document)},
		}))
	}
	session.SkipUnlessWriteToolsReady()
}
