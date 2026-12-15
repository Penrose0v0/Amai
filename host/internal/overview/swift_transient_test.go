package overview

import (
	"fmt"
	"reflect"
	"regexp"
	"strings"
	"testing"
	"time"
)

// 从 Tests/AmaiStoreTests/OverviewTransientTests.swift、OverviewWindowTests.swift、OverviewElementLabelTests.swift 移植的测试。

// ---- OverviewTransientTests：短暂出现的窗口（E13） ----

// surfaceSpec 对应 OverviewTransientTests.swift 的 `Surface`。
type surfaceSpec struct {
	id, app string
	title   string
	lines   []string
	focused bool
	scope   string
	level   int
}

func surfaceOf(id, app string, lines []string) surfaceSpec {
	return surfaceSpec{id: id, app: app, title: "窗口", lines: lines, focused: true, scope: "window", level: personal}
}

func (s surfaceSpec) unfocused() surfaceSpec {
	s.focused = false
	return s
}

// transientCapture 对应 OverviewTransientTests.swift 的 `capture(_:_:idle:)`。
func transientCapture(t float64, surfaces ...surfaceSpec) captureWrite {
	c := captureWrite{time: at(t), idle: ptr(2.0)}
	for _, s := range surfaces {
		surface := surfaceWrite{
			id: fmt.Sprintf("%s-%d", s.id, int(t)), scope: s.scope, app: sp(s.app), bundle: sp("com.example." + s.app), title: sp(s.title),
			appLevel: personal, titleLevel: personal, focused: s.focused,
		}
		for index, line := range s.lines {
			y := 0.03 * float64(index)
			surface.blocks = append(surface.blocks, blockWrite{text: line, box: &Box{X: 0.1, Y: y, Width: 0.6, Height: 0.02}, level: s.level})
		}
		c.surfaces = append(c.surfaces, surface)
	}
	return c
}

// code 是一屏代码：每次采集都有新的长行（写代码时的滚动）。
func code(t float64) []string {
	lines := make([]string, 8)
	for i := range lines {
		lines[i] = fmt.Sprintf("let value%d_%d = compute(%d) + offset * factor + somethingLonger", int(t), i, int(t)*8+i)
	}
	return lines
}

func backgroundWindowsOf(o *Overview) []BackgroundWindow {
	var out []BackgroundWindow
	for i := range o.Segments {
		out = append(out, o.Segments[i].BackgroundWindows...)
	}
	return out
}

func segmentWithApp(o *Overview, app string) *Segment {
	for i := range o.Segments {
		for _, context := range o.Segments[i].Contexts {
			if sv(context.AppName) == app {
				return &o.Segments[i]
			}
		}
	}
	return nil
}

func starts(o *Overview) []float64 {
	out := make([]float64, len(o.Segments))
	for i := range o.Segments {
		out[i] = o.Segments[i].Start
	}
	return out
}

var transientTests = []portedTest{
	// 在编辑器与终端之间来回切着写代码，中间 20 秒切到聊天窗口看到一条约定，小预算下它被并进一个较长的段。
	// 预算只够这一段写一两行时，行给编辑器与终端；预算够这一段的每个窗口各一行时，聊天窗口里带约定的那一行出现，
	// 并且写在聊天窗口自己的分组下、带它自己的标识。只按单行得分、不分窗口（基线）时它被代码淹没。
	{"briefWindowInsideALongSegmentIsRepresented", func(h *harness) {
		store := newStore()
		for t := 0.0; t < 1200; t += 5 {
			switch {
			case t >= 600 && t < 620:
				store.write(transientCapture(t, surfaceOf("chat", "Chat", []string{"#design", "王芳", "下周二下午 3 点开评审，记得带原型", "李明 收到", "陈静 好的我也去"})))
			case int(t/30)%2 == 0:
				store.write(transientCapture(t, surfaceOf("code", "Editor", code(t))))
			default:
				lines := code(t + 0.5)
				for i := range lines {
					lines[i] = "$ " + lines[i]
				}
				store.write(transientCapture(t, surfaceOf("term", "Terminal", lines)))
			}
		}
		small := h.overview(store, 0, 1200, Characters(800), ownerPrincipal, nil)
		merged := segmentWithApp(small, "Chat")
		if merged == nil {
			h.t.Fatalf("no segment with the chat window under the small budget")
		}
		h.expect(merged.ContextCount > 1, "contextCount %d", merged.ContextCount)
		h.expect(len(merged.Excerpts) > 0, "merged segment has excerpts")
		h.expect(len(merged.Windows) > 0 && sv(merged.Windows[0].AppName) != "Chat", "first window is not the chat")

		result := h.overview(store, 0, 1200, Characters(3000), ownerPrincipal, nil)
		segment := segmentWithApp(result, "Chat")
		if segment == nil {
			h.t.Fatalf("no segment with the chat window")
		}
		var chat *WindowExcerpts
		for i := range segment.Windows {
			if sv(segment.Windows[i].AppName) == "Chat" {
				chat = &segment.Windows[i]
				break
			}
		}
		if chat == nil {
			h.t.Fatalf("the chat window is not listed")
		}
		h.expect(anyExcerpt(chat.Excerpts, hasPrefix("下周二")), "chat excerpts: %q", excerptTexts(chat.Excerpts))
		hasChatID := false
		for _, id := range chat.ObservationIDs {
			hasChatID = hasChatID || strings.HasPrefix(id, "chat-")
		}
		h.expect(hasChatID, "chat ids: %q", chat.ObservationIDs)
		h.expect(regexp.MustCompile(`\n  窗口 Chat「窗口」 \d+s 观测 o:chat-`).MatchString(result.Render(time.UTC)), "chat window line")

		off := &paramOverrides{ExcerptPerContext: ptr(false), CueBonus: ptr(0), ReferencePerContext: ptr(false)}
		baseline := h.overview(store, 0, 1200, Characters(3000), ownerPrincipal, off)
		h.expect(!anyExcerpt(allExcerpts(baseline), hasPrefix("下周二")), "baseline should drown the chat line")
		equal(h, starts(baseline), starts(result), "segment starts")
	}},
	// 同一个窗口里，带时间与请求的行优先于同样长、没有线索的行。
	{"cueLinesArePreferredWithinAWindow", func(h *harness) {
		store := newStore()
		for index := 0; index < 20; index++ {
			lines := make([]string, 6)
			for i := range lines {
				lines[i] = fmt.Sprintf("第 %d 屏的普通正文第 %d 行，没有任何安排的意思，只是一段足够长的文字", index, i)
			}
			if index == 11 {
				lines[3] = "请在 12 月 4 日 17:00 前提交报销单"
			}
			store.write(transientCapture(float64(index)*10, surfaceOf("mail", "Mail", lines)))
		}
		isCue := func(e *Excerpt) bool { return e.Text == "请在 12 月 4 日 17:00 前提交报销单" }
		result := h.overview(store, 0, 300, Characters(800), ownerPrincipal, nil)
		h.expect(anyExcerpt(allExcerpts(result), isCue), "cue line is picked")
		plain := h.overview(store, 0, 300, Characters(800), ownerPrincipal, &paramOverrides{CueBonus: ptr(0)})
		h.expect(!anyExcerpt(allExcerpts(plain), isCue), "cue line is not picked without the bonus")
	}},
	{"cueDetection", func(h *harness) {
		for _, text := range []string{"下周二（12/1）下午 3 点开设计评审", "Reminder: Q4 expense reports due Fri, Dec 4, 5:00 PM",
			"来週木曜（12/3）19時から渋谷で忘年会やります", "Can you send me the numbers by Thursday?", "请在周三前把海报发给我"} {
			h.expect(CueCount(text) > 0, "%s", text)
		}
		equal(h, CueCount("下周二（12/1）下午 3 点开评审，记得带原型"), 2, "when and ask")
		equal(h, CueCount("张伟 明天上午 10 点前把海报 PDF 发我"), 2, "deadline")
		equal(h, CueCount("三天前我们讨论过这个方案的细节"), 0, "three days ago")
		// 只有时间的行（菜单栏的时钟）、编号、代码里的问号、版本号，不算。
		for _, text := range []string{"11月27日周五 14:05", "第 5 点：把候选按权重排序", "let x = value?.count ?? 0", "version 0.33 build 12",
			"这是一行普通的正文"} {
			equal(h, CueCount(text), 0, text)
		}
	}},
	// 窗口级采集：副屏上的聊天窗口没有焦点，来了一条新消息。它出现在段下的"后台"里；
	// 主时间线（切分、窗口列表、新增数、标识）与没有后台窗口时相同。
	{"unfocusedWindowWithNewTextIsListedAsBackground", func(h *harness) {
		withSide, without := newStore(), newStore()
		for t := 0.0; t < 300; t += 10 {
			main := surfaceOf("code", "Editor", code(t))
			chat := surfaceOf("chat", "微信", []string{"张伟 上午 09:12 海报初稿看了"}).unfocused()
			if t >= 150 {
				chat.lines = append(chat.lines, "张伟 明天上午 10 点前把海报 PDF 发我")
			}
			withSide.write(transientCapture(t, main, chat))
			without.write(transientCapture(t, main))
		}
		result := h.overview(withSide, 0, 300, Characters(3000), ownerPrincipal, nil)
		plain := h.overview(without, 0, 300, Characters(3000), ownerPrincipal, nil)
		background := backgroundWindowsOf(result)
		found := false
		for _, window := range background {
			if sv(window.AppName) == "微信" && window.Excerpt != nil && window.Excerpt.Text == "张伟 明天上午 10 点前把海报 PDF 发我" {
				found = true
			}
			h.expect(strings.HasPrefix(window.ObservationID, "chat-"), "background id %s", window.ObservationID)
		}
		h.expect(found, "the new message is listed as background: %+v", background)
		// 后台窗口占了一部分预算，摘录可能少几行；其余的主时间线不变。
		equal(h, starts(result), starts(plain), "starts")
		equal(h, len(result.Segments), len(plain.Segments), "segments")
		for i := range result.Segments {
			if i >= len(plain.Segments) {
				break
			}
			h.expect(reflect.DeepEqual(result.Segments[i].Contexts, plain.Segments[i].Contexts), "contexts of segment %d", i)
			equal(h, result.Segments[i].ObservationIDs, plain.Segments[i].ObservationIDs, "observationIds")
			equal(h, result.Segments[i].NewBlockCount, plain.Segments[i].NewBlockCount, "newBlockCount")
		}
		h.expect(strings.Contains(result.Render(time.UTC), "  后台 微信「窗口」 观测 o:chat-"), "background line:\n%s", result.Render(time.UTC))
		h.expect(Characters(3000).Cost(result.Render(time.UTC)) <= 3000, "within budget")
		// 整屏采集没有后台窗口。
		equal(h, len(backgroundWindowsOf(plain)), 0, "background windows without side windows")
	}},
	// 这一段里有过焦点的窗口不作为后台列出：它的内容已经在主时间线上。
	{"windowsFocusedInTheSegmentAreNotBackground", func(h *harness) {
		store := newStore()
		for index := 0; index < 12; index++ {
			t := float64(index) * 10
			editor := surfaceOf("code", "Editor", code(t))
			editor.focused = index%2 == 0
			browser := surfaceOf("doc", "Browser", []string{fmt.Sprintf("文档第 %d 屏：一段足够长的正文内容用来做摘录", index)})
			browser.focused = index%2 == 1
			store.write(transientCapture(t, editor, browser))
		}
		result := h.overview(store, 0, 120, Characters(800), ownerPrincipal, nil)
		equal(h, len(result.Segments), 1, "segments")
		equal(h, len(backgroundWindowsOf(result)), 0, "background windows")
	}},
	// 后台窗口与主时间线用同一套访问规则：看不到的后台窗口不留任何痕迹。
	{"hiddenBackgroundWindowsLeaveNoTrace", func(h *harness) {
		store := newStore()
		for t := 0.0; t < 200; t += 10 {
			main := surfaceOf("code", "Editor", code(t))
			secret := surfaceOf("bank", "Bank", []string{fmt.Sprintf("账户余额 12,000 元，请在 12 月 1 日前还款 %d", int(t))}).unfocused()
			secret.level = sensitive
			store.write(transientCapture(t, main, secret))
		}
		owner := h.overview(store, 0, 200, Characters(3000), ownerPrincipal, nil)
		hasBank := false
		for _, window := range backgroundWindowsOf(owner) {
			hasBank = hasBank || sv(window.AppName) == "Bank"
		}
		h.expect(hasBank, "owner sees the bank window")
		external := h.overview(store, 0, 200, Characters(3000), cloudPrincipal, nil)
		equal(h, len(backgroundWindowsOf(external)), 0, "background windows for the external principal")
		h.expect(!strings.Contains(external.Render(time.UTC), "余额"), "hidden text leaked")
	}},
	// 后台窗口很多时也不超出预算，也不超过分给它们的比例。
	{"backgroundWindowsStayWithinTheirShare", func(h *harness) {
		store := newStore()
		for t := 0.0; t < 1200; t += 10 {
			surfaces := []surfaceSpec{surfaceOf("code", "Editor", code(t))}
			for side := 0; side < 6; side++ {
				surfaces = append(surfaces, surfaceOf(fmt.Sprintf("side%d", side), fmt.Sprintf("App%d", side),
					[]string{fmt.Sprintf("后台窗口 %d 的新消息 %d：明天下午 3 点开会，记得带材料", side, int(t))}).unfocused())
			}
			store.write(transientCapture(t, surfaces...))
		}
		for _, budget := range []Budget{Characters(800), Characters(3000), Tokens(1000)} {
			result := h.overview(store, 0, 1200, budget, ownerPrincipal, nil)
			text := result.Render(time.UTC)
			h.expect(budget.Cost(text) <= budget.Limit, "%v: cost %d", budget, budget.Cost(text))
			var backgroundText strings.Builder
			for _, window := range backgroundWindowsOf(result) {
				backgroundText.WriteString(backgroundLine(&window, result.ObservationLabel(window.ObservationID)))
				if window.Excerpt != nil {
					fmt.Fprintf(&backgroundText, "  00:00 b%d %s\n", window.Excerpt.BlockID, window.Excerpt.Text)
				}
			}
			allowed := int(float64(budget.Limit)*DefaultParameters().BackgroundShare) + 1
			h.expect(budget.Cost(backgroundText.String()) <= allowed, "%v: background cost %d > %d", budget, budget.Cost(backgroundText.String()), allowed)
		}
	}},
	// 输入框里的行（草稿）带 〔输入框〕，开销算在预算里。这里直接给算法一条带草稿标记的时间线。
	{"draftsAreMarked", func(h *harness) {
		texts := map[int64]string{
			1: "这是一行足够长的普通正文，介绍这个项目的背景和来历和其他",
			2: "好的，我明天上午 10 点前把海报发给你",
		}
		budget := Characters(800)
		timeline := Timeline{Contexts: []Context{{AppName: sp("Chat"), BundleID: sp("com.example.chat"), WindowTitle: sp("张伟")}}}
		for _, id := range []int64{1, 2} {
			scalars, units := Measure(texts[id], 64, budget)
			timeline.Blocks = append(timeline.Blocks, Block{ID: id, Key: Fingerprint(texts[id]), Scalars: scalars, Units: units, Cues: CueCount(texts[id])})
		}
		timeline.Contents = [][]int{{0, 1}}
		for _, t := range []float64{0, 10} {
			step := NewStep(baseTime + t)
			step.Context, step.Content, step.ObservationID = 0, 0, sp("o-chat")
			timeline.Steps = append(timeline.Steps, step)
		}
		build := func(drafts map[string]map[int64]struct{}) *Overview {
			copied := timeline
			copied.Drafts = drafts
			parameters := DefaultParameters()
			parameters.ExcerptPerContext = false
			overview, err := Build(&copied, at(0), at(60), budget, false, parameters, nil, textSource(texts))
			if err != nil {
				h.t.Fatal(err)
			}
			return &overview
		}
		plain := build(nil).Segments[0].Excerpts
		drafted := build(map[string]map[int64]struct{}{"o-chat": {2: {}}}).Segments[0].Excerpts
		equal(h, len(plain), 2, "plain excerpts")
		for _, e := range plain {
			h.expect(!e.IsDraft, "plain excerpt %d is marked as a draft", e.BlockID)
		}
		marked := false
		for _, e := range drafted {
			if e.BlockID == 2 {
				marked = e.IsDraft
			}
		}
		h.expect(marked, "block 2 is a draft")
		rendered := build(map[string]map[int64]struct{}{"o-chat": {2: {}}}).Render(time.UTC)
		h.expect(strings.Contains(rendered, " b:2 〔输入框〕好的，我明天上午 10 点前把海报发给你"), "draft mark:\n%s", rendered)
		h.expect(budget.Cost(rendered) <= budget.Limit, "within budget")

		// 同样的情形经由取数层的输入：第二行落在一个辅助功能的输入框里（由几何判定为草稿），结果与直接给草稿标记相同。
		content, context := int64(1), int64(1)
		src := Source{
			UnclassifiedVisible: true,
			Contexts:            []SourceContext{{ID: 1, AppName: sp("Chat"), BundleID: sp("com.example.chat"), WindowTitle: sp("张伟"), AppVisible: true, TitleVisible: true}},
			Blocks:              []SourceBlock{{ID: 1, Text: texts[1]}, {ID: 2, Text: texts[2]}},
			Contents:            []SourceContent{{ID: 1, Blocks: []int64{1, 2}}},
			Annotations: []SourceAnnotation{{
				Observations: []string{"o-chat"},
				Ax:           []ElementBlock{labelElement(3, "", "AXTextArea", 0.78, 0.08)},
				Text: []ElementBlock{
					{ID: 1, Text: texts[1], Box: &Box{X: 0.3, Y: 0.2, Width: 0.4, Height: 0.02}},
					{ID: 2, Text: texts[2], Box: &Box{X: 0.3, Y: 0.8, Width: 0.4, Height: 0.02}},
				},
			}},
		}
		for _, t := range []float64{0, 10} {
			src.Captures = append(src.Captures, SourceCapture{Time: baseTime + t, Primary: &SourceSurface{Observation: "o-chat", Context: &context, Content: &content}})
		}
		viaSource := h.build(&src, at(0), at(60), budget, false, &paramOverrides{ExcerptPerContext: ptr(false)})
		equal(h, viaSource.Render(time.UTC), rendered, "the same case through Source")
	}},
}

// ---- OverviewWindowTests：段内的摘录按窗口组织、按窗口分配 ----

// windowCapture 对应 OverviewWindowTests.swift 的 `capture(_:app:title:lines:)`。
func windowCapture(t float64, app, title string, lines []string) captureWrite {
	lower := strings.ToLower(app)
	surface := surfaceWrite{
		id: fmt.Sprintf("%s-%d", lower, int(t)), scope: "window", app: sp(app), bundle: sp("com.example." + lower), title: sp(title),
		appLevel: personal, titleLevel: personal, focused: true,
	}
	for index, line := range lines {
		y := 0.04 * float64(index)
		surface.blocks = append(surface.blocks, blockWrite{text: line, box: &Box{X: 0.1, Y: y, Width: 0.6, Height: 0.02}, level: personal})
	}
	return captureWrite{time: at(t), idle: ptr(2.0), surfaces: []surfaceWrite{surface}}
}

// chatWithABriefBrowserVisit：聊天窗口停留了大部分时间、每次都有新的短消息；中间 10 秒切到浏览器，读到几行很长的正文。两者并在同一段里。
func chatWithABriefBrowserVisit() *fakeStore {
	store := newStore()
	message := 0
	for t := 0.0; t < 120; t += 5 {
		if t == 60 || t == 65 {
			lines := make([]string, 4)
			for i := range lines {
				lines[i] = fmt.Sprintf("浏览器里的长段落第 %d 秒第 %d 行：这是一段相当长的说明文字，介绍某个框架的设计动机与取舍", int(t), i)
			}
			store.write(windowCapture(t, "Browser", "文档", lines))
		} else {
			message++
			store.write(windowCapture(t, "Chat", "聊天", []string{fmt.Sprintf("小林说:第%d条 到站了吗", message), fmt.Sprintf("我说:还没 第%d条", message)}))
		}
	}
	return store
}

func groupedSegment(o *Overview) *Segment {
	for i := range o.Segments {
		if o.Segments[i].ContextCount > 1 {
			return &o.Segments[i]
		}
	}
	return nil
}

func countPrefix(excerpts []Excerpt, prefix string) int {
	count := 0
	for _, e := range excerpts {
		if strings.HasPrefix(e.Text, prefix) {
			count++
		}
	}
	return count
}

var windowTests = []portedTest{
	// 行不够分给每个窗口时，停留久、新内容多的窗口先得——即使另一个窗口的单行得分更高。
	{"theMainWindowGetsTheFirstLine", func(h *harness) {
		store := chatWithABriefBrowserVisit()
		result := h.overview(store, 0, 120, Characters(800), ownerPrincipal, nil)
		segment := groupedSegment(result)
		if segment == nil {
			h.t.Fatalf("no segment with several windows")
		}
		h.expect(len(segment.Windows) > 0 && sv(segment.Windows[0].AppName) == "Chat", "first window")
		h.expect(len(segment.Windows) > 0 && len(segment.Windows[0].Excerpts) > 0, "first window has excerpts")

		// 只按单行得分（不分窗口）时，浏览器 10 秒里的长行占掉名额。
		baseline := h.overview(store, 0, 120, Characters(800), ownerPrincipal, &paramOverrides{ExcerptPerContext: ptr(false)})
		baselineSegment := groupedSegment(baseline)
		if baselineSegment == nil {
			h.t.Fatalf("no segment with several windows in the baseline")
		}
		lines := baselineSegment.Excerpts
		h.expect(anyExcerpt(lines, hasPrefix("浏览器里的长段落")), "baseline picks the browser lines")
		h.expect(countPrefix(segment.Excerpts, "浏览器") <= countPrefix(lines, "浏览器"), "windowed picks no more browser lines than the baseline")
	}},
	// 有几个窗口的段按窗口分组写出：每组一行窗口与它自己的标识，下面是这个窗口的摘录。只有一个窗口的段照旧。
	{"excerptsAreGroupedByWindowWithTheirOwnIdentifiers", func(h *harness) {
		store := chatWithABriefBrowserVisit()
		result := h.overview(store, 0, 120, Characters(3000), ownerPrincipal, nil)
		segment := groupedSegment(result)
		if segment == nil {
			h.t.Fatalf("no segment with several windows")
		}
		apps := map[string]bool{}
		excerptCount := 0
		windowIDs := map[string]bool{}
		for _, window := range segment.Windows {
			if window.AppName != nil {
				apps[*window.AppName] = true
			}
			excerptCount += len(window.Excerpts)
			for _, id := range window.ObservationIDs {
				windowIDs[id] = true
			}
			if len(window.Excerpts) == 0 {
				continue
			}
			prefix := strings.ToLower(sv(window.AppName))
			h.expect(len(window.ObservationIDs) > 0, "window %s has no identifier", prefix)
			for _, id := range window.ObservationIDs {
				h.expect(strings.HasPrefix(id, prefix), "identifier %s under window %s", id, prefix)
			}
			for _, e := range window.Excerpts {
				h.expect(strings.HasPrefix(e.ObservationID, prefix), "excerpt of %s under window %s", e.ObservationID, prefix)
			}
		}
		equal(h, apps, map[string]bool{"Chat": true, "Browser": true}, "windows")
		// 分组只是写法：全部的摘录与标识仍在 Excerpts 与 ObservationIDs 里。
		equal(h, excerptCount, len(segment.Excerpts), "excerpts in windows")
		segmentIDs := map[string]bool{}
		for _, id := range segment.ObservationIDs {
			segmentIDs[id] = true
		}
		equal(h, windowIDs, segmentIDs, "identifiers in windows")

		text := result.Render(time.UTC)
		// 段头只写窗口数；窗口与时长写在各自的一行里，不重复。
		h.expect(strings.Contains(text, " 2 个窗口｜"), "window count in the header:\n%s", text)
		h.expect(strings.Contains(text, "\n  窗口 Chat「聊天」 1m"), "chat window line:\n%s", text)
		h.expect(regexp.MustCompile(`\n  窗口 Chat「聊天」 1m\d*s? 观测 o:chat-`).MatchString(text), "chat identifiers:\n%s", text)
		h.expect(regexp.MustCompile(`\n  窗口 Browser「文档」 \d+s 观测 o:browser-`).MatchString(text), "browser identifiers:\n%s", text)
		h.expect(!strings.Contains(text, "Chat「聊天」 1m；"), "windows are not repeated in the header")
		for i := range result.Segments {
			if result.Segments[i].ContextCount == 1 {
				equal(h, len(result.Segments[i].Windows), 0, "windows of a single-window segment")
			}
		}
	}},
	// 分组多出的窗口行算在预算里：各种预算下都不超，也不会因为算错而退回没有摘录的样子。
	{"groupedOutputStaysWithinBudget", func(h *harness) {
		store := chatWithABriefBrowserVisit()
		for _, budget := range []Budget{Characters(800), Characters(1200), Characters(3000), Tokens(400), Tokens(1200)} {
			result := h.overview(store, 0, 120, budget, ownerPrincipal, nil)
			h.expect(budget.Cost(result.Render(time.UTC)) <= budget.Limit, "%v: over budget", budget)
			h.expect(len(allExcerpts(result)) > 0, "%v: no excerpts", budget)
		}
	}},
}

// ---- OverviewElementLabelTests：摘录用识别行所在界面元素的辅助功能文字（标签）代替这一行 ----

func labelLine(id int64, text string, y float64) ElementBlock {
	return ElementBlock{ID: id, Text: text, Box: &Box{X: 0.5, Y: y, Width: 0.2, Height: 0.02}}
}

func labelElement(id int64, text, role string, y, height float64) ElementBlock {
	return ElementBlock{ID: id, Text: text, Role: &role, Box: &Box{X: 0.3, Y: y, Width: 0.65, Height: height}}
}

func cell(id int64, text string, y float64) ElementBlock {
	return labelElement(id, text, "AXCell", y, 0.06)
}

func labelsFor(lines []ElementBlock, elements ...ElementBlock) map[int64]ElementBlock {
	return ElementLabels(lines, elements, LabelMaxExtraScalars, LabelMaxHeightMultiple)
}

type chatMessage struct{ speaker, text string }

// chatCapture 是一次聊天窗口的采集：每条消息一行识别文字，加上它所在那一格的辅助功能文字（带发言人）。
func chatCapture(t float64, messages []chatMessage, axLevel int, withAccessibility bool) captureWrite {
	surface := surfaceWrite{
		id: fmt.Sprintf("chat-%d", int(t)), scope: "window", app: sp("Chat"), bundle: sp("com.example.chat"), title: sp("聊天"),
		appLevel: personal, titleLevel: personal, focused: true,
	}
	if withAccessibility {
		// 整个消息列表：包含每一行的中心，但它是容器，不是哪一行的标签。
		surface.ax = []blockWrite{{text: "消息", box: &Box{X: 0.3, Y: 0, Width: 0.7, Height: 0.9}, level: axLevel, role: "AXTable"}}
	}
	for index, message := range messages {
		step := 0.08 * float64(index)
		y := 0.1 + float64(step) // 显式转换：不让乘加被融合成一次运算
		lineY := y + 0.02
		surface.blocks = append(surface.blocks, blockWrite{text: message.text, box: &Box{X: 0.5, Y: lineY, Width: 0.3, Height: 0.02}, level: personal})
		if withAccessibility {
			surface.ax = append(surface.ax, blockWrite{
				text: message.speaker + "说:" + message.text, box: &Box{X: 0.3, Y: y, Width: 0.7, Height: 0.06}, level: axLevel, role: "AXCell",
			})
		}
	}
	return captureWrite{time: at(t), idle: ptr(2.0), surfaces: []surfaceWrite{surface}}
}

var conversation = []chatMessage{
	{"小林", "周五晚上六点在车站东口见，可以吗"},
	{"我", "可以的，我订好位子之后把地址发给你"},
	{"小林", "好，那我下班直接过去，大概五点五十到"},
}

func conversationStore(axLevel int, withAccessibility bool) *fakeStore {
	store := newStore()
	for step := 0; step < 6; step++ {
		store.write(chatCapture(float64(step)*10, conversation[:1+step/2], axLevel, withAccessibility))
	}
	return store
}

func containsText(texts []string, want string) bool {
	for _, text := range texts {
		if text == want {
			return true
		}
	}
	return false
}

var elementLabelTests = []portedTest{
	{"theSmallestElementThatContainsTheLineIsItsLabel", func(h *harness) {
		found := labelsFor([]ElementBlock{labelLine(1, "周五晚上六点见", 0.30)},
			labelElement(10, "消息", "AXTable", 0, 0.9),
			cell(11, "小林说:周五晚上六点见", 0.28),
			cell(12, "别的一格", 0.36),
		)
		equal(h, found[1].ID, int64(11), "label")
	}},
	{"containersLongTextsInputsAndUnrelatedElementsAreNotLabels", func(h *harness) {
		target := []ElementBlock{labelLine(1, "周五晚上六点见", 0.30)}
		// 高出这一行太多的元素（整个列表、网页、窗口），即使文字对得上。
		equal(h, len(labelsFor(target, labelElement(10, "小林说:周五晚上六点见", "AXCell", 0, 0.9))), 0, "container")
		// 多出的文字太长：是另一段更长的内容，不是这一行的标签。
		equal(h, len(labelsFor(target, cell(11, "小林说:周五晚上六点见，另外上次说的那份材料我已经整理好了，等见面的时候一并带给你，你看一下有没有要补充的地方", 0.28))), 0, "long text")
		// 输入框里的是草稿，由 DraftGeometry 处理。
		equal(h, len(labelsFor(target, labelElement(12, "回复：周五晚上六点见", "AXTextArea", 0.28, 0.06))), 0, "input")
		// 文字对不上、与这一行完全相同（没有多出任何上下文）、不在这一行的位置上。
		equal(h, len(labelsFor(target, cell(13, "小林说:周六中午见", 0.28))), 0, "unrelated text")
		equal(h, len(labelsFor(target, cell(14, "周五晚上六点见", 0.28))), 0, "identical text")
		equal(h, len(labelsFor(target, cell(15, "小林说:周五晚上六点见", 0.60))), 0, "elsewhere")
		// 很短的一行碰巧出现在长得多的文字里（日历格里的数字）：多出的部分超过这一行的两倍，不算；短消息带上发言人仍然算。
		equal(h, len(labelsFor([]ElementBlock{labelLine(3, "29", 0.30)}, cell(17, "星期日,十一月 29,2026 not selected", 0.28))), 0, "calendar cell")
		equal(h, labelsFor([]ElementBlock{labelLine(4, "回家了", 0.30)}, cell(18, "小林说:回家了", 0.28))[4].ID, int64(18), "short message")
		// 没有位置的行与元素对不上。
		unplaced := ElementBlock{ID: 2, Text: "周五晚上六点见"}
		equal(h, len(labelsFor([]ElementBlock{unplaced}, cell(16, "小林说:周五晚上六点见", 0.28))), 0, "unplaced line")
	}},
	{"comparisonIgnoresWhitespaceCaseAndWidthAndTiesAreDeterministic", func(h *harness) {
		lines := []ElementBlock{labelLine(1, "ＯＫ 明天见", 0.30)}
		// 同一格常常同时是单元格和按钮，文字与范围都一样：取标识小的。
		found := labelsFor(lines,
			labelElement(21, "Lin , ok明天见 , 18:30", "AXButton", 0.28, 0.06),
			labelElement(20, "Lin , ok明天见 , 18:30", "AXGroup", 0.28, 0.06),
		)
		equal(h, found[1].ID, int64(20), "tie")
		// 范围更小的优先。
		nested := labelsFor(lines,
			labelElement(30, "Lin , ok明天见 , 18:30", "AXCell", 0.26, 0.10),
			labelElement(31, "Lin: ok明天见", "AXCell", 0.29, 0.04),
		)
		equal(h, nested[1].ID, int64(31), "nested")
		equal(h, len(ElementLabels(lines, []ElementBlock{cell(40, "Lin , ok明天见 , 18:30", 0.28)}, 0, LabelMaxHeightMultiple)), 0, "disabled")
	}},
	// 有辅助功能文字时摘录带发言人，引用的是那个辅助功能内容块；切分与新增内容的计数不变。
	{"excerptsCarryTheSpeakerWhenTheElementSaysSo", func(h *harness) {
		store := conversationStore(personal, true)
		labelled := h.overview(store, 0, 120, Characters(1500), ownerPrincipal, nil)
		texts := excerptTexts(allExcerpts(labelled))
		h.expect(containsText(texts, "小林说:周五晚上六点在车站东口见，可以吗"), "speaker of the first message: %q", texts)
		h.expect(containsText(texts, "我说:可以的，我订好位子之后把地址发给你"), "speaker of the second message: %q", texts)
		h.expect(!containsText(texts, "周五晚上六点在车站东口见，可以吗"), "the bare line is replaced")
		// 摘录引用的是带发言人的那个块：模型据此引用证据、读取它所在的感知数据。
		for _, excerpt := range allExcerpts(labelled) {
			if !strings.HasPrefix(excerpt.Text, "小林说:周五") {
				continue
			}
			_, _, ax, ok := store.observation(excerpt.ObservationID, ownerPrincipal)
			found := false
			for _, block := range ax {
				found = found || (block.ID == excerpt.BlockID && sv(block.Role) == "AXCell")
			}
			h.expect(ok && found, "the excerpt refers to the accessibility block")
		}

		plain := h.overview(store, 0, 120, Characters(1500), ownerPrincipal, &paramOverrides{LabelExtraScalars: ptr(0)})
		h.expect(containsText(excerptTexts(allExcerpts(plain)), "周五晚上六点在车站东口见，可以吗"), "bare line without labels")
		equal(h, len(plain.Segments), len(labelled.Segments), "segments")
		for i := range plain.Segments {
			equal(h, plain.Segments[i].NewBlockCount, labelled.Segments[i].NewBlockCount, "newBlockCount")
			equal(h, plain.Segments[i].ObservationIDs, labelled.Segments[i].ObservationIDs, "observationIds")
		}
	}},
	// 没有读到辅助功能内容的窗口，概览与之前完全相同。
	{"windowsWithoutAccessibilityTextAreUnchanged", func(h *harness) {
		store := conversationStore(personal, false)
		with := h.overview(store, 0, 120, Characters(1500), ownerPrincipal, nil)
		without := h.overview(store, 0, 120, Characters(1500), ownerPrincipal, &paramOverrides{LabelExtraScalars: ptr(0)})
		h.expect(reflect.DeepEqual(with, without), "overviews differ")
	}},
	// 标签受它自己的隐私等级约束：看不到那个辅助功能块的主体，得到的是它看得到的识别行，不是标签。
	{"aLabelTheReaderCannotSeeIsNotShown", func(h *harness) {
		store := conversationStore(sensitive, true)
		owner := h.overview(store, 0, 120, Characters(1500), ownerPrincipal, nil)
		h.expect(strings.Contains(owner.Render(time.UTC), "小林说:"), "owner sees the label")
		external := h.overview(store, 0, 120, Characters(1500), cloudPrincipal, nil)
		h.expect(!strings.Contains(external.Render(time.UTC), "小林说:"), "label leaked")
		h.expect(containsText(excerptTexts(allExcerpts(external)), "周五晚上六点在车站东口见，可以吗"), "external reader gets the bare line")
	}},
	// 标签比识别行长，开销按标签算：任何预算下都不超。
	{"labelsAreChargedToTheBudget", func(h *harness) {
		store := newStore()
		for t := 0.0; t < 120; t += 10 {
			messages := make([]chatMessage, 8)
			for index := range messages {
				messages[index] = chatMessage{"项目组的小林", fmt.Sprintf("第 %d 轮第 %d 条：明天下午 3 点前把评审意见发到群里", int(t), index)}
			}
			store.write(chatCapture(t, messages, personal, true))
		}
		for _, budget := range []Budget{Characters(800), Characters(1500), Characters(6000), Tokens(400), Tokens(1500)} {
			result := h.overview(store, 0, 120, budget, ownerPrincipal, nil)
			h.expect(budget.Cost(result.Render(time.UTC)) <= budget.Limit, "%v: over budget", budget)
			h.expect(anyExcerpt(allExcerpts(result), hasPrefix("项目组的小林说:")), "%v: no labelled excerpt", budget)
		}
	}},
}

func TestOverviewTransient(t *testing.T) { runPorted(t, "OverviewTransientTests", transientTests, nil) }
func TestOverviewWindow(t *testing.T)    { runPorted(t, "OverviewWindowTests", windowTests, nil) }
func TestOverviewElementLabel(t *testing.T) {
	runPorted(t, "OverviewElementLabelTests", elementLabelTests, nil)
}
