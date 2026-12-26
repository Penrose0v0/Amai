package overview

import (
	"fmt"
	"math"
	"math/rand/v2"
	"slices"
	"strings"
	"testing"
)

// 向量的输入：移植过来的 44 个测试里构造的每一种情形、手写的补充情形、固定种子随机生成的时间线，
// 以及各个基础函数（指纹、线索、截断、开销、规范化、时间与时长的写法、草稿与标签）的输入。
// 全部是合成数据；同样的代码永远生成同样的输入（随机数用固定种子的 PCG）。

var timeZonePool = []string{
	"UTC", "Asia/Shanghai", "Asia/Tokyo", "Asia/Kolkata", "Asia/Kathmandu", "America/New_York", "America/Los_Angeles",
	"America/St_Johns", "Europe/London", "Europe/Berlin", "Australia/Lord_Howe", "Australia/Adelaide", "Pacific/Chatham",
	"Pacific/Kiritimati", "Pacific/Pago_Pago", "America/Sao_Paulo", "Africa/Casablanca",
}

// ---- 手写的补充情形 ----

func (h *harness) with(vc func(*buildCase), src *Source, from, to float64, budget Budget, filtered bool, overrides *paramOverrides) *Overview {
	h.count++
	c := buildCase{
		Name: fmt.Sprintf("%s/%d", h.name, h.count), From: from, To: to,
		Budget: caseBudget{unitName(budget.Unit), budget.Limit}, Filtered: filtered, Parameters: overrides, TimeZones: defaultTimeZones,
	}
	if vc != nil {
		vc(&c)
	}
	if h.corpus != nil {
		c.Source = h.corpus.addSource(h.name, src)
		h.corpus.addCase(c)
	}
	_, overview := runCase(src, &c)
	return overview
}

func zones(names ...string) func(*buildCase) {
	return func(c *buildCase) { c.TimeZones = names }
}

var trickyLines = []string{
	"中文、English と 日本語 が混ざった一行：会议改到周五下午 3 点，please confirm by Thursday",
	"emoji 👩\u200d👩\u200d👧 family 👍🏻 flags 🇯🇵🇺🇸 keycap 1\ufe0f\u20e3 and party 🎉🎉🎉 明天见？",
	"combining: e\u0301tude, a\u0308\u0323, 각, क\u094dष, q\u0301\u0302 — İstanbul ﬁnal ＡＢＣ ｶﾞ",
	strings.Repeat("长", 64),
	strings.Repeat("长", 65),
	strings.Repeat("ab ", 21) + "x",
	strings.Repeat("超长的一行文字，没有任何换行，", 40),
	strings.Repeat("👩\u200d👩\u200d👧", 12),
	strings.Repeat("x", 62) + "👍🏻尾巴",
	strings.Repeat("字", 62) + "e\u0301e\u0301e\u0301",
	"带\t制表符、\r\n回车换行、\u2028行分隔、\u0085下一行、\u007f删除符的一行",
	"短",
	"OK",
	"a b",
	"\u3000全角空格\u3000与 \u00a0 不换行空格 ",
	"𠮷野家で牛丼を食べる（来週木曜 19時から）",
	"Reminder: Q4 expense reports due Fri, Dec 4, 5:00 PM",
	"let x = value?.count ?? 0 // version 0.33 build 12",
	"第 5 点：把候选按权重排序",
	"请在 12 月 4 日 17:00 前提交报销单",
}

func surfaceWithLines(id, scope, app, title string, focused bool, lines []string) surfaceWrite {
	surface := surfaceWrite{
		id: id, scope: scope, app: sp(app), bundle: sp("com.example." + app), title: sp(title),
		appLevel: personal, titleLevel: personal, focused: focused,
	}
	for index, line := range lines {
		y := 0.04 * float64(index)
		surface.blocks = append(surface.blocks, blockWrite{text: line, box: &Box{X: 0.2, Y: y, Width: 0.5, Height: 0.02}, level: personal})
	}
	return surface
}

var extraScenarios = []portedTest{
	// 多窗口多屏：每次采集有一个有焦点的窗口、同屏与副屏上没有焦点的窗口、两块显示器各自的整屏面。
	{"multipleWindowsAndDisplays", func(h *harness) {
		store := newStore()
		for index := 0; index < 60; index++ {
			t := float64(index) * 7
			focus := []string{"Editor", "Browser", "Chat"}[(index/9)%3]
			var surfaces []surfaceWrite
			for _, app := range []string{"Editor", "Browser", "Chat", "Music", "Mail"} {
				lines := []string{
					fmt.Sprintf("%s 里一直都在的一行标题文字", app),
					fmt.Sprintf("%s 第 %d 阶段的内容：这一行每隔一阵换一次", app, index/(3+len(app)%4)),
				}
				if app == "Chat" && index >= 30 {
					lines = append(lines, "王芳 明天上午 10 点前把评审意见发我，可以吗？")
				}
				if app == "Mail" && index%20 == 19 {
					lines = append(lines, fmt.Sprintf("新邮件 %d：Reminder, report due Fri, Dec 4", index))
				}
				surfaces = append(surfaces, surfaceWithLines(fmt.Sprintf("%s-%d", strings.ToLower(app), index), "window", app, app+" 的窗口", app == focus, lines))
			}
			surfaces = append(surfaces,
				surfaceWithLines(fmt.Sprintf("display1-%d", index), "display", "Display", "主屏", true, []string{"主屏上的全部文字"}),
				surfaceWithLines(fmt.Sprintf("display2-%d", index), "display", "Display", "副屏", false, []string{"副屏上的全部文字"}),
			)
			store.write(captureWrite{time: at(t), idle: ptr(1.0), surfaces: surfaces})
		}
		for _, budget := range []Budget{Characters(800), Characters(2000), Characters(6000), Tokens(500), Tokens(3000)} {
			result := h.overview(store, 0, 420, budget, ownerPrincipal, nil)
			h.expect(budget.Cost(result.Render(nil)) <= budget.Limit, "%v: over budget", budget)
		}
		h.overview(store, 0, 420, Characters(3000), ownerPrincipal, &paramOverrides{BackgroundShare: ptr(0.0)})
		h.overview(store, 0, 420, Characters(3000), ownerPrincipal, &paramOverrides{BackgroundShare: ptr(0.5)})
		h.overview(store, 0, 420, Characters(3000), ownerPrincipal, &paramOverrides{MaxContextsShown: ptr(1)})
	}},
	// 同一个窗口里内容集合的相似度：恰好等于阈值（0.25）不切，低于阈值（0.2）切开。
	{"similarityAtTheThreshold", func(h *harness) {
		line := func(name string) string { return name + "：这是用来计算相似度的一行足够长的文字" }
		screens := [][]string{
			{line("甲"), line("乙"), line("丙"), line("丁"), line("戊")},
			{line("甲"), line("乙"), line("己"), line("庚"), line("辛")}, // 与上一屏共 2 行，并集 8：0.25
			{line("甲"), line("壬"), line("癸")},                       // 与上一屏共 1 行，并集 7
			{line("甲"), line("子"), line("丑")},                       // 共 1 行，并集 5：0.2
		}
		store := newStore()
		for index := 0; index < 40; index++ {
			shot(float64(index)*10, strings.Join(screens[index/10], "\n")).write(store)
		}
		result := h.overview(store, 0, 400, Tokens(4000), ownerPrincipal, nil)
		equal(h, result.Statistics.ContentSegmentCount, 3, "atoms")
		h.overview(store, 0, 400, Tokens(4000), ownerPrincipal, &paramOverrides{SimilarityCut: ptr(0.26)})
		h.overview(store, 0, 400, Tokens(4000), ownerPrincipal, &paramOverrides{SimilarityCut: ptr(0.0)})
		h.overview(store, 0, 400, Tokens(4000), ownerPrincipal, &paramOverrides{SimilarityCut: ptr(1.0), MergeFloor: ptr(0.0)})
	}},
	// 并列：停留时长相同的窗口、长度与得分相同的行、权重相同的段、代价相同的边界——都取最靠前的。
	{"ties", func(h *harness) {
		store := newStore()
		for index := 0; index < 48; index++ {
			app := []string{"甲应用", "乙应用", "丙应用", "丁应用"}[index%4]
			lines := make([]string, 6)
			for i := range lines {
				lines[i] = fmt.Sprintf("%s第%02d屏第%d行同样长度的文字内容", app, index/4, i)
			}
			shot(float64(index)*10, strings.Join(lines, "\n")).in(app, "窗口").write(store)
		}
		for index := 0; index < 24; index++ {
			lines := make([]string, 4)
			for i := range lines {
				lines[i] = fmt.Sprintf("第%d段第%d行：完全对称的两个段落", index/12, i)
			}
			shot(1000+float64(index/12)*500+float64(index%12)*10, strings.Join(lines, "\n")).in("对称", "窗口").write(store)
		}
		for _, budget := range []Budget{Characters(800), Characters(1200), Characters(2500), Characters(8000), Tokens(600)} {
			h.overview(store, 0, 2000, budget, ownerPrincipal, nil)
			h.overview(store, 0, 2000, budget, ownerPrincipal, &paramOverrides{ExcerptPerContext: ptr(false)})
		}
		h.overview(store, 0, 2000, Characters(4000), ownerPrincipal, &paramOverrides{CueBonus: ptr(0), ScoreCap: ptr(8)})
		h.overview(store, 0, 2000, Characters(4000), ownerPrincipal, &paramOverrides{ReferenceEvery: ptr(1), MinReferenceGain: ptr(1), MaxObservationRefs: ptr(3)})
		h.overview(store, 0, 2000, Characters(4000), ownerPrincipal, &paramOverrides{ReferencePerContext: ptr(false), ReferenceEvery: ptr(3)})
	}},
	// 中日英混排、emoji、组合字符、超长行、需要截断的块、控制字符。
	{"mixedScriptsAndClipping", func(h *harness) {
		store := newStore()
		for index := 0; index < 30; index++ {
			var lines []string
			for i := 0; i < 7; i++ {
				lines = append(lines, trickyLines[(index*3+i)%len(trickyLines)])
			}
			lines = append(lines, fmt.Sprintf("第 %d 屏 👩\u200d👩\u200d👧 %s", index, strings.Repeat("é", index*5)))
			title := trickyLines[index%len(trickyLines)]
			store.write(captureWrite{time: at(float64(index) * 11), idle: ptr(0.0), surfaces: []surfaceWrite{
				surfaceWithLines(fmt.Sprintf("o-%d", index), "window", []string{"備忘録📝", "Ｅｄｉｔｏｒ\u3000全角", strings.Repeat("很长的应用名", 9)}[(index/4)%3], title, true, lines),
			}})
		}
		for _, budget := range []Budget{Characters(800), Characters(2000), Characters(20_000), Tokens(400), Tokens(2000), Tokens(20_000)} {
			result := h.overview(store, 0, 400, budget, ownerPrincipal, nil)
			h.expect(budget.Cost(result.Render(nil)) <= budget.Limit, "%v: over budget", budget)
		}
		h.overview(store, 0, 400, Characters(5000), ownerPrincipal, &paramOverrides{MaxLineScalars: ptr(10)})
		h.overview(store, 0, 400, Characters(5000), ownerPrincipal, &paramOverrides{MaxLineScalars: ptr(200)})
		h.overview(store, 0, 400, Characters(5000), ownerPrincipal, &paramOverrides{MaxLineScalars: ptr(1)})
	}},
	// 极小与极大的预算（绕过下限）。
	{"extremeBudgets", func(h *harness) {
		store := busy()
		for _, limit := range []int{0, 1, 60, 150, 260, 400, 799, 1_000_000} {
			h.overview(store, 0, 360, Budget{Limit: limit, Unit: UnitCharacters}, ownerPrincipal, nil)
		}
		for _, limit := range []int{0, 1, 40, 120, 399, 1_000_000} {
			h.overview(store, 0, 360, Budget{Limit: limit, Unit: UnitEstimatedTokens}, ownerPrincipal, nil)
		}
	}},
	// 参数逐项改动：同一份数据上每次只动一个参数。
	{"parameterVariations", func(h *harness) {
		store := busy()
		variations := []*paramOverrides{
			{IdleSeconds: ptr(0.0)}, {MaxCaptureGap: ptr(5.0)}, {MaxCaptureGap: ptr(9.0)}, {MergeFloor: ptr(0.0)}, {MergeFloor: ptr(900.0)},
			{HeaderShare: ptr(0.05)}, {HeaderShare: ptr(0.95)}, {MaxContextsShown: ptr(0)}, {MaxContextsShown: ptr(10)}, {MaxAppsShown: ptr(1)},
			{MaxAppsShown: ptr(0)}, {ScoreCap: ptr(4)}, {ScoreCap: ptr(500)}, {WeightExponent: ptr(1.0)}, {WeightExponent: ptr(0.0)},
			{ReferenceEvery: ptr(1)}, {ReferenceEvery: ptr(5)}, {MinReferenceGain: ptr(0)}, {MinReferenceGain: ptr(50)}, {MaxObservationRefs: ptr(1)},
			{MaxObservationRefs: ptr(0)}, {MinWindowSeconds: ptr(0.0)}, {MinWindowSeconds: ptr(100.0)}, {CueBonus: ptr(1000)},
			{ExcerptPerContext: ptr(false), ReferencePerContext: ptr(false)}, {SimilarityCut: ptr(0.9)},
		}
		for index, overrides := range variations {
			if index%2 == 0 {
				h.overview(store, 0, 900, Characters(2000), ownerPrincipal, overrides)
			} else {
				h.overview(store, 0, 900, Tokens(600), ownerPrincipal, overrides)
			}
		}
	}},
	// 时区：半小时与 45 分钟的偏移、夏令时切换日（含 30 分钟的夏令时）、跨午夜、超过一天的范围、国际日期变更线两侧。
	{"timeZonesAndMidnight", func(h *harness) {
		all := zones(timeZonePool...)
		// 2026-03-08 07:00 UTC：纽约进入夏令时（02:00 → 03:00）。2026-11-01 06:00 UTC：退出（02:00 → 01:00）。
		// 2026-10-03 15:30 UTC：豪勋爵岛进入夏令时（+10:30 → +11:00）。2026-03-29 01:00 UTC：伦敦与柏林进入夏令时。
		for _, start := range []float64{1772952000, 1793511000, 1791041400, 1774744200, 1792378800 + 20*3600 + 1800} {
			store := newStore()
			for index := 0; index < 80; index++ {
				t := start + float64(index)*90 - baseTime
				shot(t, page(fmt.Sprintf("时区第 %d 部分", index/16), 5)).in([]string{"Safari", "Xcode"}[(index/16)%2], "文档").write(store)
			}
			src := store.source(start-600, start+8000, ownerPrincipal)
			few := zones("America/New_York", "Australia/Lord_Howe", "Asia/Kathmandu")
			h.with(all, &src, start-600, start+8000, Characters(1500), false, nil)
			h.with(few, &src, start-600, start+8000, Tokens(600), true, nil)
			// 范围恰好一天（不带日期）、比一天多半秒（带日期）、好几天。
			h.with(few, &src, start-600, start-600+86_400, Characters(1500), false, nil)
			h.with(few, &src, start-600, start-600+86_400.5, Characters(1500), false, nil)
			h.with(all, &src, start-200_000, start+300_000, Characters(1500), false, nil)
		}
	}},
	// 2001 年之前、1970 年之前与带小数的时间：Swift 的 `Date` 以 2001 年为参照，换算会丢掉末尾几位。
	{"oldAndFractionalTimes", func(h *harness) {
		for _, start := range []float64{1_000_000_000.125, 946_684_800.3, 86_400.7, 0.1, -1_000_000.3, 4_102_444_800.9} {
			src := Source{UnclassifiedVisible: true}
			content := int64(1)
			context := int64(1)
			src.Contexts = []SourceContext{{ID: 1, AppName: sp("Notes"), WindowTitle: sp("旧时间"), AppVisible: true, TitleVisible: true}}
			src.Contents = []SourceContent{{ID: 1, Blocks: []int64{1, 2}}}
			src.Blocks = []SourceBlock{{ID: 1, Text: "很久以前的一行足够长的文字"}, {ID: 2, Text: "带小数的时间戳上的另一行文字"}}
			for index := 0; index < 30; index++ {
				third := float64(index) * 7.3
				src.Captures = append(src.Captures, SourceCapture{
					Time: start + float64(third), Primary: &SourceSurface{Observation: fmt.Sprintf("old-%d", index), Context: &context, Content: &content},
				})
			}
			h.with(zones("UTC", "Asia/Tokyo", "Asia/Kolkata"), &src, start-0.4, start+400.6, Characters(1000), false, nil)
			h.with(zones("UTC", "Asia/Tokyo", "Asia/Kolkata"), &src, start-90_000.4, start+400.6, Characters(1000), false, nil)
		}
	}},
	// 短标识、取不回文字的块、输入框里的草稿（由几何判定）。
	{"labelsMissingTextsAndDrafts", func(h *harness) {
		store := newStore()
		for index := 0; index < 20; index++ {
			surface := surfaceWrite{
				id: fmt.Sprintf("0195f3a2-7c%02d-7b1e-9d44-chat", index), scope: "window", app: sp("Chat"), bundle: sp("com.example.chat"), title: sp("张伟"),
				appLevel: personal, titleLevel: personal, focused: true,
			}
			texts := []string{
				fmt.Sprintf("张伟：第 %d 条消息，周五下午 3 点开评审", index/4),
				"这是一行足够长的普通正文，介绍这个项目的背景和来历",
				fmt.Sprintf("好的，我明天上午 10 点前把海报发给你 %d", index/5),
			}
			for i, text := range texts {
				y := 0.1 + float64(0.3*float64(i))
				surface.blocks = append(surface.blocks, blockWrite{text: text, box: &Box{X: 0.3, Y: y, Width: 0.4, Height: 0.02}, level: personal})
			}
			surface.ax = []blockWrite{
				{text: "消息列表", box: &Box{X: 0.2, Y: 0, Width: 0.8, Height: 0.6}, level: personal, role: "AXTable"},
				{text: "张伟说:" + texts[0], box: &Box{X: 0.25, Y: 0.08, Width: 0.6, Height: 0.06}, level: personal, role: "AXCell"},
				// 输入框：第三行落在里面，是草稿。
				{text: texts[2], box: &Box{X: 0.25, Y: 0.66, Width: 0.6, Height: 0.1}, level: personal, role: "AXTextArea"},
				// 编辑区（高度超过窗口的 35%）不是输入框。
				{text: "大块的编辑区", box: &Box{X: 0.25, Y: 0.2, Width: 0.6, Height: 0.36}, level: personal, role: "AXTextArea"},
			}
			store.write(captureWrite{time: at(float64(index) * 10), idle: ptr(1.0), surfaces: []surfaceWrite{surface}})
		}
		src := store.source(at(0), at(300), ownerPrincipal)
		short := func(c *buildCase) { c.LabelScalars = 8 }
		result := h.with(short, &src, at(0), at(300), Characters(1500), false, nil)
		text := result.Render(nil)
		h.expect(strings.Contains(text, "〔输入框〕好的，我明天上午 10 点前把海报发给你"), "draft mark:\n%s", text)
		h.expect(strings.Contains(text, " 张伟说:张伟：第 0 条消息"), "label:\n%s", text)
		h.expect(strings.Contains(text, "观测 o:0195f3a2\n"), "short identifier:\n%s", text)
		h.with(func(c *buildCase) { c.LabelScalars = 1 }, &src, at(0), at(300), Tokens(500), false, nil)
		var ids []int64
		for _, e := range allExcerpts(result) {
			ids = append(ids, e.BlockID)
		}
		h.with(func(c *buildCase) { c.DropTexts = ids[:len(ids)/2] }, &src, at(0), at(300), Characters(1500), false, nil)
		h.with(func(c *buildCase) { c.DropTexts = ids }, &src, at(0), at(300), Characters(1500), true, nil)
	}},
}

// ---- 随机时间线 ----

var fragments = [][]string{
	{"会议改到", "周五下午", " 3 点", "记得带", "原型", "请", "截止", "之前", "报销单", "明天", "上午 10 点前", "海报", "发给我", "评审", "预算表",
		"第 5 点", "三天前", "可以吗？", "的", "了", "月底前", "12 月 4 日", "周三前", "下周二", "麻烦", "别忘", "答应", "我们讨论过", "这个方案", "细节"},
	{"deadline", "due ", " by ", "Friday", "tomorrow", "please", "send", "the", "report", "Dec 4", "3pm", "5:00 PM", "can you", "version 0.33",
		"value?.count ?? 0", "review", "meeting", "I'll", "next week", " ", "RSVP", "May 5", "a/b/c", "12/1", "15:00", "b12", "Q4", "?", "? ", "Will send"},
	{"来週", "木曜", "19時", "から", "渋谷で", "お願い", "します", "まで", "締め切り", "リマインド", "参加", "です", "明後日", "午前", "忘れず", "に"},
	{"👩\u200d👩\u200d👧", "👍🏻", "🇯🇵", "é", "e\u0301", "ｶﾞ", "ﬁ", "İ", "ß", "①", "Ⅻ", "\t", "\r\n", "\u2028", "\u0085", "\u3000", "\u00a0", "…", "𠮷", "🎉",
		"1\ufe0f\u20e3", "क\u094dष", "한글", "ᄀ", "\n", "ς", "Σ", "ǅ", "\u200d", "\ufe0f", "\u0301", "ﾟ", "㍿", "½"},
}

func randomLine(r *rand.Rand) string {
	var b strings.Builder
	switch r.IntN(12) {
	case 0: // 很短
		for i := 1 + r.IntN(3); i > 0; i-- {
			b.WriteRune([]rune("好OK嗯a1？")[r.IntN(7)])
		}
		return b.String()
	case 1: // 很长
		for i := 20 + r.IntN(40); i > 0; i-- {
			pool := fragments[r.IntN(len(fragments))]
			b.WriteString(pool[r.IntN(len(pool))])
		}
		return b.String()
	}
	weights := []int{0, 0, 0, 0, 0, 1, 1, 1, 2, 2, 3}
	for i := 2 + r.IntN(7); i > 0; i-- {
		pool := fragments[weights[r.IntN(len(weights))]]
		b.WriteString(pool[r.IntN(len(pool))])
		if r.IntN(4) == 0 {
			b.WriteByte(' ')
		}
		if r.IntN(9) == 0 {
			fmt.Fprintf(&b, "%d", r.IntN(2000))
		}
	}
	return b.String()
}

func randomLevel(r *rand.Rand) int {
	switch n := r.IntN(20); {
	case n < 13:
		return personal
	case n < 15:
		return shareable
	case n < 17:
		return sensitive
	case n < 18:
		return restricted
	case n < 19:
		return unclassified
	default:
		return cloudProhibited
	}
}

type randomWindow struct {
	app, title           *string
	bundle               *string
	appLevel, titleLevel int
	lines                []string
	levels               []int
	chatLike             bool
}

// randomStore 生成一段随机的采集：窗口来回切换、滚动与整屏更替、空档、空闲、隐私跳过、后台窗口、辅助功能内容、各种隐私等级。
func randomStore(r *rand.Rand, size int, start float64) (store *fakeStore, from, to float64) {
	store = newStore()
	apps := []string{"Safari", "Xcode", "微信", "備忘録", "Terminal", "Mail", "一个名字特别特别长的应用程序用来测试截断是否生效"}
	windows := make([]*randomWindow, 1+r.IntN(6))
	for i := range windows {
		w := &randomWindow{appLevel: randomLevel(r), titleLevel: randomLevel(r), chatLike: r.IntN(3) == 0}
		if r.IntN(15) != 0 {
			app := apps[r.IntN(len(apps))]
			w.app = &app
			if r.IntN(8) != 0 {
				w.bundle = sp("com.example." + app)
			}
		}
		if r.IntN(6) != 0 {
			w.title = sp(randomLine(r))
		}
		windows[i] = w
	}
	refresh := func(w *randomWindow) {
		switch n := r.IntN(20); {
		case n < 9 && len(w.lines) > 0: // 画面不变
		case n < 15 && len(w.lines) > 0: // 滚动
			drop := min(1+r.IntN(3), len(w.lines))
			w.lines, w.levels = w.lines[drop:], w.levels[drop:]
			for i := 1 + r.IntN(3); i > 0; i-- {
				w.lines, w.levels = append(w.lines, randomLine(r)), append(w.levels, randomLevel(r))
			}
		case n < 17 && len(w.lines) > 0: // 改一行
			index := r.IntN(len(w.lines))
			w.lines = append([]string(nil), w.lines...)
			w.lines[index] = randomLine(r)
		case n < 18: // 清空
			w.lines, w.levels = nil, nil
		default: // 整屏更替
			w.lines, w.levels = nil, nil
			for i := r.IntN(14); i > 0; i-- {
				w.lines, w.levels = append(w.lines, randomLine(r)), append(w.levels, randomLevel(r))
			}
		}
	}
	surface := func(w *randomWindow, id string, focused bool) surfaceWrite {
		s := surfaceWrite{id: id, scope: "window", app: w.app, bundle: w.bundle, title: w.title, appLevel: w.appLevel, titleLevel: w.titleLevel, focused: focused}
		if r.IntN(10) == 0 {
			s.scope = "display"
		}
		for index, line := range w.lines {
			y := 0.05 + float64(0.06*float64(index))
			s.blocks = append(s.blocks, blockWrite{text: line, box: &Box{X: 0.4, Y: y, Width: 0.3, Height: 0.02}, level: w.levels[index]})
		}
		if w.chatLike && len(w.lines) > 0 {
			s.ax = []blockWrite{{text: "列表", box: &Box{X: 0.2, Y: 0, Width: 0.8, Height: 0.9}, level: personal, role: "AXTable"}}
			for index, line := range w.lines {
				y := 0.03 + float64(0.06*float64(index))
				switch r.IntN(6) {
				case 0, 1, 2:
					s.ax = append(s.ax, blockWrite{text: "小林说:" + line, box: &Box{X: 0.3, Y: y, Width: 0.6, Height: 0.06}, level: randomLevel(r), role: "AXCell"})
				case 3:
					s.ax = append(s.ax, blockWrite{text: strings.ToUpper(line) + " , 18:30", box: &Box{X: 0.3, Y: y, Width: 0.6, Height: 0.05}, level: personal, role: "AXButton"})
				case 4:
					if index == len(w.lines)-1 {
						s.ax = append(s.ax, blockWrite{text: line, box: &Box{X: 0.3, Y: y, Width: 0.6, Height: 0.06}, level: personal, role: "AXTextArea"})
					}
				}
			}
		}
		return s
	}
	t := start
	current := 0
	idleLeft, skipLeft := 0, 0
	skipReason := ""
	for index := 0; index < size; index++ {
		switch n := r.IntN(100); {
		case n < 60:
			t += float64(1 + r.IntN(15))
		case n < 72:
			t += r.Float64() * 20
		case n < 75:
			t += 120
		case n < 77:
			t += 120.5
		case n < 86:
			t += float64(121 + r.IntN(800))
		case n < 88:
			t += float64(2000 + r.IntN(90_000))
		case n < 90:
			// 与上一次同一时刻
		default:
			t += 30
		}
		if index == 0 {
			from = t - []float64{0, 5, 121, 200}[r.IntN(4)]
		}
		c := captureWrite{time: t}
		if idleLeft > 0 {
			idleLeft--
			c.idle = ptr(60 + float64(r.IntN(500)))
		} else if r.IntN(25) == 0 {
			idleLeft = 1 + r.IntN(8)
			c.idle = ptr(60.0)
		} else if r.IntN(5) != 0 {
			c.idle = ptr([]float64{0, 2, 59.9, 30}[r.IntN(4)])
		}
		if skipLeft == 0 && r.IntN(30) == 0 {
			skipLeft = 1 + r.IntN(8)
			skipReason = []string{"secureInput", "excludedApp", "userPaused", "一个很长很长很长很长很长很长很长很长很长的跳过原因"}[r.IntN(4)]
		}
		if skipLeft > 0 {
			skipLeft--
			if r.IntN(6) == 0 {
				skipReason = []string{"secureInput", "excludedApp"}[r.IntN(2)]
			}
			c.skip = &skipReason
			store.write(c)
			continue
		}
		if r.IntN(6) == 0 {
			current = r.IntN(len(windows))
		}
		refresh(windows[current])
		if r.IntN(40) != 0 {
			c.surfaces = append(c.surfaces, surface(windows[current], fmt.Sprintf("obs-%04d-main", index), true))
			for other, w := range windows {
				if other == current || r.IntN(3) != 0 {
					continue
				}
				if r.IntN(4) == 0 {
					refresh(w)
				}
				c.surfaces = append(c.surfaces, surface(w, fmt.Sprintf("obs-%04d-side%d", index, other), false))
			}
		}
		store.write(c)
	}
	to = t + []float64{0.001, 5, 121, 500}[r.IntN(4)]
	return store, from, to
}

func randomOverrides(r *rand.Rand) *paramOverrides {
	if r.IntN(10) < 6 {
		return nil
	}
	o := &paramOverrides{}
	for i := 1 + r.IntN(3); i > 0; i-- {
		switch r.IntN(18) {
		case 0:
			o.IdleSeconds = ptr([]float64{30, 59.9, 600}[r.IntN(3)])
		case 1:
			o.MaxCaptureGap = ptr([]float64{10, 60, 119.5, 1000}[r.IntN(4)])
		case 2:
			o.SimilarityCut = ptr([]float64{0, 0.1, 0.5, 1}[r.IntN(4)])
		case 3:
			o.MergeFloor = ptr([]float64{0, 10, 300}[r.IntN(3)])
		case 4:
			o.HeaderShare = ptr([]float64{0.1, 0.25, 0.7, 1}[r.IntN(4)])
		case 5:
			o.MaxContextsShown = ptr(r.IntN(6))
		case 6:
			o.MaxAppsShown = ptr(r.IntN(8))
		case 7:
			o.MaxLineScalars = ptr([]int{8, 32, 100, 300}[r.IntN(4)])
		case 8:
			o.ScoreCap = ptr([]int{4, 16, 64, 200}[r.IntN(4)])
		case 9:
			o.ReferenceEvery = ptr(1 + r.IntN(4))
		case 10:
			o.MinReferenceGain = ptr(r.IntN(8))
		case 11:
			o.MaxObservationRefs = ptr(r.IntN(14))
		case 12:
			o.ExcerptPerContext = ptr(false)
		case 13:
			o.MinWindowSeconds = ptr([]float64{0, 1, 30}[r.IntN(3)])
		case 14:
			o.CueBonus = ptr([]int{0, 8, 100}[r.IntN(3)])
		case 15:
			o.ReferencePerContext = ptr(false)
		case 16:
			o.BackgroundShare = ptr([]float64{0, 0.05, 0.5, 1}[r.IntN(4)])
		case 17:
			o.LabelExtraScalars = ptr([]int{0, 4, 60}[r.IntN(3)])
			o.LabelHeightMultiple = ptr([]float64{2, 6, 50}[r.IntN(3)])
		}
	}
	return o
}

func randomBudget(r *rand.Rand) Budget {
	if r.IntN(2) == 0 {
		limits := []int{800, 800, 1000, 1500, 2500, 4000, 6000, 300, 120}
		return Budget{Limit: limits[r.IntN(len(limits))] + r.IntN(50), Unit: UnitCharacters}
	}
	limits := []int{400, 400, 600, 1000, 2000, 3000, 150, 60}
	return Budget{Limit: limits[r.IntN(len(limits))] + r.IntN(30), Unit: UnitEstimatedTokens}
}

// mutate 把取数层给出的行改成不常见但合法的样子：没有上下文或内容的面、没有面的采集、带着面的跳过、乱序的行、缺掉的块。
func mutate(r *rand.Rand, src *Source) {
	for i := range src.Captures {
		c := &src.Captures[i]
		if c.Primary == nil || r.IntN(12) != 0 {
			continue
		}
		primary := *c.Primary
		c.Primary = &primary
		switch r.IntN(5) {
		case 0:
			c.Primary.Context = nil
		case 1:
			c.Primary.Content = nil
		case 2:
			c.Primary = nil
		case 3:
			c.SkipReason = sp("mutated")
		case 4:
			c.Primary.Content = ptr(int64(999_999))
		}
	}
	r.Shuffle(len(src.Contexts), func(i, j int) { src.Contexts[i], src.Contexts[j] = src.Contexts[j], src.Contexts[i] })
	r.Shuffle(len(src.Contents), func(i, j int) { src.Contents[i], src.Contents[j] = src.Contents[j], src.Contents[i] })
	if len(src.Blocks) > 3 {
		drop := r.IntN(len(src.Blocks))
		src.Blocks = append(append([]SourceBlock(nil), src.Blocks[:drop]...), src.Blocks[drop+1:]...)
		r.Shuffle(len(src.Blocks), func(i, j int) { src.Blocks[i], src.Blocks[j] = src.Blocks[j], src.Blocks[i] })
	}
}

// addRandomCases 往语料里加 count 条随机时间线（每条一到两个用例）。同样的种子永远得到同样的输入。
func addRandomCases(c *corpus, prefix string, seed uint64, count int, maxSize int) {
	r := rand.New(rand.NewPCG(seed, 0x9E3779B97F4A7C15))
	for index := 0; index < count; index++ {
		size := 1 + r.IntN(maxSize)
		if r.IntN(12) == 0 {
			size = r.IntN(3)
		}
		start := baseTime + float64(r.IntN(10_000_000))
		if r.IntN(5) == 0 {
			start += r.Float64()
		}
		store, from, to := randomStore(r, size, start)
		principal := []visibility{ownerPrincipal, ownerPrincipal, enginePrincipal, externalPrincipal(personal), externalPrincipal(sensitive)}[r.IntN(5)]
		src := store.source(from, to, principal)
		if r.IntN(8) == 0 {
			mutate(r, &src)
		}
		name := fmt.Sprintf("%s-%04d", prefix, index)
		sourceName := c.addSource(name, &src)
		texts := sourceTexts(&src)
		for variant := 0; variant < 1+r.IntN(2); variant++ {
			vc := buildCase{
				Name: fmt.Sprintf("%s/%d", name, variant+1), Source: sourceName, From: from, To: to,
				Filtered: principal.filtered(), Parameters: randomOverrides(r),
				TimeZones: []string{timeZonePool[r.IntN(len(timeZonePool))], timeZonePool[r.IntN(len(timeZonePool))]},
			}
			budget := randomBudget(r)
			vc.Budget = caseBudget{unitName(budget.Unit), budget.Limit}
			if vc.TimeZones[0] == vc.TimeZones[1] {
				vc.TimeZones = vc.TimeZones[:1]
			}
			if r.IntN(4) == 0 {
				vc.LabelScalars = 4 + r.IntN(12)
			}
			if r.IntN(6) == 0 {
				// 按标识的顺序抽：map 的遍历顺序不确定，不能让它决定用掉多少随机数。
				ids := make([]int64, 0, len(texts))
				for id := range texts {
					ids = append(ids, id)
				}
				slices.Sort(ids)
				for _, id := range ids {
					if r.IntN(3) == 0 {
						vc.DropTexts = append(vc.DropTexts, id)
					}
				}
			}
			c.addCase(vc)
		}
	}
}

// buildCorpus 是提交到 testdata/spec/overview 的全部构建用例。
func buildCorpus(t *testing.T) *corpus {
	c := newCorpus()
	runPorted(t, "OverviewSegmentationTests", segmentationTests, c)
	runPorted(t, "OverviewBudgetTests", budgetTests, c)
	runPorted(t, "OverviewAccessTests", accessTests, c)
	runPorted(t, "OverviewTransientTests", transientTests, c)
	runPorted(t, "OverviewWindowTests", windowTests, c)
	runPorted(t, "OverviewElementLabelTests", elementLabelTests, c)
	runPorted(t, "Extra", extraScenarios, c)
	addRandomCases(c, "random", 20261215, 600, 22)
	addRandomCases(c, "random-large", 7, 8, 350)
	return c
}

// ---- 基础函数的输入 ----

var primitiveSeeds = []string{
	"", "短", "exactly sixteen!", "中文四字", "abcdefgh", "12345678",
	"mixed 中英文 with\nnewline and\ttab " + strings.Repeat("x", 80),
	"emoji 👩\u200d👩\u200d👧 family and more text to pass the limit …………………………………………………………",
	"下周二（12/1）下午 3 点开设计评审", "Reminder: Q4 expense reports due Fri, Dec 4, 5:00 PM",
	"来週木曜（12/3）19時から渋谷で忘年会やります", "Can you send me the numbers by Thursday?", "请在周三前把海报发给我",
	"下周二（12/1）下午 3 点开评审，记得带原型", "张伟 明天上午 10 点前把海报 PDF 发我", "三天前我们讨论过这个方案的细节",
	"11月27日周五 14:05", "第 5 点：把候选按权重排序", "let x = value?.count ?? 0", "version 0.33 build 12", "这是一行普通的正文",
	"ＯＫ 明天见", "Lin , ok明天见 , 18:30", "Lin: ok明天见", "星期日,十一月 29,2026 not selected", "İstanbul", "ΟΔΟΣ ΌΣΟΣ", "ǅungla ǈ ǋ",
	"ﬁnal ﬃ ﬆ", "㍿ ㌔ ㍍ ½ ¼ ² ³ ™ ℡ № Å Ω K", "ｶﾞｷﾞｸﾞ ﾊﾟﾋﾟ", "ḱ q\u0301 a\u0308\u0323 a\u0323\u0308", "한글 한 ᄀ",
	"a\u00a0b\u2003c\u3000d\u200be\u2028f\u2029g\u0085h\u180ei\ufeffj\u202fk\u205fl\u1680m",
	"may 5", "may", "sep. 12", "dec4", "xdec 4", "mar 3rd is fine for everyone", "3pm", "3 pm ok for you all", "3pmx", "12am.", "tue 9a",
	"10 点前", "10点 前", "周三 前交给我们吧", "星期五前交作业本", "三前", "月底前请全部完成", "号前", "99 前要全部弄完",
	"a ? b : c", "is that ok? yes it is", "真的吗?好的好的好的", "what??", "ok ?", "?", "好的好的好的？", "a?.b?.c", "really?", "why?)",
	"第12点", "第 12 点", "第  12 点", "b12 月", "0.5 月", "123 月", "12 月", "12  月", "1/2/3", "1/x", "12:", "12:3", "x12:30", "é12:30 开会啦各位",
	"due", "due ", "overdue: now", " by ", "standby mode", "eod", "eodx", "please", "PLEASE REMIND ME", "i'll", "I’LL", "rsvp", "参加者一覧表",
	"next week", "next  week", "nextweek", "march", "marching band", "april", "august", "may", "june", "sunday", "sundays are fun",
	"截止", "截止日期是下周", "之前说过的事情", "请", "请请请请请", "记得带伞出门哦", "能不能", "可以吗", "まで", "お願いします", "締め切りは明日です",
	"A", "Z", "[", "@", "a", "z", "{", "`", "0", "9", "/", ":", " ", "\x00", "\x1f", "\x7f", "\u0080", "\u2e7f", "⺀", "\uffff", "\U00010000", "\U0010ffff",
}

// primitiveInputs 是基础函数的输入：测试里的字符串、线索关键词的片段拼接、随机混排、Unicode 标量的抽样。
func primitiveInputs(c *corpus) []string {
	seen := map[string]bool{}
	var out []string
	add := func(text string) {
		if !seen[text] {
			seen[text] = true
			out = append(out, text)
		}
	}
	for _, text := range primitiveSeeds {
		add(text)
	}
	for _, text := range trickyLines {
		add(text)
	}
	// 用例里出现的内容块文字，每 23 条取 1 条。
	count := 0
	for _, named := range c.sources {
		for _, block := range named.Source.Blocks {
			if count++; count%23 == 0 {
				add(block.Text)
			}
		}
	}
	r := rand.New(rand.NewPCG(21, 21))
	for i := 0; i < 2500; i++ {
		add(randomLine(r))
	}
	// 线索规则的片段拼接：数字、单位、"前"、"第"、问号、月份缩写、am / pm 之类挨在一起的各种排列。
	pieces := []string{"1", "12", "123", "3", " ", " ", "月", "日", "号", "点", "時", "时", "前", "第", "周", "期", "三", "六", "七", "末", "底", "/", ":",
		".", "a", "p", "m", "am", "pm", "dec", "may", "jan.", "sep", "?", "？", "x", "é", "好", "的", "by", "due", "请", "ok", "B", "Dec", "，", "(", ")"}
	for i := 0; i < 4000; i++ {
		var b strings.Builder
		for n := 1 + r.IntN(9); n > 0; n-- {
			b.WriteString(pieces[r.IntN(len(pieces))])
		}
		add(b.String())
	}
	// Unicode 标量的抽样（每 211 个取 1 个，外加前 0x3100 个里每 7 个取 1 个）：
	// 四个连着再加全角问号，线索分是否为 1 取决于它是不是字母（Alphabetic）；夹在 A 与 b 之间，看规范化与大小写。
	for value := rune(0); value <= 0x10FFFF; value++ {
		if value >= 0xD800 && value <= 0xDFFF {
			continue
		}
		if value%211 != 0 && !(value < 0x3100 && value%7 == 0) {
			continue
		}
		add(scalarProbe(value))
	}
	return out
}

func scalarProbe(value rune) string {
	s := string(value)
	return s + s + s + s + "？A" + s + "b"
}

// timeInputs 是时间写法的输入：各时区里的随机时刻、夏令时切换前后、整天的边界。
func timeInputs() []timeInput {
	r := rand.New(rand.NewPCG(5, 5))
	var out []timeInput
	add := func(from, to float64, tz string) {
		out = append(out, timeInput{floatBits(from), floatBits(to), tz})
	}
	// 2026 年几次夏令时切换的时刻（UTC）：纽约 3 月 8 日 07:00 与 11 月 1 日 06:00，伦敦 3 月 29 日 01:00 与 10 月 25 日 01:00，
	// 豪勋爵岛 4 月 4 日 15:00 与 10 月 3 日 15:30，查塔姆 4 月 4 日 14:00 与 9 月 26 日 14:00，圣约翰斯 3 月 8 日 05:30。
	transitions := []float64{1772953200, 1793512800, 1774746000, 1792890000, 1775314800, 1791041400, 1775311200, 1790431200, 1772947800}
	for _, instant := range transitions {
		for _, tz := range timeZonePool {
			for _, delta := range []float64{-3600, -1, -0.5, 0, 0.5, 1, 59, 60, 3600} {
				add(instant+delta, instant+delta+float64(r.IntN(200_000)), tz)
			}
		}
	}
	for i := 0; i < 2000; i++ {
		// 1971 年到 2037 年。明确写成融合乘加：有的处理器上编译器会这样合并，有的不会，最后一位不同。
		from := math.FMA(r.Float64(), 2_082_758_400, 31_536_000)
		if r.IntN(3) == 0 {
			from = math.Floor(from)
		}
		span := []float64{1, 60, 3600, 86_399.5, 86_400, 86_400.5, 172_800, 2_000_000}[r.IntN(8)]
		add(from, from+span, timeZonePool[r.IntN(len(timeZonePool))])
	}
	// 1970 年之前、2001 年之前带小数、很远的将来：只用没有夏令时规则变动之忧的时区。
	for _, from := range []float64{0, -0.5, -1, -86_400, -86_400.5, -2_208_988_800, 978_307_199.999, 978_307_200, 0.1, 1e-7, 86_399.999999,
		4_102_444_800, 32_503_680_000, 253_402_300_799, -62_135_596_800, -62_167_219_200, -1e11} {
		for _, tz := range []string{"UTC", "Asia/Kolkata", "Asia/Tokyo"} {
			if tz != "UTC" && from < -86_400*365*20 {
				continue
			}
			add(from, from+90_000, tz)
			add(from, from+1.5, tz)
		}
	}
	return out
}

// durationInputs 是时长写法的输入（位模式）。
func durationInputs() []string {
	r := rand.New(rand.NewPCG(9, 9))
	values := []float64{0, 0.49, 0.5, 0.51, 1, 1.5, 2.5, 59, 59.49, 59.5, 59.99, 60, 60.5, 89, 89.5, 90, 119.5, 3569.4, 3569.5, 3570, 3599, 3599.5,
		3600, 3629.5, 3630, 5400, 86_399.5, 86_400, 359_999.5, 1e7, 1e12, -0.4, -0.5, -1, -29.5, -30, -31, -59.5, -60, -90, -3600, -1e7, 1e-300, math.Copysign(0, -1)}
	for i := 0; i < 3000; i++ {
		switch r.IntN(4) {
		case 0:
			values = append(values, r.Float64()*120)
		case 1:
			values = append(values, r.Float64()*8000)
		case 2:
			values = append(values, float64(r.IntN(400_000))+0.5)
		default:
			values = append(values, math.FMA(r.Float64(), 1e6, -1000))
		}
	}
	out := make([]string, len(values))
	for i, value := range values {
		out[i] = floatBits(value)
	}
	return out
}

// annotateInputs 是草稿与标签的输入：随机的行与界面元素，文字之间有各种关系（加前后缀、大小写与全半角、空白、组合字符），
// 位置与大小落在规则的边界附近。
func annotateInputs() []annotateInput {
	r := rand.New(rand.NewPCG(13, 13))
	roles := []string{"AXCell", "AXButton", "AXGroup", "AXStaticText", "AXTextArea", "AXTextField", "AXComboBox", "AXSearchField", "AXRow", "Custom"}
	prefixes := []string{"小林说:", "我说:", "Lin , ", "", "", "未读 ", "X", "\u0301", "👍🏻", "ﬁ", "İ"}
	suffixes := []string{"", "", " , 18:30", "，另外上次说的那份材料我已经整理好了，等见面的时候一并带给你", "\u0301", "\u200d", "\ufe0f", "🏻", " ", "x", "ᅡ", "\u094dष"}
	decorate := func(text string) string {
		switch r.IntN(8) {
		case 0:
			return strings.ToUpper(text)
		case 1:
			return strings.ReplaceAll(text, " ", "")
		case 2:
			return strings.ReplaceAll(text, " ", " \u3000")
		case 3:
			var b strings.Builder
			for _, c := range text {
				if c > 0x20 && c < 0x7F {
					c += 0xFEE0 // 全角
				}
				b.WriteRune(c)
			}
			return b.String()
		case 4:
			if runes := []rune(text); len(runes) > 2 {
				return string(runes[:len(runes)-1])
			}
		}
		return text
	}
	out := labelRuleInputs()
	for i := 0; i < 1500; i++ {
		in := annotateInput{Unit: []string{"characters", "estimatedTokens"}[r.IntN(2)], Ax: []ElementBlock{}}
		if r.IntN(6) == 0 {
			in.Parameters = &paramOverrides{
				LabelExtraScalars: ptr([]int{0, 3, 24, 80}[r.IntN(4)]), LabelHeightMultiple: ptr([]float64{1, 3, 6, 40}[r.IntN(4)]),
				MaxLineScalars: ptr([]int{12, 64}[r.IntN(2)]),
			}
		}
		id := int64(0)
		next := func() int64 { id++; return id }
		for line := r.IntN(6); line > 0; line-- {
			text := randomLine(r)
			height := []float64{0.02, 0.02, 0.03, 0.01, 0}[r.IntN(5)]
			box := &Box{X: 0.3 + float64(r.IntN(3))/10, Y: float64(r.IntN(16)) / 20, Width: 0.2, Height: height}
			block := ElementBlock{ID: next(), Text: text, Box: box}
			if r.IntN(15) == 0 {
				block.Box = nil
			}
			in.Text = append(in.Text, block)
			// 围着这一行的几个元素。
			for n := r.IntN(4); n > 0; n-- {
				role := roles[r.IntN(len(roles))]
				multiple := []float64{1, 3, 6, 6.5, 0.5, 20}[r.IntN(6)]
				elementHeight := float64(height * multiple)
				offset := float64(elementHeight * []float64{0.5, 0.25, 0, 1, -0.2}[r.IntN(5)])
				frame := &Box{X: box.X - 0.1, Y: box.Y + height/2 - offset, Width: []float64{0.4, 0.2, 0.1}[r.IntN(3)], Height: elementHeight}
				element := ElementBlock{ID: next(), Text: prefixes[r.IntN(len(prefixes))] + decorate(text) + suffixes[r.IntN(len(suffixes))], Role: &role, Box: frame}
				if r.IntN(12) == 0 {
					element.Box = nil
				}
				if r.IntN(20) == 0 {
					element.Text = ""
				}
				if r.IntN(25) == 0 {
					element.Role = nil
				}
				in.Ax = append(in.Ax, element)
			}
		}
		// 输入框与编辑区。
		for n := r.IntN(3); n > 0; n-- {
			role := roles[4+r.IntN(4)]
			frame := &Box{X: 0.2, Y: float64(r.IntN(16)) / 20, Width: 0.5, Height: []float64{0.05, 0.1, 0.34, 0.35, 0.36, 0.6}[r.IntN(6)]}
			in.Ax = append(in.Ax, ElementBlock{ID: next(), Text: randomLine(r), Role: &role, Box: frame})
		}
		r.Shuffle(len(in.Ax), func(a, b int) { in.Ax[a], in.Ax[b] = in.Ax[b], in.Ax[a] })
		out = append(out, in)
	}
	return out
}

// labelRuleInputs 是 OverviewElementLabelTests 里三个规则测试的输入（theSmallestElementThatContainsTheLineIsItsLabel、
// containersLongTextsInputsAndUnrelatedElementsAreNotLabels、comparisonIgnoresWhitespaceCaseAndWidthAndTiesAreDeterministic），
// 再加一个输入框草稿的情形（OverviewTransientTests.draftsAreMarked 的几何版本）。
func labelRuleInputs() []annotateInput {
	target := labelLine(1, "周五晚上六点见", 0.30)
	wide := labelLine(1, "ＯＫ 明天见", 0.30)
	one := func(line ElementBlock, elements ...ElementBlock) annotateInput {
		return annotateInput{Unit: "characters", Text: []ElementBlock{line}, Ax: elements}
	}
	disabled := one(wide, cell(40, "Lin , ok明天见 , 18:30", 0.28))
	disabled.Parameters = &paramOverrides{LabelExtraScalars: ptr(0)}
	return []annotateInput{
		one(target, labelElement(10, "消息", "AXTable", 0, 0.9), cell(11, "小林说:周五晚上六点见", 0.28), cell(12, "别的一格", 0.36)),
		one(target, labelElement(10, "小林说:周五晚上六点见", "AXCell", 0, 0.9)),
		one(target, cell(11, "小林说:周五晚上六点见，另外上次说的那份材料我已经整理好了，等见面的时候一并带给你，你看一下有没有要补充的地方", 0.28)),
		one(target, labelElement(12, "回复：周五晚上六点见", "AXTextArea", 0.28, 0.06)),
		one(target, cell(13, "小林说:周六中午见", 0.28)),
		one(target, cell(14, "周五晚上六点见", 0.28)),
		one(target, cell(15, "小林说:周五晚上六点见", 0.60)),
		one(labelLine(3, "29", 0.30), cell(17, "星期日,十一月 29,2026 not selected", 0.28)),
		one(labelLine(4, "回家了", 0.30), cell(18, "小林说:回家了", 0.28)),
		one(ElementBlock{ID: 2, Text: "周五晚上六点见"}, cell(16, "小林说:周五晚上六点见", 0.28)),
		one(wide, labelElement(21, "Lin , ok明天见 , 18:30", "AXButton", 0.28, 0.06), labelElement(20, "Lin , ok明天见 , 18:30", "AXGroup", 0.28, 0.06)),
		one(wide, labelElement(30, "Lin , ok明天见 , 18:30", "AXCell", 0.26, 0.10), labelElement(31, "Lin: ok明天见", "AXCell", 0.29, 0.04)),
		disabled,
		{
			Unit: "characters",
			Text: []ElementBlock{
				{ID: 1, Text: "这是一行足够长的普通正文，介绍这个项目的背景和来历和其他", Box: &Box{X: 0.3, Y: 0.2, Width: 0.4, Height: 0.02}},
				{ID: 2, Text: "好的，我明天上午 10 点前把海报发给你", Box: &Box{X: 0.3, Y: 0.8, Width: 0.4, Height: 0.02}},
			},
			Ax: []ElementBlock{labelElement(3, "好的，我明天上午 10 点前把海报发给你", "AXTextArea", 0.78, 0.08)},
		},
	}
}
