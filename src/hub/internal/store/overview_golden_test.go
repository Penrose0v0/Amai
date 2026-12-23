package store

import (
	"bufio"
	"compress/gzip"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/overview"
)

// 差分核对：同一份数据库上，Go 的取数层 + 算法与 Swift 的 `AmaiDatabase.perceptionOverview` 给出相同的概览——
// 渲染文本**逐字节**相同，结构化结果**逐字段**相同（段、窗口分组、摘录、后台窗口、统计、短标识）；访问被拒的主体两边都被拒。
//
// testdata/overview/<名字>.sqlite.gz 是合成数据库（`amai-agent synth` 的四种场景，与 Benchmark 的 workday 场景经真实管线
// 写成的一份），<名字>.golden.jsonl.gz 是 Swift 的 `amai-store overview --cases` 在它的副本上的输出：每行一组参数
// （时间范围、预算、访问主体、时区）与结果。生成脚本已随 Swift 后端移除（最后能重新生成的提交是 171ff95），这些文件现在是冻结的参照。

var overviewGoldenDatabases = []string{"morning", "window", "ocr", "session", "workday"}

type overviewGoldenCase struct {
	From      float64         `json:"from"`
	To        float64         `json:"to"`
	Budget    int             `json:"budget"`
	Unit      string          `json:"unit"`
	Principal string          `json:"principal"`
	TimeZone  string          `json:"timeZone"`
	Error     *string         `json:"error"`
	Rendered  *string         `json:"rendered"`
	Overview  json.RawMessage `json:"overview"`
}

func (c *overviewGoldenCase) String() string {
	return fmt.Sprintf("[%v, %v) %s %d as %s in %s", c.From, c.To, c.Unit, c.Budget, c.Principal, c.TimeZone)
}

// 下面几个类型与 Sources/AmaiStoreCLI/OverviewCommand.swift 的输出一一对应（键名相同；Swift 不输出为 nil 的可选值）。

type overviewDocument struct {
	From              float64                   `json:"from"`
	To                float64                   `json:"to"`
	BudgetLimit       int                       `json:"budgetLimit"`
	BudgetUnit        string                    `json:"budgetUnit"`
	IsFiltered        bool                      `json:"isFiltered"`
	Segments          []overviewSegmentDocument `json:"segments"`
	Statistics        overviewStatsDocument     `json:"statistics"`
	ObservationLabels map[string]string         `json:"observationLabels"`
}

type overviewSegmentDocument struct {
	ID                int                          `json:"id"`
	Kind              string                       `json:"kind"`
	Start             float64                      `json:"start"`
	End               float64                      `json:"end"`
	CaptureCount      int                          `json:"captureCount"`
	Contexts          []overviewContextDocument    `json:"contexts"`
	ContextCount      int                          `json:"contextCount"`
	SwitchCount       int                          `json:"switchCount"`
	ActiveSeconds     float64                      `json:"activeSeconds"`
	IdleSeconds       float64                      `json:"idleSeconds"`
	SkippedSeconds    float64                      `json:"skippedSeconds"`
	GapSeconds        float64                      `json:"gapSeconds"`
	SkipReasons       []string                     `json:"skipReasons"`
	NewBlockCount     int                          `json:"newBlockCount"`
	Excerpts          []overviewExcerptDocument    `json:"excerpts"`
	ObservationIDs    []string                     `json:"observationIds"`
	GroupedByWindow   bool                         `json:"groupedByWindow"`
	Windows           []overviewWindowDocument     `json:"windows"`
	BackgroundWindows []overviewBackgroundDocument `json:"backgroundWindows"`
}

type overviewContextDocument struct {
	AppName      *string `json:"appName,omitempty"`
	BundleID     *string `json:"bundleId,omitempty"`
	WindowTitle  *string `json:"windowTitle,omitempty"`
	Seconds      float64 `json:"seconds"`
	CaptureCount int     `json:"captureCount"`
}

type overviewWindowDocument struct {
	AppName        *string                   `json:"appName,omitempty"`
	BundleID       *string                   `json:"bundleId,omitempty"`
	WindowTitle    *string                   `json:"windowTitle,omitempty"`
	Seconds        float64                   `json:"seconds"`
	ObservationIDs []string                  `json:"observationIds"`
	Excerpts       []overviewExcerptDocument `json:"excerpts"`
}

type overviewBackgroundDocument struct {
	AppName       *string                  `json:"appName,omitempty"`
	BundleID      *string                  `json:"bundleId,omitempty"`
	WindowTitle   *string                  `json:"windowTitle,omitempty"`
	ObservationID string                   `json:"observationId"`
	NewBlockCount int                      `json:"newBlockCount"`
	Excerpt       *overviewExcerptDocument `json:"excerpt,omitempty"`
}

type overviewExcerptDocument struct {
	BlockID       int64   `json:"blockId"`
	ObservationID string  `json:"observationId"`
	Time          float64 `json:"time"`
	Text          string  `json:"text"`
	IsDraft       bool    `json:"isDraft"`
}

type overviewStatsDocument struct {
	CaptureCount        int                       `json:"captureCount"`
	ActiveSeconds       float64                   `json:"activeSeconds"`
	IdleSeconds         float64                   `json:"idleSeconds"`
	SkippedSeconds      float64                   `json:"skippedSeconds"`
	GapSeconds          float64                   `json:"gapSeconds"`
	Apps                []overviewContextDocument `json:"apps"`
	AppCount            int                       `json:"appCount"`
	ContentSegmentCount int                       `json:"contentSegmentCount"`
	NewBlockCount       int                       `json:"newBlockCount"`
	ExcerptCount        int                       `json:"excerptCount"`
}

func excerptDocuments(excerpts []overview.Excerpt) []overviewExcerptDocument {
	out := make([]overviewExcerptDocument, len(excerpts))
	for i, e := range excerpts {
		out[i] = overviewExcerptDocument{BlockID: e.BlockID, ObservationID: e.ObservationID, Time: e.Time, Text: e.Text, IsDraft: e.IsDraft}
	}
	return out
}

func nonNil[T any](items []T) []T {
	if items == nil {
		return []T{}
	}
	return items
}

// documentOf 把 Go 的结构化结果写成与 Swift 工具相同的形状。每个字段都在里面：少比一个字段就等于没有核对它。
func documentOf(o *overview.Overview) overviewDocument {
	doc := overviewDocument{
		From: o.From, To: o.To, BudgetLimit: o.Budget.Limit, BudgetUnit: "characters", IsFiltered: o.IsFiltered,
		Segments: []overviewSegmentDocument{}, ObservationLabels: map[string]string{},
	}
	if o.Budget.Unit == overview.UnitEstimatedTokens {
		doc.BudgetUnit = "tokens"
	}
	for id, label := range o.ObservationLabels {
		doc.ObservationLabels[id] = label
	}
	for i := range o.Segments {
		s := &o.Segments[i]
		segment := overviewSegmentDocument{
			ID: s.ID, Kind: string(s.Kind), Start: s.Start, End: s.End, CaptureCount: s.CaptureCount,
			Contexts: []overviewContextDocument{}, ContextCount: s.ContextCount, SwitchCount: s.SwitchCount,
			ActiveSeconds: s.ActiveSeconds, IdleSeconds: s.IdleSeconds, SkippedSeconds: s.SkippedSeconds, GapSeconds: s.GapSeconds,
			SkipReasons: nonNil(s.SkipReasons), NewBlockCount: s.NewBlockCount, Excerpts: excerptDocuments(s.Excerpts),
			ObservationIDs: nonNil(s.ObservationIDs), GroupedByWindow: s.GroupedByWindow,
			Windows: []overviewWindowDocument{}, BackgroundWindows: []overviewBackgroundDocument{},
		}
		for _, c := range s.Contexts {
			segment.Contexts = append(segment.Contexts, overviewContextDocument{
				AppName: c.AppName, BundleID: c.BundleID, WindowTitle: c.WindowTitle, Seconds: c.Seconds, CaptureCount: c.CaptureCount,
			})
		}
		for _, w := range s.Windows {
			segment.Windows = append(segment.Windows, overviewWindowDocument{
				AppName: w.AppName, BundleID: w.BundleID, WindowTitle: w.WindowTitle, Seconds: w.Seconds,
				ObservationIDs: nonNil(w.ObservationIDs), Excerpts: excerptDocuments(w.Excerpts),
			})
		}
		for _, b := range s.BackgroundWindows {
			window := overviewBackgroundDocument{
				AppName: b.AppName, BundleID: b.BundleID, WindowTitle: b.WindowTitle, ObservationID: b.ObservationID,
				NewBlockCount: b.NewBlockCount,
			}
			if b.Excerpt != nil {
				window.Excerpt = &excerptDocuments([]overview.Excerpt{*b.Excerpt})[0]
			}
			segment.BackgroundWindows = append(segment.BackgroundWindows, window)
		}
		doc.Segments = append(doc.Segments, segment)
	}
	st := &o.Statistics
	doc.Statistics = overviewStatsDocument{
		CaptureCount: st.CaptureCount, ActiveSeconds: st.ActiveSeconds, IdleSeconds: st.IdleSeconds,
		SkippedSeconds: st.SkippedSeconds, GapSeconds: st.GapSeconds, Apps: []overviewContextDocument{},
		AppCount: st.AppCount, ContentSegmentCount: st.ContentSegmentCount, NewBlockCount: st.NewBlockCount,
		ExcerptCount: st.ExcerptCount,
	}
	for _, a := range st.Apps {
		doc.Statistics.Apps = append(doc.Statistics.Apps, overviewContextDocument{
			AppName: a.AppName, BundleID: a.BundleID, Seconds: a.Seconds, CaptureCount: a.CaptureCount,
		})
	}
	return doc
}

// jsonTree 把一个值变成通用的 JSON 树（对象、数组、字符串、float64、布尔）：两边都经过它之后逐节点比较，
// 键的集合、数组的长度、每个数（按 float64 逐位）都必须相同。
func jsonTree(t *testing.T, raw []byte) any {
	t.Helper()
	var tree any
	noError(t, json.Unmarshal(raw, &tree))
	return tree
}

// firstDifference 返回两棵 JSON 树第一处不同的位置与两边的值；相同时返回空串。
func firstDifference(path string, got, want any) string {
	switch w := want.(type) {
	case map[string]any:
		g, ok := got.(map[string]any)
		if !ok {
			return fmt.Sprintf("%s: Go %v, Swift %v", path, got, want)
		}
		for key := range w {
			if _, present := g[key]; !present {
				return fmt.Sprintf("%s.%s: missing on the Go side (Swift %v)", path, key, w[key])
			}
		}
		for key := range g {
			if _, present := w[key]; !present {
				return fmt.Sprintf("%s.%s: missing on the Swift side (Go %v)", path, key, g[key])
			}
			if diff := firstDifference(path+"."+key, g[key], w[key]); diff != "" {
				return diff
			}
		}
		return ""
	case []any:
		g, ok := got.([]any)
		if !ok || len(g) != len(w) {
			return fmt.Sprintf("%s: Go %v, Swift %v", path, got, want)
		}
		for i := range w {
			if diff := firstDifference(fmt.Sprintf("%s[%d]", path, i), g[i], w[i]); diff != "" {
				return diff
			}
		}
		return ""
	default:
		if !reflect.DeepEqual(got, want) {
			return fmt.Sprintf("%s: Go %v, Swift %v", path, got, want)
		}
		return ""
	}
}

// overviewPrincipal 解析黄金文件里访问主体的写法（与 OverviewCommand.principal 相同）。
func overviewPrincipal(t *testing.T, text string) domain.Principal {
	t.Helper()
	switch {
	case text == "owner":
		return domain.Owner()
	case text == "assistant":
		return domain.Assistant()
	case strings.HasPrefix(text, "device:"):
		return domain.OnDevice(strings.TrimPrefix(text, "device:"))
	case strings.HasPrefix(text, "engine:"):
		return domain.CloudEngine(strings.TrimPrefix(text, "engine:"))
	case strings.HasPrefix(text, "external:"):
		return domain.External(strings.TrimPrefix(text, "external:"))
	case strings.HasPrefix(text, "mcp:"):
		return domain.External(text)
	}
	t.Fatalf("unknown principal %q", text)
	return domain.Principal{}
}

func overviewBudget(t *testing.T, unit string, limit int) overview.Budget {
	t.Helper()
	switch unit {
	case "characters":
		return overview.Characters(limit)
	case "tokens":
		return overview.Tokens(limit)
	}
	t.Fatalf("unknown budget unit %q", unit)
	return overview.Budget{}
}

func readOverviewGolden(t *testing.T, name string) []overviewGoldenCase {
	t.Helper()
	file, err := os.Open(filepath.Join("testdata", "overview", name+".golden.jsonl.gz"))
	noError(t, err)
	defer file.Close()
	zr, err := gzip.NewReader(file)
	noError(t, err)
	var cases []overviewGoldenCase
	scanner := bufio.NewScanner(zr)
	scanner.Buffer(make([]byte, 0, 1<<20), 64<<20)
	for scanner.Scan() {
		var c overviewGoldenCase
		noError(t, json.Unmarshal(scanner.Bytes(), &c))
		cases = append(cases, c)
	}
	noError(t, scanner.Err())
	return cases
}

// openWithRecordedLevels 打开一个 Swift 时代的数据库，并把内容块的等级放回文件里原来的样子：第六条迁移会按同一信息统一等级
// （ADR-0024），而这里要比较的是"同样的等级之下，两个实现的输出相同"。
func openWithRecordedLevels(t *testing.T, dir string) *Store {
	t.Helper()
	db, err := sql.Open("sqlite", filepath.Join(dir, DatabaseFileName))
	noError(t, err)
	levels := map[int64]sql.NullInt64{}
	rows, err := db.Query("SELECT id, privacy_level FROM block")
	noError(t, err)
	for rows.Next() {
		var id int64
		var level sql.NullInt64
		noError(t, rows.Scan(&id, &level))
		levels[id] = level
	}
	noError(t, errors.Join(rows.Err(), rows.Close(), db.Close()))
	s := openStoreAt(t, dir)
	noError(t, s.write(ctxBg, func(tx *sql.Tx) error {
		// 旧版没有类别这一层：开放全部类别，比较的才是同样的权限。
		for _, category := range memoryCategories {
			if _, err := tx.Exec(`INSERT OR REPLACE INTO access_grant (principal, scope, max_level, sensitive_confirmed, allows_images, updated_at)
				SELECT principal, 'memory:' || ?, max_level, sensitive_confirmed, 0, updated_at FROM access_grant WHERE scope = 'observation'`, category); err != nil {
				return err
			}
		}
		for id, level := range levels {
			if _, err := tx.Exec("UPDATE block SET privacy_level = ? WHERE id = ? AND privacy_level IS NOT ?", level, id, level); err != nil {
				return err
			}
		}
		return nil
	}))
	return s
}

func TestOverview_MatchesTheSwiftImplementationOnSyntheticDatabases(t *testing.T) {
	type tally struct{ cases, identical, denied, segments, excerpts, drafts, background, grouped, filtered int }
	var total tally
	var mismatches []string
	for _, name := range overviewGoldenDatabases {
		// 经存储层的接管路径打开 Swift 时代的数据库（GRDB 创建，迁移 v1–v7）。
		dir := fixtureDir(t, filepath.Join("overview", name))
		s := openWithRecordedLevels(t, dir)
		cases := readOverviewGolden(t, name)
		if len(cases) < 100 {
			t.Fatalf("%s: only %d golden cases", name, len(cases))
		}
		var sub tally
		for i := range cases {
			c := &cases[i]
			sub.cases++
			principal := overviewPrincipal(t, c.Principal)
			result, _, err := s.perceptionOverview(
				ctxBg, principal, c.From, c.To, overviewBudget(t, c.Unit, c.Budget), overview.DefaultParameters(),
			)
			if c.Error != nil {
				// Swift：`accessDenied <主体标识> <范围>`。
				var denied *domain.Error
				if !errors.As(err, &denied) || !errors.Is(err, domain.ErrAccessDenied) ||
					"accessDenied "+denied.Principal+" "+denied.Scope != *c.Error {
					mismatches = append(mismatches, fmt.Sprintf("%s %s: Swift %q, Go %v", name, c, *c.Error, err))
					continue
				}
				sub.denied++
				sub.identical++
				continue
			}
			if err != nil {
				mismatches = append(mismatches, fmt.Sprintf("%s %s: Go failed: %v", name, c, err))
				continue
			}
			location, err := time.LoadLocation(c.TimeZone)
			noError(t, err)
			if rendered := result.Render(location); rendered != *c.Rendered {
				mismatches = append(mismatches, fmt.Sprintf("%s %s: rendered text differs\n--- Go\n%s--- Swift\n%s", name, c, rendered, *c.Rendered))
				continue
			}
			encoded, err := json.Marshal(documentOf(&result))
			noError(t, err)
			if diff := firstDifference("overview", jsonTree(t, encoded), jsonTree(t, c.Overview)); diff != "" {
				mismatches = append(mismatches, fmt.Sprintf("%s %s: structure differs at %s", name, c, diff))
				continue
			}
			sub.identical++
			if result.IsFiltered {
				sub.filtered++
			}
			sub.segments += len(result.Segments)
			for j := range result.Segments {
				segment := &result.Segments[j]
				if segment.GroupedByWindow {
					sub.grouped++
				}
				sub.background += len(segment.BackgroundWindows)
				for _, excerpt := range segment.AllExcerpts() {
					sub.excerpts++
					if excerpt.IsDraft {
						sub.drafts++
					}
				}
			}
		}
		t.Logf("%s: %d of %d identical to the Swift output (%d denied on both sides; %d segments, %d excerpts)",
			name, sub.identical, sub.cases, sub.denied, sub.segments, sub.excerpts)
		total.cases += sub.cases
		total.identical += sub.identical
		total.denied += sub.denied
		total.segments += sub.segments
		total.excerpts += sub.excerpts
		total.drafts += sub.drafts
		total.background += sub.background
		total.grouped += sub.grouped
		total.filtered += sub.filtered
	}
	t.Logf("total: %d of %d identical (%d denied; %d filtered views; %d segments, %d grouped by window; %d excerpts, %d drafts; %d background windows)",
		total.identical, total.cases, total.denied, total.filtered, total.segments, total.grouped, total.excerpts, total.drafts, total.background)
	for i, mismatch := range mismatches {
		if i == 5 {
			t.Errorf("… and %d more", len(mismatches)-i)
			break
		}
		t.Error(mismatch)
	}
	// 黄金数据要真的覆盖到这些路径：否则"全部一致"说明不了什么。
	if total.denied == 0 || total.filtered == 0 || total.grouped == 0 || total.background == 0 || total.excerpts < 1000 {
		t.Errorf("golden data no longer covers denied / filtered / grouped / background cases: %+v", total)
	}
}
