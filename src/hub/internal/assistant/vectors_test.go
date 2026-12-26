//go:build amai_testcontrol

package assistant

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"math"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"sort"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
)

// 与 Swift 的逐字节 / 逐值比较：testdata/spec/assistant 下的参照向量（原由 testdata/spec/assistant/gen 从 Sources/AmaiAssistant 等生成；生成器已随 Swift 后端移除（最后能重新生成的提交是 171ff95），向量现在是冻结的参照）。
// 浮点数在向量里是 IEEE 754 的位模式。进入模型上下文的字符串全部逐字节相等。

var refSpecFiles = []string{"strings.json", "text.jsonl", "dates.jsonl", "hybrid.jsonl", "context.jsonl", "recall.jsonl", "session.jsonl"}

func refSpecPath(name string) string {
	_, file, _, _ := runtime.Caller(0)
	return filepath.Join(filepath.Dir(file), "..", "..", "testdata", "spec", "assistant", name)
}

type refLine = map[string]json.RawMessage

func refLines(t *testing.T, name string) []refLine {
	t.Helper()
	f, err := os.Open(refSpecPath(name))
	if err != nil {
		t.Fatalf("open %s: %v", name, err)
	}
	defer f.Close()
	var out []refLine
	scanner := bufio.NewScanner(f)
	scanner.Buffer(make([]byte, 64<<20), 64<<20)
	for scanner.Scan() {
		var line refLine
		if err := json.Unmarshal(scanner.Bytes(), &line); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		out = append(out, line)
	}
	if err := scanner.Err(); err != nil {
		t.Fatal(err)
	}
	return out
}

func refGet[T any](t *testing.T, raw json.RawMessage) T {
	t.Helper()
	var v T
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatalf("decode %.200s: %v", raw, err)
	}
	return v
}

func refIsNull(raw json.RawMessage) bool { return len(raw) == 0 || string(raw) == "null" }

// refStr：null 读成空字符串（Go 侧"没有"的写法）。
func refStr(t *testing.T, raw json.RawMessage) string {
	if refIsNull(raw) {
		return ""
	}
	return refGet[string](t, raw)
}

func refStrPtr(t *testing.T, raw json.RawMessage) *string {
	if refIsNull(raw) {
		return nil
	}
	s := refGet[string](t, raw)
	return &s
}

func refBits(t *testing.T, raw json.RawMessage) float64 {
	t.Helper()
	b, err := strconv.ParseUint(refGet[string](t, raw), 10, 64)
	if err != nil {
		t.Fatal(err)
	}
	return math.Float64frombits(b)
}

func refBits32(t *testing.T, raw json.RawMessage) float32 {
	t.Helper()
	b, err := strconv.ParseUint(refGet[string](t, raw), 10, 32)
	if err != nil {
		t.Fatal(err)
	}
	return math.Float32frombits(uint32(b))
}

func refTime(t *testing.T, raw json.RawMessage) time.Time {
	seconds := refGet[float64](t, raw)
	whole, frac := math.Modf(seconds)
	return time.Unix(int64(whole), int64(math.Round(frac*1e9))).UTC()
}

func refZone(t *testing.T, raw json.RawMessage) *time.Location {
	loc, err := time.LoadLocation(refGet[string](t, raw))
	if err != nil {
		t.Fatal(err)
	}
	return loc
}

// refDiff 给出第一处不同（带上下文），便于看清是哪个字节。
func refDiff(got, want string) string {
	i := 0
	for i < len(got) && i < len(want) && got[i] == want[i] {
		i++
	}
	from := max(0, i-80)
	return "got  …" + strconv.Quote(got[from:min(len(got), i+80)]) + "\nwant …" + strconv.Quote(want[from:min(len(want), i+80)])
}

func refExpect(t *testing.T, label, got, want string) {
	t.Helper()
	if got != want {
		t.Fatalf("%s differs:\n%s", label, refDiff(got, want))
	}
}

func TestReferenceVectorsExist(t *testing.T) {
	for _, name := range refSpecFiles {
		info, err := os.Stat(refSpecPath(name))
		if err != nil || info.Size() == 0 {
			t.Errorf("%s missing or empty: %v", name, err)
		}
	}
}

// MARK: strings.json

func TestFixedStringsMatchSwiftReference(t *testing.T) {
	data, err := os.ReadFile(refSpecPath("strings.json"))
	if err != nil {
		t.Fatal(err)
	}
	var s refLine
	if err := json.Unmarshal(data, &s); err != nil {
		t.Fatal(err)
	}
	system := refGet[map[string]map[string]string](t, s["systemPrompt"])
	for language, prompts := range system {
		b := ContextBuilder{Language: language, Location: time.UTC}
		refExpect(t, language+" memory", b.SystemPrompt(true), prompts["memory"])
		refExpect(t, language+" noMemory", b.SystemPrompt(false), prompts["noMemory"])
	}
	refExpect(t, "screenHeader", screenHeader, refGet[string](t, s["screenHeader"]))
	refExpect(t, "screenshotBlocked", screenshotNote(ScreenshotBlocked, "excludedApp"), refGet[string](t, s["screenshotBlocked"]))
	refExpect(t, "screenshotDenied", screenshotNote(ScreenshotPermissionDenied, ""), refGet[string](t, s["screenshotDenied"]))
	refExpect(t, "screenshotUnavailable", screenshotNote(ScreenshotUnavailable, ""), refGet[string](t, s["screenshotUnavailable"]))
	refExpect(t, "withheldLine", llm.WithheldLine, refGet[string](t, s["withheldLine"]))
	if got := refGet[[]string](t, s["sameDayWords"]); !slices.Equal(got, sameDayWords) {
		t.Errorf("sameDayWords = %q, want %q", sameDayWords, got)
	}
	ints := map[string]int{
		"defaultTokenBudget": DefaultTokenBudget, "searchLimit": RecallSearchLimit, "rangeDayCharacters": rangeDayCharacters,
		"observationLimit": observationLimit, "selectionLimit": SelectionLimit, "screenTextLimit": ScreenTextLimit,
		"recentTextLimit": RecentTextLimit, "maxRecentStates": MaxRecentStates, "maxDays": maxMentionedDays, "maxRangeDays": maxRangeDays,
	}
	for name, got := range ints {
		if want := refGet[int](t, s[name]); got != want {
			t.Errorf("%s = %d, want %d", name, got, want)
		}
	}
	if refBits(t, s["relativeFloor"]) != RelativeFloor || refBits(t, s["sameScreenThreshold"]) != SameScreenThreshold {
		t.Errorf("relativeFloor / sameScreenThreshold differ")
	}
	session := refGet[refLine](t, s["session"])
	config := DefaultConfig()
	if config.MaxTokens != refGet[int](t, session["maxTokens"]) || config.Temperature != refBits32(t, session["temperature"]) ||
		config.MaxHistoryCharacters != refGet[int](t, session["maxHistoryCharacters"]) ||
		config.MemoryTokenBudget != refGet[int](t, session["memoryTokenBudget"]) ||
		config.PreparedContextMaxAge.Seconds() != refBits(t, session["preparedContextMaxAge"]) ||
		config.TransientRetryDelay.Seconds() != refBits(t, session["transientRetryDelay"]) ||
		config.MaxRetryAfter.Seconds() != refBits(t, session["maxRetryAfter"]) {
		t.Errorf("session defaults differ from Swift: %+v vs %s", config, s["session"])
	}
}

// MARK: text.jsonl

func TestTextHelpersMatchSwiftReference(t *testing.T) {
	texts, pairs := 0, 0
	for index, line := range refLines(t, "text.jsonl") {
		switch refGet[string](t, line["kind"]) {
		case "text":
			texts++
			s := refGet[string](t, line["text"])
			label := func(name string) string {
				return "line " + strconv.Itoa(index) + " " + name + " of " + strconv.Quote(s)
			}
			if got, want := characterCount(s), refGet[int](t, line["count"]); got != want {
				t.Fatalf("%s: %d, want %d", label("count"), got, want)
			}
			if got, want := recallTokens(s), refGet[int](t, line["tokens"]); got != want {
				t.Fatalf("%s: %d, want %d", label("tokens"), got, want)
			}
			refExpect(t, label("normalize"), normalizeForMatching(s), refGet[string](t, line["normalize"]))
			refExpect(t, label("title"), chatTitle(s), refGet[string](t, line["title"]))
			refExpect(t, label("clip5"), clip(s, 5), refGet[string](t, line["clip5"]))
			refExpect(t, label("clip60"), clip(s, 60), refGet[string](t, line["clip60"]))
			refExpect(t, label("replaceNewline"), strings.ReplaceAll(s, "\n", " "), refGet[string](t, line["replaceNewline"]))
			refExpect(t, label("replaceArrow"), strings.ReplaceAll(s, "\n", " ⏎ "), refGet[string](t, line["replaceArrow"]))
			refExpect(t, label("trimmed"), trimWhitespace(s), refGet[string](t, line["trimmed"]))
		case "similarity":
			pairs++
			a, b := refGet[string](t, line["a"]), refGet[string](t, line["b"])
			if got, want := ScreenTextSimilarity(a, b), refBits(t, line["similarity"]); got != want {
				t.Fatalf("similarity(%q, %q) = %v, want %v", a, b, got, want)
			}
			if IsSameScreenText(a, b, SameScreenThreshold) != refGet[bool](t, line["same"]) || IsSameScreenText(a, b, 0.7) != refGet[bool](t, line["same07"]) {
				t.Fatalf("isSame(%q, %q) differs", a, b)
			}
		}
	}
	t.Logf("text vectors: %d texts, %d pairs", texts, pairs)
}

// MARK: dates.jsonl

func TestDateMentionsMatchSwiftReference(t *testing.T) {
	lines := refLines(t, "dates.jsonl")
	for index, line := range lines {
		text := refGet[string](t, line["text"])
		loc := refZone(t, line["tz"])
		result := ParseDateMentions(text, refTime(t, line["now"]), loc)
		var days []string
		for _, day := range result.Days {
			days = append(days, dayName(day, loc))
		}
		want := refGet[[]string](t, line["days"])
		if !slices.Equal(days, want) {
			t.Errorf("line %d %q (now %s, %s): days %q, want %q", index, text, line["now"], line["tz"], days, want)
		}
		var got []string
		if result.HasRange {
			got = []string{dayName(result.RangeFrom, loc), dayName(result.RangeTo, loc)}
		}
		var wantRange []string
		if !refIsNull(line["range"]) {
			wantRange = refGet[[]string](t, line["range"])
		}
		if !slices.Equal(got, wantRange) {
			t.Errorf("line %d %q (now %s, %s): range %q, want %q", index, text, line["now"], line["tz"], got, wantRange)
		}
	}
	t.Logf("date vectors: %d", len(lines))
}

// MARK: context.jsonl

func refFocus(t *testing.T, raw json.RawMessage) *Focus {
	if refIsNull(raw) {
		return nil
	}
	f := refGet[refLine](t, raw)
	return &Focus{AppName: refStr(t, f["app"]), BundleID: refStr(t, f["bundle"]), WindowTitle: refStr(t, f["title"]), SelectedText: refStr(t, f["selection"])}
}

func refStates(t *testing.T, raw json.RawMessage) []RecentState {
	var out []RecentState
	for _, s := range refGet[[]refLine](t, raw) {
		out = append(out, RecentState{
			FirstSeen: refTime(t, s["firstSeen"]), LastSeen: refTime(t, s["lastSeen"]),
			AppName: refStr(t, s["app"]), WindowTitle: refStr(t, s["title"]), Text: refGet[string](t, s["text"]),
		})
	}
	return out
}

func TestContextBuilderMatchesSwiftReference(t *testing.T) {
	lines := refLines(t, "context.jsonl")
	for index, line := range lines {
		c := refGet[refLine](t, line["context"])
		context := LiveContext{
			Time: refTime(t, c["time"]), Focus: refFocus(t, c["focus"]), ScreenText: refStr(t, c["screenText"]),
			ScreenUnchanged: refGet[bool](t, c["screenUnchanged"]), BlockedReason: refStr(t, c["blockedReason"]), Recent: refStates(t, c["recent"]),
		}
		builder := ContextBuilder{
			Language: refGet[string](t, line["language"]), Location: refZone(t, line["tz"]), Gate: llm.StandardGate,
			ScreensUserInput: refGet[bool](t, line["screensUserInput"]),
		}
		block := builder.ContextBlock(context)
		refExpect(t, "line "+strconv.Itoa(index)+" block", block, refGet[string](t, line["block"]))
		for i, m := range refGet[[]refLine](t, line["messages"]) {
			label := "line " + strconv.Itoa(index) + " message " + strconv.Itoa(i)
			question := refGet[string](t, m["question"])
			refExpect(t, label, builder.UserMessage(block, refStr(t, m["memory"]), refStr(t, m["screenNote"]), question), refGet[string](t, m["output"]))
			refExpect(t, label+" screenedQuestion", builder.ScreenedQuestion(question), refGet[string](t, m["screenedQuestion"]))
		}
	}
	t.Logf("context vectors: %d", len(lines))
}

// MARK: 假的记忆来源（recall.jsonl、session.jsonl）

var errRefTimeline = errors.New("ref: no timeline")

type refSource struct {
	categories retrieval.CategorySet
	screen     bool
	location   *time.Location
	hits       []RecallHit
	dayHits    map[string][]RecallHit
	timelines  map[string]DayTimeline
	seen       []RecalledObservation
}

func (s *refSource) Categories() retrieval.CategorySet { return s.categories }
func (s *refSource) ReadsScreenHistory() bool          { return s.screen }
func (s *refSource) Prepare(context.Context)           {}
func (s *refSource) SearchForRecall(_ context.Context, _ string, _ int, _ time.Time, days *DayRange) ([]RecallHit, error) {
	if days != nil {
		return s.dayHits[dayName(days.From, s.location)], nil
	}
	return s.hits, nil
}
func (s *refSource) Timeline(_ context.Context, date string) (DayTimeline, error) {
	timeline, ok := s.timelines[date]
	if !ok {
		return DayTimeline{}, errRefTimeline
	}
	return timeline, nil
}
func (s *refSource) Observations(_ context.Context, _ string, _ *DayRange, limit int) []RecalledObservation {
	return s.seen[:min(limit, len(s.seen))]
}

func refHit(t *testing.T, h refLine) RecallHit {
	category, ok := retrieval.ParseCategory(refGet[string](t, h["category"]))
	if !ok {
		t.Fatalf("category %s", h["category"])
	}
	hit := RecallHit{
		Kind: RecallHitKind(refGet[string](t, h["kind"])), ID: refStr(t, h["id"]), Category: category, File: refGet[string](t, h["file"]),
		Section: refGet[string](t, h["section"]), Content: refGet[string](t, h["content"]), Date: refStr(t, h["date"]),
		Sources: refGet[[]string](t, h["sources"]), Score: refBits(t, h["score"]), Evidence: refGet[[]string](t, h["evidence"]),
	}
	if !refIsNull(h["privacyLevel"]) {
		level := domain.PrivacyLevel(refGet[int](t, h["privacyLevel"]))
		hit.PrivacyLevel = &level
	}
	return hit
}

func refMakeSource(t *testing.T, raw json.RawMessage, loc *time.Location) *refSource {
	s := refGet[refLine](t, raw)
	source := &refSource{categories: retrieval.CategorySet{}, screen: refGet[bool](t, s["readsScreenHistory"]), location: loc,
		dayHits: map[string][]RecallHit{}, timelines: map[string]DayTimeline{}}
	for _, name := range refGet[[]string](t, s["categories"]) {
		category, _ := retrieval.ParseCategory(name)
		source.categories[category] = true
	}
	for _, h := range refGet[[]refLine](t, s["hits"]) {
		source.hits = append(source.hits, refHit(t, h))
	}
	for day, hits := range refGet[map[string][]refLine](t, s["dayHits"]) {
		list := []RecallHit{}
		for _, h := range hits {
			list = append(list, refHit(t, h))
		}
		source.dayHits[day] = list
	}
	for day, tl := range refGet[map[string]refLine](t, s["timelines"]) {
		timeline := DayTimeline{Date: refGet[string](t, tl["date"]), Exists: refGet[bool](t, tl["exists"]), Summary: refStr(t, tl["summary"]), UserNotes: refGet[string](t, tl["userNotes"])}
		for _, e := range refGet[[]refLine](t, tl["entries"]) {
			entry := TimelineEntry{Start: refGet[string](t, e["start"]), End: refGet[string](t, e["end"]), Title: refGet[string](t, e["title"]),
				Summary: refGet[string](t, e["summary"]), LowConfidence: refGet[bool](t, e["lowConfidence"])}
			if !refIsNull(e["confidence"]) {
				c := refBits(t, e["confidence"])
				entry.Confidence = &c
			}
			timeline.Entries = append(timeline.Entries, entry)
		}
		source.timelines[day] = timeline
	}
	for _, o := range refGet[[]refLine](t, s["observations"]) {
		source.seen = append(source.seen, RecalledObservation{
			ID: refGet[string](t, o["id"]), FirstSeen: refTime(t, o["firstSeen"]), LastSeen: refTime(t, o["lastSeen"]),
			App: refStr(t, o["app"]), WindowTitle: refStr(t, o["title"]), Excerpt: refGet[string](t, o["excerpt"]),
		})
	}
	return source
}

func refSources(t *testing.T, raw json.RawMessage) []MemorySource {
	var out []MemorySource
	for _, s := range refGet[[]refLine](t, raw) {
		category, _ := retrieval.ParseCategory(refGet[string](t, s["category"]))
		out = append(out, MemorySource{Category: category, File: refGet[string](t, s["file"]), Section: refStr(t, s["section"]), Date: refStr(t, s["date"])})
	}
	return out
}

// MARK: recall.jsonl

func TestMemoryRecallMatchesSwiftReference(t *testing.T) {
	lines := refLines(t, "recall.jsonl")
	compared := 0
	for index, line := range lines {
		budget := refGet[int](t, line["budget"])
		loc := refZone(t, line["tz"])
		source := refMakeSource(t, line["source"], loc)
		recall := NewMemoryRecall(source, loc, budget)
		if recall.IsEnabled() != refGet[bool](t, line["enabled"]) {
			t.Fatalf("line %d: enabled differs", index)
		}
		shown := map[string]bool{}
		for _, key := range refGet[[]string](t, line["shown"]) {
			shown[key] = true
		}
		got := recall.Recall(context.Background(), refGet[string](t, line["question"]), refStr(t, line["previousQuestion"]),
			refGet[[]string](t, line["previousDays"]), shown, refTime(t, line["now"]))
		label := "line " + strconv.Itoa(index) + " " + string(line["question"])
		if refIsNull(line["result"]) {
			if got != nil {
				t.Fatalf("%s: got %q, want nil", label, got.Text)
			}
			compared++
			continue
		}
		if got == nil {
			t.Fatalf("%s: got nil", label)
		}
		want := refGet[refLine](t, line["result"])
		refExpect(t, label+" text", got.Text, refGet[string](t, want["text"]))
		if wantSources := refSources(t, want["sources"]); !slices.Equal(got.Sources, wantSources) {
			t.Fatalf("%s: sources %+v, want %+v", label, got.Sources, wantSources)
		}
		var keys []string
		for key := range got.Keys {
			keys = append(keys, key)
		}
		sort.Strings(keys)
		wantKeys := refGet[[]string](t, want["keys"])
		// Swift 的 sorted() 按 Unicode 码位比较，与 Go 的字节序一致（UTF-8 保序）。
		if !slices.Equal(keys, wantKeys) {
			t.Fatalf("%s: keys %q, want %q", label, keys, wantKeys)
		}
		if !slices.Equal(got.Days, refGet[[]string](t, want["days"])) {
			t.Fatalf("%s: days %q, want %s", label, got.Days, want["days"])
		}
		compared++
	}
	t.Logf("recall vectors: %d compared of %d", compared, len(lines))
}

// MARK: session.jsonl

// refLive 是假 live 在这一步的状态（Swift 生成器里的 Live）。
type refLive struct {
	focus      *Focus
	text       *string
	textError  string
	blocked    string
	screenshot string
	states     []RecentState
}

func refReadLive(t *testing.T, raw json.RawMessage) refLive {
	l := refGet[refLine](t, raw)
	return refLive{
		focus: refFocus(t, l["focus"]), text: refStrPtr(t, l["text"]), textError: refStr(t, l["textError"]), blocked: refStr(t, l["blocked"]),
		screenshot: refGet[string](t, l["screenshot"]), states: refStates(t, l["states"]),
	}
}

// screen 是 Node 交给 Hub 的屏幕上下文：Swift 的 collect 从 LiveContextReading 读到的同一份内容。
// given 是已经读好的焦点（Swift 的 prepare(focus:) / TurnOptions.focus），它取代 live.focus()。
func (l refLive) screen(given *Focus) *ScreenContext {
	screen := &ScreenContext{Recent: l.states}
	switch {
	case given != nil:
		screen.Focus = *given
	case l.blocked == "" && l.focus != nil:
		screen.Focus = *l.focus
	}
	switch {
	case l.blocked != "":
		screen.BlockedReason = l.blocked
	case l.textError != "":
	default:
		text := ""
		if l.text != nil {
			text = *l.text
		}
		screen.ScreenText = &text
	}
	return screen
}

func (l refLive) attachment() *ScreenAttachment {
	if l.blocked != "" {
		return &ScreenAttachment{Failure: ScreenshotBlocked, BlockReason: l.blocked}
	}
	switch l.screenshot {
	case "image":
		hash := uint64(42)
		return &ScreenAttachment{Image: &llm.Image{JPEG: []byte{0xFF, 0xD8, 0xFF}, PerceptualHash: &hash}}
	case "blocked":
		return &ScreenAttachment{Failure: ScreenshotBlocked, BlockReason: "secureInput"}
	case "denied":
		return &ScreenAttachment{Failure: ScreenshotPermissionDenied}
	default:
		return &ScreenAttachment{Failure: ScreenshotUnavailable}
	}
}

func refCompareRequests(t *testing.T, label string, got []llm.Request, raw json.RawMessage) {
	t.Helper()
	want := refGet[[]refLine](t, raw)
	if len(got) != len(want) {
		t.Fatalf("%s: %d requests, want %d", label, len(got), len(want))
	}
	for i, w := range want {
		r := got[i]
		l := label + " request " + strconv.Itoa(i)
		refExpect(t, l+" system", r.System, refGet[string](t, w["system"]))
		if r.MaxTokens != refGet[int](t, w["maxTokens"]) || r.Temperature != refBits32(t, w["temperature"]) {
			t.Fatalf("%s: maxTokens/temperature %d/%v", l, r.MaxTokens, r.Temperature)
		}
		messages := refGet[[]refLine](t, w["messages"])
		if len(r.Messages) != len(messages) {
			t.Fatalf("%s: %d messages, want %d", l, len(r.Messages), len(messages))
		}
		for j, m := range messages {
			lm := l + " message " + strconv.Itoa(j)
			if string(r.Messages[j].Role) != refGet[string](t, m["role"]) || len(r.Messages[j].Images) != refGet[int](t, m["images"]) {
				t.Fatalf("%s: role/images %s/%d, want %s/%s", lm, r.Messages[j].Role, len(r.Messages[j].Images), m["role"], m["images"])
			}
			refExpect(t, lm, r.Messages[j].Text, refGet[string](t, m["text"]))
		}
	}
}

func refCompareSummary(t *testing.T, label string, got TurnContextSummary, raw json.RawMessage) {
	t.Helper()
	w := refGet[refLine](t, raw)
	want := TurnContextSummary{
		AppName: refStr(t, w["appName"]), WindowTitle: refStr(t, w["windowTitle"]), HasSelection: refGet[bool](t, w["hasSelection"]),
		IncludesScreenText: refGet[bool](t, w["includesScreenText"]), IncludesScreenshot: refGet[bool](t, w["includesScreenshot"]),
		RecentStateCount: refGet[int](t, w["recentStateCount"]), MemorySourceCount: refGet[int](t, w["memorySourceCount"]),
		UsedPreparedContext: refGet[bool](t, w["usedPreparedContext"]), BlockedReason: refStr(t, w["blockedReason"]),
	}
	if got != want {
		t.Fatalf("%s: summary %+v, want %+v", label, got, want)
	}
}

func TestSessionMatchesSwiftReference(t *testing.T) {
	scenarios := refLines(t, "session.jsonl")
	turns := 0
	for _, scenario := range scenarios {
		name := refGet[string](t, scenario["name"])
		t.Run(name, func(t *testing.T) {
			loc := refZone(t, scenario["tz"])
			var source RecallSource
			if !refIsNull(scenario["source"]) {
				source = refMakeSource(t, scenario["source"], loc)
			}
			steps := refGet[[]refLine](t, scenario["steps"])
			var replies [][]string
			for _, step := range steps {
				if refGet[string](t, step["op"]) == "send" {
					replies = append(replies, refGet[[]string](t, step["reply"]))
				}
			}
			var options []llmtest.Option
			if !refGet[bool](t, scenario["images"]) {
				options = append(options, llmtest.WithoutImages())
			}
			// 回复按发送的顺序取：出错（空问题）的那一轮不调用模型，它的回复由 next 跳过。
			next := 0
			model := llmtest.New(func(_ context.Context, _ int, _ llm.Request) llmtest.Turn {
				reply := []string{"ok"}
				if next < len(replies) {
					reply = replies[next]
				}
				var events []llm.Event
				for _, text := range reply {
					events = append(events, llm.TextDelta{Text: text})
				}
				return llmtest.Turn{Events: append(events, llm.Finished{})}
			}, options...)
			now := refTime(t, steps[0]["at"])
			config := DefaultConfig()
			config.MaxHistoryCharacters = refGet[int](t, scenario["maxHistoryCharacters"])
			config.Now = func() time.Time { return now }
			builder := ContextBuilder{
				Language: refGet[string](t, scenario["language"]), Location: loc, Gate: llm.StandardGate,
				ScreensUserInput: refGet[bool](t, scenario["screensUserInput"]),
			}
			service := NewService(model, source, builder, Options{Config: &config, Logger: quietRefLogger()})
			defer service.Close()
			hasLive := refGet[bool](t, scenario["live"])
			ctx := context.Background()
			sendIndex := 0
			for i, step := range steps {
				label := name + " step " + strconv.Itoa(i)
				now = refTime(t, step["at"])
				live := refReadLive(t, step["live"])
				requestsBefore, preparedBefore := len(model.Requests()), len(model.Prepared())
				switch refGet[string](t, step["op"]) {
				case "prepare":
					var screen *ScreenContext
					if hasLive {
						screen = live.screen(refFocus(t, step["focus"]))
					}
					summary, err := service.Prepare(ctx, "s", screen)
					if err != nil {
						t.Fatalf("%s: %v", label, err)
					}
					if refIsNull(step["summary"]) {
						if summary != nil {
							t.Fatalf("%s: summary %+v, want nil", label, summary)
						}
					} else {
						refCompareSummary(t, label, *summary, step["summary"])
					}
				case "send":
					opts := refGet[refLine](t, step["options"])
					request := AskRequest{
						SessionID: "s", Question: refGet[string](t, step["text"]), Focus: refFocus(t, opts["focus"]),
						SkipScreenContext: !refGet[bool](t, opts["includeLiveContext"]), SkipMemory: !refGet[bool](t, opts["includeMemory"]),
					}
					if hasLive && !request.SkipScreenContext {
						request.Screen = live.screen(request.Focus)
					}
					if hasLive && refGet[bool](t, opts["attachScreen"]) {
						request.Attachment = live.attachment()
					}
					next = sendIndex
					sendIndex++
					var events []Event
					var failure error
					for event, err := range service.Ask(ctx, request) {
						if err != nil {
							failure = err
							break
						}
						events = append(events, event)
					}
					wantError := refStr(t, step["error"])
					switch {
					case wantError == "emptyMessage":
						if !errors.Is(failure, ErrEmptyMessage) {
							t.Fatalf("%s: error %v, want empty message", label, failure)
						}
					case wantError != "":
						t.Fatalf("%s: unexpected Swift error %s", label, wantError)
					case failure != nil:
						t.Fatalf("%s: %v", label, failure)
					}
					wantEvents := refGet[[]refLine](t, step["events"])
					if len(events) != len(wantEvents) {
						t.Fatalf("%s: %d events, want %d", label, len(events), len(wantEvents))
					}
					for j, w := range wantEvents {
						le := label + " event " + strconv.Itoa(j)
						switch e := events[j].(type) {
						case ContextEvent:
							refCompareSummary(t, le, e.Summary, w["summary"])
						case TextEvent:
							refExpect(t, le, e.Text, refGet[string](t, w["text"]))
						case FinishedEvent:
							refExpect(t, le, e.Text, refGet[string](t, w["text"]))
							if want := refSources(t, w["sources"]); !slices.Equal(e.Sources, want) {
								t.Fatalf("%s: sources %+v, want %+v", le, e.Sources, want)
							}
						}
						if got, want := refEventType(events[j]), refGet[string](t, w["type"]); got != want {
							t.Fatalf("%s: event %s, want %s", le, got, want)
						}
					}
					turns++
				case "restore":
					var messages []DisplayMessage
					for _, m := range refGet[[]refLine](t, step["messages"]) {
						messages = append(messages, DisplayMessage{Role: MessageRole(refGet[string](t, m["role"])), Text: refGet[string](t, m["text"])})
					}
					if err := service.Restore(ctx, "s", messages); err != nil {
						t.Fatal(err)
					}
				case "reset":
					if err := service.Reset(ctx, "s"); err != nil {
						t.Fatal(err)
					}
				}
				refCompareRequests(t, label, model.Requests()[requestsBefore:], step["requests"])
				refCompareRequests(t, label+" prepared", model.Prepared()[preparedBefore:], step["prepared"])
			}
		})
	}
	t.Logf("session vectors: %d scenarios, %d turns", len(scenarios), turns)
}

func refEventType(event Event) string {
	switch event.(type) {
	case ContextEvent:
		return "context"
	case TextEvent:
		return "text"
	case FinishedEvent:
		return "finished"
	}
	return "unknown"
}

func quietRefLogger() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }
