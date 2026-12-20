package store

import (
	"fmt"
	"math"
	"strings"
	"testing"

	"github.com/rivo/uniseg"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// MARK: ObservationWriteTests（StoreTests.swift）

func TestObservationWrite_IdenticalContentIsStoredOnceButEveryEventIsKept(t *testing.T) {
	s := openStore(t)
	for i := 0; i < 5; i++ {
		newBlocks := 0
		if i == 0 {
			newBlocks = 1
		}
		expectWritten(t, mustWrite(t, s, capture(float64(i)*10)), 1, newBlocks)
	}
	st := stats(t, s)
	equal(t, "captures", st.Captures, 5)
	equal(t, "observations", st.Observations, 5)
	equal(t, "contents", st.Contents, 1)
	equal(t, "blocks", st.Blocks, 1)
	hits := search(t, s, owner, nil)
	equal(t, "hits", len(hits), 1)
	equal(t, "count", hits[0].Count, 5)
	equal(t, "first seen", hits[0].FirstSeen, at(0))
	equal(t, "last seen", hits[0].LastSeen, at(40))
}

// 画面只变了一行：新的一次提取只新增那一行，其余的行复用已有的块。
func TestObservationWrite_UnchangedLinesAreSharedBetweenExtractions(t *testing.T) {
	s := openStore(t)
	expectWritten(t, mustWrite(t, s, capture(0, withText("标题栏\n第一段\n金额 100"))), 1, 3)
	expectWritten(t, mustWrite(t, s, capture(10, withText("标题栏\n第一段\n金额 200"))), 1, 1)
	st := stats(t, s)
	equal(t, "contents", st.Contents, 2)
	equal(t, "blocks", st.Blocks, 4)
	equal(t, "block references", st.BlockReferences, 6)
	text, _ := requireObservation(t, s, owner, "o-c-10.0").Text()
	equal(t, "text", text, "标题栏\n第一段\n金额 200")
}

// 合并的是**连续**出现：上午与下午各看了一眼同一个页面是两条，不能合成"从上午到下午"。
func TestObservationWrite_SeparateVisitsToTheSameContentAreSeparateResults(t *testing.T) {
	s := openStore(t)
	for _, when := range []float64{0, 10, 20, 3600, 3610} {
		mustWrite(t, s, capture(when))
	}
	hits := search(t, s, owner, nil)
	equal(t, "hits", len(hits), 2)
	equalSlices(t, "counts", []int{hits[0].Count, hits[1].Count}, []int{2, 3})
	equal(t, "first seen 0", hits[0].FirstSeen, at(3600))
	equal(t, "first seen 1", hits[1].FirstSeen, at(0))
	equal(t, "last seen 0", hits[0].LastSeen, at(3610))
	equal(t, "last seen 1", hits[1].LastSeen, at(20))
}

func TestObservationWrite_WritingTheSameBatchTwiceIsIdempotent(t *testing.T) {
	s := openStore(t)
	expectWritten(t, mustWrite(t, s, capture(0)), 1, 1)
	equal(t, "second write", mustWrite(t, s, capture(0)).Result, Duplicate)
	equal(t, "observations", stats(t, s).Observations, 1)
}

func TestObservationWrite_SkippedCaptureKeepsOnlyTheReason(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withSkip("secureInput")))
	st := stats(t, s)
	equal(t, "captures", st.Captures, 1)
	equal(t, "skipped", st.SkippedCaptures, 1)
	equal(t, "observations", st.Observations, 0)
	equal(t, "contexts", st.Contexts, 0)
}

func TestObservationWrite_BlocksKeepTheirPositionAndStableIds(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("第一行\n第二行")))
	detail := requireObservation(t, s, owner, "o-c-0.0")
	equalSlices(t, "texts", blockTexts(detail.Blocks), []string{"第一行", "第二行"})
	if detail.Blocks[1].Box == nil || math.Abs(detail.Blocks[1].Box.Y-0.05) >= 0.0001 {
		t.Fatalf("box = %+v", detail.Blocks[1].Box)
	}
	if detail.Blocks[0].Confidence == nil || math.Abs(float64(*detail.Blocks[0].Confidence)-0.9) >= 0.001 {
		t.Fatalf("confidence = %v", detail.Blocks[0].Confidence)
	}
	// 同一份内容再出现时，块的标识不变：来源关联引用的就是它。
	mustWrite(t, s, capture(10, withText("第一行\n第二行")))
	equalSlices(t, "ids", blockIDs(requireObservation(t, s, owner, "o-c-10.0").Blocks), blockIDs(detail.Blocks))
}

// 文字不为模型截断：存进去多长，读出来就多长。
func TestObservationWrite_LongTextIsStoredInFull(t *testing.T) {
	s := openStore(t)
	lines := make([]string, 3000)
	for i := range lines {
		lines[i] = fmt.Sprintf("第 %d 行：酒店预订确认 confirmation line", i)
	}
	long := strings.Join(lines, "\n")
	mustWrite(t, s, capture(0, withText(long)))
	detail := requireObservation(t, s, owner, "o-c-0.0")
	text, _ := detail.Text()
	if text != long {
		t.Fatal("long text was not stored in full")
	}
	equal(t, "truncated", detail.Truncated, false)
}

// MARK: 写入的其余字段与摄入时的复检（Go 新增）

// 一条窗口级感知数据的全部字段都能原样读回：几何、层级、辅助功能内容与焦点、设备、空闲时间。
func TestObservationWrite_EveryFieldRoundTrips(t *testing.T) {
	s := openStore(t)
	role := "AXTextArea"
	batch := SealedBatch{Capture: CaptureWrite{
		ID: "0b3d1e5a-0000-4000-8000-00000000c001", WallTime: at(5), MonoTime: math.MaxUint64 - 1, TriggerKind: "click",
		TriggerDetail: Str("left"), IdleSeconds: func() *float64 { v := 1.5; return &v }(), KeyIdleSeconds: func() *float64 { v := 12.0; return &v }(),
		Origin: "batch",
		Observations: []ObservationWrite{{
			ID: "0b3d1e5a-0000-4000-8000-0000000000a1", Scope: "window", DisplayID: u32(2), WindowID: u32(4_000_000_000),
			Context:   ContextWrite{AppName: Str("Editor"), BundleID: Str("com.example.editor"), WindowTitle: Str("main.go"), CloudCheck: "rules-2"},
			IsFocused: true, Blocks: []BlockWrite{{Text: "package main", Box: &Box{X: 0.1, Y: 0.1, Width: 0.3, Height: 0.02}, CloudCheck: "rules-2"}},
			RedactionCount: 2, Truncated: true, OCRState: "fresh", RawRef: Str("seg#1"), RedactionVersion: 2,
			Frame: &Rect{X: -100, Y: 20, Width: 600, Height: 800}, ZOrder: func() *int { v := 0; return &v }(),
			Layer: func() *int { v := 3; return &v }(), VisibleFraction: func() *float64 { v := 0.75; return &v }(),
			AXBlocks:    []BlockWrite{{Kind: "ax_node", Text: "editor body", Role: &role, CloudCheck: "rules-2"}, {Kind: "ax_node", Text: "sidebar", CloudCheck: "rules-2"}},
			AXTruncated: true, AXState: "fresh", AXFocus: &AXFocusWrite{Role: role, BlockOrdinal: func() *int { v := 0; return &v }()},
		}},
	}, DeviceTimeZone: "Asia/Tokyo", ReceivedAt: at(9)}
	expectWritten(t, mustWrite(t, s, batch), 1, 3)

	// 小写的 UUID 归到同一个标识上：重发是重复，读取也认。
	lower := batch
	lower.Capture.ID = strings.ToLower(batch.Capture.ID)
	equal(t, "lowercase resend", mustWrite(t, s, lower).Result, Duplicate)
	d := requireObservation(t, s, owner, strings.ToLower(batch.Capture.Observations[0].ID))
	equal(t, "id", d.ID, "0B3D1E5A-0000-4000-8000-0000000000A1")
	equal(t, "capture id", d.CaptureID, "0B3D1E5A-0000-4000-8000-00000000C001")
	equal(t, "device", d.DeviceID, LocalDeviceID)
	equal(t, "wall time", d.WallTime, at(5))
	equal(t, "trigger", d.TriggerKind, "click")
	equal(t, "idle", *d.IdleSeconds, 1.5)
	equal(t, "key idle", *d.KeyIdleSeconds, 12.0)
	equal(t, "scope", d.Scope, "window")
	equal(t, "display", *d.DisplayID, uint32(2))
	equal(t, "window", *d.WindowID, uint32(4_000_000_000))
	equal(t, "frame", *d.Frame, Rect{X: -100, Y: 20, Width: 600, Height: 800})
	equal(t, "z order", *d.ZOrder, 0)
	equal(t, "layer", *d.Layer, 3)
	equal(t, "visible fraction", *d.VisibleFraction, 0.75)
	equal(t, "redaction count", d.RedactionCount, 2)
	equal(t, "truncated", d.Truncated, true)
	equal(t, "ax truncated", d.AXTruncated, true)
	equal(t, "raw ref", str(d.RawRef), "seg#1")
	equal(t, "redaction version", d.RedactionVersion, 2)
	equal(t, "ax state", d.AXState, "fresh")
	equalSlices(t, "ax texts", blockTexts(d.AXBlocks), []string{"editor body", "sidebar"})
	equal(t, "ax role", str(d.AXBlocks[0].Role), role)
	equal(t, "editable", d.AXBlocks[0].IsEditable(), true)
	if d.AXFocus == nil || d.AXFocus.BlockID == nil || *d.AXFocus.BlockID != d.AXBlocks[0].ID || d.AXFocus.IsEmpty {
		t.Fatalf("focus = %+v", d.AXFocus)
	}
	axText, _ := d.AXText()
	equal(t, "ax text", axText, "editor body\nsidebar")
	// 设备、时区、接收时间与最大的单调时钟值原样落库。
	var mono int64
	var tz string
	var received float64
	noError(t, s.readDB.QueryRow("SELECT mono_time, device_tz, received_at FROM capture WHERE id = ?", d.CaptureID).Scan(&mono, &tz, &received))
	equal(t, "mono time bits", uint64(mono), uint64(math.MaxUint64-1))
	equal(t, "tz", tz, "Asia/Tokyo")
	equal(t, "received", received, toUnix(at(9)))
	// 统计里辅助功能的部分。
	st := stats(t, s)
	equal(t, "ax contents", st.AXContents, 1)
	equal(t, "ax blocks", st.AXBlocks, 2)
	equal(t, "ax references", st.AXBlockReferences, 2)
	equal(t, "ax bytes", st.AXBlockBytes, int64(len("editor body")+len("sidebar")))
	equal(t, "with ax", st.ObservationsWithAX, 1)
}

// 摄入时的复检：Client 声明检测过、没有标成 L4，而 Host 的规则判为 L4 的，按 L4 保存（只收紧，不放开）。
func TestIngestRecheck_HostFlagsWhatTheClientMissed(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, SealedBatch{Capture: CaptureWrite{
		ID: "c", WallTime: at(0), MonoTime: 1, TriggerKind: "timer", Origin: "batch",
		Observations: []ObservationWrite{{
			ID: "o", Scope: "window",
			Context: ContextWrite{AppName: Str("Notes"), BundleID: Str("com.apple.Notes"), WindowTitle: Str("我的密码本"), CloudCheck: "client-1"},
			Blocks: []BlockWrite{
				{Text: "普通的一行", CloudCheck: "client-1"},
				{Text: "password: hunter2", CloudCheck: "client-1"},
				// Client 给了一个语义等级，Host 判为 L4：仍然收紧。
				{Text: "验证码 123456", Privacy: verdict(l1), CloudCheck: "client-1"},
				// Client 自己标成 L4 的保持 Client 的结论与由来。
				{Text: "client flagged this", Privacy: domain.Verdict(domain.CloudProhibited, domain.BasisCloudCheck("client-1")), CloudCheck: "client-1"},
			},
			OCRState: "fresh", RedactionVersion: 2,
		}},
	}})
	d := requireObservation(t, s, owner, "o")
	equalSlices(t, "levels", levelsOf(d.Blocks), []int{-1, 4, 4, 4})
	hostBasis := domain.BasisCloudCheck(textrules.L4RulesVersion)
	equal(t, "host basis", *d.Blocks[1].PrivacyBasis, hostBasis)
	equal(t, "host basis over a client level", *d.Blocks[2].PrivacyBasis, hostBasis)
	equal(t, "client basis kept", *d.Blocks[3].PrivacyBasis, domain.BasisCloudCheck("client-1"))
	equal(t, "title level", levelInt(d.TitlePrivacyLevel), 4)
	// 声明的检测版本原样保存：之后规则升级时据此重检。
	equal(t, "cloud_check", count(t, s, "SELECT COUNT(*) FROM block WHERE cloud_check = 'client-1'"), 4)
	// 引擎只看得到没被判成 L4 的那一行。
	engine := requireObservation(t, s, local, "o")
	equalSlices(t, "engine texts", blockTexts(engine.Blocks), []string{"普通的一行"})
	if engine.WindowTitle != nil {
		t.Fatal("an L4 title was returned to the engine")
	}
}

// 前台是密码管理器（或用户追加的应用）时，整屏内容按 L4 保存。
func TestIngestRecheck_LocalOnlyAppsAreFlaggedWholesale(t *testing.T) {
	dir := t.TempDir()
	opts := testOptions()
	opts.AdditionalLocalOnlyApps = []string{"com.example.vault"}
	s, err := Open(ctxBg, dir, opts)
	noError(t, err)
	t.Cleanup(func() { _ = s.Close() })
	mustWrite(t, s, capture(0, withText("看起来很普通的一行"), withApp("1Password", "com.1password.1password"), withTitle("All Items")))
	mustWrite(t, s, capture(10, withText("另一行普通文字"), withApp("Vault", "com.example.vault")))
	mustWrite(t, s, capture(20, withText("第三行普通文字"), withApp("Notes", "com.apple.Notes")))
	equalSlices(t, "password manager", levelsOf(requireObservation(t, s, owner, "o-c-0.0").Blocks), []int{4})
	equal(t, "password manager title", levelInt(requireObservation(t, s, owner, "o-c-0.0").TitlePrivacyLevel), 4)
	equalSlices(t, "user-listed app", levelsOf(requireObservation(t, s, owner, "o-c-10.0").Blocks), []int{4})
	equalSlices(t, "ordinary app", levelsOf(requireObservation(t, s, owner, "o-c-20.0").Blocks), []int{-1})
}

func TestWrite_RejectsMalformedBatchesWithoutWritingAnything(t *testing.T) {
	s := openStore(t)
	bad := capture(0)
	bad.Capture.Observations[0].Blocks[0].Box = &Box{X: math.NaN()}
	_, err := s.Write(ctxBg, bad)
	expectError(t, err, domain.ErrInvalidWrite)
	outOfRange := capture(0)
	level := domain.PrivacyLevel(9)
	outOfRange.Capture.Observations[0].Blocks[0].Privacy = &domain.PrivacyVerdict{Level: &level, Basis: domain.BasisAuto("x")}
	_, err = s.Write(ctxBg, outOfRange)
	expectError(t, err, domain.ErrInvalidWrite)
	unknownDevice := capture(0)
	unknownDevice.Stream = StreamRef{DeviceID: "never-registered"}
	_, err = s.Write(ctxBg, unknownDevice)
	expectError(t, err, domain.ErrInvalidWrite)
	equal(t, "captures", stats(t, s).Captures, 0)
}

// MARK: ObservationSearchTests（StoreTests.swift）

func seededSearchStore(t *testing.T) *Store {
	t.Helper()
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("酒店预订确认：东京站前酒店 3 晚\n截止日期 11 月 30 日"), withApp("Safari", "com.apple.Safari"), withTitle("Booking")))
	mustWrite(t, s, capture(60, withText("ミーティングで進捗を報告した。来週は歯医者に行く"), withApp("Notes", "com.apple.Notes")))
	mustWrite(t, s, capture(120, withText("refactor-plan.md\nThe observation store uses SQLite FTS5"), withApp("Xcode", "com.apple.dt.Xcode"), withTitle("refactor-plan.md")))
	mustWrite(t, s, capture(180, withText("API 设计评审：感知数据的存储接口"), withApp("Xcode", "com.apple.dt.Xcode"), withTrigger("appSwitch")))
	return s
}

func appNames(hits []ObservationHit) []string {
	out := make([]string, len(hits))
	for i, h := range hits {
		out[i] = str(h.AppName)
	}
	return out
}

func TestObservationSearch_FindsChineseJapaneseAndEnglish(t *testing.T) {
	s := seededSearchStore(t)
	equalSlices(t, "酒店", appNames(search(t, s, owner, keywords("酒店"))), []string{"Safari"})
	equal(t, "截止日期", len(search(t, s, owner, keywords("截止日期"))), 1)
	equalSlices(t, "ミーティング", appNames(search(t, s, owner, keywords("ミーティング"))), []string{"Notes"})
	equal(t, "歯医者", len(search(t, s, owner, keywords("歯医者"))), 1)
	equalSlices(t, "sqlite", appNames(search(t, s, owner, keywords("sqlite"))), []string{"Xcode"})
	equal(t, "API 设计", len(search(t, s, owner, keywords("API 设计"))), 1)
	// 两个词在同一份屏幕文字的不同行里也算命中。
	equal(t, "two lines", len(search(t, s, owner, keywords("东京站前酒店 截止日期"))), 1)
	// 两个词都要出现；"酒店" 与 "sqlite" 不在同一条里。
	equal(t, "all", len(search(t, s, owner, keywords("酒店 sqlite"))), 0)
	equal(t, "any", len(search(t, s, owner, func(q *ObservationQuery) { q.Keywords = "酒店 sqlite"; q.Match = MatchAny })), 2)
	// 汉字按相邻两字索引，查询是连续的一段时要求原文里连续出现："酒店确认" 不是原文里的连续片段。
	equal(t, "non-contiguous", len(search(t, s, owner, keywords("酒店确认"))), 0)
}

func TestObservationSearch_ExcerptCentersOnTheMatch(t *testing.T) {
	s := openStore(t)
	lines := make([]string, 40)
	for i := range lines {
		lines[i] = fmt.Sprintf("无关内容第 %d 行", i)
	}
	padding := strings.Join(lines, "\n")
	mustWrite(t, s, capture(0, withText(padding+"\n截止日期是周五\n"+padding)))
	hits := search(t, s, owner, keywords("截止日期"))
	equal(t, "hits", len(hits), 1)
	if !strings.Contains(hits[0].Excerpt, "截止日期是周五") {
		t.Fatalf("excerpt does not contain the match: %q", hits[0].Excerpt)
	}
	if n := uniseg.GraphemeClusterCount(hits[0].Excerpt); n >= 260 {
		t.Fatalf("excerpt is %d characters long", n)
	}
}

func TestObservationSearch_CombinesFilters(t *testing.T) {
	s := seededSearchStore(t)
	n := func(configure func(q *ObservationQuery)) int { return len(search(t, s, owner, configure)) }
	equal(t, "bundle", n(func(q *ObservationQuery) { q.BundleIDs = []string{"com.apple.dt.Xcode"} }), 2)
	equal(t, "app name", n(func(q *ObservationQuery) { q.AppName = "safari" }), 1)
	equal(t, "window title", n(func(q *ObservationQuery) { q.WindowTitle = "refactor" }), 1)
	from, to := at(30), at(130)
	equal(t, "time range", n(func(q *ObservationQuery) { q.From, q.To = &from, &to }), 2)
	equal(t, "trigger", n(func(q *ObservationQuery) { q.TriggerKind = "appSwitch" }), 1)
	later := at(100)
	equal(t, "combined", n(func(q *ObservationQuery) {
		q.BundleIDs = []string{"com.apple.dt.Xcode"}
		q.Keywords = "sqlite"
		q.From = &later
	}), 1)
	limited := search(t, s, owner, func(q *ObservationQuery) { q.Limit = 2 })
	equal(t, "limited", len(limited), 2)
	equal(t, "newest first", limited[0].LastSeen, at(180))
	equal(t, "then older", limited[1].LastSeen, at(120))
	equal(t, "offset", n(func(q *ObservationQuery) { q.Limit = 2; q.Offset = 2 }), 2)
}

func TestObservationSearch_WildcardCharactersInFiltersAreLiteral(t *testing.T) {
	s := seededSearchStore(t)
	equal(t, "percent", len(search(t, s, owner, func(q *ObservationQuery) { q.AppName = "%" })), 0)
	equal(t, "underscore", len(search(t, s, owner, func(q *ObservationQuery) { q.WindowTitle = "_" })), 0)
}

func TestObservationSearch_QueriesWithNothingSearchableReturnNothing(t *testing.T) {
	s := seededSearchStore(t)
	equal(t, "stop words", len(search(t, s, owner, keywords("the of ?!"))), 0)
	// 引号等 FTS 语法字符不会被当成查询语法。
	equal(t, "fts syntax", len(search(t, s, owner, keywords(`" OR NEAR( *`))), 0)
}

// MARK: 查询构造与摘录的单元测试（Go 新增）

func TestMatchExpression_QuotesPhrasesAndPrefixesSingleHanCharacters(t *testing.T) {
	equal(t, "phrase", matchExpression([][]string{{"酒店", "店预", "预订"}}, MatchAll), `"酒店 店预 预订"`)
	equal(t, "single han", matchExpression([][]string{{"酒"}}, MatchAll), `"酒"*`)
	equal(t, "single latin", matchExpression([][]string{{"a"}}, MatchAll), `"a"`)
	equal(t, "and", matchExpression([][]string{{"sqlite"}, {"fts5"}}, MatchAll), `"sqlite" AND "fts5"`)
	equal(t, "or", matchExpression([][]string{{"sqlite"}, {"fts5"}}, MatchAny), `"sqlite" OR "fts5"`)
	equal(t, "quote escaped", matchExpression([][]string{{`a"b`}}, MatchAll), `"a""b"`)
	equal(t, "joined", joinedPhrase([]string{"酒店", "店预", "预订"}), "酒店预订")
	equal(t, "like", likePattern(`50%_off\now`), `%50\%\_off\\now%`)
}

func TestExcerpt_FollowsTheSwiftRules(t *testing.T) {
	equal(t, "empty", excerpt(nil, nil, 200), "")
	// 没有关键词：从开头取，取不完时在末尾加省略号。
	equal(t, "from the start", excerpt([]string{"甲", "乙", "丙"}, nil, 200), "甲 ⏎ 乙 ⏎ 丙")
	long := strings.Repeat("字", 150)
	equal(t, "start truncated", excerpt([]string{long, long, "尾"}, nil, 200), strings.Repeat("字", 150)+" ⏎ "+strings.Repeat("字", 47)+"…")
	// 命中的块居中，前后各带相邻的块；被略去的一侧有省略号。
	lines := []string{"更前", strings.Repeat("前", 60), "命中 Needle 在这里", strings.Repeat("后", 60), "更后", strings.Repeat("远", 20)}
	equal(t, "centered on the hit", excerpt(lines, []string{"needle"}, 200), strings.Join(lines, " ⏎ "))
	// 相邻的块加起来超过上限：以命中位置为中心截取。
	lines = []string{strings.Repeat("前", 120), "命中 Needle 在这里", strings.Repeat("后", 120), "更后"}
	got := excerpt(lines, []string{"needle"}, 200)
	if uniseg.GraphemeClusterCount(got) != 202 || !strings.Contains(got, " ⏎ 命中 Needle 在这里 ⏎ ") || !strings.HasPrefix(got, "…前") || !strings.HasSuffix(got, "后…") {
		t.Fatalf("excerpt = %q", got)
	}
	// 命中的块本身很长：以命中位置为中心截取，两侧有省略号。全角与大小写不影响定位。
	huge := strings.Repeat("头", 300) + "ＮＥＥＤＬＥ" + strings.Repeat("尾", 300)
	got = excerpt([]string{huge}, []string{"needle"}, 200)
	if uniseg.GraphemeClusterCount(got) != 202 || !strings.Contains(got, "ＮＥＥＤＬＥ") || !strings.HasPrefix(got, "…头") || !strings.HasSuffix(got, "尾…") {
		t.Fatalf("centered excerpt = %q", got)
	}
}
