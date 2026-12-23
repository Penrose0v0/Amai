package privacy

import (
	"encoding/json"
	"fmt"
	"os"
	"slices"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 用真实模型核对 ADR-0024 的两件事（默认跳过；`AMAI_LIVE_CLASSIFIER=sonnet` 时用本机已登录的 `claude`，只发送
// testdata/live-levels.json 里的虚构内容，约 50 次调用）：
//
//   - 长文本分段定级：敏感内容在开头、中间、分段处、结尾时都能评出来；对照组只给开头 300 个字符（旧的做法）；
//   - 同一信息：识别文字与辅助功能文字分开定级时有多少不一致；一起写入时交给模型的条目少多少、等级是否一致。
//
// `AMAI_LIVE_OUT` 给出文件时把逐条结果写成 JSON。这是测量，不是门槛：只对"每一项都有等级"与"同一信息等级一致"断言。
type liveCases struct {
	Filler []string `json:"filler"`
	Long   []struct {
		ID        string              `json:"id"`
		Sensitive string              `json:"sensitive"`
		Expected  domain.PrivacyLevel `json:"expected"`
	} `json:"long"`
	Windows []struct {
		ID    string     `json:"id"`
		App   string     `json:"app"`
		Title string     `json:"title"`
		Lines [][]string `json:"lines"` // [辅助功能的文字, 识别文字（省略时相同）]
	} `json:"windows"`
}

type liveResult struct {
	Case      string `json:"case"`
	Condition string `json:"condition"`
	Expected  int    `json:"expected"`
	Level     int    `json:"level"`
}

func TestLiveLevels(t *testing.T) {
	model := os.Getenv("AMAI_LIVE_CLASSIFIER")
	if model == "" {
		t.Skip("set AMAI_LIVE_CLASSIFIER=<claude model alias> to run against the real model")
	}
	data, err := os.ReadFile("testdata/live-levels.json")
	if err != nil {
		t.Fatal(err)
	}
	var cases liveCases
	if err := json.Unmarshal(data, &cases); err != nil {
		t.Fatal(err)
	}
	availability := MakeClassifier(EngineConfiguration{Mode: EngineClaudeCode, ClaudeCodeModel: model}, FactoryContext{TemporaryDirectory: t.TempDir()})
	if availability.Classifier == nil {
		t.Fatal(availability.Reason)
	}
	options := DefaultServiceOptions()
	options.Logger, options.RequestTimeout = quietLogger(), 5*time.Minute

	// 每个条件一个数据库：互不沿用。
	type entry struct {
		id      string
		ocr, ax []store.BlockWrite
	}
	classify := func(entries []entry, app func(id string) (string, string)) (*store.Store, Outcome) {
		database := openStore(t)
		authorize(t, database, availability.PrincipalName)
		var ids []string
		for i, e := range entries {
			name, windowTitle := app(e.id)
			ids = append(ids, "o-"+e.id)
			if _, err := database.Write(background, store.SealedBatch{Capture: store.CaptureWrite{
				ID: "c-" + e.id, WallTime: at(float64(i * 10)), MonoTime: uint64(i + 1), TriggerKind: "timer", Origin: "test",
				Observations: []store.ObservationWrite{{
					ID: "o-" + e.id, Scope: "window", IsFocused: true, OCRState: "fresh", AXState: "fresh", RedactionVersion: 1,
					Context: store.ContextWrite{AppName: &name, BundleID: store.Str("test." + name), WindowTitle: &windowTitle, CloudCheck: "test"},
					Blocks:  e.ocr, AXBlocks: e.ax,
				}},
			}}); err != nil {
				t.Fatal(err)
			}
		}
		service := newService(t, database, availability.Classifier, availability.PrincipalName, options)
		return database, service.ClassifyObservations(background, ids, "live", domain.Principal{}, 0)
	}
	var results []liveResult
	line := func(i int, text, kind string, height float64) store.BlockWrite {
		return store.BlockWrite{Kind: kind, Text: text, Box: &store.Box{X: 0.1, Y: 0.04 * float64(i), Width: 0.6, Height: height}, CloudCheck: "test"}
	}

	t.Run("long text", func(t *testing.T) {
		filler := strings.Join(cases.Filler, "")
		prefix := func(runes int) string { return string([]rune(filler)[:runes]) }
		place := map[string]func(sensitive string) string{
			"start":  func(s string) string { return s + prefix(700) },
			"middle": func(s string) string { return prefix(420) + s + prefix(350) },
			// 正好跨过第一段的结尾（第 300 个字符）。
			"boundary": func(s string) string { return prefix(300-utf8.RuneCountInString(s)/2) + s + prefix(400) },
			"end":      func(s string) string { return prefix(760) + s },
		}
		expected := map[string]int{}
		var whole, truncated []entry
		add := func(id, text string, level int) {
			expected[id] = level
			whole = append(whole, entry{id: id, ax: []store.BlockWrite{line(0, text, "ax_node", 0.5)}})
			truncated = append(truncated, entry{id: id, ax: []store.BlockWrite{line(0, string([]rune(text)[:300]), "ax_node", 0.5)}})
		}
		positions := []string{"start", "middle", "boundary", "end"}
		for i, c := range cases.Long {
			// 每条敏感内容放两个位置，四种位置各出现同样多次。
			for _, p := range []string{positions[i%4], positions[(i+2)%4]} {
				add(c.ID+"@"+p, place[p](c.Sensitive), int(c.Expected))
			}
		}
		for i := range 4 {
			add(fmt.Sprintf("benign-%d", i), string([]rune(filler)[i*60:i*60+800]), -1)
		}
		for name, entries := range map[string][]entry{"segments": whole, "first 300": truncated} {
			// 每条一个窗口：不互相作上下文。标题只有编号，不提示内容。
			numbers := map[string]string{}
			for i, e := range entries {
				numbers[e.id] = fmt.Sprintf("文稿 %d", i+1)
			}
			database, outcome := classify(entries, func(id string) (string, string) { return "TextEdit", numbers[id] })
			t.Logf("%s: %+v", name, outcome)
			for _, e := range entries {
				detail := observation(t, database, domain.Owner(), "o-"+e.id)
				level := levelValue(detail.AXBlocks[0].PrivacyLevel)
				if level < 0 {
					t.Errorf("%s: %s has no level", name, e.id)
				}
				results = append(results, liveResult{Case: e.id, Condition: name, Expected: expected[e.id], Level: level})
			}
		}
	})

	t.Run("same information", func(t *testing.T) {
		names := map[string][2]string{}
		var ocr, ax, both []entry
		for _, w := range cases.Windows {
			names[w.ID] = [2]string{w.App, w.Title}
			var recognized, nodes []store.BlockWrite
			for i, l := range w.Lines {
				nodes = append(nodes, line(i, l[0], "ax_node", 0.03))
				recognized = append(recognized, line(i, l[len(l)-1], "ocr_line", 0.03))
			}
			ocr = append(ocr, entry{id: w.ID, ocr: recognized})
			ax = append(ax, entry{id: w.ID, ax: nodes})
			both = append(both, entry{id: w.ID, ocr: recognized, ax: nodes})
		}
		app := func(id string) (string, string) { return names[id][0], names[id][1] }
		for name, entries := range map[string][]entry{"ocr only": ocr, "ax only": ax, "both": both} {
			database, outcome := classify(entries, app)
			t.Logf("%s: %+v", name, outcome)
			for _, e := range entries {
				detail := observation(t, database, domain.Owner(), "o-"+e.id)
				for _, half := range []struct {
					name   string
					blocks []store.ObservationBlock
				}{{"ocr", detail.Blocks}, {"ax", detail.AXBlocks}} {
					for i, b := range half.blocks {
						results = append(results, liveResult{Case: fmt.Sprintf("%s#%d", e.id, i), Condition: name + "/" + half.name, Expected: -1, Level: levelValue(b.PrivacyLevel)})
						if name == "both" && levelValue(b.PrivacyLevel) != levelValue(detail.Blocks[i].PrivacyLevel) {
							t.Errorf("%s line %d: the copies have different levels", e.id, i)
						}
					}
				}
			}
		}
	})

	slices.SortStableFunc(results, func(a, b liveResult) int { return strings.Compare(a.Condition+a.Case, b.Condition+b.Case) })
	if out := os.Getenv("AMAI_LIVE_OUT"); out != "" {
		encoded, err := json.MarshalIndent(results, "", " ")
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(out, append(encoded, '\n'), 0o600); err != nil {
			t.Fatal(err)
		}
	}
}
