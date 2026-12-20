package overview

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"sort"
	"strconv"
	"strings"
	"testing"
	"time"
)

// 与 Swift 参照输出对照用的工具：时间线的规范文本、结构化结果的规范形式、向量文件的读写、调用参照生成器。
// 规范形式与 eval/experiments/E21-overview-golden/swift/main.swift 里的写法逐项对应。

func hex16(value uint64) string { return fmt.Sprintf("%016x", value) }

func floatBits(value float64) string { return hex16(math.Float64bits(value)) }

func canonStr(text string) string { return strconv.Itoa(len(text)) + ":" + text }

func canonOpt(text *string) string {
	if text == nil {
		return "-"
	}
	return canonStr(*text)
}

func boolDigit(value bool) int {
	if value {
		return 1
	}
	return 0
}

// canonicalTimeline 是时间线的规范文本：两边组装出的时间线逐字节相同时，这段文本相同。
func canonicalTimeline(t *Timeline) string {
	var b strings.Builder
	line := func(format string, args ...any) { fmt.Fprintf(&b, format+"\n", args...) }
	line("steps %d", len(t.Steps))
	for _, s := range t.Steps {
		line("%s %d %d %d %d %s", floatBits(s.Time), s.SkipReason, boolDigit(s.IsIdle), s.Context, s.Content, canonOpt(s.ObservationID))
	}
	line("contexts %d", len(t.Contexts))
	for _, c := range t.Contexts {
		line("%s %s %s", canonOpt(c.AppName), canonOpt(c.BundleID), canonOpt(c.WindowTitle))
	}
	line("skipReasons %d", len(t.SkipReasons))
	for _, r := range t.SkipReasons {
		line("%s", canonStr(r))
	}
	line("blocks %d", len(t.Blocks))
	for _, block := range t.Blocks {
		line("%d %s %d %d %d", block.ID, hex16(block.Key), block.Scalars, block.Units, block.Cues)
	}
	line("contents %d", len(t.Contents))
	for _, content := range t.Contents {
		parts := make([]string, len(content))
		for i, index := range content {
			parts[i] = strconv.Itoa(index)
		}
		line("%s", strings.Join(parts, ","))
	}
	line("background %d", len(t.Background))
	for _, side := range t.Background {
		line("%d %d %d %s", side.Step, side.Context, side.Content, canonStr(side.ObservationID))
	}
	line("drafts %d", len(t.Drafts))
	for _, key := range sortedKeys(t.Drafts) {
		ids := make([]int64, 0, len(t.Drafts[key]))
		for id := range t.Drafts[key] {
			ids = append(ids, id)
		}
		sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
		parts := make([]string, len(ids))
		for i, id := range ids {
			parts[i] = strconv.FormatInt(id, 10)
		}
		line("%s %s", canonStr(key), strings.Join(parts, ","))
	}
	line("labels %d", len(t.Labels))
	for _, key := range sortedKeys(t.Labels) {
		found := t.Labels[key]
		ids := make([]int64, 0, len(found))
		for id := range found {
			ids = append(ids, id)
		}
		sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
		parts := make([]string, len(ids))
		for i, id := range ids {
			parts[i] = fmt.Sprintf("%d:%d:%d", id, found[id].ID, found[id].Units)
		}
		line("%s %s", canonStr(key), strings.Join(parts, ","))
	}
	return b.String()
}

func sortedKeys[V any](m map[string]V) []string {
	keys := make([]string, 0, len(m))
	for key := range m {
		keys = append(keys, key)
	}
	sort.Strings(keys) // 按 UTF-8 字节
	return keys
}

func timelineDigest(t *Timeline) string {
	sum := sha256.Sum256([]byte(canonicalTimeline(t)))
	return hex.EncodeToString(sum[:])
}

type object = map[string]any

func putOptional(o object, key string, value *string) {
	if value != nil {
		o[key] = *value
	}
}

func goldenExcerpt(e *Excerpt) object {
	return object{"blockId": e.BlockID, "observationId": e.ObservationID, "time": floatBits(e.Time), "text": e.Text, "isDraft": e.IsDraft}
}

func goldenExcerpts(excerpts []Excerpt) []any {
	out := make([]any, len(excerpts))
	for i := range excerpts {
		out[i] = goldenExcerpt(&excerpts[i])
	}
	return out
}

func stringList(values []string) []any {
	out := make([]any, len(values))
	for i, value := range values {
		out[i] = value
	}
	return out
}

// goldenOverview 是结构化结果的规范形式：与 main.swift 的 `OutOverview` 字段一一对应，浮点数写成位模式。
func goldenOverview(o *Overview) object {
	segments := make([]any, len(o.Segments))
	for i := range o.Segments {
		s := &o.Segments[i]
		contexts := make([]any, len(s.Contexts))
		for j, c := range s.Contexts {
			item := object{"seconds": floatBits(c.Seconds), "captureCount": c.CaptureCount}
			putOptional(item, "appName", c.AppName)
			putOptional(item, "bundleId", c.BundleID)
			putOptional(item, "windowTitle", c.WindowTitle)
			contexts[j] = item
		}
		windows := make([]any, len(s.Windows))
		for j := range s.Windows {
			window := &s.Windows[j]
			item := object{"seconds": floatBits(window.Seconds), "observationIds": stringList(window.ObservationIDs), "excerpts": goldenExcerpts(window.Excerpts)}
			putOptional(item, "appName", window.AppName)
			putOptional(item, "bundleId", window.BundleID)
			putOptional(item, "windowTitle", window.WindowTitle)
			windows[j] = item
		}
		background := make([]any, len(s.BackgroundWindows))
		for j := range s.BackgroundWindows {
			window := &s.BackgroundWindows[j]
			item := object{"observationId": window.ObservationID, "newBlockCount": window.NewBlockCount}
			putOptional(item, "appName", window.AppName)
			putOptional(item, "bundleId", window.BundleID)
			putOptional(item, "windowTitle", window.WindowTitle)
			if window.Excerpt != nil {
				item["excerpt"] = goldenExcerpt(window.Excerpt)
			}
			background[j] = item
		}
		segments[i] = object{
			"id": s.ID, "kind": string(s.Kind), "start": floatBits(s.Start), "end": floatBits(s.End), "duration": floatBits(s.Duration()),
			"captureCount": s.CaptureCount, "contexts": contexts, "contextCount": s.ContextCount, "switchCount": s.SwitchCount,
			"activeSeconds": floatBits(s.ActiveSeconds), "idleSeconds": floatBits(s.IdleSeconds),
			"skippedSeconds": floatBits(s.SkippedSeconds), "gapSeconds": floatBits(s.GapSeconds),
			"skipReasons": stringList(s.SkipReasons), "newBlockCount": s.NewBlockCount, "excerpts": goldenExcerpts(s.Excerpts),
			"observationIds": stringList(s.ObservationIDs), "groupedByWindow": s.GroupedByWindow, "windows": windows, "backgroundWindows": background,
		}
	}
	st := &o.Statistics
	apps := make([]any, len(st.Apps))
	for i, app := range st.Apps {
		item := object{"seconds": floatBits(app.Seconds), "captureCount": app.CaptureCount}
		putOptional(item, "appName", app.AppName)
		putOptional(item, "bundleId", app.BundleID)
		apps[i] = item
	}
	labels := object{}
	for id, label := range o.ObservationLabels {
		labels[id] = label
	}
	return object{
		"from": floatBits(o.From), "to": floatBits(o.To), "budgetLimit": o.Budget.Limit, "budgetUnit": o.Budget.Unit.String(),
		"isFiltered": o.IsFiltered, "segments": segments,
		"statistics": object{
			"captureCount": st.CaptureCount, "activeSeconds": floatBits(st.ActiveSeconds), "idleSeconds": floatBits(st.IdleSeconds),
			"skippedSeconds": floatBits(st.SkippedSeconds), "gapSeconds": floatBits(st.GapSeconds), "apps": apps, "appCount": st.AppCount,
			"contentSegmentCount": st.ContentSegmentCount, "newBlockCount": st.NewBlockCount, "excerptCount": st.ExcerptCount,
		},
		"observationLabels": labels,
	}
}

// normalize 把一个值经 JSON 变成只含 map、slice、string、json.Number、bool 的形式，便于逐字段比较。
func normalize(value any) any {
	decoder := json.NewDecoder(bytes.NewReader(marshal(value)))
	decoder.UseNumber()
	var out any
	if err := decoder.Decode(&out); err != nil {
		panic(err)
	}
	return out
}

func decodeAny(data []byte) any {
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	var out any
	if err := decoder.Decode(&out); err != nil {
		panic(err)
	}
	return out
}

// firstDifference 给出两个规范形式第一处不同的位置；相同时返回空串。
func firstDifference(path string, got, want any) string {
	switch w := want.(type) {
	case map[string]any:
		g, ok := got.(map[string]any)
		if !ok {
			return fmt.Sprintf("%s: got %v, want an object", path, got)
		}
		keys := map[string]bool{}
		for key := range w {
			keys[key] = true
		}
		for key := range g {
			keys[key] = true
		}
		names := make([]string, 0, len(keys))
		for key := range keys {
			names = append(names, key)
		}
		sort.Strings(names)
		for _, key := range names {
			gv, gok := g[key]
			wv, wok := w[key]
			if gok != wok {
				return fmt.Sprintf("%s.%s: present in got=%v, want=%v (got %v, want %v)", path, key, gok, wok, gv, wv)
			}
			if diff := firstDifference(path+"."+key, gv, wv); diff != "" {
				return diff
			}
		}
		return ""
	case []any:
		g, ok := got.([]any)
		if !ok {
			return fmt.Sprintf("%s: got %v, want a list", path, got)
		}
		for i := 0; i < len(g) && i < len(w); i++ {
			if diff := firstDifference(fmt.Sprintf("%s[%d]", path, i), g[i], w[i]); diff != "" {
				return diff
			}
		}
		if len(g) != len(w) {
			return fmt.Sprintf("%s: got %d items, want %d", path, len(g), len(w))
		}
		return ""
	default:
		if !reflect.DeepEqual(got, want) {
			return fmt.Sprintf("%s: got %v, want %v", path, got, want)
		}
		return ""
	}
}

// ---- 向量文件 ----

func specPath(name string) string {
	return filepath.Join("..", "..", "testdata", "spec", "overview", name)
}

// readLines 逐行读一个 JSON Lines 文件。
func readLines(t testing.TB, path string, each func(line []byte)) int {
	t.Helper()
	file, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 1<<20), 1<<28)
	count := 0
	for scanner.Scan() {
		if len(scanner.Bytes()) == 0 {
			continue
		}
		count++
		each(scanner.Bytes())
	}
	if err := scanner.Err(); err != nil {
		t.Fatal(err)
	}
	return count
}

type vector struct {
	In  json.RawMessage `json:"in"`
	Out json.RawMessage `json:"out"`
}

func jsonLines[T any](items []T) []byte {
	var buffer bytes.Buffer
	for i := range items {
		buffer.Write(marshal(items[i]))
		buffer.WriteByte('\n')
	}
	return buffer.Bytes()
}

// reference 调用 Swift 参照生成器（环境变量 E21REF 指向 build-swift.sh 编译出的可执行文件），输入每行一项，返回每行一项输出。
func reference(t testing.TB, input []byte, args ...string) [][]byte {
	t.Helper()
	command := exec.Command(os.Getenv("E21REF"), args...)
	command.Stdin = bytes.NewReader(input)
	var stderr bytes.Buffer
	command.Stderr = &stderr
	output, err := command.Output()
	if err != nil {
		t.Fatalf("e21ref %v: %v\n%s", args, err, stderr.String())
	}
	lines := bytes.Split(bytes.TrimRight(output, "\n"), []byte("\n"))
	if len(output) == 0 {
		lines = nil
	}
	return lines
}

func requireReference(t testing.TB) {
	t.Helper()
	if os.Getenv("E21REF") == "" {
		t.Skip("需要 Swift 参照生成器：先运行 eval/experiments/E21-overview-golden/build-swift.sh，再把 E21REF 设为编译出的 e21ref")
	}
}

var locations = map[string]*time.Location{}

func location(t testing.TB, name string) *time.Location {
	t.Helper()
	if loc, ok := locations[name]; ok {
		return loc
	}
	loc, err := time.LoadLocation(name)
	if err != nil {
		t.Fatalf("time zone %s: %v", name, err)
	}
	locations[name] = loc
	return loc
}

// ---- 各类向量在 Go 一侧的输出（规范形式） ----

type buildOutput struct {
	Name     string            `json:"name"`
	Timeline string            `json:"timeline"`
	Overview any               `json:"overview"`
	Rendered map[string]string `json:"rendered"`
}

func goBuildOutput(t testing.TB, src *Source, vc *buildCase) buildOutput {
	timeline, overview := runCase(src, vc)
	out := buildOutput{Name: vc.Name, Timeline: timelineDigest(timeline), Overview: goldenOverview(overview), Rendered: map[string]string{}}
	for _, name := range vc.TimeZones {
		out.Rendered[name] = overview.Render(location(t, name))
	}
	return out
}

// compareBuild 逐字节比较渲染文本、逐字段比较结构化结果与时间线摘要；返回各处不同的说明。
func compareBuild(got buildOutput, want []byte) []string {
	var expected struct {
		Name     string            `json:"name"`
		Timeline string            `json:"timeline"`
		Overview json.RawMessage   `json:"overview"`
		Rendered map[string]string `json:"rendered"`
	}
	if err := json.Unmarshal(want, &expected); err != nil {
		return []string{"cannot decode the reference output: " + err.Error()}
	}
	var problems []string
	if got.Name != expected.Name {
		problems = append(problems, fmt.Sprintf("name: got %s, want %s", got.Name, expected.Name))
	}
	if got.Timeline != expected.Timeline {
		problems = append(problems, "the assembled timeline differs (digest)")
	}
	if diff := firstDifference("overview", normalize(got.Overview), decodeAny(expected.Overview)); diff != "" {
		problems = append(problems, diff)
	}
	if len(got.Rendered) != len(expected.Rendered) {
		problems = append(problems, fmt.Sprintf("rendered: %d time zones, want %d", len(got.Rendered), len(expected.Rendered)))
	}
	for name, text := range expected.Rendered {
		if got.Rendered[name] != text {
			problems = append(problems, fmt.Sprintf("rendered[%s] differs:\n--- got\n%s--- want\n%s", name, clipForLog(got.Rendered[name]), clipForLog(text)))
		}
	}
	return problems
}

func clipForLog(text string) string {
	const limit = 6000
	if len(text) > limit {
		return text[:limit] + "…\n"
	}
	return text
}

type primitiveOutput struct {
	Fingerprint string `json:"fp"`
	Cues        int    `json:"cues"`
	Tokens      int    `json:"tokens"`
	Scalars     int    `json:"scalars"`
	UnitsC      int    `json:"unitsC"`
	UnitsT      int    `json:"unitsT"`
	Clip64      string `json:"clip64"`
	Clip40      string `json:"clip40"`
	Clip24      string `json:"clip24"`
	Norm        string `json:"norm"`
}

func goPrimitive(text string) primitiveOutput {
	scalars, unitsC := Measure(text, 64, Characters(1000))
	_, unitsT := Measure(text, 64, Tokens(1000))
	return primitiveOutput{
		Fingerprint: hex16(Fingerprint(text)), Cues: CueCount(text), Tokens: EstimatedTokens(text), Scalars: scalars,
		UnitsC: unitsC, UnitsT: unitsT, Clip64: Clipped(text, 64), Clip40: Clipped(text, 40), Clip24: Clipped(text, 24),
		Norm: normalizeLabelText(text),
	}
}

type timeInput struct {
	From string `json:"from"`
	To   string `json:"to"`
	TZ   string `json:"tz"`
}

type timeOutput struct {
	Preamble string `json:"preamble"`
	From     string `json:"from"`
	To       string `json:"to"`
}

func bitsFloat(text string) float64 {
	value, err := strconv.ParseUint(text, 16, 64)
	if err != nil {
		panic(err)
	}
	return math.Float64frombits(value)
}

func goTime(t testing.TB, in timeInput) timeOutput {
	from, to := swiftDate(bitsFloat(in.From)), swiftDate(bitsFloat(in.To))
	st := newStyle(from, to, location(t, in.TZ))
	empty := Overview{From: from, To: to, Budget: Characters(1000)}
	return timeOutput{Preamble: preambleText(&empty, st), From: timeText(from, st), To: timeText(to, st)}
}

type annotateInput struct {
	Ax         []ElementBlock  `json:"ax"`
	Text       []ElementBlock  `json:"text,omitempty"`
	Unit       string          `json:"unit"`
	Parameters *paramOverrides `json:"parameters,omitempty"`
}

type annotateLabel struct {
	Line  int64 `json:"line"`
	ID    int64 `json:"id"`
	Units int   `json:"units"`
}

type annotateOutput struct {
	Drafts []int64         `json:"drafts"`
	Labels []annotateLabel `json:"labels"`
}

func goAnnotate(in *annotateInput) annotateOutput {
	found := Annotate(in.Ax, in.Text, caseBudget{in.Unit, 1000}.budget(), in.Parameters.parameters())
	out := annotateOutput{Drafts: []int64{}, Labels: []annotateLabel{}}
	for id := range found.Drafts {
		out.Drafts = append(out.Drafts, id)
	}
	sort.Slice(out.Drafts, func(i, j int) bool { return out.Drafts[i] < out.Drafts[j] })
	for line, label := range found.Labels {
		out.Labels = append(out.Labels, annotateLabel{line, label.ID, label.Units})
	}
	sort.Slice(out.Labels, func(i, j int) bool { return out.Labels[i].Line < out.Labels[j].Line })
	return out
}

// sameJSON：两段 JSON 表示同一个值（键的顺序、转义的写法不计）。
func sameJSON(a, b []byte) bool { return reflect.DeepEqual(decodeAny(a), decodeAny(b)) }
