package store

import (
	"fmt"
	"regexp"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/overview"
)

// 感知概览取数层的测试：Tests/AmaiStoreTests/OverviewTests.swift 里与访问主体、取数（时间范围、面的选取、空闲与跳过）
// 有关的测试。算法本身的测试在 overview 包；那里留给取数层的两条（访问被拒、两种引擎主体各跑一遍）在这里。
// 数据全部是合成的。

// shotSpec 对应 Swift 测试里 shot(...) 的参数。
type shotSpec struct {
	text       string
	levels     []*domain.PrivacyLevel
	app, title *string
	appLevel   *domain.PrivacyLevel
	titleLevel *domain.PrivacyLevel
	idle       *float64
	skip       *string
}

type shotOption func(*shotSpec)

func shotLevels(levels ...*domain.PrivacyLevel) shotOption {
	return func(s *shotSpec) { s.levels = levels }
}
func shotApp(app, title string) shotOption {
	return func(s *shotSpec) { s.app, s.title = &app, &title }
}
func shotAppLevel(l *domain.PrivacyLevel) shotOption   { return func(s *shotSpec) { s.appLevel = l } }
func shotTitleLevel(l *domain.PrivacyLevel) shotOption { return func(s *shotSpec) { s.titleLevel = l } }
func shotIdle(seconds float64) shotOption              { return func(s *shotSpec) { s.idle = &seconds } }
func shotSkip(reason string) shotOption                { return func(s *shotSpec) { s.skip = &reason } }

// shot 是一次采集：一个有焦点的显示器面，每行一个内容块（位置按行号）。给了 shotSkip 时是被隐私策略跳过的采集。
// 没有给等级的块、应用与标题都是 L1（与 Swift 的测试相同）。
func shot(t float64, text string, opts ...shotOption) SealedBatch {
	spec := shotSpec{text: text, app: Str("Safari"), title: Str("文档"), appLevel: l1, titleLevel: l1}
	for _, o := range opts {
		o(&spec)
	}
	c := CaptureWrite{
		ID: fmt.Sprintf("c-%d", int(t)), WallTime: at(t), MonoTime: uint64(t*1e9) + 1, TriggerKind: "timer",
		IdleSeconds: spec.idle, SkipReason: spec.skip, Origin: "test",
	}
	if spec.skip == nil {
		o := ObservationWrite{
			ID: fmt.Sprintf("o-%d", int(t)), Scope: "display", DisplayID: u32(1),
			Context: ContextWrite{
				AppName: spec.app, WindowTitle: spec.title,
				AppPrivacy: verdict(spec.appLevel), TitlePrivacy: verdict(spec.titleLevel), CloudCheck: "test",
			},
			IsFocused: true, OCRState: "empty", RedactionVersion: 1,
		}
		if spec.app != nil {
			o.Context.BundleID = Str("com.example." + *spec.app)
		}
		index := 0
		for _, line := range strings.Split(text, "\n") {
			if line == "" {
				continue
			}
			level := l1
			if spec.levels != nil {
				level = spec.levels[index]
			}
			o.Blocks = append(o.Blocks, BlockWrite{
				Text: line, Box: &Box{X: 0.1, Y: 0.03 * float64(index), Width: 0.6, Height: 0.02},
				Privacy: verdict(level), CloudCheck: "test",
			})
			index++
		}
		if len(o.Blocks) > 0 {
			o.OCRState = "fresh"
		}
		c.Observations = []ObservationWrite{o}
	}
	return SealedBatch{Capture: c}
}

// page 是若干行互不相同的正文。
func page(name string) string {
	lines := make([]string, 12)
	for i := range lines {
		lines[i] = fmt.Sprintf("%s的第 %d 行：这里是一段足够长的正文内容", name, i+1)
	}
	return strings.Join(lines, "\n")
}

// hold 从 start 起每 10 秒写一次同样的画面，共 count 次。idleFrom 不小于 0 时，空闲秒数从它起每次加 10。
func hold(t *testing.T, s *Store, start float64, count int, text string, idleFrom float64, opts ...shotOption) {
	t.Helper()
	for i := 0; i < count; i++ {
		all := opts
		if idleFrom >= 0 {
			all = append(append([]shotOption(nil), opts...), shotIdle(idleFrom+float64(i)*10))
		}
		mustWrite(t, s, shot(start+float64(i)*10, text, all...))
	}
}

func overviewAs(t *testing.T, s *Store, from, to float64, budget overview.Budget, principal domain.Principal) overview.Overview {
	t.Helper()
	result, err := s.PerceptionOverview(ctxBg, principal, at(from), at(to), budget)
	noError(t, err)
	return result
}

// overviewTo：从测试的起点到 to 秒，预算 4000 个估算 token。
func overviewTo(t *testing.T, s *Store, to float64, principal domain.Principal) overview.Overview {
	t.Helper()
	return overviewAs(t, s, 0, to, overview.Tokens(4000), principal)
}

func kindsOf(o overview.Overview) string {
	kinds := make([]string, len(o.Segments))
	for i := range o.Segments {
		kinds[i] = string(o.Segments[i].Kind)
	}
	return strings.Join(kinds, " ")
}

func excerptTexts(segment overview.Segment) string {
	texts := make([]string, len(segment.Excerpts))
	for i, e := range segment.Excerpts {
		texts[i] = e.Text
	}
	return strings.Join(texts, "|")
}

// everythingIn 是结构里出现的全部字符串，加上渲染后的文本：用来确认某段文字没有从任何字段漏出去。
func everythingIn(o overview.Overview) string {
	parts := []string{o.Render(nil)}
	for i := range o.Segments {
		segment := &o.Segments[i]
		parts = append(parts, segment.SkipReasons...)
		for _, e := range segment.AllExcerpts() {
			parts = append(parts, e.Text)
		}
		for _, c := range segment.Contexts {
			parts = append(parts, str(c.AppName), str(c.BundleID), str(c.WindowTitle))
		}
		for _, w := range segment.Windows {
			parts = append(parts, str(w.AppName), str(w.BundleID), str(w.WindowTitle))
		}
		for _, w := range segment.BackgroundWindows {
			parts = append(parts, str(w.AppName), str(w.BundleID), str(w.WindowTitle))
		}
	}
	for _, app := range o.Statistics.Apps {
		parts = append(parts, str(app.AppName), str(app.BundleID))
	}
	return strings.Join(parts, "\n")
}

// shapeOf 是概览去掉标识之后的样子：段的类别、时间、次数、窗口、摘录的文字。
// 内容块标识随数据库里其他数据的多少变化，比较两份数据库上的输出时不看它。
func shapeOf(o overview.Overview) string {
	lines := []string{fmt.Sprintf("%d|%d|%v", o.Statistics.CaptureCount, o.Statistics.NewBlockCount, o.Statistics.GapSeconds)}
	for i := range o.Segments {
		segment := &o.Segments[i]
		var contexts []string
		for _, c := range segment.Contexts {
			contexts = append(contexts, fmt.Sprintf("%s/%s/%v/%d", str(c.AppName), str(c.WindowTitle), c.Seconds, c.CaptureCount))
		}
		lines = append(lines, fmt.Sprintf("%s %v–%v n=%d ctx=%v switches=%d new=%d lines=%s ids=%v",
			segment.Kind, segment.Start, segment.End, segment.CaptureCount, contexts, segment.SwitchCount, segment.NewBlockCount,
			excerptTexts(*segment), segment.ObservationIDs))
	}
	return strings.Join(lines, "\n")
}

var overviewBlockID = regexp.MustCompile(` b:\d+ `)

func withoutBlockIDs(text string) string { return overviewBlockID.ReplaceAllString(text, " b:# ") }

func expectContains(t *testing.T, haystack string, needles ...string) {
	t.Helper()
	for _, needle := range needles {
		if !strings.Contains(haystack, needle) {
			t.Errorf("%q is missing", needle)
		}
	}
}

func expectAbsent(t *testing.T, haystack string, needles ...string) {
	t.Helper()
	for _, needle := range needles {
		if strings.Contains(haystack, needle) {
			t.Errorf("%q leaked", needle)
		}
	}
}

// ---- 时间范围、面的选取、空闲与跳过（OverviewSegmentationTests 里依赖取数的几条） ----

func TestOverview_IdleSkippedAndGapsAreReported(t *testing.T) {
	s := openStore(t)
	hold(t, s, 0, 30, page("表格"), -1, shotApp("Numbers", "预算"))
	hold(t, s, 300, 30, page("表格"), 60, shotApp("Numbers", "预算"))
	for i := 0; i < 30; i++ {
		mustWrite(t, s, shot(600+float64(i)*10, "", shotSkip("secureInput")))
	}
	hold(t, s, 900, 30, page("终端"), -1, shotApp("终端", "zsh"))
	hold(t, s, 3000, 30, page("日历"), -1, shotApp("日历", "本周"))
	result := overviewTo(t, s, 3600, owner)
	equal(t, "kinds", kindsOf(result), "activity idle skipped activity gap activity gap")
	equal(t, "idle app", str(result.Segments[1].Contexts[0].AppName), "Numbers")
	equal(t, "idle seconds", result.Segments[1].IdleSeconds, 300)
	equalSlices(t, "skip reasons", result.Segments[2].SkipReasons, []string{"secureInput"})
	equal(t, "skipped contexts", len(result.Segments[2].Contexts), 0)
	equal(t, "skipped identifiers", len(result.Segments[2].ObservationIDs), 0)
	equal(t, "gap start", result.Segments[4].Start, toUnix(at(1190)))
	equal(t, "gap end", result.Segments[4].End, toUnix(at(3000)))
	equal(t, "gap captures", result.Segments[4].CaptureCount, 0)
	equal(t, "idle total", result.Statistics.IdleSeconds, 300)
	equal(t, "skipped total", result.Statistics.SkippedSeconds, 300)
	equal(t, "gap total", result.Statistics.GapSeconds, 1810+310)
	equal(t, "active total", result.Statistics.ActiveSeconds, 300+290+290)
	expectContains(t, result.Render(nil), "空闲｜Numbers「预算」", "隐私跳过（secureInput）", "30m 无采集")
	equal(t, "filtered", result.IsFiltered, false)
}

func TestOverview_EmptyRangesAndHalfOpenBounds(t *testing.T) {
	s := openStore(t)
	empty := overviewTo(t, s, 600, owner)
	equal(t, "kinds", kindsOf(empty), "gap")
	equal(t, "gap", empty.Statistics.GapSeconds, 600)
	equal(t, "empty range", len(overviewAs(t, s, 600, 600, overview.Tokens(4000), owner).Segments), 0)
	equal(t, "reversed range", len(overviewAs(t, s, 600, 0, overview.Tokens(4000), owner).Segments), 0)

	mustWrite(t, s, shot(0, page("甲")))
	mustWrite(t, s, shot(10, page("甲")))
	mustWrite(t, s, shot(20, page("乙")))
	// 结束时间不含在内：相邻的两个范围不会把同一次采集算两遍。
	first := overviewAs(t, s, 0, 20, overview.Tokens(4000), owner)
	equal(t, "first range", first.Statistics.CaptureCount, 2)
	equal(t, "second range", overviewAs(t, s, 20, 40, overview.Tokens(4000), owner).Statistics.CaptureCount, 1)
	for _, segment := range first.Segments {
		for _, excerpt := range segment.Excerpts {
			if !strings.HasPrefix(excerpt.Text, "甲") {
				t.Errorf("excerpt from outside the range: %q", excerpt.Text)
			}
		}
	}
}

// 一次采集有几个面时，取有焦点的窗口。
func TestOverview_FocusedWindowRepresentsTheCapture(t *testing.T) {
	s := openStore(t)
	surface := func(id, scope, app string, focused bool, text string) ObservationWrite {
		return ObservationWrite{
			ID: id, Scope: scope, Context: ContextWrite{AppName: Str(app), AppPrivacy: verdict(l1), CloudCheck: "test"},
			IsFocused: focused, Blocks: []BlockWrite{{Text: text, Privacy: verdict(l1), CloudCheck: "test"}},
			OCRState: "fresh", RedactionVersion: 1,
		}
	}
	mustWrite(t, s, SealedBatch{Capture: CaptureWrite{
		ID: "c", WallTime: at(0), MonoTime: 1, TriggerKind: "timer", Origin: "test",
		Observations: []ObservationWrite{
			surface("a-display", "display", "整块屏幕", true, "显示器上的全部文字"),
			surface("b-background", "window", "音乐", false, "后台窗口的文字"),
			surface("c-front", "window", "Xcode", true, "前台窗口的文字"),
		},
	}})
	result := overviewTo(t, s, 60, owner)
	equal(t, "segments", len(result.Segments) > 0, true)
	first := result.Segments[0]
	equal(t, "contexts", len(first.Contexts), 1)
	equal(t, "app", str(first.Contexts[0].AppName), "Xcode")
	equalSlices(t, "identifiers", first.ObservationIDs, []string{"c-front"})
	equal(t, "excerpts", excerptTexts(first), "前台窗口的文字")
}

// ---- 访问主体（OverviewAccessTests）。概览是一条读取路径：与检索、读取用同一套访问规则，而且切分方式不能泄露看不到的东西。 ----

func grantOverview(t *testing.T, s *Store) {
	t.Helper()
	grantFully(t, s, cloud, domain.ScopeObservation, domain.Personal, GrantOptions{})
}

// mixedOverviewStore：三段活动接连发生：一段各等级混在一起（0–120 秒）；一段应用与内容可见、标题是 L2（120–240 秒）；
// 一段对任何模型都不可见，是 L4 的密码管理器（240–540 秒）。之后五分钟的采集被隐私策略跳过（540–830 秒）。
func mixedOverviewStore(t *testing.T) *Store {
	t.Helper()
	s := openStore(t)
	// L3 那一行在 Swift 的测试里是"保险箱口令"：Hub 摄入时会用本地规则复检 L4，"口令"会被升成 L4，这里换一个不触发规则的词。
	text := "公开的发布说明 release notes\n我的项目笔记 project plan\n工资条明细 salary slip\n保险箱清单 vault phrase\n来历不明的一行 unknown line"
	for i := 0; i < 12; i++ {
		mustWrite(t, s, shot(float64(i)*10, text, shotLevels(l0, l1, l2, l3, nil), shotApp("Safari", "混合页面")))
	}
	for i := 0; i < 12; i++ {
		mustWrite(t, s, shot(120+float64(i)*10, "季度计划第一条 roadmap\n体检报告摘要 checkup",
			shotLevels(l1, l2), shotApp("备忘录", "体检与计划"), shotTitleLevel(l2)))
	}
	for i := 0; i < 30; i++ {
		mustWrite(t, s, shot(240+float64(i)*10, "银行卡主密码 master key",
			shotLevels(l4), shotApp("密码管理器", "保险库"), shotAppLevel(l4), shotTitleLevel(l4)))
	}
	for i := 0; i < 30; i++ {
		mustWrite(t, s, shot(540+float64(i)*10, "", shotSkip("excludedApp")))
	}
	return s
}

func TestOverviewAccess_PrincipalsWithoutGrantAreDenied(t *testing.T) {
	s := mixedOverviewStore(t)
	_, err := s.PerceptionOverview(ctxBg, cloud, at(0), at(1000), overview.Tokens(1000))
	expectDenied(t, err, "external:claude", "observation")
	// 只有别的范围的授权也不行。
	grant(t, s, cloud, domain.ScopeMemory("work"), domain.Personal, GrantOptions{})
	_, err = s.PerceptionOverview(ctxBg, cloud, at(0), at(1000), overview.Tokens(1000))
	expectDenied(t, err, "external:claude", "observation")
	// 助手与下游 Agent 用同一套规则；没有给出主体（零值）同样被拒绝。
	_, err = s.PerceptionOverview(ctxBg, domain.Assistant(), at(0), at(1000), overview.Tokens(1000))
	expectDenied(t, err, "assistant", "observation")
	_, err = s.PerceptionOverview(ctxBg, domain.Principal{}, at(0), at(1000), overview.Tokens(1000))
	expectError(t, err, domain.ErrAccessDenied)
	// 被拒绝时不返回任何东西，空范围也一样（授权判定先于其他一切）。
	result, err := s.PerceptionOverview(ctxBg, cloud, at(10), at(10), overview.Tokens(1000))
	expectError(t, err, domain.ErrAccessDenied)
	equal(t, "nothing returned", len(result.Segments)+result.Statistics.CaptureCount+len(result.ObservationLabels), 0)
}

func TestOverviewAccess_OwnerSeesEverything(t *testing.T) {
	result := overviewTo(t, mixedOverviewStore(t), 1000, owner)
	equal(t, "kinds", kindsOf(result), "activity activity activity skipped gap")
	equal(t, "filtered", result.IsFiltered, false)
	expectContains(t, everythingIn(result), "release notes", "salary slip", "vault phrase", "unknown line", "checkup", "master key",
		"混合页面", "体检与计划", "密码管理器", "保险库", "excludedApp")
	equal(t, "captures", result.Statistics.CaptureCount, 84)
}

// Amai 自己的引擎（本机，或用户选定的云端模型）：读得到 L0–L3 与尚未分类的内容，读不到 L4；被跳过的时段看得到（只有原因）。
func TestOverviewAccess_EnginesSeeEverythingButCloudProhibited(t *testing.T) {
	for _, principal := range []domain.Principal{domain.OnDevice("gemma"), domain.CloudEngine("claude")} {
		t.Run(principal.Identifier(), func(t *testing.T) {
			s := mixedOverviewStore(t)
			if principal.Kind() == domain.PrincipalCloudEngine {
				// 云端引擎要先由用户选定。
				_, err := s.PerceptionOverview(ctxBg, principal, at(0), at(1000), overview.Tokens(4000))
				expectDenied(t, err, "engine:claude", "engine")
				// 给同名的下游主体的授权不算数。
				grantFully(t, s, domain.External("claude"), domain.ScopeObservation, domain.Personal, GrantOptions{})
				_, err = s.PerceptionOverview(ctxBg, principal, at(0), at(1000), overview.Tokens(4000))
				expectError(t, err, domain.ErrAccessDenied)
				noError(t, s.AuthorizeCloudEngine(ctxBg, "claude", false, at(0)))
			}
			result := overviewTo(t, s, 1000, principal)
			equal(t, "filtered", result.IsFiltered, true)
			all := everythingIn(result)
			expectContains(t, all, "release notes", "salary slip", "vault phrase", "unknown line", "checkup", "混合页面", "体检与计划", "excludedApp")
			expectAbsent(t, all, "master key", "银行卡", "密码管理器", "保险库")
			// 密码管理器那五分钟没有任何可见的东西：落在空档里，写成"无可见数据"。
			equal(t, "kinds", kindsOf(result), "activity activity gap skipped gap")
			equal(t, "gap start", result.Segments[2].Start, toUnix(at(230)))
			equal(t, "gap end", result.Segments[2].End, toUnix(at(540)))
			equalSlices(t, "skip reasons", result.Segments[3].SkipReasons, []string{"excludedApp"})
			equal(t, "captures", result.Statistics.CaptureCount, 54)
			expectContains(t, all, "无可见数据")
			expectAbsent(t, all, "无采集")
		})
	}
}

// 授权到 L1 的外部主体：L2、L3、未分类的块，被隐藏的标题与应用，被跳过的时段，都不出现在任何字段里。
func TestOverviewAccess_ExternalPrincipalSeesOnlyWhatItMayRead(t *testing.T) {
	s := mixedOverviewStore(t)
	grantOverview(t, s)
	for _, budget := range []overview.Budget{overview.Tokens(400), overview.Tokens(4000), overview.Characters(800)} {
		result := overviewAs(t, s, 0, 1000, budget, cloud)
		equal(t, "filtered", result.IsFiltered, true)
		expectAbsent(t, everythingIn(result), "salary", "工资条", "vault", "保险箱", "unknown", "来历不明", "checkup", "体检", "master key",
			"银行卡", "密码管理器", "保险库", "excludedApp", "隐私跳过")
		equal(t, "kinds", kindsOf(result), "activity activity gap")
		equal(t, "first excerpts", excerptTexts(result.Segments[0]), "公开的发布说明 release notes|我的项目笔记 project plan")
		equal(t, "first new blocks", result.Segments[0].NewBlockCount, 2)
		equal(t, "first title", str(result.Segments[0].Contexts[0].WindowTitle), "混合页面")
		// 标题是 L2：应用可见，标题不给。
		equal(t, "second contexts", len(result.Segments[1].Contexts), 1)
		equal(t, "second app", str(result.Segments[1].Contexts[0].AppName), "备忘录")
		equal(t, "second title hidden", result.Segments[1].Contexts[0].WindowTitle == nil, true)
		equal(t, "second excerpts", excerptTexts(result.Segments[1]), "季度计划第一条 roadmap")
		// 密码管理器与被跳过的时段合在一个空档里，与"没有采集"不可区分。
		equal(t, "gap start", result.Segments[2].Start, toUnix(at(230)))
		equal(t, "gap end", result.Segments[2].End, toUnix(at(1000)))
		equal(t, "gap captures", result.Segments[2].CaptureCount, 0)
		equal(t, "captures", result.Statistics.CaptureCount, 24)
		equal(t, "skipped", result.Statistics.SkippedSeconds, 0)
		equal(t, "apps", len(result.Statistics.Apps), 2)
		equal(t, "first app", str(result.Statistics.Apps[0].AppName), "Safari")
		equal(t, "second app", str(result.Statistics.Apps[1].AppName), "备忘录")
	}
}

// 概览给出的每个标识，同一个主体都能用读取接口取到，取到的内容里有那一行摘录。
func TestOverviewAccess_IdentifiersInTheOverviewAreReadableByTheSamePrincipal(t *testing.T) {
	s := mixedOverviewStore(t)
	grantOverview(t, s)
	for _, principal := range []domain.Principal{owner, local, cloud} {
		result := overviewTo(t, s, 1000, principal)
		excerpts := 0
		for i := range result.Segments {
			segment := &result.Segments[i]
			for _, id := range segment.ObservationIDs {
				requireObservation(t, s, principal, id)
				// 渲染里写的短标识同样读得到。
				equal(t, "short identifier", requireObservation(t, s, principal, result.ObservationLabel(id)).ID, id)
			}
			for _, excerpt := range segment.Excerpts {
				excerpts++
				detail := requireObservation(t, s, principal, excerpt.ObservationID)
				found := false
				for _, block := range detail.Blocks {
					found = found || (block.ID == excerpt.BlockID && block.Text == excerpt.Text)
				}
				equal(t, "excerpt readable as "+principal.Identifier(), found, true)
				equal(t, "excerpt time", toUnix(detail.WallTime), excerpt.Time)
			}
		}
		equal(t, "has excerpts as "+principal.Identifier(), excerpts > 0, true)
	}
}

// 以下三个测试是同一种做法：两份数据只在访问主体**看不到**的地方不同，它得到的概览必须相同
//（内容块标识除外：标识随数据库里别的数据的多少变化，现有的读取接口也是如此）。

// 被隐藏的标题来回变：不能在输出里留下任何痕迹——不切段、不计切换、不多出"窗口"。
func TestOverviewAccess_HiddenTitleChangesLeaveNoTrace(t *testing.T) {
	build := func(titles []string) *Store {
		s := openStore(t)
		for i := 0; i < 60; i++ {
			text := page(fmt.Sprintf("公开文档第 %d 部分", i/20))
			mustWrite(t, s, shot(float64(i)*10, text, shotApp("Safari", titles[(i/3)%len(titles)]), shotTitleLevel(l2)))
		}
		grantOverview(t, s)
		return s
	}
	steady := build([]string{"工资单"})
	changing := build([]string{"工资单", "体检报告", "离职协议", "贷款合同"})
	a := overviewTo(t, steady, 600, cloud)
	b := overviewTo(t, changing, 600, cloud)
	equal(t, "shape", shapeOf(a), shapeOf(b))
	equal(t, "rendered", withoutBlockIDs(a.Render(nil)), withoutBlockIDs(b.Render(nil)))
	equal(t, "segments", len(a.Segments), 3)
	for _, segment := range a.Segments {
		if segment.SwitchCount != 0 || segment.ContextCount != 1 || segment.Contexts[0].WindowTitle != nil {
			t.Errorf("a hidden title left a trace: %+v", segment)
		}
	}
	expectAbsent(t, everythingIn(b), "体检报告")
	// 对照：用户本人看得到标题的变化。
	ownerView := overviewTo(t, changing, 600, owner)
	equal(t, "owner atoms", ownerView.Statistics.ContentSegmentCount, 22)
	switches := 0
	titles := map[string]bool{}
	for _, segment := range ownerView.Segments {
		switches += segment.SwitchCount
		for _, c := range segment.Contexts {
			if c.WindowTitle != nil {
				titles[*c.WindowTitle] = true
			}
		}
	}
	equal(t, "owner sees switches", switches > 10, true)
	equal(t, "owner sees titles", len(titles) >= 3, true)
	equal(t, "owner sees the difference", shapeOf(ownerView) != shapeOf(overviewTo(t, steady, 600, owner)), true)
}

// 看不到的内容块整屏更替，而看得到的那几行没变：不切段，新增内容数也不变。
func TestOverviewAccess_HiddenContentChangesLeaveNoTrace(t *testing.T) {
	build := func(changing bool) *Store {
		s := openStore(t)
		for i := 0; i < 40; i++ {
			var lines []string
			var levels []*domain.PrivacyLevel
			for n := 1; n <= 4; n++ {
				lines = append(lines, fmt.Sprintf("看板上公开的第 %d 行指标说明", n))
				levels = append(levels, l1)
			}
			customer := 0
			if changing {
				customer = i / 2
			}
			for n := 1; n <= 20; n++ {
				lines = append(lines, fmt.Sprintf("客户 %d 的第 %d 笔交易明细与金额", customer, n))
				levels = append(levels, l2)
			}
			mustWrite(t, s, shot(float64(i)*10, strings.Join(lines, "\n"), shotLevels(levels...), shotApp("Numbers", "看板")))
		}
		grantOverview(t, s)
		return s
	}
	steady := build(false)
	changing := build(true)
	a := overviewTo(t, steady, 400, cloud)
	b := overviewTo(t, changing, 400, cloud)
	equal(t, "shape", shapeOf(a), shapeOf(b))
	equal(t, "rendered", withoutBlockIDs(a.Render(nil)), withoutBlockIDs(b.Render(nil)))
	equal(t, "segments", len(a.Segments), 1)
	equal(t, "new blocks", a.Statistics.NewBlockCount, 4)
	equal(t, "atoms", a.Statistics.ContentSegmentCount, 1)
	// 对照：用户本人眼里内容每二十秒整屏更替一次，会被切开。
	equal(t, "owner atoms (changing)", overviewTo(t, changing, 400, owner).Statistics.ContentSegmentCount, 20)
	equal(t, "owner atoms (steady)", overviewTo(t, steady, 400, owner).Statistics.ContentSegmentCount, 1)
}

// 完全不可见的活动与被跳过的时段：与"那些采集根本不存在"得到同样的概览。
func TestOverviewAccess_InvisibleCapturesAreIndistinguishableFromNoCaptures(t *testing.T) {
	build := func(withHidden bool) *Store {
		s := openStore(t)
		hold(t, s, 0, 20, page("上午的公开文档"), -1)
		if withHidden {
			// 未分类的应用里未分类的内容，再加一段被跳过的采集。
			for i := 0; i < 30; i++ {
				mustWrite(t, s, shot(200+float64(i)*10, page("未分类应用里的内容"),
					shotLevels(make([]*domain.PrivacyLevel, 12)...), shotApp("某个应用", "某个窗口"), shotAppLevel(nil), shotTitleLevel(nil)))
			}
			for i := 0; i < 10; i++ {
				mustWrite(t, s, shot(500+float64(i)*10, "", shotSkip("userPaused")))
			}
		}
		hold(t, s, 600, 20, page("下午的公开文档"), -1)
		grantOverview(t, s)
		return s
	}
	hidden := build(true)
	absent := build(false)
	a := overviewTo(t, hidden, 800, cloud)
	b := overviewTo(t, absent, 800, cloud)
	equal(t, "shape", shapeOf(a), shapeOf(b))
	equal(t, "rendered", withoutBlockIDs(a.Render(nil)), withoutBlockIDs(b.Render(nil)))
	equal(t, "kinds", kindsOf(a), "activity gap activity")
	equal(t, "captures", a.Statistics.CaptureCount, 40)
	expectContains(t, a.Render(nil), "#2 03:03–03:10 7m 无可见数据\n")
	// 对照：本机主体读得到未分类的内容与跳过的原因。
	localView := overviewTo(t, hidden, 800, local)
	equal(t, "local kinds", kindsOf(localView), "activity activity skipped activity")
	equal(t, "local captures", localView.Statistics.CaptureCount, 80)
}
