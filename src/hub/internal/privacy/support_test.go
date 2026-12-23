package privacy

import (
	"context"
	"fmt"
	"io"
	"log/slog"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 测试夹具，对应 Tests/AmaiPrivacyTests 里的辅助类型。数据全部是合成的；时间全部显式给出。

var background = context.Background()

// base：2026-10-19T03:00:00Z
var base = time.Unix(1_792_378_800, 0).UTC()

func at(seconds float64) time.Time {
	return base.Add(time.Duration(seconds * float64(time.Second)))
}

func quietLogger() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }

func openStore(t testing.TB) *store.Store {
	t.Helper()
	database, err := store.Open(background, t.TempDir(), store.Options{
		Now: func() time.Time { return at(100_000) }, Logger: quietLogger(),
	})
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	t.Cleanup(func() { _ = database.Close() })
	return database
}

type ingestSpec struct {
	app, bundle string
	title       *string
	lines       []string
	at          float64
	// 把整体下移（同样的文字换了位置）。
	shift float64
}

var ingestCounter struct {
	sync.Mutex
	next int
}

// ingest 写入一个窗口（一次采集），返回感知数据的标识。行按顺序排在不同的位置。
// 内容声明经过了本地的 L4 检测（存储层摄入时再复检一遍）。
func ingest(t testing.TB, database *store.Store, spec ingestSpec) string {
	t.Helper()
	if spec.app == "" {
		spec.app, spec.bundle = "Notes", "com.apple.Notes"
	}
	ingestCounter.Lock()
	ingestCounter.next++
	id := fmt.Sprintf("obs-%04d", ingestCounter.next)
	ingestCounter.Unlock()
	var blocks []store.BlockWrite
	confidence := float32(0.9)
	for index, text := range spec.lines {
		blocks = append(blocks, store.BlockWrite{
			Text: text, Confidence: &confidence, CloudCheck: "test",
			Box: &store.Box{X: 0.1, Y: 0.05*float64(index) + spec.shift, Width: 0.5, Height: 0.03},
		})
	}
	windowID := uint32(1)
	outcome, err := database.Write(background, store.SealedBatch{Capture: store.CaptureWrite{
		ID: "c-" + id, WallTime: at(spec.at), MonoTime: uint64(spec.at*1e9) + 1, TriggerKind: "click", Origin: "test",
		Observations: []store.ObservationWrite{{
			ID: id, Scope: "window", WindowID: &windowID,
			Context:   store.ContextWrite{AppName: &spec.app, BundleID: &spec.bundle, WindowTitle: spec.title, CloudCheck: "test"},
			IsFocused: true, Blocks: blocks, OCRState: "fresh", RedactionVersion: 1,
		}},
	}})
	if err != nil || outcome.Result != store.Written {
		t.Fatalf("ingest: %v (%+v)", err, outcome)
	}
	return id
}

func title(s string) *string { return &s }

func observation(t testing.TB, database *store.Store, principal domain.Principal, id string) *store.ObservationDetail {
	t.Helper()
	detail, err := database.Observation(background, principal, id)
	if err != nil {
		t.Fatalf("observation %s: %v", id, err)
	}
	return detail
}

// levelsOf 是一条感知数据里各行文字的等级（-1 表示未分类）。
func levelsOf(t testing.TB, database *store.Store, id string) map[string]int {
	t.Helper()
	detail := observation(t, database, domain.Owner(), id)
	if detail == nil {
		t.Fatalf("observation %s not found", id)
	}
	levels := map[string]int{}
	for _, block := range detail.Blocks {
		if _, seen := levels[block.Text]; seen {
			continue
		}
		levels[block.Text] = levelValue(block.PrivacyLevel)
	}
	return levels
}

func levelValue(level *domain.PrivacyLevel) int {
	if level == nil {
		return -1
	}
	return int(*level)
}

func allLevels(t testing.TB, database *store.Store, id string, want int) bool {
	t.Helper()
	levels := levelsOf(t, database, id)
	if len(levels) == 0 {
		return false
	}
	for _, level := range levels {
		if level != want {
			return false
		}
	}
	return true
}

// fakeClassifier 是可编程的假分类器：给每个目标同一个等级；可以变慢、失败、漏项。对应 OnDemandClassificationTests.Fake。
type fakeClassifier struct {
	identifier  string
	level       domain.PrivacyLevel
	delay       time.Duration
	fails       bool
	dropsBlocks bool
	// 待分类块多于这个数时报告个数不符（模拟模型在大批次上数错）；零表示不启用。
	miscountsAbove int
	// 非 nil 时代替默认的回答。
	answer func(batch Batch) (Result, error)

	mu      sync.Mutex
	count   int
	batches []Batch
}

func newFake(level domain.PrivacyLevel) *fakeClassifier {
	return &fakeClassifier{identifier: "fake-cloud", level: level}
}

func (f *fakeClassifier) Identifier() string { return f.identifier }

func (f *fakeClassifier) calls() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.count
}

func (f *fakeClassifier) seen() []Batch {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]Batch(nil), f.batches...)
}

func (f *fakeClassifier) Classify(ctx context.Context, batch Batch) (Result, error) {
	f.mu.Lock()
	f.count++
	f.batches = append(f.batches, batch)
	f.mu.Unlock()
	if f.delay > 0 {
		timer := time.NewTimer(f.delay)
		defer timer.Stop()
		select {
		case <-timer.C:
		case <-ctx.Done():
			return Result{}, ctx.Err()
		}
	}
	if f.fails {
		return Result{}, ErrUnparseable
	}
	pending := 0
	for _, window := range batch.Windows {
		pending += len(window.PendingBlockIDs())
	}
	if f.miscountsAbove > 0 && pending > f.miscountsAbove {
		return Result{}, ErrLengthMismatch
	}
	if f.answer != nil {
		return f.answer(batch)
	}
	result := newResult()
	for target := range batch.Targets() {
		if f.dropsBlocks && target.Kind == TargetBlock {
			continue
		}
		result.Levels[target] = f.level
	}
	result.Usage = &llm.Usage{InputTokens: 100, OutputTokens: 10}
	return result, nil
}

func constantResult(batch Batch, level domain.PrivacyLevel) Result {
	result := newResult()
	for target := range batch.Targets() {
		result.Levels[target] = level
	}
	return result
}

// scriptedModel 是固定回复的模型（标识 "scripted"，用量 10 / 5 / 命中缓存 4）。对应 PrivacyClassificationTests.ScriptedChatModel。
func scriptedModel(reply func(request llm.Request) string) *llmtest.Model {
	return llmtest.New(func(_ context.Context, _ int, request llm.Request) llmtest.Turn {
		return llmtest.Turn{Events: llmtest.Say(reply(request), llm.Usage{InputTokens: 10, OutputTokens: 5, CachedInputTokens: 4})}
	}, llmtest.WithIdentifier("scripted"))
}

func testOptions() ServiceOptions {
	options := DefaultServiceOptions()
	options.Now = func() time.Time { return at(200_000) }
	options.Logger = quietLogger()
	return options
}

// newService 建一个用固定分类器的服务。principal 为空表示本机分类器。
func newService(t testing.TB, database *store.Store, classifier Classifier, principal string, options ServiceOptions) *Service {
	t.Helper()
	service := NewService(database, nil, func(context.Context) Availability { return Available(classifier, principal) }, options)
	t.Cleanup(service.Close)
	return service
}

// everyScope 是屏幕历史、活动记录与六个类别：全部开放的主体不需要判定类别。
func everyScope() []domain.AccessScope {
	scopes := []domain.AccessScope{domain.ScopeObservation, domain.ScopeActivity}
	for _, category := range store.MemoryCategories() {
		scopes = append(scopes, domain.ScopeMemory(category))
	}
	return scopes
}

func authorize(t testing.TB, database *store.Store, name string) {
	t.Helper()
	if err := database.AuthorizeCloudEngine(background, name, false, at(0)); err != nil {
		t.Fatal(err)
	}
}

func stats(t testing.TB, database *store.Store) []store.PrivacyClassificationStatsGroup {
	t.Helper()
	groups, err := database.PrivacyClassificationStats(background, time.Unix(0, 0))
	if err != nil {
		t.Fatal(err)
	}
	return groups
}
