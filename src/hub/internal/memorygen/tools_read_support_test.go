package memorygen

import (
	"context"
	"sort"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 读取工具的直接测试用的环境：只有 10 个读取工具（不依赖 Writer），并记下交给读后分类队列的数据。
// 走的仍是完整路径（脚本化执行器 → 宿主的参数校验与结果封装 → 工具 → 存储层）。

var rtReadToolBuilders = []func(ToolEnvironment) (toolloop.Tool, error){
	newGetPerceptionOverviewTool,
	newSearchObservationsTool, newGetObservationTool,
	newSearchActivitiesTool, newGetActivityTool,
	newSearchMemoriesTool, newGetMemoryTool, newGetMemoryEvidenceTool,
	newSearchPersonTool, newGetPersonTool,
}

type rtHarness struct {
	t          testing.TB
	Store      *store.Store
	Ledger     *RunReadLedger
	Evidence   *RunEvidenceIndex
	Classifier *RunReadClassifier
	Catalog    toolloop.Catalog

	mu                     sync.Mutex
	classifiedObservations []string
	classifiedBlocks       []int64
}

// newRTHarness 建环境。
func newRTHarness(t testing.TB, s *store.Store) *rtHarness {
	t.Helper()
	h := &rtHarness{t: t, Store: s, Ledger: NewRunReadLedger(), Evidence: NewRunEvidenceIndex()}
	h.Classifier = NewRunReadClassifier(context.Background(), ReadClassification{
		Observations: func(_ context.Context, ids []string) {
			h.mu.Lock()
			defer h.mu.Unlock()
			h.classifiedObservations = append(h.classifiedObservations, ids...)
		},
		Blocks: func(_ context.Context, ids []int64) {
			h.mu.Lock()
			defer h.mu.Unlock()
			h.classifiedBlocks = append(h.classifiedBlocks, ids...)
		},
	})
	environment := ToolEnvironment{
		Store: s, Ledger: h.Ledger, Evidence: h.Evidence, Location: time.UTC, Language: LanguageZhHans,
		Policy: DefaultPolicy(), ReadClassifier: h.Classifier,
	}
	tools := make([]toolloop.Tool, len(rtReadToolBuilders))
	for i, build := range rtReadToolBuilders {
		tool, err := build(environment)
		if err != nil {
			t.Fatalf("tool %d: %v", i, err)
		}
		tools[i] = tool
	}
	catalog, err := toolloop.NewCatalog(tools...)
	if err != nil {
		t.Fatalf("catalog: %v", err)
	}
	h.Catalog = catalog
	return h
}

// run 以本机引擎（cloud 为真时以云端引擎）发出一次调用，返回宿主封装后的结果。
func (h *rtHarness) run(cloud bool, resultBudget int, name string, arguments map[string]any) toolloop.Invocation {
	h.t.Helper()
	if arguments == nil {
		arguments = map[string]any{}
	}
	results := fixtureRunCalls(h.t, h.Catalog, cloud, []toolloop.ScriptedCall{toolloop.Call(name, fixtureJSON(arguments))}, resultBudget, 200, 100)
	if len(results) != 1 {
		h.t.Fatalf("%s: got %d results, want 1", name, len(results))
	}
	return results[0]
}

// call 以本机引擎发出一次调用（结果上限 12000 个字符）。
func (h *rtHarness) call(name string, arguments map[string]any) toolloop.Invocation {
	h.t.Helper()
	return h.run(false, 12_000, name, arguments)
}

// text 发出一次调用并取出工具输出的正文（标记之间的部分）；调用必须成功。
func (h *rtHarness) text(name string, arguments map[string]any) string {
	h.t.Helper()
	invocation := h.call(name, arguments)
	if invocation.Outcome != toolloop.OutcomeOK {
		h.t.Fatalf("%s: outcome = %v: %s", name, invocation.Outcome, invocation.Text)
	}
	return fixtureUnwrap(h.t, invocation)
}

// failure 发出一次调用，断言它是工具给出的失败说明，返回说明的正文。
func (h *rtHarness) failure(name string, arguments map[string]any) string {
	h.t.Helper()
	invocation := h.call(name, arguments)
	if invocation.Outcome != toolloop.OutcomeToolError {
		h.t.Fatalf("%s: outcome = %v, want tool_error: %s", name, invocation.Outcome, invocation.Text)
	}
	return fixtureUnwrap(h.t, invocation)
}

// classified 等读后分类的队列清空，返回到目前为止交给它的感知数据与内容块（各自排序）。
func (h *rtHarness) classified() (observations []string, blocks []int64) {
	h.t.Helper()
	h.Classifier.Drain(5 * time.Second)
	h.mu.Lock()
	defer h.mu.Unlock()
	observations = append([]string(nil), h.classifiedObservations...)
	blocks = append([]int64(nil), h.classifiedBlocks...)
	sort.Strings(observations)
	sort.Slice(blocks, func(i, j int) bool { return blocks[i] < blocks[j] })
	return observations, blocks
}

// rtExpectText 逐字节比较。
func rtExpectText(t testing.TB, what, got, want string) {
	t.Helper()
	if got != want {
		t.Errorf("%s mismatch\n--- got ---\n%s\n--- want ---\n%s", what, got, want)
	}
}

// rtExpectDisclosure 核对账本里的披露概况：maxLevel 为 -1 表示没有读到已分类的内容。
func rtExpectDisclosure(t testing.TB, ledger *RunReadLedger, maxLevel int, unclassified bool, reads int) {
	t.Helper()
	disclosure := ledger.Disclosure()
	got := -1
	if disclosure.MaxLevel != nil {
		got = int(*disclosure.MaxLevel)
	}
	if got != maxLevel || disclosure.IncludesUnclassified != unclassified || ledger.Reads() != reads {
		t.Errorf("ledger = (max %d, unclassified %v, reads %d), want (max %d, unclassified %v, reads %d)",
			got, disclosure.IncludesUnclassified, ledger.Reads(), maxLevel, unclassified, reads)
	}
}

// rtStringsEqual、rtIDsEqual 比较两个切片。
func rtStringsEqual(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func rtIDsEqual(a, b []int64) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// 派生数据的测试数据直接用存储层的写接口建（写入工具不归这一块）。

var rtAgentAuthor = domain.AuthorAgent("rt-run")

func rtInherited(level *domain.PrivacyLevel) store.DerivedPrivacy {
	return store.InheritedPrivacy(store.PrivacyFloor{Level: level})
}

// rtAddActivity 新建一条活动（写入时间是 at），返回标识。
func rtAddActivity(t testing.TB, s *store.Store, write store.ActivityWrite, links []store.LinkWrite, author domain.WriteAuthor, at time.Time) string {
	t.Helper()
	outcome, err := s.UpsertActivity(fixtureContext, write, links, author, at)
	if err != nil {
		t.Fatalf("upsert activity: %v", err)
	}
	if outcome.ID == "" {
		t.Fatalf("activity was not written: %+v", outcome)
	}
	return outcome.ID
}

// rtAddMemory 新建一条记忆，返回标识。
func rtAddMemory(t testing.TB, s *store.Store, write store.MemoryWrite, links []store.LinkWrite, author domain.WriteAuthor, at time.Time) string {
	t.Helper()
	creation, err := s.CreateMemory(fixtureContext, write, links, author, at)
	if err != nil {
		t.Fatalf("create memory: %v", err)
	}
	return creation.ID
}

// rtAddPerson 新建一份人物档案，返回记录。
func rtAddPerson(t testing.TB, s *store.Store, write store.PersonWrite, memories []string, author domain.WriteAuthor, at time.Time) store.PersonRecord {
	t.Helper()
	person, err := s.CreatePerson(fixtureContext, write, nil, memories, author, at)
	if err != nil {
		t.Fatalf("create person: %v", err)
	}
	return person
}
