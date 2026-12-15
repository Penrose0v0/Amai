package assistant

import (
	"context"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/host/internal/domain"
	"github.com/Penrose0v0/Amai/host/internal/llm"
	"github.com/Penrose0v0/Amai/host/internal/llm/llmtest"
	"github.com/Penrose0v0/Amai/host/internal/privacy"
	"github.com/Penrose0v0/Amai/host/internal/retrieval"
	"github.com/Penrose0v0/Amai/host/internal/store"
)

// 端到端（Go 内）：真实的主数据库与检索索引（临时目录，合成数据）+ 确定性的假向量 + 唯一的按需分类服务
// （privacy.Service，分类器是假的）+ llmtest 的假模型，走完 Prepare / Ask。

// e2eDerived 把 privacy 包的派生数据接口接到 store 上（privacy 包里的说明：store 合入对应方法之后改成别名，
// 在那之前由装配方做这层转换）。按需分类以 owner 读未分类的原文。
type e2eDerived struct{ store *store.Store }

func e2eTarget(t privacy.DerivedTarget) store.DerivedClassificationTarget {
	switch t.Kind {
	case privacy.DerivedMemory:
		return store.ClassifyMemory(t.ID)
	case privacy.DerivedActivity:
		return store.ClassifyActivity(t.ID)
	default:
		return store.ClassifyNote(t.ID)
	}
}

func (d e2eDerived) UnclassifiedDerived(ctx context.Context, targets []privacy.DerivedTarget) ([]privacy.DerivedItem, error) {
	converted := make([]store.DerivedClassificationTarget, len(targets))
	for i, t := range targets {
		converted[i] = e2eTarget(t)
	}
	items, err := d.store.UnclassifiedDerived(ctx, domain.Owner(), converted)
	if err != nil {
		return nil, err
	}
	out := make([]privacy.DerivedItem, len(items))
	for i, item := range items {
		out[i] = privacy.DerivedItem{
			Target: privacy.DerivedTarget{Kind: privacy.DerivedKind(item.Target.Kind()), ID: item.Target.ID()}, Text: item.Text, Context: item.Context,
		}
	}
	return out, nil
}

func (d e2eDerived) ApplyDerivedClassification(ctx context.Context, levels map[privacy.DerivedTarget]domain.PrivacyLevel, basis domain.PrivacyBasis) (int, error) {
	converted := map[store.DerivedClassificationTarget]domain.PrivacyLevel{}
	for t, level := range levels {
		converted[e2eTarget(t)] = level
	}
	return d.store.ApplyDerivedClassification(ctx, converted, basis)
}

// e2eClassifier 给每条待分类的内容一个等级：正文里有 restrictedWord 的定为 L3，其余 L1。记下看过的正文。
type e2eClassifier struct {
	restrictedWord string
	mu             sync.Mutex
	texts          []string
}

func (c *e2eClassifier) Identifier() string { return "fake-e2e" }

func (c *e2eClassifier) Classify(_ context.Context, batch privacy.Batch) (privacy.Result, error) {
	result := privacy.Result{Levels: map[privacy.Target]domain.PrivacyLevel{}, Reasons: map[privacy.Target]privacy.Reason{}}
	for target := range batch.Targets() {
		result.Levels[target] = domain.Personal
	}
	// 派生数据在批次里是待分类的块（每条一块）。
	for _, window := range batch.Windows {
		for _, block := range window.Blocks {
			if !block.Pending {
				continue
			}
			c.mu.Lock()
			c.texts = append(c.texts, block.Text)
			c.mu.Unlock()
			if strings.Contains(block.Text, c.restrictedWord) {
				result.Levels[privacy.BlockTarget(block.ID)] = domain.Restricted
			}
		}
	}
	return result, nil
}

func TestEndToEnd(t *testing.T) {
	now := dbAt(5000)
	d := openTestDB(t, now)
	activity := d.activity(dbDay, dbAt(540), dbAt(600), "实现 Lumen 的离线同步", "决定放弃 CloudKit，改用自建同步服务", personalPrivacy())
	decided := d.memory("work", "Lumen", "Lumen 放弃 CloudKit，因为要支持安卓", []string{dbDay}, personalPrivacy(), store.KeyLink(store.ActivityTarget(activity)))
	d.memory("health", "", "Lumen 项目期间每周跑步三次，膝盖有旧伤", nil, fixedPrivacy(domain.Level(domain.Sensitive)))
	d.memory("work", "Lumen", "Lumen 的同步服务部署在 Fly.io", nil, migratedPrivacy())
	// 假向量按"概念"给方向：每条都带一个概念，免得不含概念的条目与不含概念的问题向量完全重合、压过关键词命中。
	d.memory("work", "Lumen", "Lumen 同步服务的合同报价是保密的", nil, migratedPrivacy())
	// 助手的授权以授权表为准：work 与活动记录开放到 L2，health 与屏幕历史不开放。
	if err := WriteAccess(bg, d.store, access(map[domain.AccessScope]domain.PrivacyLevel{
		domain.ScopeMemory("work"): domain.Sensitive, domain.ScopeActivity: domain.Sensitive,
	}), now); err != nil {
		t.Fatal(err)
	}
	granted, err := ReadAccess(bg, d.store)
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := granted.Ceiling(domain.ScopeMemory("health")); ok {
		t.Fatal("health granted")
	}

	classifier := &e2eClassifier{restrictedWord: "合同"}
	resolve := func(context.Context) privacy.Availability { return privacy.Available(classifier, "") }
	options := privacy.DefaultServiceOptions()
	options.Logger = quiet()
	options.Now = func() time.Time { return now }
	classification := privacy.NewService(d.store, e2eDerived{d.store}, resolve, options)
	t.Cleanup(classification.Close)

	recallIndex, err := store.OpenRecallIndex(bg, filepath.Join(d.dir, "index", "assistant-recall.sqlite"), store.RecallIndexOptions{Logger: quiet()})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = recallIndex.Close() })
	index := retrieval.NewIndex(recallIndex, quiet())
	source, err := NewDatabaseSourceFromGrants(bg, d.store, index, DatabaseSourceOptions{
		Embedder: conceptEmbedder{}, Location: time.UTC, Logger: quiet(), Now: func() time.Time { return now },
		Classification: ServiceClassification{Service: classification, Resolve: resolve, Store: d.store},
	})
	if err != nil {
		t.Fatal(err)
	}
	chat, err := store.OpenChatSessions(bg, filepath.Join(d.dir, "index", "assistant.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = chat.Close() })

	var mu sync.Mutex
	var script []llmtest.Turn
	push := func(turns ...llmtest.Turn) { mu.Lock(); script = append(script, turns...); mu.Unlock() }
	model := llmtest.New(func(context.Context, int, llm.Request) llmtest.Turn {
		mu.Lock()
		defer mu.Unlock()
		if len(script) == 0 {
			return say("ok")
		}
		turn := script[0]
		script = script[1:]
		return turn
	}, llmtest.OffDevice())
	config := testConfig(func(c *Config) { c.Now = func() time.Time { return now } })
	service := NewService(model, source, testBuilder(), Options{Config: config, Chat: chat, Logger: quiet()})
	t.Cleanup(service.Close)
	if !service.HasMemory() || !service.SendsDataOffDevice() {
		t.Fatal("service setup")
	}

	// 1. Prepare：同步索引、预填充屏幕上下文。
	screen := &ScreenContext{Focus: Focus{AppName: "Xcode", BundleID: "com.apple.dt.Xcode", WindowTitle: "SyncEngine.swift"}, ScreenText: ptr("func merge()\nlet conflict")}
	summary, err := service.Prepare(bg, "s1", screen)
	if err != nil || summary == nil || summary.AppName != "Xcode" || !summary.IncludesScreenText {
		t.Fatalf("prepare: %+v %v", summary, err)
	}
	if refs, _ := index.Refs(bg); len(refs) == 0 {
		t.Fatal("index not synced by prepare")
	}

	// 2. Ask：记忆块、来源、授权与按需分类。三个问题在同一段对话里。
	memoryOf := func(request llm.Request) string {
		message := lastUserText(t, request)
		begin, finish := strings.Index(message, "<memory>"), strings.Index(message, "</memory>")
		if begin < 0 || finish < 0 {
			return ""
		}
		return message[begin:finish]
	}
	push(say("Lumen ", "放弃了 CloudKit。"))
	result := ask(service, AskRequest{SessionID: "s1", Question: "为什么放弃 CloudKit？", Screen: screen})
	if result.err != nil {
		t.Fatal(result.err)
	}
	if !result.context(t).UsedPreparedContext || result.finished(t).Text != "Lumen 放弃了 CloudKit。" {
		t.Fatalf("result: %+v", result)
	}
	first := model.Requests()[0]
	if !strings.HasPrefix(lastUserText(t, first), lastUserText(t, model.Prepared()[len(model.Prepared())-1])+"\n\n<memory>\n") {
		t.Fatalf("message does not start with the prepared block: %s", lastUserText(t, first))
	}
	if block := memoryOf(first); !strings.Contains(block,
		"- [work › Lumen, 2026-10-19] Lumen 放弃 CloudKit，因为要支持安卓 (based on: 2026-10-19 09:00–10:00 实现 Lumen 的离线同步)") {
		t.Fatalf("memory block: %s", block)
	}
	sources := result.finished(t).Sources
	if !containsSourceT(sources, MemorySource{Category: retrieval.Work, File: "work.md", Section: "Lumen", Date: dbDay}) {
		t.Fatalf("sources: %+v", sources)
	}

	// 未分类的候选：经按需分类为 L1 之后按助手主体读到，才进入提示词。
	push(say("Fly.io。"))
	ask(service, AskRequest{SessionID: "s1", Question: "Lumen 的同步服务部署在哪？", Screen: screen})
	if block := memoryOf(model.Requests()[1]); !strings.Contains(block, "- [work › Lumen] Lumen 的同步服务部署在 Fly.io") {
		t.Fatalf("classified candidate missing: %s", block)
	}
	// 分为 L3 的候选与没有授权的分区（health）：读不到，不进入提示词。
	push(say("没有记录。"))
	result = ask(service, AskRequest{SessionID: "s1", Question: "Lumen 的合同报价和膝盖旧伤？", Screen: screen})
	for _, request := range model.Requests() {
		block := memoryOf(request)
		for _, absent := range []string{"合同报价是保密的", "膝盖有旧伤"} {
			if strings.Contains(block, absent) {
				t.Fatalf("%q in the memory block: %s", absent, block)
			}
		}
	}
	for _, source := range result.finished(t).Sources {
		if source.Category == retrieval.Health {
			t.Fatalf("health source: %+v", source)
		}
	}
	classifier.mu.Lock()
	seen := strings.Join(classifier.texts, "\n")
	classifier.mu.Unlock()
	// 分类器只看到助手有授权的范围里的未分类内容。
	if !strings.Contains(seen, "Fly.io") || !strings.Contains(seen, "合同报价") || strings.Contains(seen, "膝盖") {
		t.Fatalf("classifier saw: %s", seen)
	}
	if got := historyText(t, service, "s1"); len(got) != 6 {
		t.Fatalf("history: %v", got)
	}

	// 3. 取消：生成到一半取消 ctx，整轮撤回，回答不保存。
	before := service.Transcript("s1")
	push(llmtest.Turn{Events: []llm.Event{llm.TextDelta{Text: "正在"}, llm.TextDelta{Text: "生成"}, llm.Finished{}}})
	ctx, cancel := context.WithCancel(bg)
	var events []Event
	var streamErr error
	for event, err := range service.Ask(ctx, AskRequest{SessionID: "s1", Question: "再说说细节", Screen: screen}) {
		if err != nil {
			streamErr = err
			break
		}
		events = append(events, event)
		if _, isText := event.(TextEvent); isText {
			cancel()
		}
	}
	cancel()
	if streamErr == nil || len(service.Transcript("s1")) != len(before) {
		t.Fatalf("cancel: %v, transcript %d", streamErr, len(service.Transcript("s1")))
	}
	if got := historyText(t, service, "s1"); !slices.Equal(got[len(got)-1:], []string{"user:再说说细节"}) {
		t.Fatalf("history after cancel: %v", got)
	}

	// 4. 失败：整轮撤回。
	push(llmtest.Turn{Err: unauthorized{}})
	if result := ask(service, AskRequest{SessionID: "s1", Question: "还有吗", Screen: screen}); result.err == nil {
		t.Fatal("failure not reported")
	}
	if len(service.Transcript("s1")) != len(before) {
		t.Fatal("failed turn not rolled back")
	}

	// 5. 用户删除记忆：同一编排里清理索引；之后的检索不再给出它。
	if ok, err := d.store.DeleteMemory(bg, decided, domain.AuthorUser()); !ok || err != nil {
		t.Fatalf("delete: %v %v", ok, err)
	}
	if removed, err := retrieval.NewCleaner(d.store, index).ScrubDeleted(bg, false); err != nil || removed != 1 {
		t.Fatalf("scrub: %d %v", removed, err)
	}

	// 6. 会话恢复：Host 上的状态被回收之后，从对话记录恢复文字。
	service.EndSession("s1")
	push(say("没有记录了。"))
	result = ask(service, AskRequest{SessionID: "s1", Question: "为什么放弃 CloudKit？", Screen: screen})
	last := model.Requests()[len(model.Requests())-1]
	if got := roles(last.Messages); len(got) < 3 || got[0] != llm.RoleUser || got[1] != llm.RoleAssistant {
		t.Fatalf("restored roles: %v", got)
	}
	if last.Messages[1].Text != "Lumen 放弃了 CloudKit。" {
		t.Fatalf("restored answer: %q", last.Messages[1].Text)
	}
	if strings.Contains(lastUserText(t, last), "Lumen 放弃 CloudKit，因为要支持安卓") {
		t.Fatal("deleted memory recalled")
	}
}
