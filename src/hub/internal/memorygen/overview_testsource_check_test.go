package memorygen

import (
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/overview"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// newTestOverviewSource 的核对：一条合成的小时间线，按不同的访问主体取概览，段与摘录符合 Swift 取数的规则
// （AmaiDatabase+Overview.swift）：L4 对引擎不可见、未分类对引擎可见、对下游按上限过滤；
// 被隐私策略跳过的采集、空闲、后台窗口、辅助功能块与输入框草稿都带上。

// tosTimeline 写入时间线，返回数据库。时间以分钟计（相对 fixtureBase）：
//
//	 1–3   Xcode「Plan.md」三次采集，各有一行新的 L1 文字；第 2 次另有一行未分类、一行 L4；
//	       第 1 次同时有一个后台窗口（Safari「文档」，一行 L0 文字）。
//	 5     Chat「王芳」：一条消息与输入框里的草稿（带辅助功能块与焦点）。
//	 6–12  Chat「王芳」同样的画面，用户没有输入（空闲）。
//	20     被隐私策略跳过的采集（只有原因）。
func tosTimeline(t testing.TB) *store.Store {
	t.Helper()
	s := fixtureStore(t)
	display := uint32(1)
	text := func(value string, y float64, level *domain.PrivacyLevel) store.BlockWrite {
		confidence := float32(0.9)
		return store.BlockWrite{Text: value, Box: fixtureBox(0.1, y, 0.5, 0.03), Confidence: &confidence, Privacy: fixtureVerdict(level), CloudCheck: "test"}
	}
	context := func(app, bundle, title string, level *domain.PrivacyLevel) store.ContextWrite {
		return store.ContextWrite{
			AppName: &app, BundleID: &bundle, WindowTitle: &title,
			AppPrivacy: fixtureVerdict(level), TitlePrivacy: fixtureVerdict(level), CloudCheck: "test",
		}
	}
	active := 1.0
	for index, minute := range []float64{1, 2, 3} {
		blocks := []store.BlockWrite{text("重构方案 第 "+string(rune('1'+index))+" 节 数据迁移的步骤", 0.1, fixtureL1)}
		if index == 1 {
			blocks = append(blocks, text("尚未分类的会议纪要草稿", 0.2, nil), text("只能留在本机的恢复密钥", 0.3, fixtureL4))
		}
		observations := []store.ObservationWrite{{
			ID: "plan-" + string(rune('1'+index)), Scope: "window", DisplayID: &display,
			Context: context("Xcode", "com.apple.dt.Xcode", "Plan.md", fixtureL1), IsFocused: true,
			Blocks: blocks, OCRState: "fresh", RedactionVersion: 1,
		}}
		if index == 0 {
			observations = append(observations, store.ObservationWrite{
				ID: "docs-1", Scope: "window", DisplayID: &display,
				Context: context("Safari", "com.apple.Safari", "文档", fixtureL0), IsFocused: false,
				Blocks: []store.BlockWrite{text("SQLite 的 WAL 模式说明", 0.1, fixtureL0)}, OCRState: "fresh", RedactionVersion: 1,
			})
		}
		fixtureWrite(t, s, store.CaptureWrite{
			ID: "c-plan-" + string(rune('1'+index)), WallTime: fixtureAt(minute), MonoTime: uint64(minute*60*1e9) + 1,
			TriggerKind: "click", IdleSeconds: &active, Origin: "test", Observations: observations,
		})
	}
	role := func(value string) *string { return &value }
	chat := func(id string, minute float64, idle float64) {
		ordinal := 1
		fixtureWrite(t, s, store.CaptureWrite{
			ID: "c-" + id, WallTime: fixtureAt(minute), MonoTime: uint64(minute*60*1e9) + 1,
			TriggerKind: "typingPause", IdleSeconds: &idle, Origin: "test",
			Observations: []store.ObservationWrite{{
				ID: id, Scope: "window", DisplayID: &display,
				Context: context("Chat", "example.chat", "王芳", fixtureL1), IsFocused: true,
				Blocks: []store.BlockWrite{
					{Text: "王芳：下周三能来吗？", Box: fixtureBox(0.06, 0.2, 0.3, 0.03), Privacy: fixtureVerdict(fixtureL1), CloudCheck: "test"},
					{Text: "我下周可能要请假", Box: fixtureBox(0.07, 0.9, 0.3, 0.03), Privacy: fixtureVerdict(fixtureL1), CloudCheck: "test"},
				},
				OCRState: "fresh", RedactionVersion: 1,
				AXBlocks: []store.BlockWrite{
					{Kind: "ax_node", Text: "王芳：下周三能来吗？", Box: fixtureBox(0.06, 0.2, 0.3, 0.03), Privacy: fixtureVerdict(fixtureL1), CloudCheck: "test", Role: role("AXStaticText")},
					{Kind: "ax_node", Text: "我下周可能要请假", Box: fixtureBox(0.05, 0.88, 0.82, 0.07), Privacy: fixtureVerdict(fixtureL1), CloudCheck: "test", Role: role("AXTextArea")},
				},
				AXState: "fresh", AXFocus: &store.AXFocusWrite{Role: "AXTextArea", BlockOrdinal: &ordinal},
			}},
		})
	}
	chat("chat-1", 5, 1)
	for index, minute := range []float64{6, 7, 8, 9, 10, 11, 12} {
		chat("chat-idle-"+string(rune('1'+index)), minute, 60*(minute-5))
	}
	reason := "excluded_app"
	fixtureWrite(t, s, store.CaptureWrite{
		ID: "c-skipped", WallTime: fixtureAt(20), MonoTime: uint64(20*60*1e9) + 1, TriggerKind: "click", SkipReason: &reason, Origin: "test",
	})
	return s
}

type tosView struct {
	overview overview.Overview
	texts    map[string]overview.Excerpt
	kinds    map[overview.Kind]int
	rendered string
}

func tosOverview(t testing.TB, source OverviewSource, principal domain.Principal) tosView {
	t.Helper()
	result, err := source.PerceptionOverview(fixtureContext, principal, fixtureAt(0), fixtureAt(30), overview.Characters(6000))
	if err != nil {
		t.Fatalf("overview as %s: %v", principal.Identifier(), err)
	}
	view := tosView{overview: result, texts: map[string]overview.Excerpt{}, kinds: map[overview.Kind]int{}, rendered: result.Render(time.UTC)}
	for i := range result.Segments {
		view.kinds[result.Segments[i].Kind]++
		for _, excerpt := range result.Segments[i].AllExcerpts() {
			view.texts[excerpt.Text] = excerpt
		}
	}
	return view
}

func (v tosView) has(text string) bool {
	_, ok := v.texts[text]
	return ok
}

func TestOverviewTestSource_FiltersByPrincipalLikeTheStore(t *testing.T) {
	s := tosTimeline(t)
	source := newTestOverviewSource(t, s)
	const (
		unclassified = "尚未分类的会议纪要草稿"
		prohibited   = "只能留在本机的恢复密钥"
		background   = "SQLite 的 WAL 模式说明"
		draft        = "我下周可能要请假"
		message      = "王芳：下周三能来吗？"
	)

	// 用户本人：全部可见，包括 L4；不是"过滤过的"概览。
	owner := tosOverview(t, source, domain.Owner())
	if owner.overview.IsFiltered {
		t.Error("the owner's overview is marked as filtered")
	}
	for _, text := range []string{unclassified, prohibited, background, draft, message} {
		if !owner.has(text) {
			t.Errorf("owner does not see %q\n%s", text, owner.rendered)
		}
	}
	if owner.overview.Statistics.CaptureCount != 12 {
		t.Errorf("owner capture count = %d, want 12", owner.overview.Statistics.CaptureCount)
	}

	// 本机引擎：L4 之外的全部，包括未分类的与被跳过的采集（只有原因）。
	engine := tosOverview(t, source, domain.OnDevice("tester"))
	if !engine.overview.IsFiltered {
		t.Error("the engine's overview is not marked as filtered")
	}
	if engine.has(prohibited) || strings.Contains(engine.rendered, "恢复密钥") {
		t.Errorf("the engine sees L4 content\n%s", engine.rendered)
	}
	for _, text := range []string{unclassified, background, draft, message} {
		if !engine.has(text) {
			t.Errorf("engine does not see %q\n%s", text, engine.rendered)
		}
	}
	if engine.kinds[overview.KindSkipped] != 1 || engine.kinds[overview.KindIdle] == 0 || engine.kinds[overview.KindActivity] == 0 {
		t.Errorf("engine segment kinds = %v\n%s", engine.kinds, engine.rendered)
	}
	if engine.overview.Statistics.CaptureCount != 12 || !(engine.overview.Statistics.IdleSeconds > 0) || !(engine.overview.Statistics.SkippedSeconds >= 0) {
		t.Errorf("engine statistics = %+v", engine.overview.Statistics)
	}
	for i := range engine.overview.Segments {
		if segment := &engine.overview.Segments[i]; segment.Kind == overview.KindSkipped {
			if len(segment.SkipReasons) != 1 || segment.SkipReasons[0] != "excluded_app" {
				t.Errorf("skip reasons = %v", segment.SkipReasons)
			}
		}
	}
	// 输入框里的草稿标出来（辅助功能的输入框本身，或者落在输入框里的识别行）；输入框外的行不标。
	if !engine.texts[draft].IsDraft || engine.texts[message].IsDraft || engine.texts[unclassified].IsDraft {
		t.Errorf("draft marks: draft=%v message=%v", engine.texts[draft].IsDraft, engine.texts[message].IsDraft)
	}
	if !strings.Contains(engine.rendered, "〔输入框〕"+draft) || strings.Contains(engine.rendered, "〔输入框〕王芳") {
		t.Errorf("rendered draft marks\n%s", engine.rendered)
	}
	// 后台窗口：没有焦点、有新文字的可见窗口另外列在段下。
	foundBackground := false
	for i := range engine.overview.Segments {
		for _, window := range engine.overview.Segments[i].BackgroundWindows {
			if window.ObservationID == "docs-1" && window.AppName != nil && *window.AppName == "Safari" && window.Excerpt != nil && window.Excerpt.Text == background {
				foundBackground = true
			}
		}
	}
	if !foundBackground {
		t.Errorf("the background window is missing\n%s", engine.rendered)
	}
	// 每条摘录都能由同一个主体经存储层读到：内容块在它所在的感知数据里、对这个主体可见。
	for text, excerpt := range engine.texts {
		detail, err := s.Observation(fixtureContext, domain.OnDevice("tester"), excerpt.ObservationID)
		if err != nil || detail == nil {
			t.Errorf("excerpt %q: observation %s is not readable: %v", text, excerpt.ObservationID, err)
			continue
		}
		found := false
		for _, block := range append(append([]store.ObservationBlock(nil), detail.Blocks...), detail.AXBlocks...) {
			if block.ID == excerpt.BlockID {
				found = true
				if block.Text != text {
					t.Errorf("excerpt %q is block %d whose text is %q", text, block.ID, block.Text)
				}
			}
		}
		if !found {
			t.Errorf("excerpt %q: block %d is not among the visible blocks of %s", text, excerpt.BlockID, excerpt.ObservationID)
		}
	}

	// 云端引擎：没有授权时被拒绝；授权后与本机引擎看到的一样。
	if _, err := source.PerceptionOverview(fixtureContext, domain.CloudEngine("tester"), fixtureAt(0), fixtureAt(30), overview.Characters(6000)); !errors.Is(err, domain.ErrAccessDenied) {
		t.Errorf("unauthorized cloud engine: err = %v, want access denied", err)
	}
	if err := s.AuthorizeCloudEngine(fixtureContext, "tester", false, fixtureBase); err != nil {
		t.Fatal(err)
	}
	if cloud := tosOverview(t, source, domain.CloudEngine("tester")); cloud.rendered != engine.rendered {
		t.Errorf("cloud engine overview differs from the on-device engine\n%s\n---\n%s", cloud.rendered, engine.rendered)
	}

	// 下游 Agent：没有授权时被拒绝。授权到 L0 时什么都看不到：唯一的 L0 内容在一个后台窗口里，而后台窗口跟着它所在的采集——
	// 那次采集的主面（Xcode，L1）对它不存在，后台窗口也就不存在（AmaiDatabase+Overview.swift:277-287）。
	downstream := domain.External("claude")
	if _, err := source.PerceptionOverview(fixtureContext, downstream, fixtureAt(0), fixtureAt(30), overview.Characters(6000)); !errors.Is(err, domain.ErrAccessDenied) {
		t.Errorf("downstream without a grant: err = %v, want access denied", err)
	}
	if err := s.SetGrant(fixtureContext, downstream, domain.ScopeObservation, domain.Shareable, store.GrantOptions{}, fixtureBase); err != nil {
		t.Fatal(err)
	}
	low := tosOverview(t, source, downstream)
	if len(low.texts) != 0 || low.overview.Statistics.CaptureCount != 0 || len(low.overview.Segments) != 1 || low.kinds[overview.KindGap] != 1 {
		t.Errorf("downstream at L0 sees %v\n%s", low.texts, low.rendered)
	}
	if strings.Contains(low.rendered, "Xcode") || strings.Contains(low.rendered, "Safari") || strings.Contains(low.rendered, "王芳") {
		t.Errorf("downstream at L0 sees what it should not\n%s", low.rendered)
	}
	if err := s.SetGrant(fixtureContext, downstream, domain.ScopeObservation, domain.Personal, store.GrantOptions{}, fixtureBase); err != nil {
		t.Fatal(err)
	}
	personal := tosOverview(t, source, downstream)
	if personal.has(unclassified) || personal.has(prohibited) || !personal.has(draft) || !personal.has(background) {
		t.Errorf("downstream at L1 sees %v\n%s", personal.texts, personal.rendered)
	}
	// 被跳过的采集没有等级，按未分类处理：下游看不到，它占的时间落在"无可见数据"里。
	if personal.kinds[overview.KindSkipped] != 0 || personal.overview.Statistics.CaptureCount != 11 {
		t.Errorf("downstream sees the skipped capture\n%s", personal.rendered)
	}
}

// 短标识与空范围：概览里写的是感知数据的短标识；from ≥ to 时不查，结果没有采集。
func TestOverviewTestSource_ShortLabelsAndEmptyRange(t *testing.T) {
	s := fixtureStore(t)
	fixtureObserve(t, s, 1, "0A1B2C3D-1111-4000-8000-000000000001", []fixtureLine{{"迁移方案第一节：数据表的拆分顺序", fixtureL1}})
	fixtureObserve(t, s, 2, "9F8E7D6C-3333-4000-8000-000000000003", []fixtureLine{{"迁移方案第三节：切换当天的检查清单", fixtureL1}})
	source := newTestOverviewSource(t, s)
	result, err := source.PerceptionOverview(fixtureContext, domain.OnDevice("tester"), fixtureAt(0), fixtureAt(10), overview.Characters(6000))
	if err != nil {
		t.Fatal(err)
	}
	rendered := result.Render(time.UTC)
	if !strings.Contains(rendered, "观测 o:0A1B2C3D\n") || strings.Contains(rendered, "-4000-8000-") {
		t.Errorf("short labels\n%s", rendered)
	}
	empty, err := source.PerceptionOverview(fixtureContext, domain.OnDevice("tester"), fixtureAt(10), fixtureAt(10), overview.Characters(6000))
	if err != nil {
		t.Fatal(err)
	}
	if empty.Statistics.CaptureCount != 0 {
		t.Errorf("empty range: capture count = %d", empty.Statistics.CaptureCount)
	}
}
