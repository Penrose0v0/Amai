package privacy

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
)

// 派生数据（记忆、活动、笔记）的按需分类。对应 DerivedOnDemandClassificationTests。
//
// 存储层的派生数据接口还没有移植，这里用一个内存里的替身：它实现 Swift 的 unclassifiedDerived / applyDerivedClassification
// 的可见语义（只返回、只改写仍未分类且不是用户设定的条目）。"分类之后下游按授权读到"那一段依赖存储层的读取接口，
// 在这里验证不了，留给 store 合入之后的集成测试。

type derivedRow struct {
	text, context string
	level         *domain.PrivacyLevel
	basis         domain.PrivacyBasis
}

type derivedStore struct {
	mu      sync.Mutex
	rows    map[DerivedTarget]*derivedRow
	applied []map[DerivedTarget]domain.PrivacyLevel
	failing bool
}

func newDerivedStore() *derivedStore { return &derivedStore{rows: map[DerivedTarget]*derivedRow{}} }

func (d *derivedStore) add(target DerivedTarget, text, context string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.rows[target] = &derivedRow{text: text, context: context, basis: domain.BasisRule("migration")}
}

func (d *derivedStore) setUser(target DerivedTarget, level domain.PrivacyLevel) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.rows[target].level, d.rows[target].basis = &level, domain.BasisUser
}

func (d *derivedStore) level(target DerivedTarget) int {
	d.mu.Lock()
	defer d.mu.Unlock()
	return levelValue(d.rows[target].level)
}

func (d *derivedStore) UnclassifiedDerived(_ context.Context, targets []DerivedTarget) ([]DerivedItem, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.failing {
		return nil, errors.New("store failure")
	}
	var items []DerivedItem
	for _, target := range targets {
		if row, ok := d.rows[target]; ok && row.level == nil && !row.basis.IsUser() {
			items = append(items, DerivedItem{Target: target, Text: row.text, Context: row.context})
		}
	}
	return items, nil
}

func (d *derivedStore) ApplyDerivedClassification(_ context.Context, levels map[DerivedTarget]domain.PrivacyLevel, basis domain.PrivacyBasis) (int, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.applied = append(d.applied, levels)
	written := 0
	for target, level := range levels {
		row, ok := d.rows[target]
		if !ok || !level.IsSemantic() || row.level != nil || row.basis.IsUser() {
			continue
		}
		value := level
		row.level, row.basis = &value, basis
		written++
	}
	return written, nil
}

// 旧数据的替身没有类别：真正的行为由 topics_service_test.go 在主数据库上验证。
func (d *derivedStore) DerivedMissingTopics(context.Context, domain.Principal, []DerivedTarget) ([]DerivedItem, error) {
	return nil, nil
}

func (d *derivedStore) ApplyDerivedTopics(context.Context, DerivedItem, []domain.Topics) (bool, error) {
	return false, errors.New("not expected")
}

var (
	legacyMemory = DerivedTarget{Kind: DerivedMemory, ID: "m-1"}
	legacyNote   = DerivedTarget{Kind: DerivedNote, ID: "n-1"}
)

func legacy() *derivedStore {
	derived := newDerivedStore()
	derived.add(legacyMemory, "在做 Amai 的重构", "memory · work / Amai")
	derived.add(legacyNote, "我自己的工作笔记", "note · category:work")
	return derived
}

func derivedService(t *testing.T, derived DerivedStore, classifier Classifier, principal string) *Service {
	t.Helper()
	database := openStore(t)
	if principal != "" {
		authorize(t, database, principal)
	}
	service := NewService(database, derived, func(context.Context) Availability { return Available(classifier, principal) }, testOptions())
	t.Cleanup(service.Close)
	return service
}

func TestDerived_LegacyMemoriesAreClassifiedOnDemand(t *testing.T) {
	derived := legacy()
	fake := newFake(domain.Personal)
	service := derivedService(t, derived, fake, "fake-cloud")
	outcome := service.ClassifyDerived(background, []DerivedTarget{legacyMemory, legacyNote}, "downstream:search_memory", domain.External("mcp:x"))
	// 记忆与笔记在不同的位置（分区 / 小节），各成一组、各一批。
	if outcome.Outcome != OutcomeOK || outcome.Requested != 2 || outcome.Classified != 2 || outcome.Contexts != 2 || fake.calls() != 2 {
		t.Fatalf("outcome = %+v, calls = %d", outcome, fake.calls())
	}
	if derived.level(legacyMemory) != 1 || derived.level(legacyNote) != 1 {
		t.Fatal("the memory or the note was not classified")
	}
	// 依据是分类器。
	if derived.rows[legacyNote].basis != domain.BasisModel("fake-cloud") {
		t.Fatalf("basis = %q", derived.rows[legacyNote].basis)
	}
	// 已分类的不再分类。
	again := service.ClassifyDerived(background, []DerivedTarget{legacyMemory, legacyNote}, "downstream:search_memory", domain.Principal{})
	if fake.calls() != 2 || again.Requested != 0 {
		t.Fatalf("calls = %d, again = %+v", fake.calls(), again)
	}
	// 交给分类器的窗口：固定的应用名，位置作为标题，正文是待评条目；局部编号，不是数据库标识。
	windows := map[string]Window{}
	for _, batch := range fake.seen() {
		for _, window := range batch.Windows {
			windows[*window.WindowTitle] = window
		}
	}
	memory := windows["memory · work / Amai"]
	if *memory.AppName != "Amai memory (notes Amai keeps about the user)" || memory.BundleID != nil || memory.NeedsApp || memory.NeedsTitle ||
		!memory.ContentBelongsToApp || memory.ContextID != -1 || memory.ObservationID != "" {
		t.Fatalf("window = %+v", memory)
	}
	if !reflect.DeepEqual(memory.Blocks, []Block{{ID: 1, Kind: "derived", Text: "在做 Amai 的重构", Pending: true}}) {
		t.Fatalf("blocks = %+v", memory.Blocks)
	}
	if note := windows["note · category:work"]; note.ContextID != -2 || note.Blocks[0].ID != 2 {
		t.Fatalf("note window = %+v", note)
	}
}

// 派生数据的分类请求与感知数据用同一份系统提示；用户消息的写法逐字节固定。
func TestDerived_ThePromptIsTheOrderedOne(t *testing.T) {
	derived := legacy()
	derived.add(DerivedTarget{DerivedMemory, "m-2"}, "和森爱子合写一篇 CHI 论文", "memory · work / Amai")
	model := llmtest.New(func(_ context.Context, _ int, request llm.Request) llmtest.Turn {
		return llmtest.Turn{Events: llmtest.Say(scriptedReply(request))}
	}, llmtest.WithIdentifier("local:test"))
	service := derivedService(t, derived, NewOrderedClassifier(model, ModeDirect), "")
	outcome := service.ClassifyDerived(background, []DerivedTarget{legacyMemory, {DerivedMemory, "m-2"}}, "downstream:search_memory", domain.Principal{})
	if outcome.Outcome != OutcomeOK || outcome.Contexts != 1 {
		t.Fatalf("outcome = %+v", outcome)
	}
	requests := model.Requests()
	if len(requests) != 1 || requests[0].System != DirectSystemPrompt() {
		t.Fatalf("%d requests", len(requests))
	}
	want := "Window 1\n- app: Amai memory (notes Amai keeps about the user)\n- title: memory · work / Amai\n" +
		"1. 在做 Amai 的重构\n2. 和森爱子合写一篇 CHI 论文\n\n" +
		"Numbered items to rate: 2. Lines starting with \"-\" are context only.\n" +
		"Answer with exactly 2 integers, one per numbered item, in order, and nothing else: {\"levels\":[...]}"
	if got := requests[0].Messages[0].Text; got != want {
		t.Fatalf("user message:\n got %q\nwant %q", got, want)
	}
	// (i * 7 + 2) % 4：第 1 项 L2，第 2 项 L1。
	if derived.level(legacyMemory) != 2 || derived.level(DerivedTarget{DerivedMemory, "m-2"}) != 1 {
		t.Fatalf("levels = %d, %d", derived.level(legacyMemory), derived.level(DerivedTarget{DerivedMemory, "m-2"}))
	}
}

func TestDerived_AFailedOrUnauthorizedClassificationKeepsLegacyMemoriesUnclassified(t *testing.T) {
	derived := legacy()
	// 没有授权：不调用。
	unauthorizedFake := newFake(domain.Personal)
	database := openStore(t)
	service := NewService(database, derived, func(context.Context) Availability { return Available(unauthorizedFake, "fake-cloud") }, testOptions())
	defer service.Close()
	unauthorized := service.ClassifyDerived(background, []DerivedTarget{legacyMemory}, "downstream:t", domain.Principal{})
	if unauthorized.Outcome != OutcomeUnauthorized || unauthorized.Remaining != 1 || unauthorizedFake.calls() != 0 {
		t.Fatalf("unauthorized = %+v", unauthorized)
	}

	authorize(t, database, "fake-cloud")
	broken := newFake(domain.Personal)
	broken.fails = true
	failing := NewService(database, derived, func(context.Context) Availability { return Available(broken, "fake-cloud") }, testOptions())
	defer failing.Close()
	failed := failing.ClassifyDerived(background, []DerivedTarget{legacyMemory}, "downstream:t", domain.Principal{})
	if failed.Outcome != OutcomeFailed || failed.Remaining != 1 || derived.level(legacyMemory) != -1 {
		t.Fatalf("failed = %+v", failed)
	}
	// 没有分类器。
	none := NewService(database, derived, func(context.Context) Availability { return Unavailable(ReasonNotConfigured) }, testOptions())
	defer none.Close()
	if unavailable := none.ClassifyDerived(background, []DerivedTarget{legacyMemory}, "downstream:t", domain.Principal{}); unavailable.Outcome != OutcomeUnavailable || unavailable.Remaining != 1 {
		t.Fatalf("unavailable = %+v", unavailable)
	}
	// 三次请求各有一条记录：一次失败，两次没有调用。
	groups := stats(t, database)
	if len(groups) != 1 || groups[0].Events != 3 || groups[0].Failed != 1 || groups[0].Skipped != 2 {
		t.Fatalf("stats = %+v", groups)
	}
	// 一部分分好：partial。
	half := legacy()
	dropping := newFake(domain.Personal)
	dropping.answer = func(batch Batch) (Result, error) {
		if *batch.Windows[0].WindowTitle == "note · category:work" {
			return Result{}, ErrLengthMismatch
		}
		return constantResult(batch, domain.Sensitive), nil
	}
	partial := NewService(database, half, func(context.Context) Availability { return Available(dropping, "") }, testOptions())
	defer partial.Close()
	if outcome := partial.ClassifyDerived(background, []DerivedTarget{legacyMemory, legacyNote}, "downstream:t", domain.Principal{}); outcome.Outcome != OutcomePartial ||
		outcome.Remaining != 1 || outcome.Classified != 1 || half.level(legacyMemory) != 2 || half.level(legacyNote) != -1 {
		t.Fatalf("partial = %+v", outcome)
	}
}

func TestDerived_AUserSetLevelIsNeverTouched(t *testing.T) {
	derived := legacy()
	derived.setUser(legacyMemory, domain.Shareable)
	fake := newFake(domain.Sensitive)
	outcome := derivedService(t, derived, fake, "fake-cloud").ClassifyDerived(background, []DerivedTarget{legacyMemory}, "downstream:t", domain.Principal{})
	if fake.calls() != 0 || outcome.Requested != 0 || derived.level(legacyMemory) != 0 {
		t.Fatalf("calls = %d, outcome = %+v", fake.calls(), outcome)
	}
}

// 同一条派生数据的并发请求合并成一次模型调用。
func TestDerived_ConcurrentRequestsShareOneClassification(t *testing.T) {
	derived := legacy()
	fake := newFake(domain.Personal)
	fake.delay = 200 * time.Millisecond
	service := derivedService(t, derived, fake, "")
	const requests = 12
	outcomes := make([]Outcome, requests)
	var wait sync.WaitGroup
	wait.Add(1)
	go func() {
		defer wait.Done()
		outcomes[0] = service.ClassifyDerived(background, []DerivedTarget{legacyMemory, legacyNote}, "downstream:search_memory", domain.Principal{})
	}()
	time.Sleep(50 * time.Millisecond)
	for i := 1; i < requests; i++ {
		wait.Add(1)
		go func() {
			defer wait.Done()
			targets := []DerivedTarget{legacyMemory}
			if i%2 == 0 {
				targets = []DerivedTarget{legacyNote, legacyMemory}
			}
			outcomes[i] = service.ClassifyDerived(background, targets, "assistant:recall", domain.Assistant())
		}()
	}
	wait.Wait()
	if fake.calls() != 2 {
		t.Fatalf("the model was called %d times for two groups", fake.calls())
	}
	for i, outcome := range outcomes {
		if outcome.Outcome != OutcomeOK || outcome.Remaining != 0 {
			t.Fatalf("request %d: %+v", i, outcome)
		}
		if i > 0 && outcome.Joined != outcome.Requested {
			t.Fatalf("request %d did not join: %+v", i, outcome)
		}
	}
	if len(derived.applied) != 2 {
		t.Fatalf("%d writes", len(derived.applied))
	}
}

// 派生数据的存储接口还没有接上时：有请求就以 failed 结束，不调用模型。
func TestDerived_WithoutADerivedStoreTheRequestFails(t *testing.T) {
	fake := newFake(domain.Personal)
	service := derivedService(t, nil, fake, "")
	if outcome := service.ClassifyDerived(background, []DerivedTarget{legacyMemory}, "downstream:t", domain.Principal{}); outcome.Outcome != OutcomeFailed || fake.calls() != 0 {
		t.Fatalf("outcome = %+v", outcome)
	}
	if outcome := service.ClassifyDerived(background, nil, "downstream:t", domain.Principal{}); outcome.Outcome != OutcomeOK {
		t.Fatalf("empty = %+v", outcome)
	}
	// 存储出错：与没有未分类的条目一样，直接返回（与 Swift 的 `try?` 相同）。
	broken := legacy()
	broken.failing = true
	if outcome := derivedService(t, broken, fake, "").ClassifyDerived(background, []DerivedTarget{legacyMemory}, "downstream:t", domain.Principal{}); outcome.Outcome != OutcomeOK || fake.calls() != 0 {
		t.Fatalf("outcome = %+v", outcome)
	}
	if (DerivedTarget{DerivedActivity, "a-1"}).Key() != "activity:a-1" || legacyMemory.Key() != "memory:m-1" || legacyNote.Key() != "note:n-1" {
		t.Fatal("derived keys")
	}
}

// MARK: 工厂

func fakeExecutable(t *testing.T, home string) string {
	t.Helper()
	directory := filepath.Join(home, ".claude", "local")
	if err := os.MkdirAll(directory, 0o755); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(directory, "claude")
	if err := os.WriteFile(path, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestFactory_TheClassifierFollowsTheMemoryModel(t *testing.T) {
	cloud := llmtest.New(llmtest.Turns(), llmtest.WithIdentifier("anthropic:claude-sonnet-5-5"), llmtest.OffDevice())
	plan := llmtest.New(llmtest.Turns(), llmtest.WithIdentifier("chatgpt-plan:gpt-6.2-sol"), llmtest.OffDevice())
	home := t.TempDir()

	// 未配置（以及认不出来的取值，含已移除的 `local`）：没有分类器。
	for _, mode := range []EngineMode{EngineUnconfigured, "local", "something-else"} {
		if got := MakeClassifier(EngineConfiguration{Mode: mode}, FactoryContext{}); got.Classifier != nil || got.Reason != "not configured" {
			t.Fatalf("%q = %+v", mode, got)
		}
	}

	// API Key：没有 Key 时不可用；有时是按顺序输出的直接四分类，主体名是模型标识。
	for _, context := range []FactoryContext{{}, {APIKeyModel: func() llm.Model { return nil }}} {
		if got := MakeClassifier(EngineConfiguration{Mode: EngineAPIKey}, context); got.Classifier != nil || got.Reason != "no api key" {
			t.Fatalf("api key without a key = %+v", got)
		}
	}
	got := MakeClassifier(EngineConfiguration{Mode: EngineAPIKey}, FactoryContext{APIKeyModel: func() llm.Model { return cloud }})
	ordered, ok := got.Classifier.(*OrderedClassifier)
	if !ok || ordered.Mode != ModeDirect || got.PrincipalName != "anthropic:claude-sonnet-5-5" ||
		ordered.Identifier() != "anthropic:claude-sonnet-5-5#p6-ordered" || ordered.Options != DefaultOrderedOptions() {
		t.Fatalf("api key = %+v", got)
	}
	// 模型包在外发闸门里：发出去之前再做一次凭据替换。
	if _, gated := ordered.Model.(*llm.GatedModel); !gated {
		t.Fatalf("the cloud model is not gated: %T", ordered.Model)
	}
	// 指向本机的外部模型服务（回环地址）：同样分类，访问主体是本机，不需要授权。
	onDevice := llmtest.New(llmtest.Turns(), llmtest.WithIdentifier("openai:qwen3.5"))
	got = MakeClassifier(EngineConfiguration{Mode: EngineAPIKey}, FactoryContext{APIKeyModel: func() llm.Model { return onDevice }})
	if got.Classifier == nil || got.PrincipalName != "" {
		t.Fatalf("on-device service = %+v", got)
	}

	// ChatGPT 订阅：没有会话、或没有选模型时不可用。
	for _, attempt := range []struct {
		configuration EngineConfiguration
		context       FactoryContext
	}{
		{EngineConfiguration{Mode: EngineChatGPTPlan, ChatGPTModel: "gpt-6.2-sol"}, FactoryContext{}},
		{EngineConfiguration{Mode: EngineChatGPTPlan}, FactoryContext{ChatGPTModel: func() llm.Model { return plan }}},
		{EngineConfiguration{Mode: EngineChatGPTPlan, ChatGPTModel: "gpt-6.2-sol"}, FactoryContext{ChatGPTModel: func() llm.Model { return nil }}},
	} {
		if got := MakeClassifier(attempt.configuration, attempt.context); got.Classifier != nil || got.Reason != "chatgpt not available here" {
			t.Fatalf("chatgpt = %+v", got)
		}
	}
	got = MakeClassifier(EngineConfiguration{Mode: EngineChatGPTPlan, ChatGPTModel: "gpt-6.2-sol"}, FactoryContext{ChatGPTModel: func() llm.Model { return plan }})
	if got.Classifier == nil || got.PrincipalName != "chatgpt-plan:gpt-6.2-sol" {
		t.Fatalf("chatgpt = %+v", got)
	}

	// Claude 订阅：找不到程序时不可用；指定的路径不可执行时不回退。
	if got := MakeClassifier(EngineConfiguration{Mode: EngineClaudeCode, ClaudeCodeModel: "sonnet", ClaudeCodePath: "/nonexistent/claude"}, FactoryContext{Home: home}); got.Reason != "claude not found" {
		t.Fatalf("claude = %+v", got)
	}
	executable := fakeExecutable(t, home)
	temporary := t.TempDir()
	got = MakeClassifier(EngineConfiguration{Mode: EngineClaudeCode, ClaudeCodeModel: " sonnet "}, FactoryContext{Home: home, TemporaryDirectory: temporary})
	ordered, ok = got.Classifier.(*OrderedClassifier)
	if !ok || got.PrincipalName != "claude-code:sonnet" || ordered.Identifier() != "claude-code:sonnet#p6-ordered" || ordered.Mode != ModeDirect {
		t.Fatalf("claude = %+v", got)
	}
	if info, err := os.Stat(filepath.Join(temporary, "amai-privacy-classifier")); err != nil || !info.IsDir() {
		t.Fatalf("the working directory was not created: %v", err)
	}
	if !strings.HasSuffix(executable, ".claude/local/claude") || !ordered.Model.SendsDataOffDevice() || ordered.Model.SupportsTools() {
		t.Fatal("claude model")
	}
}
