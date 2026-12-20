package overview

import (
	"fmt"
	"reflect"
	"regexp"
	"strings"
	"testing"
	"time"
	_ "time/tzdata" // 系统没有时区数据库时的后备
	"unicode/utf8"
)

// 从 Tests/AmaiStoreTests/OverviewTests.swift 移植的测试（`OverviewSegmentationTests` 与 `OverviewBudgetTests`）。
// 每个函数与 Swift 的同名测试一一对应，断言逐条照搬。数据全部是合成的。

func sp(s string) *string { return &s }

func sv(s *string) string {
	if s == nil {
		return "<nil>"
	}
	return *s
}

func (h *harness) expect(ok bool, format string, args ...any) {
	h.t.Helper()
	if !ok {
		h.t.Errorf(format, args...)
	}
}

func equal[T any](h *harness, got, want T, what string) {
	h.t.Helper()
	if !reflect.DeepEqual(got, want) {
		h.t.Errorf("%s: got %v, want %v", what, got, want)
	}
}

// swiftSplitLines 是 Swift 的 `text.split(separator: "\n")`：按 Character 切，"\r\n" 是一个字符、不等于 "\n"，所以不在那里切开；空的片段丢掉。
func swiftSplitLines(text string) []string {
	var lines []string
	start := 0
	for i := 0; i < len(text); i++ {
		if text[i] == '\n' && (i == 0 || text[i-1] != '\r') {
			if i > start {
				lines = append(lines, text[start:i])
			}
			start = i + 1
		}
	}
	if start < len(text) {
		lines = append(lines, text[start:])
	}
	return lines
}

// shotSpec 对应 OverviewTests.swift 的 `shot(...)`：一次采集，一个有焦点的显示器面，每行一个内容块（位置按行号）。
type shotSpec struct {
	t                    float64
	text                 string
	levels               []int
	app, title           *string
	appLevel, titleLevel int
	idle                 *float64
	skip                 string
}

func shot(t float64, text string) *shotSpec {
	return &shotSpec{t: t, text: text, app: sp("Safari"), title: sp("文档"), appLevel: personal, titleLevel: personal}
}

func (s *shotSpec) in(app, title string) *shotSpec {
	s.app, s.title = &app, &title
	return s
}

func (s *shotSpec) withLevels(levels ...int) *shotSpec {
	s.levels = levels
	return s
}

func skippedShot(t float64, reason string) *shotSpec {
	s := shot(t, "")
	s.skip = reason
	return s
}

func (s *shotSpec) capture() captureWrite {
	c := captureWrite{time: at(s.t), idle: s.idle}
	if s.skip != "" {
		c.skip = &s.skip
		return c
	}
	surface := surfaceWrite{
		id: fmt.Sprintf("o-%d", int(s.t)), scope: "display", app: s.app, title: s.title,
		appLevel: s.appLevel, titleLevel: s.titleLevel, focused: true,
	}
	if s.app != nil {
		surface.bundle = sp("com.example." + *s.app)
	}
	for index, line := range swiftSplitLines(s.text) {
		level := personal
		if s.levels != nil {
			level = s.levels[index]
		}
		y := 0.03 * float64(index)
		surface.blocks = append(surface.blocks, blockWrite{text: line, box: &Box{X: 0.1, Y: y, Width: 0.6, Height: 0.02}, level: level})
	}
	c.surfaces = []surfaceWrite{surface}
	return c
}

func (s *shotSpec) write(store *fakeStore) { store.write(s.capture()) }

// page 是若干行互不相同的正文。
func page(name string, lines int) string {
	parts := make([]string, lines)
	for i := range parts {
		parts[i] = fmt.Sprintf("%s的第 %d 行：这里是一段足够长的正文内容", name, i+1)
	}
	return strings.Join(parts, "\n")
}

// hold 从 start 起每 10 秒写一次同样的画面，共 count 次。
func hold(store *fakeStore, start float64, count int, text, app, title string, idleFrom *float64) {
	for index := 0; index < count; index++ {
		s := shot(start+float64(index)*10, text).in(app, title)
		if idleFrom != nil {
			s.idle = ptr(*idleFrom + float64(index)*10)
		}
		s.write(store)
	}
}

func holdDefault(store *fakeStore, start float64, count int, text string) {
	hold(store, start, count, text, "Safari", "文档", nil)
}

func kinds(o *Overview) []Kind {
	out := make([]Kind, len(o.Segments))
	for i := range o.Segments {
		out[i] = o.Segments[i].Kind
	}
	return out
}

func allExcerpts(o *Overview) []Excerpt {
	var out []Excerpt
	for i := range o.Segments {
		out = append(out, o.Segments[i].Excerpts...)
	}
	return out
}

func excerptTexts(excerpts []Excerpt) []string {
	out := make([]string, len(excerpts))
	for i := range excerpts {
		out[i] = excerpts[i].Text
	}
	return out
}

func anyExcerpt(excerpts []Excerpt, match func(*Excerpt) bool) bool {
	for i := range excerpts {
		if match(&excerpts[i]) {
			return true
		}
	}
	return false
}

func hasPrefix(prefix string) func(*Excerpt) bool {
	return func(e *Excerpt) bool { return strings.HasPrefix(e.Text, prefix) }
}

// everything 是结构里出现的全部字符串，加上渲染后的文本：用来确认某段文字没有从任何字段漏出去。
func everything(o *Overview) string {
	parts := []string{o.Render(time.UTC)}
	for i := range o.Segments {
		segment := &o.Segments[i]
		parts = append(parts, segment.SkipReasons...)
		parts = append(parts, excerptTexts(segment.Excerpts)...)
		for _, context := range segment.Contexts {
			for _, field := range []*string{context.AppName, context.BundleID, context.WindowTitle} {
				if field != nil {
					parts = append(parts, *field)
				}
			}
		}
	}
	for _, app := range o.Statistics.Apps {
		for _, field := range []*string{app.AppName, app.BundleID} {
			if field != nil {
				parts = append(parts, *field)
			}
		}
	}
	return strings.Join(parts, "\n")
}

// shape 是概览去掉标识之后的样子：段的类别、时间、次数、窗口、摘录的文字。
func shape(o *Overview) []string {
	out := []string{fmt.Sprintf("%d|%d|%v", o.Statistics.CaptureCount, o.Statistics.NewBlockCount, o.Statistics.GapSeconds)}
	for i := range o.Segments {
		segment := &o.Segments[i]
		var contexts []string
		for _, c := range segment.Contexts {
			contexts = append(contexts, fmt.Sprintf("%s/%s/%v/%d", sv(c.AppName), sv(c.WindowTitle), c.Seconds, c.CaptureCount))
		}
		out = append(out, fmt.Sprintf("%s %v–%v n=%d ctx=%v switches=%d new=%d lines=%q ids=%q",
			segment.Kind, segment.Start-baseTime, segment.End-baseTime, segment.CaptureCount, contexts, segment.SwitchCount,
			segment.NewBlockCount, excerptTexts(segment.Excerpts), segment.ObservationIDs))
	}
	return out
}

var blockIDPattern = regexp.MustCompile(` b:\d+ `)

func withoutBlockIDs(text string) string { return blockIDPattern.ReplaceAllString(text, " b:# ") }

type portedTest struct {
	name string
	run  func(h *harness)
}

// ---- OverviewSegmentationTests ----

var segmentationTests = []portedTest{
	// Screenpipe 的问题一：标题不变的窗口里先后做了三件事，要能看出是三件事。
	{"sameWindowWithChangingContentIsSplit", func(h *harness) {
		store := newStore()
		holdDefault(store, 0, 30, page("预算表", 12))
		holdDefault(store, 300, 30, page("行程单", 12))
		holdDefault(store, 600, 30, page("面试记录", 12))
		result := h.overview(store, 0, 900, Tokens(4000), ownerPrincipal, nil)
		equal(h, kinds(result), []Kind{KindActivity, KindActivity, KindActivity}, "kinds")
		for i, name := range []string{"预算表", "行程单", "面试记录"} {
			if i >= len(result.Segments) {
				break
			}
			segment := &result.Segments[i]
			equal(h, segment.CaptureCount, 30, "captureCount")
			equal(h, segment.Start-baseTime, float64(i*300), "start")
			h.expect(len(segment.Contexts) == 1 && sv(segment.Contexts[0].WindowTitle) == "文档" && segment.NewBlockCount == 12, "segment %d contexts/new", i)
			equal(h, len(segment.Excerpts), 12, "excerpts")
			for _, e := range segment.Excerpts {
				h.expect(strings.HasPrefix(e.Text, name), "excerpt %q should start with %s", e.Text, name)
			}
		}
	}},
	// Screenpipe 的问题二：标题频繁变化的窗口不碎成很多行，也不把别的活动挤出去。
	{"rapidTitleChangesCollapseIntoOneSegment", func(h *harness) {
		store := newStore()
		hold(store, 0, 30, page("周报", 12), "备忘录", "周报", nil)
		for index := 0; index < 30; index++ {
			file := index % 5
			shot(300+float64(index)*10, page(fmt.Sprintf("文件%d", file), 12)).in("Xcode", fmt.Sprintf("File%d.swift", file)).write(store)
		}
		hold(store, 600, 30, page("邮件", 12), "邮件", "收件箱", nil)
		result := h.overview(store, 0, 900, Tokens(4000), ownerPrincipal, nil)
		if equal(h, len(result.Segments), 3, "segments"); len(result.Segments) != 3 {
			return
		}
		middle := &result.Segments[1]
		equal(h, middle.ContextCount, 5, "contextCount")
		equal(h, middle.SwitchCount, 29, "switchCount")
		equal(h, middle.CaptureCount, 30, "captureCount")
		equal(h, len(middle.Contexts), 3, "contexts shown")
		// 五个文件的内容都算这一段的新增，回到看过的文件不再算。
		equal(h, middle.NewBlockCount, 60, "newBlockCount")
		equal(h, sv(result.Segments[0].Contexts[0].AppName), "备忘录", "first app")
		equal(h, sv(result.Segments[2].Contexts[0].AppName), "邮件", "last app")
		for i := range result.Segments {
			h.expect(len(result.Segments[i].Excerpts) > 0 && len(result.Segments[i].ObservationIDs) > 0, "segment %d has excerpts and ids", i)
		}
		equal(h, result.Statistics.ContentSegmentCount, 32, "contentSegmentCount")
	}},
	// 画面长时间不变：一段，采集次数与时长都保留，内容只出现一次。
	{"staticScreenIsOneSegment", func(h *harness) {
		store := newStore()
		holdDefault(store, 0, 120, page("看板", 12))
		result := h.overview(store, 0, 1200, Tokens(4000), ownerPrincipal, nil)
		if equal(h, len(result.Segments), 1, "segments"); len(result.Segments) != 1 {
			return
		}
		equal(h, result.Segments[0].CaptureCount, 120, "captureCount")
		equal(h, result.Segments[0].Duration(), 1190.0, "duration")
		equal(h, len(result.Segments[0].Excerpts), 12, "excerpts")
		equal(h, result.Segments[0].ObservationIDs, []string{"o-0"}, "observationIds")
		equal(h, result.Statistics.ActiveSeconds, 1190.0, "activeSeconds")
	}},
	// 聊天窗口每次多一行、旧的行上移（位置变了，在数据库里是新的内容块）：每行文字只算一次新增。
	{"scrolledLinesAreNewOnlyOnce", func(h *harness) {
		store := newStore()
		messages := make([]string, 40)
		for i := range messages {
			messages[i] = fmt.Sprintf("第 %d 条消息：晚上一起吃饭吗，我订了位置", i+1)
		}
		for index := 0; index < 30; index++ {
			shot(float64(index)*10, strings.Join(messages[index:index+10], "\n")).in("微信", "微信").write(store)
		}
		result := h.overview(store, 0, 300, Tokens(4000), ownerPrincipal, nil)
		h.expect(len(store.blocks) > 250, "blocks in store: %d", len(store.blocks))
		equal(h, len(result.Segments), 1, "segments")
		equal(h, result.Statistics.NewBlockCount, 39, "newBlockCount")
		lines := excerptTexts(allExcerpts(result))
		equal(h, len(lines), 39, "lines")
		distinct := map[string]bool{}
		for _, line := range lines {
			distinct[line] = true
		}
		equal(h, len(distinct), len(lines), "distinct lines")
		// 摘录带着这行文字第一次出现的时间与所在的感知数据。
		excerpts := result.Segments[0].Excerpts
		if len(excerpts) == 0 {
			h.t.Errorf("no excerpts")
			return
		}
		last := excerpts[len(excerpts)-1]
		h.expect(strings.HasPrefix(last.Text, "第 39 条消息"), "last excerpt %q", last.Text)
		equal(h, last.Time, at(290), "last time")
		equal(h, last.ObservationID, "o-290", "last observation")
		// 一条感知数据盖不住全部新增内容时，多给几条。
		h.expect(len(result.Segments[0].ObservationIDs) > 1, "more than one observation id")
	}},
	// 同样的内容换了窗口标题（数据库里是另一组内容块）：不是新内容。
	{"sameTextUnderAnotherTitleIsNotNew", func(h *harness) {
		store := newStore()
		hold(store, 0, 12, page("终端输出", 12), "终端", "zsh", nil)
		hold(store, 120, 12, page("终端输出", 12), "终端", "zsh — 运行中", nil)
		result := h.overview(store, 0, 240, Tokens(4000), ownerPrincipal, nil)
		equal(h, result.Statistics.NewBlockCount, 12, "newBlockCount")
		equal(h, len(allExcerpts(result)), 12, "excerpts")
		equal(h, result.Segments[len(result.Segments)-1].NewBlockCount, 0, "last newBlockCount")
	}},
	// 没有内容的时间也要留下：空闲、被隐私策略跳过（只有原因）、没有采集。
	{"idleSkippedAndGapsAreReported", func(h *harness) {
		store := newStore()
		hold(store, 0, 30, page("表格", 12), "Numbers", "预算", nil)
		hold(store, 300, 30, page("表格", 12), "Numbers", "预算", ptr(60.0))
		for index := 0; index < 30; index++ {
			skippedShot(600+float64(index)*10, "secureInput").write(store)
		}
		hold(store, 900, 30, page("终端", 12), "终端", "zsh", nil)
		hold(store, 3000, 30, page("日历", 12), "日历", "本周", nil)
		result := h.overview(store, 0, 3600, Tokens(4000), ownerPrincipal, nil)
		want := []Kind{KindActivity, KindIdle, KindSkipped, KindActivity, KindGap, KindActivity, KindGap}
		if equal(h, kinds(result), want, "kinds"); len(result.Segments) != len(want) {
			return
		}
		equal(h, sv(result.Segments[1].Contexts[0].AppName), "Numbers", "idle app")
		equal(h, result.Segments[1].IdleSeconds, 300.0, "idleSeconds")
		equal(h, result.Segments[2].SkipReasons, []string{"secureInput"}, "skipReasons")
		equal(h, len(result.Segments[2].Contexts), 0, "skipped contexts")
		equal(h, len(result.Segments[2].ObservationIDs), 0, "skipped observationIds")
		equal(h, result.Segments[4].Start, at(1190), "gap start")
		equal(h, result.Segments[4].End, at(3000), "gap end")
		equal(h, result.Segments[4].CaptureCount, 0, "gap captures")
		equal(h, result.Statistics.IdleSeconds, 300.0, "statistics idle")
		equal(h, result.Statistics.SkippedSeconds, 300.0, "statistics skipped")
		equal(h, result.Statistics.GapSeconds, 1810.0+310, "statistics gap")
		equal(h, result.Statistics.ActiveSeconds, 300.0+290+290, "statistics active")
		text := result.Render(time.UTC)
		h.expect(strings.Contains(text, "空闲｜Numbers「预算」"), "idle header")
		h.expect(strings.Contains(text, "隐私跳过（secureInput）"), "skipped header")
		h.expect(strings.Contains(text, "30m 无采集"), "gap header")
		h.expect(!result.IsFiltered, "not filtered")
	}},
	// 一两次被跳过的采集不单独成段，但它占的时间与原因仍然给出。
	{"briefSkipIsAbsorbedButStillCounted", func(h *harness) {
		store := newStore()
		holdDefault(store, 0, 20, page("登录页", 12))
		skippedShot(200, "secureInput").write(store)
		holdDefault(store, 210, 20, page("登录页", 12))
		result := h.overview(store, 0, 420, Tokens(4000), ownerPrincipal, nil)
		if equal(h, len(result.Segments), 1, "segments"); len(result.Segments) != 1 {
			return
		}
		equal(h, result.Segments[0].Kind, KindActivity, "kind")
		equal(h, result.Segments[0].SkippedSeconds, 10.0, "skippedSeconds")
		equal(h, result.Segments[0].SkipReasons, []string{"secureInput"}, "skipReasons")
		equal(h, result.Segments[0].CaptureCount, 41, "captureCount")
		h.expect(strings.Contains(result.Render(time.UTC), "含隐私跳过 10s"), "absorbed skip note")
	}},
	{"emptyRangesAndHalfOpenBounds", func(h *harness) {
		store := newStore()
		empty := h.overview(store, 0, 600, Tokens(4000), ownerPrincipal, nil)
		equal(h, kinds(empty), []Kind{KindGap}, "kinds of empty range")
		equal(h, empty.Statistics.GapSeconds, 600.0, "gapSeconds")
		equal(h, len(h.overview(store, 600, 600, Tokens(4000), ownerPrincipal, nil).Segments), 0, "segments of zero-length range")

		shot(0, page("甲", 12)).write(store)
		shot(10, page("甲", 12)).write(store)
		shot(20, page("乙", 12)).write(store)
		// 结束时间不含在内：相邻的两个范围不会把同一次采集算两遍。
		first := h.overview(store, 0, 20, Tokens(4000), ownerPrincipal, nil)
		equal(h, first.Statistics.CaptureCount, 2, "captures in [0, 20)")
		equal(h, h.overview(store, 20, 40, Tokens(4000), ownerPrincipal, nil).Statistics.CaptureCount, 1, "captures in [20, 40)")
		for _, e := range allExcerpts(first) {
			h.expect(strings.HasPrefix(e.Text, "甲"), "excerpt %q", e.Text)
		}
	}},
	// 一次采集有几个面时，取有焦点的窗口。
	{"focusedWindowRepresentsTheCapture", func(h *harness) {
		store := newStore()
		surface := func(id, scope, app string, focused bool, text string) surfaceWrite {
			return surfaceWrite{
				id: id, scope: scope, app: &app, appLevel: personal, titleLevel: unclassified, focused: focused,
				blocks: []blockWrite{{text: text, level: personal}},
			}
		}
		store.write(captureWrite{time: at(0), surfaces: []surfaceWrite{
			surface("a-display", "display", "整块屏幕", true, "显示器上的全部文字"),
			surface("b-background", "window", "音乐", false, "后台窗口的文字"),
			surface("c-front", "window", "Xcode", true, "前台窗口的文字"),
		}})
		result := h.overview(store, 0, 60, Tokens(4000), ownerPrincipal, nil)
		if len(result.Segments) == 0 {
			h.t.Errorf("no segments")
			return
		}
		first := &result.Segments[0]
		h.expect(len(first.Contexts) == 1 && sv(first.Contexts[0].AppName) == "Xcode", "contexts %v", first.Contexts)
		equal(h, first.ObservationIDs, []string{"c-front"}, "observationIds")
		equal(h, excerptTexts(first.Excerpts), []string{"前台窗口的文字"}, "excerpts")
	}},
}

// ---- OverviewBudgetTests ----

// busy 是一段内容很杂的数据：多个应用、长标题、中英文、很长的行与换行符。
func busy() *fakeStore {
	store := newStore()
	apps := []string{"Safari", "一个名字特别特别长的应用程序用来测试截断是否生效", "Xcode", "微信", "Terminal"}
	for index := 0; index < 400; index++ {
		app := apps[(index/7)%len(apps)]
		title := fmt.Sprintf("窗口标题 %d：", index/5) + strings.Repeat("很长的标题", index%3*6)
		lines := make([]string, 10)
		for line := range lines {
			if line == 3 {
				lines[line] = fmt.Sprintf("A long English line number %d with enough words to be cut at the limit of one excerpt line, really", index)
			} else {
				lines[line] = fmt.Sprintf("第 %d 行，制表符\t与一些内容 %s", index+line, strings.Repeat("字", line*9))
			}
		}
		shot(float64(index)*9, strings.Join(lines, "\n")).in(app, title).write(store)
	}
	return store
}

var budgetTests = []portedTest{
	{"renderedTextNeverExceedsTheBudget", func(h *harness) {
		store := busy()
		budgets := []Budget{
			Characters(0), Characters(800), Characters(1500), Characters(6000), Characters(40_000),
			Tokens(1), Tokens(400), Tokens(1000), Tokens(4000), Tokens(20_000),
		}
		for _, budget := range budgets {
			for _, span := range []float64{600, 3600} {
				result := h.overview(store, 0, span, budget, ownerPrincipal, nil)
				text := result.Render(time.UTC)
				h.expect(budget.Cost(text) <= budget.Limit, "%v over %vs: cost %d", budget, span, budget.Cost(text))
				h.expect(len(result.Segments) > 0, "%v over %vs: no segments", budget, span)
				for _, line := range strings.Split(text, "\n") {
					h.expect(utf8.RuneCountInString(line) < 700, "line too long: %d", utf8.RuneCountInString(line))
				}
			}
		}
		equal(h, Characters(0).Limit, MinimumCharacters, "minimum characters")
		equal(h, Tokens(1).Limit, MinimumTokens, "minimum tokens")
	}},
	// 公开的预算有下限；即使绕过下限给一个放不下任何段的预算，也只是不给出段，不会超出。
	{"impossiblySmallBudgetDropsSegmentsInsteadOfOverflowing", func(h *harness) {
		store := busy()
		budget := Budget{Limit: 260, Unit: UnitCharacters}
		result := h.overview(store, 0, 3600, budget, ownerPrincipal, nil)
		equal(h, len(result.Segments), 0, "segments")
		h.expect(budget.Cost(result.Render(time.UTC)) <= 260, "cost %d", budget.Cost(result.Render(time.UTC)))
		equal(h, result.Statistics.CaptureCount, 400, "captureCount")
	}},
	// 预算小的时候段合并得更粗，但时间一秒都不少，新增内容的总数也不变。
	{"smallerBudgetsMergeSegmentsButKeepTheTime", func(h *harness) {
		store := busy()
		large := h.overview(store, 0, 3600, Tokens(8000), ownerPrincipal, nil)
		small := h.overview(store, 0, 3600, Tokens(600), ownerPrincipal, nil)
		h.expect(len(small.Segments) < len(large.Segments), "segments %d vs %d", len(small.Segments), len(large.Segments))
		h.expect(small.Statistics.ExcerptCount < large.Statistics.ExcerptCount, "excerpts %d vs %d", small.Statistics.ExcerptCount, large.Statistics.ExcerptCount)
		for _, result := range []*Overview{large, small} {
			equal(h, result.Segments[0].Start, at(0), "first start")
			equal(h, result.Segments[len(result.Segments)-1].End, at(3591), "last end")
			captures, blocks := 0, 0
			for i := range result.Segments {
				captures += result.Segments[i].CaptureCount
				blocks += result.Segments[i].NewBlockCount
				if i > 0 {
					equal(h, result.Segments[i-1].End, result.Segments[i].Start, "contiguous")
				}
			}
			equal(h, captures, 400, "captures")
			equal(h, blocks, result.Statistics.NewBlockCount, "new blocks")
		}
		equal(h, small.Statistics.ActiveSeconds, large.Statistics.ActiveSeconds, "activeSeconds")
		equal(h, small.Statistics.NewBlockCount, large.Statistics.NewBlockCount, "newBlockCount")
		equal(h, small.Statistics.ContentSegmentCount, large.Statistics.ContentSegmentCount, "contentSegmentCount")
	}},
	// 一个很长的段不能吃掉全部预算：每个有新内容的段至少有一行摘录。
	{"everySegmentWithNewContentGetsAnExcerpt", func(h *harness) {
		store := newStore()
		for index := 0; index < 200; index++ {
			shot(float64(index)*10, page(fmt.Sprintf("长文第 %d 屏", index), 20)).in("预览", "长文.pdf").write(store)
		}
		hold(store, 2000, 12, page("短暂的查询", 12), "词典", "查词", nil)
		hold(store, 2120, 12, page("回复消息", 12), "微信", "微信", nil)
		result := h.overview(store, 0, 2400, Tokens(500), ownerPrincipal, nil)
		want := []Kind{KindActivity, KindActivity, KindActivity, KindGap}
		if equal(h, kinds(result), want, "kinds"); len(result.Segments) != len(want) {
			return
		}
		for i := 0; i < 3; i++ {
			h.expect(len(result.Segments[i].Excerpts) > 0, "segment %d has no excerpt", i)
		}
		h.expect(len(result.Segments[0].Excerpts) > 3, "first segment excerpts: %d", len(result.Segments[0].Excerpts))
		h.expect(anyExcerpt(allExcerpts(result), hasPrefix("短暂的查询")), "lookup excerpt")
		h.expect(anyExcerpt(allExcerpts(result), hasPrefix("回复消息")), "reply excerpt")
	}},
	{"sameDataAndParametersGiveTheSameOutput", func(h *harness) {
		var texts []string
		for round := 0; round < 2; round++ {
			// 两份各自新建的数据：结果不依赖进程里某个对象的状态。
			store := busy()
			first := h.overview(store, 0, 3600, Tokens(1500), ownerPrincipal, nil)
			second := h.overview(store, 0, 3600, Tokens(1500), ownerPrincipal, nil)
			h.expect(reflect.DeepEqual(first, second), "two runs differ")
			texts = append(texts, first.Render(time.UTC))
		}
		h.expect(texts[0] == texts[1], "two stores differ")
	}},
	// 时间的写法定宽：换一个时区渲染，长度不变，仍在预算之内。
	{"renderingInAnotherTimeZoneCostsTheSame", func(h *harness) {
		store := busy()
		budget := Tokens(1000)
		result := h.overview(store, 0, 3600, budget, ownerPrincipal, nil)
		tokyoZone, err := time.LoadLocation("Asia/Tokyo")
		if err != nil {
			h.t.Fatal(err)
		}
		kolkataZone, err := time.LoadLocation("Asia/Kolkata")
		if err != nil {
			h.t.Fatal(err)
		}
		tokyo, kolkata := result.Render(tokyoZone), result.Render(kolkataZone)
		equal(h, budget.Cost(tokyo), budget.Cost(result.Render(time.UTC)), "cost in Tokyo")
		equal(h, budget.Cost(kolkata), budget.Cost(tokyo), "cost in Kolkata")
		// base 是 2026-10-19 03:00 UTC。
		h.expect(strings.HasPrefix(tokyo, "感知概览 2026-10-19 12:00 – 2026-10-19 13:00（UTC+09:00）\n"), "Tokyo preamble: %q", firstLine(tokyo))
		h.expect(strings.HasPrefix(kolkata, "感知概览 2026-10-19 08:30 – 2026-10-19 09:30（UTC+05:30）\n"), "Kolkata preamble: %q", firstLine(kolkata))
		h.expect(strings.Contains(tokyo, "\n#1 12:00–"), "Tokyo segment header")
	}},
	// 范围超过一天时，时间带上日期。
	{"rangesLongerThanADayShowDates", func(h *harness) {
		store := newStore()
		holdDefault(store, 0, 6, page("第一天", 12))
		holdDefault(store, 100_000, 6, page("第二天", 12))
		text := h.overview(store, 0, 180_000, Tokens(4000), ownerPrincipal, nil).Render(time.UTC)
		h.expect(strings.Contains(text, "#1 10-19 03:00–10-19 03:00 50s Safari「文档」"), "first header:\n%s", text)
		h.expect(strings.Contains(text, "\n#3 10-20 06:46–"), "third header:\n%s", text)
	}},
	{"textFormatIsStable", func(h *harness) {
		store := newStore()
		// 第二个内容块里带着回车换行：写出来仍然只占一行。
		shot(0, "第一行内容\n第二行\r\n带换行").in("Safari", "文档").write(store)
		shot(30, "第一行内容\n第三行内容").in("Safari", "文档").write(store)
		result := h.overview(store, 0, 60, Tokens(4000), ownerPrincipal, nil)
		want := strings.Join([]string{
			"感知概览 2026-10-19 03:00 – 2026-10-19 03:01（UTC+00:00）",
			"采集 2 次｜活动 30s｜空闲 0s｜隐私跳过 0s｜无采集 0s",
			"应用（活动时长）：Safari 30s",
			"切分 1 段，合并为 1 段｜新增内容块 3，摘录 3",
			"#1 03:00–03:00 30s Safari「文档」｜采集 2｜新增 3",
			"  观测 o:o-0",
			"  03:00 b:1 第一行内容",
			"  03:00 b:2 第二行  带换行",
			"  03:00 b:3 第三行内容",
			"",
		}, "\n")
		if got := result.Render(time.UTC); got != want {
			h.t.Errorf("rendered text:\n%s\nwant:\n%s", got, want)
		}
	}},
	// 读取时算的开销与实际写出来的那一行一致。
	{"measuredCostMatchesTheClippedLine", func(h *harness) {
		samples := []string{
			"", "短", "exactly sixteen!", strings.Repeat("长", 64), strings.Repeat("长", 65),
			"mixed 中英文 with\nnewline and\ttab " + strings.Repeat("x", 80),
			"emoji 👩\u200d👩\u200d👧 family and more text to pass the limit …………………………………………………………",
		}
		for _, budget := range []Budget{Characters(1000), Tokens(1000)} {
			for _, sample := range samples {
				clippedText := Clipped(sample, 64)
				h.expect(utf8.RuneCountInString(clippedText) <= 64, "clipped length of %q", sample)
				h.expect(!strings.Contains(clippedText, "\n"), "clipped %q contains a newline", sample)
				scalars, units := Measure(sample, 64, budget)
				equal(h, units, budget.unitsOf(clippedText), "units of "+sample)
				equal(h, scalars, utf8.RuneCountInString(sample), "scalars of "+sample)
			}
		}
		equal(h, EstimatedTokens(""), 0, "tokens of empty")
		equal(h, EstimatedTokens("中文四字"), 4, "tokens of 中文四字")
		equal(h, EstimatedTokens("abcdefgh"), 2, "tokens of abcdefgh")
		equal(h, EstimatedTokens("12345678"), 4, "tokens of 12345678")
	}},
}

func firstLine(text string) string {
	line, _, _ := strings.Cut(text, "\n")
	return line
}

func runPorted(t *testing.T, suite string, tests []portedTest, c *corpus) {
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			test.run(&harness{t: t, name: suite + "." + test.name, corpus: c})
		})
	}
}

func TestOverviewSegmentation(t *testing.T) {
	runPorted(t, "OverviewSegmentationTests", segmentationTests, nil)
}
func TestOverviewBudget(t *testing.T) { runPorted(t, "OverviewBudgetTests", budgetTests, nil) }
