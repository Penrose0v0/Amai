package privacy

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 用真实模型测量类别判定（默认跳过；`AMAI_LIVE_CLASSIFIER=sonnet` 时用本机已登录的 `claude`，只发送
// eval/benchmark/datasets/privacy 里的虚构内容）。两种问法各跑 `AMAI_LIVE_REPEAT` 次（缺省 1），逐条结果写进
// `AMAI_LIVE_OUT`，并集的漏标与多标由 eval/benchmark/tools/topics_votes.py 计分。
// 这是测量：测试只断言每次调用都有合格的输出，不断言准确率。

type topicCase struct {
	ID    string
	Batch Batch
	// Items：待评条目 → 它在标注里的编号。
	Items map[Target]string
}

func datasetFile(t *testing.T, name string, into any) {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "eval", "benchmark", "datasets", "privacy", name))
	if err == nil {
		err = json.Unmarshal(data, into)
	}
	if err != nil {
		t.Fatal(err)
	}
}

// topicCases 把两个数据集变成一个窗口一批的输入（与 App 的按需分类相同）。金标准是 L4 的行不给模型。
func topicCases(t *testing.T) []topicCase {
	t.Helper()
	var e11 struct {
		Windows []struct {
			AppName  string  `json:"appName"`
			BundleID string  `json:"bundleId"`
			Title    *string `json:"title"`
			Lines    []struct {
				Gold int    `json:"gold"`
				Text string `json:"text"`
			} `json:"lines"`
		} `json:"windows"`
	}
	datasetFile(t, "e11-privacy-dev.json", &e11)
	var boundary struct {
		Windows []struct {
			App   string `json:"app"`
			Title string `json:"title"`
			Items []struct {
				ID   string `json:"id"`
				Text string `json:"text"`
			} `json:"items"`
		} `json:"windows"`
	}
	extra, name := "topics-boundary.json", "boundary"
	if held := os.Getenv("AMAI_LIVE_DATASET"); held != "" {
		// 独立编写的验证集：方案冻结之后才使用，不与开发集混在一起。
		extra, name = "topics-"+held+".json", held
		e11.Windows = nil
	}
	datasetFile(t, extra, &boundary)
	var cases []topicCase
	for i, w := range e11.Windows {
		c := topicCase{ID: fmt.Sprintf("e11-%d", i), Items: map[Target]string{}}
		window := Window{ContextID: int64(i + 1), AppName: &w.AppName, BundleID: &w.BundleID, WindowTitle: w.Title, NeedsApp: true, NeedsTitle: w.Title != nil, ContentBelongsToApp: true}
		c.Items[AppTarget(window.ContextID)] = c.ID + "/app"
		if w.Title != nil {
			c.Items[TitleTarget(window.ContextID)] = c.ID + "/title"
		}
		for j, line := range w.Lines {
			if line.Gold == 4 {
				continue
			}
			window.Blocks = append(window.Blocks, Block{ID: int64(j + 1), Kind: "ocr_line", Text: line.Text, Pending: true})
			c.Items[BlockTarget(int64(j+1))] = c.ID + "/" + strconv.Itoa(j)
		}
		c.Batch = Batch{Windows: []Window{window}}
		cases = append(cases, c)
	}
	for i, w := range boundary.Windows {
		c := topicCase{ID: fmt.Sprintf("%s-%d", name, i), Items: map[Target]string{}}
		window := Window{ContextID: int64(i + 1), AppName: &w.App, BundleID: store.Str("test." + strings.ToLower(strings.ReplaceAll(w.App, " ", ""))), WindowTitle: &w.Title, ContentBelongsToApp: true}
		for j, item := range w.Items {
			window.Blocks = append(window.Blocks, Block{ID: int64(j + 1), Kind: "ocr_line", Text: item.Text, Pending: true})
			c.Items[BlockTarget(int64(j+1))] = item.ID
		}
		c.Batch = Batch{Windows: []Window{window}}
		cases = append(cases, c)
	}
	// 生产环境一批最多 20 个条目，这里的窗口多数更小：AMAI_LIVE_WINDOWS=4 把几个窗口合成一批，核对批次变大时不漏。
	merge, _ := strconv.Atoi(os.Getenv("AMAI_LIVE_WINDOWS"))
	if merge <= 1 {
		return cases
	}
	var merged []topicCase
	next := int64(1)
	for start := 0; start < len(cases); start += merge {
		c := topicCase{ID: cases[start].ID + "+", Items: map[Target]string{}}
		for _, part := range cases[start:min(start+merge, len(cases))] {
			window := part.Batch.Windows[0]
			old := window.ContextID
			window.ContextID = next
			next++
			for target, id := range part.Items {
				if target.Kind != TargetBlock && target.ID == old {
					c.Items[Target{Kind: target.Kind, ID: window.ContextID}] = id
				}
			}
			for i, block := range window.Blocks {
				window.Blocks[i].ID = next
				c.Items[BlockTarget(next)] = part.Items[BlockTarget(block.ID)]
				next++
			}
			c.Batch.Windows = append(c.Batch.Windows, window)
		}
		merged = append(merged, c)
	}
	return merged
}

type topicResult struct {
	Item      string   `json:"item"`
	Condition string   `json:"condition"`
	Repeat    int      `json:"repeat"`
	Level     int      `json:"level"`
	Topics    []string `json:"topics"`
	Judged    bool     `json:"judged"`
}

type topicRun struct {
	Model     string        `json:"model"`
	StartedAt time.Time     `json:"startedAt"`
	Results   []topicResult `json:"results"`
	// Usage：条件 → 调用次数、失败次数、输入与输出 token。
	Usage map[string]*topicUsage `json:"usage"`
}

type topicUsage struct {
	Calls        int     `json:"calls"`
	Failed       int     `json:"failed"`
	InputTokens  int     `json:"inputTokens"`
	OutputTokens int     `json:"outputTokens"`
	Seconds      float64 `json:"seconds"`
}

func TestLiveTopics(t *testing.T) {
	model := os.Getenv("AMAI_LIVE_CLASSIFIER")
	if model == "" {
		t.Skip("set AMAI_LIVE_CLASSIFIER=<claude model alias> to run against the real model")
	}
	repeats, _ := strconv.Atoi(os.Getenv("AMAI_LIVE_REPEAT"))
	availability := MakeClassifier(EngineConfiguration{Mode: EngineClaudeCode, ClaudeCodeModel: model}, FactoryContext{TemporaryDirectory: t.TempDir()})
	base, ok := availability.Classifier.(*OrderedClassifier)
	if !ok {
		t.Fatal(availability.Reason)
	}
	run := topicRun{Model: availability.PrincipalName, StartedAt: time.Now().UTC(), Usage: map[string]*topicUsage{}}
	cases := topicCases(t)
	// AMAI_LIVE_MODES=topics 只跑其中一种，direct 是等级。
	modes := []OrderedMode{ModeTopics, ModeChecklist}
	if names := os.Getenv("AMAI_LIVE_MODES"); names != "" {
		modes = nil
		for _, name := range strings.Split(names, ",") {
			modes = append(modes, OrderedMode(name))
		}
	}
	var mu sync.Mutex
	var wg sync.WaitGroup
	slots := make(chan struct{}, 6)
	for repeat := range max(1, repeats) {
		// 两种条件交替进行：模型服务随时间的变化对两边相同。
		for _, c := range cases {
			for _, mode := range modes {
				wg.Add(1)
				slots <- struct{}{}
				go func() {
					defer func() { <-slots; wg.Done() }()
					classifier := &OrderedClassifier{Model: base.Model, Mode: mode, Options: base.Options}
					var result Result
					var err error
					started := time.Now()
					failed := 0
					for range 3 {
						if result, err = classifyWithTimeout(background, 2*time.Minute, classifier, c.Batch); err == nil {
							break
						}
						failed++
					}
					mu.Lock()
					defer mu.Unlock()
					u := run.Usage[string(mode)]
					if u == nil {
						u = &topicUsage{}
						run.Usage[string(mode)] = u
					}
					u.Calls++
					u.Failed += failed
					u.Seconds += time.Since(started).Seconds()
					if err != nil {
						t.Errorf("%s %s: %v", c.ID, mode, err)
						return
					}
					if result.Usage != nil {
						u.InputTokens += result.Usage.InputTokens
						u.OutputTokens += result.Usage.OutputTokens
					}
					for target, id := range c.Items {
						topics, judged := result.Topics[target]
						run.Results = append(run.Results, topicResult{
							Item: id, Condition: string(mode), Repeat: repeat, Level: int(result.Levels[target]), Topics: topics.Names(), Judged: judged,
						})
					}
				}()
			}
		}
	}
	wg.Wait()
	slices.SortFunc(run.Results, func(a, b topicResult) int {
		return strings.Compare(fmt.Sprint(a.Condition, a.Repeat, a.Item), fmt.Sprint(b.Condition, b.Repeat, b.Item))
	})
	for name, u := range run.Usage {
		t.Logf("%s: %+v", name, *u)
	}
	if out := os.Getenv("AMAI_LIVE_OUT"); out != "" {
		encoded, err := json.MarshalIndent(run, "", " ")
		if err == nil {
			err = os.WriteFile(out, append(encoded, '\n'), 0o600)
		}
		if err != nil {
			t.Fatal(err)
		}
	}
}
