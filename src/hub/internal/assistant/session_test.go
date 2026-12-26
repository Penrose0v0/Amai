//go:build amai_testcontrol

package assistant

import (
	"context"
	"fmt"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 对应 Tests/AmaiAssistantTests/AssistantTests.swift 的 "Assistant session" 与 "Date mentions"。
// Swift 的会话测试用 Markdown 记忆目录（MemoryAPI）作来源；Hub 没有 Markdown 来源，这里换成主数据库里同样的合成记忆，
// 经 DatabaseSource 检索——断言照搬。

// memoryFixture 对应 MemoryFixture：work 与 health 各一条记忆，2026-11-10 一个活动。
func memoryFixture(t *testing.T) *testDB {
	t.Helper()
	d := openTestDB(t, testClock)
	d.memory("work", "Amai", "论文投到了 CHI 2027", []string{"2026-11-10"}, personalPrivacy())
	d.memory("health", "基本指标", "身高 175 cm", []string{"2026-10-01"}, personalPrivacy())
	d.activity("2026-11-10", time.Date(2026, 11, 10, 10, 0, 0, 0, time.UTC), time.Date(2026, 11, 10, 11, 30, 0, 0, time.UTC),
		"提交 CHI 论文", "在投稿系统里上传了终稿。", personalPrivacy())
	return d
}

// api 对应 MemoryFixture.api(categories)：记忆主题开放到 L2，含 daily 时活动记录也开放。
func (d *testDB) api(categories ...retrieval.Category) *DatabaseSource {
	ceilings := map[domain.AccessScope]domain.PrivacyLevel{}
	for _, category := range categories {
		if category == retrieval.Daily {
			d.judge(goalsOnly)
			ceilings[domain.ScopeActivity], ceilings[domain.ScopeMemory("goals")] = domain.Sensitive, domain.Sensitive
		} else {
			ceilings[domain.ScopeMemory(string(category))] = domain.Sensitive
		}
	}
	return d.source(access(ceilings), nil, nil)
}

// derivedSnapshot 是主数据库里全部记忆与活动的文字（"记忆从不被写入"）。
func (d *testDB) derivedSnapshot() []string {
	d.t.Helper()
	query := store.NewMemoryQuery()
	query.Limit = 1000
	memories, err := d.store.SearchMemories(bg, domain.Owner(), query)
	if err != nil {
		d.t.Fatal(err)
	}
	activityQuery := store.NewActivityQuery()
	activityQuery.Limit = 1000
	activities, err := d.store.SearchActivities(bg, domain.Owner(), activityQuery)
	if err != nil {
		d.t.Fatal(err)
	}
	var out []string
	for _, m := range memories {
		level := -1
		if m.PrivacyLevel != nil {
			level = int(*m.PrivacyLevel)
		}
		out = append(out, fmt.Sprintf("m %s %s %d", m.ID, m.Text, level))
	}
	for _, a := range activities {
		out = append(out, fmt.Sprintf("a %s %s %s", a.ID, a.Title, a.Summary))
	}
	slices.Sort(out)
	return out
}

func TestSessionMemoryIsRetrievedByTheBackend(t *testing.T) {
	d := memoryFixture(t)
	before := d.derivedSnapshot()
	// 一个既不会调用工具、也看不了图的模型：记忆问答照样完整。
	model := llmtest.New(scripted(say("投到了 CHI 2027（2026-11-10）。")), llmtest.WithoutImages(), llmtest.WithoutTools())
	service := newTestService(model, d.api(retrieval.Work, retrieval.Daily))

	result := ask(service, AskRequest{SessionID: "s", Question: "我的论文投到哪里了？", SkipScreenContext: true})
	requests := model.Requests()
	if len(requests) != 1 {
		t.Fatalf("requests: %d (%v)", len(requests), result.err)
	}
	request := requests[0]
	if len(request.Tools) != 0 || !strings.Contains(request.System, "Amai searches the user's memory before every answer") {
		t.Fatalf("system/tools: %q", request.System)
	}
	message := lastUserText(t, request)
	if !strings.Contains(message, "<memory>") || !strings.Contains(message, "[work › Amai, 2026-11-10] 论文投到了 CHI 2027") {
		t.Fatalf("message: %s", message)
	}
	if !strings.HasSuffix(message, "User's message:\n我的论文投到哪里了？") {
		t.Fatalf("suffix: %s", message)
	}
	if result.context(t).MemorySourceCount < 1 {
		t.Fatal("no memory sources in the summary")
	}
	finished := result.finished(t)
	if finished.Text != "投到了 CHI 2027（2026-11-10）。" {
		t.Fatalf("text: %q", finished.Text)
	}
	if !containsSourceT(finished.Sources, MemorySource{Category: retrieval.Work, File: "work.md", Section: "Amai", Date: "2026-11-10"}) {
		t.Fatalf("sources: %+v", finished.Sources)
	}
	if got := roles(service.Transcript("s")); !slices.Equal(got, []llm.Role{llm.RoleUser, llm.RoleAssistant}) {
		t.Fatalf("transcript: %v", got)
	}
	if !slices.Equal(d.derivedSnapshot(), before) {
		t.Fatal("memory was written")
	}
}

func TestSessionTurnWithoutMemory(t *testing.T) {
	d := memoryFixture(t)
	model := llmtest.New(scripted(say("Translated.")), llmtest.WithoutImages(), llmtest.WithoutTools())
	service := newTestService(model, d.api(retrieval.Work, retrieval.Daily))
	result := ask(service, AskRequest{SessionID: "s", Question: "我的论文投到哪里了？", SkipScreenContext: true, SkipMemory: true})
	if strings.Contains(lastUserText(t, model.Requests()[0]), "<memory>") {
		t.Fatal("memory block in a turn that skips memory")
	}
	if len(result.finished(t).Sources) != 0 {
		t.Fatal("sources in a turn that skips memory")
	}
}

func TestSessionDatesAndThatDay(t *testing.T) {
	d := memoryFixture(t)
	model := llmtest.New(scripted(say("提交了 CHI 论文。"), say("没有记录到决定。")))
	service := newTestService(model, d.api(retrieval.Work, retrieval.Daily))

	result := ask(service, AskRequest{SessionID: "s", Question: "我昨天做了什么？", SkipScreenContext: true})
	first := lastUserText(t, model.Requests()[0])
	if !strings.Contains(first, "Timeline for 2026-11-10:") || !strings.Contains(first, "- 10:00–11:30 提交 CHI 论文 — 在投稿系统里上传了终稿。") {
		t.Fatalf("first: %s", first)
	}
	if !containsSourceT(result.finished(t).Sources, MemorySource{Category: retrieval.Daily, File: "daily/2026-11-10.md", Date: "2026-11-10"}) {
		t.Fatalf("sources: %+v", result.finished(t).Sources)
	}

	ask(service, AskRequest{SessionID: "s", Question: "那天还做了什么决定？", SkipScreenContext: true})
	second := model.Requests()[1]
	// 第一轮原样留在历史里（缓存前缀），这一轮不重复给时间线。
	if second.Messages[0].Text != first {
		t.Fatal("first turn was rewritten")
	}
	follow := lastUserText(t, second)
	if !strings.Contains(follow, "\"That day\" in the question refers to 2026-11-10") {
		t.Fatalf("follow: %s", follow)
	}
	if strings.Contains(follow, "Timeline for 2026-11-10:") || strings.Contains(follow, "提交 CHI 论文") {
		t.Fatalf("timeline repeated: %s", follow)
	}
}

func TestRecallLongDayBudget(t *testing.T) {
	d := memoryFixture(t)
	// 60 个片段：超过旧的 1800 字符上限，要找的那条在最后。
	day := "2026-11-09"
	for i := 0; i < 59; i++ {
		start := time.Date(2026, 11, 9, 6+i/4, (i%4)*15, 0, 0, time.UTC)
		d.activity(day, start, start.Add(10*time.Minute), fmt.Sprintf("整理 Orbit 标注数据第 %d 批", i+1), "", personalPrivacy())
	}
	d.activity(day, time.Date(2026, 11, 9, 22, 0, 0, 0, time.UTC), time.Date(2026, 11, 9, 22, 30, 0, 0, time.UTC), "给妈妈订了抹茶生日蛋糕", "", personalPrivacy())
	source := d.api(retrieval.Work, retrieval.Daily)

	full := NewMemoryRecall(source, time.UTC, DefaultTokenBudget).Recall(bg, "11 月 9 日晚上我订了什么？", "", nil, nil, testClock)
	if full == nil || !strings.Contains(full.Text, "给妈妈订了抹茶生日蛋糕") || !strings.Contains(full.Text, "第 1 批") {
		t.Fatalf("full: %+v", full)
	}
	if strings.Contains(full.Text, "not shown") || strings.Contains(full.Text, "[…]") {
		t.Fatalf("full was cut: %s", full.Text)
	}

	tight := NewMemoryRecall(source, time.UTC, 300)
	first := tight.Recall(bg, "11 月 9 日我给妈妈订的蛋糕是什么口味？", "", nil, nil, testClock)
	if first == nil {
		t.Fatal("no recall")
	}
	if recallTokens(first.Text) > 300+20 {
		t.Fatalf("over budget: %d", recallTokens(first.Text))
	}
	if !strings.Contains(first.Text, "抹茶生日蛋糕") || !strings.Contains(first.Text, "more entries of this day not shown") {
		t.Fatalf("first: %s", first.Text)
	}
	// 追问"那天"：给过的不再给，补上剩下的，并说明之前给过几条。
	second := tight.Recall(bg, "那天还做了什么？", "11 月 9 日我给妈妈订的蛋糕是什么口味？", first.Days, first.Keys, testClock)
	if second == nil || strings.Contains(second.Text, "抹茶生日蛋糕") || !strings.Contains(second.Text, "entries of this day were shown earlier") {
		t.Fatalf("second: %+v", second)
	}
	if len(second.Keys) == 0 {
		t.Fatal("second gave nothing new")
	}
	for key := range second.Keys {
		if first.Keys[key] {
			t.Fatalf("repeated key %s", key)
		}
	}
}

func TestRecallDayHitsNotDuplicated(t *testing.T) {
	d := memoryFixture(t)
	recalled := NewMemoryRecall(d.api(retrieval.Work, retrieval.Daily), time.UTC, DefaultTokenBudget).
		Recall(bg, "我昨天提交 CHI 论文了吗？", "", nil, nil, testClock)
	if recalled == nil {
		t.Fatal("no recall")
	}
	if n := strings.Count(recalled.Text, "提交 CHI 论文"); n != 1 {
		t.Fatalf("appears %d times: %s", n, recalled.Text)
	}
	if strings.Contains(recalled.Text, "[timeline 2026-11-10]") {
		t.Fatal("hit duplicated outside the day")
	}
	if !containsSourceT(recalled.Sources, MemorySource{Category: retrieval.Daily, File: "daily/2026-11-10.md", Date: "2026-11-10"}) {
		t.Fatalf("sources: %+v", recalled.Sources)
	}
}

func TestSessionAccessIsRespected(t *testing.T) {
	d := memoryFixture(t)
	model := llmtest.New(scripted(say("没有记录。"), say("好")))
	service := newTestService(model, d.api(retrieval.Work))
	result := ask(service, AskRequest{SessionID: "s", Question: "我的身高是多少？昨天做了什么？", SkipScreenContext: true})
	message := lastUserText(t, model.Requests()[0])
	if strings.Contains(message, "175") || strings.Contains(message, "提交 CHI 论文") {
		t.Fatalf("unauthorised content: %s", message)
	}
	if !strings.Contains(message, "has not allowed the assistant to read daily timelines") {
		t.Fatalf("no note: %s", message)
	}
	for _, source := range result.finished(t).Sources {
		if source.Category == retrieval.Health || source.Category == retrieval.Daily {
			t.Fatalf("source %+v", source)
		}
	}

	none := newTestService(model, d.api())
	ask(none, AskRequest{SessionID: "s", Question: "论文投到哪里了？", SkipScreenContext: true})
	request := model.Requests()[len(model.Requests())-1]
	if strings.Contains(request.System, "<memory>") || strings.Contains(lastUserText(t, request), "<memory>") || none.HasMemory() {
		t.Fatal("memory part without any grant")
	}
}

func TestSessionContextOrderAndDedup(t *testing.T) {
	live := newFakeLive()
	t0 := time.Unix(1_780_000_000, 0).UTC()
	live.states = []RecentState{{FirstSeen: t0, LastSeen: t0, AppName: "Safari", WindowTitle: "ADR-0008", Text: "只读 MCP Server\n授权分区"}}
	model := llmtest.New(scripted(say("一"), say("二")))
	service := newTestService(model, nil)

	ask(service, AskRequest{SessionID: "s", Question: "这段代码做什么？", Screen: live.screen()})
	first := model.Requests()[0]
	if strings.Contains(first.System, "Xcode") || strings.Contains(first.System, "Time:") {
		t.Fatal("system has changing content")
	}
	message := lastUserText(t, first)
	if !strings.HasPrefix(message, "<context>") || !strings.HasSuffix(message, "这段代码做什么？") {
		t.Fatalf("message: %s", message)
	}
	for _, want := range []string{"Active app: Xcode — window \"AgentSession.swift\"", "let x = 1", "func runTurn", "Safari — \"ADR-0008\""} {
		if !strings.Contains(message, want) {
			t.Fatalf("missing %q in %s", want, message)
		}
	}

	ask(service, AskRequest{SessionID: "s", Question: "那下一行呢？", Screen: live.screen()})
	second := model.Requests()[1]
	if !second.Messages[0].Equal(first.Messages[0]) {
		t.Fatal("first turn was rewritten")
	}
	follow := lastUserText(t, second)
	if !strings.Contains(follow, "Screen text: unchanged since the previous message.") {
		t.Fatalf("follow: %s", follow)
	}
	if strings.Contains(follow, "func runTurn") || strings.Contains(follow, "ADR-0008") {
		t.Fatalf("repeated: %s", follow)
	}
}

func TestSessionPrepareThenSend(t *testing.T) {
	d := memoryFixture(t)
	live := newFakeLive()
	model := llmtest.New(scripted(say("好"), say("好")))
	service := newTestService(model, d.api(retrieval.Work))

	summary, err := service.Prepare(bg, "s", live.screen())
	if err != nil || summary == nil || summary.AppName != "Xcode" || !summary.IncludesScreenText {
		t.Fatalf("prepare: %+v %v", summary, err)
	}
	// 两次预填充：先是系统提示词与历史（与整理屏幕同时开始），再加上整理好的屏幕上下文。
	prepared := model.Prepared()
	if len(prepared) != 2 || len(prepared[0].Messages) != 0 {
		t.Fatalf("prepared: %d", len(prepared))
	}
	block := lastUserText(t, prepared[1])
	if !strings.HasPrefix(block, "<context>") || !strings.HasSuffix(block, "</context>") || !strings.Contains(block, "func runTurn") {
		t.Fatalf("block: %s", block)
	}
	if strings.Contains(block, "<memory>") || len(model.Requests()) != 0 {
		t.Fatal("prepare sent memory or a request")
	}

	result := ask(service, AskRequest{SessionID: "s", Question: "论文投到哪里了？", Screen: live.screen()})
	message := lastUserText(t, model.Requests()[0])
	// 提交的消息以预填充过的那一段原样开头，记忆和问题只追加在后面。
	if !strings.HasPrefix(message, block+"\n\n<memory>") {
		t.Fatalf("message: %s", message)
	}
	if model.Requests()[0].System != prepared[1].System {
		t.Fatal("system differs from the prepared one")
	}
	if !result.context(t).UsedPreparedContext || !service.LastTimings("s").UsedPreparedContext {
		t.Fatal("prepared context not used")
	}

	// 准备之后屏幕变了：不用过期的那一份。
	if _, err := service.Prepare(bg, "s", live.screen()); err != nil {
		t.Fatal(err)
	}
	stale := lastUserText(t, model.Prepared()[len(model.Prepared())-1])
	live.text = "完全不同的一屏\n另一个文件"
	next := ask(service, AskRequest{SessionID: "s", Question: "现在呢？", Screen: live.screen()})
	second := lastUserText(t, model.Requests()[len(model.Requests())-1])
	if strings.HasPrefix(second, stale) || !strings.Contains(second, "完全不同的一屏") {
		t.Fatalf("second: %s", second)
	}
	if next.context(t).UsedPreparedContext {
		t.Fatal("stale prepared context used")
	}
}

// Node 确认屏幕与准备时相同、不再上传：Hub 用保存的那一份，结果与带上屏幕上下文相同。
func TestSessionReusePreparedScreen(t *testing.T) {
	live := newFakeLive()
	model := llmtest.New(scripted(say("好")))
	service := newTestService(model, nil)
	if result := ask(service, AskRequest{SessionID: "s", Question: "q", ReusePreparedScreen: true}); result.err != ErrNoPreparedScreen {
		t.Fatalf("without prepare: %v", result.err)
	}
	if _, err := service.Prepare(bg, "s", live.screen()); err != nil {
		t.Fatal(err)
	}
	result := ask(service, AskRequest{SessionID: "s", Question: "这段代码做什么？", ReusePreparedScreen: true})
	if !result.context(t).UsedPreparedContext {
		t.Fatal("prepared context not used")
	}
	if !strings.HasPrefix(lastUserText(t, model.Requests()[0]), lastUserText(t, model.Prepared()[1])) {
		t.Fatal("message does not start with the prepared block")
	}
}

// 准备好的上下文最多用 600 秒：屏幕没变也要重新整理（上下文里的时间是准备时的时间）。
func TestSessionPreparedContextExpires(t *testing.T) {
	live := newFakeLive()
	now := testClock
	model := llmtest.New(scripted(say("好")))
	service := newTestService(model, nil, func(o *Options) { o.Config.Now = func() time.Time { return now } })
	if _, err := service.Prepare(bg, "s", live.screen()); err != nil {
		t.Fatal(err)
	}
	now = testClock.Add(601 * time.Second)
	result := ask(service, AskRequest{SessionID: "s", Question: "q", Screen: live.screen()})
	if result.context(t).UsedPreparedContext {
		t.Fatal("expired prepared context used")
	}
	if !strings.Contains(lastUserText(t, model.Requests()[0]), "Time: 2026-11-11 12:10 (Wed), GMT") {
		t.Fatalf("time: %s", lastUserText(t, model.Requests()[0]))
	}
}

func TestSessionPrivacyBlock(t *testing.T) {
	live := newFakeLive()
	live.blocked = "excludedApp"
	model := llmtest.New(scripted(say("好")))
	service := newTestService(model, nil)
	result := ask(service, AskRequest{SessionID: "s", Question: "屏幕上是什么？", Screen: live.screen()})
	message := lastUserText(t, model.Requests()[0])
	if !strings.Contains(message, "not read") || !strings.Contains(message, "excludedApp") {
		t.Fatalf("message: %s", message)
	}
	if strings.Contains(message, "Xcode") || strings.Contains(message, "func runTurn") {
		t.Fatalf("blocked content: %s", message)
	}
	summary := result.context(t)
	if summary.BlockedReason != "excludedApp" || summary.IncludesScreenText {
		t.Fatalf("summary: %+v", summary)
	}
}

func TestSessionRollback(t *testing.T) {
	model := llmtest.New(scripted(
		say("第一轮"),
		llmtest.Turn{Events: []llm.Event{llm.TextDelta{Text: "半句"}}, Err: errFake},
		say("第三轮"),
	))
	service := newTestService(model, nil)
	ask(service, AskRequest{SessionID: "s", Question: "一", SkipScreenContext: true})
	if result := ask(service, AskRequest{SessionID: "s", Question: "二", SkipScreenContext: true}); result.err != errFake {
		t.Fatalf("error: %v", result.err)
	}
	if got := roles(service.Transcript("s")); !slices.Equal(got, []llm.Role{llm.RoleUser, llm.RoleAssistant}) {
		t.Fatalf("transcript after failure: %v", got)
	}
	ask(service, AskRequest{SessionID: "s", Question: "三", SkipScreenContext: true})
	if n := len(service.Transcript("s")); n != 4 {
		t.Fatalf("transcript: %d", n)
	}
	if result := ask(service, AskRequest{SessionID: "s", Question: "   ", SkipScreenContext: true}); result.err != ErrEmptyMessage {
		t.Fatalf("empty: %v", result.err)
	}
}

func TestSessionScreenshots(t *testing.T) {
	live := newFakeLive()
	hash := uint64(42)
	image := &llm.Image{JPEG: []byte{0xFF, 0xD8, 0xFF}, PerceptualHash: &hash}
	seeing := llmtest.New(scripted(say("看到了"), say("好")))
	service := newTestService(seeing, nil)
	ask(service, AskRequest{SessionID: "s", Question: "看看屏幕", Screen: live.screen(), Attachment: &ScreenAttachment{Image: image}})
	attached := seeing.Requests()[0].Messages[len(seeing.Requests()[0].Messages)-1]
	if attached.Role != llm.RoleUser || len(attached.Images) != 1 || *attached.Images[0].PerceptualHash != 42 {
		t.Fatalf("attached: %+v", attached.Images)
	}
	// 下一轮：历史里的截图不再发送。
	ask(service, AskRequest{SessionID: "s", Question: "继续", Screen: live.screen()})
	for _, message := range seeing.Requests()[1].Messages {
		if len(message.Images) != 0 {
			t.Fatal("old screenshot resent")
		}
	}

	blind := llmtest.New(scripted(say("明白")), llmtest.WithoutImages())
	textService := newTestService(blind, nil)
	result := ask(textService, AskRequest{SessionID: "s", Question: "屏幕上是什么？", Screen: live.screen(), Attachment: &ScreenAttachment{Image: image}})
	message := blind.Requests()[0].Messages[len(blind.Requests()[0].Messages)-1]
	if len(message.Images) != 0 || strings.Contains(message.Text, "<screenshot>") {
		t.Fatal("a text model got a screenshot")
	}
	if !result.context(t).IncludesScreenshot {
		t.Fatal("summary does not say a screenshot was asked for")
	}
}

// 截图没有取到（被拦下、没有权限）：给模型一段说明，原文与 ScreenLook.describe 相同。
func TestSessionScreenshotFailureNote(t *testing.T) {
	model := llmtest.New(scripted(say("好")))
	service := newTestService(model, nil)
	ask(service, AskRequest{SessionID: "s", Question: "看看屏幕", SkipScreenContext: true,
		Attachment: &ScreenAttachment{Failure: ScreenshotBlocked, BlockReason: "excludedApp"}})
	message := lastUserText(t, model.Requests()[0])
	want := "<screenshot>\nThe user asked to attach a screenshot, but the screen can't be read right now because of their privacy settings (excludedApp). Tell the user; do not guess what is on screen.\n</screenshot>"
	if !strings.Contains(message, want) {
		t.Fatalf("message: %s", message)
	}
}

func TestSessionRestoreAndReset(t *testing.T) {
	model := llmtest.New(scripted(say("接着说")))
	service := newTestService(model, nil)
	if err := service.Restore(bg, "s", []DisplayMessage{{Role: RoleUser, Text: "你好"}, {Role: RoleAssistant, Text: "你好！"}}); err != nil {
		t.Fatal(err)
	}
	ask(service, AskRequest{SessionID: "s", Question: "继续", SkipScreenContext: true})
	if got := roles(model.Requests()[0].Messages); !slices.Equal(got, []llm.Role{llm.RoleUser, llm.RoleAssistant, llm.RoleUser}) {
		t.Fatalf("roles: %v", got)
	}
	if err := service.Reset(bg, "s"); err != nil {
		t.Fatal(err)
	}
	if len(service.Transcript("s")) != 0 || model.Resets() != 2 {
		t.Fatalf("after reset: %d messages, %d resets", len(service.Transcript("s")), model.Resets())
	}
}

func TestSessionTrimming(t *testing.T) {
	long := strings.Repeat("很长的回答。", 40)
	model := llmtest.New(scripted(say(long), say(long), say("短")))
	service := newTestService(model, nil, func(o *Options) { o.Config.MaxHistoryCharacters = 400 })
	for _, q := range []string{"一", "二", "三"} {
		ask(service, AskRequest{SessionID: "s", Question: q, SkipScreenContext: true})
	}
	last := model.Requests()[len(model.Requests())-1]
	if last.Messages[0].Role != llm.RoleUser || len(last.Messages) >= 5 || !strings.HasSuffix(lastUserText(t, last), "三") {
		t.Fatalf("trimmed: %d messages", len(last.Messages))
	}
}

// 同一段对话同时只进行一轮。
func TestSessionBusy(t *testing.T) {
	release := make(chan struct{})
	started := make(chan struct{})
	model := llmtest.New(func(_ context.Context, call int, _ llm.Request) llmtest.Turn {
		if call == 0 {
			close(started)
			<-release
		}
		return say("好")
	})
	service := newTestService(model, nil)
	done := make(chan askResult)
	go func() { done <- ask(service, AskRequest{SessionID: "s", Question: "一", SkipScreenContext: true}) }()
	<-started
	if result := ask(service, AskRequest{SessionID: "s", Question: "二", SkipScreenContext: true}); result.err != ErrBusy {
		t.Fatalf("second turn: %v", result.err)
	}
	// 另一段对话不受影响。
	if result := ask(service, AskRequest{SessionID: "other", Question: "三", SkipScreenContext: true}); result.err != nil {
		t.Fatalf("other session: %v", result.err)
	}
	// 正在生成时 Prepare 什么都不做。
	if summary, err := service.Prepare(bg, "s", nil); summary != nil || err != nil {
		t.Fatalf("prepare while busy: %+v %v", summary, err)
	}
	close(release)
	if result := <-done; result.err != nil {
		t.Fatal(result.err)
	}
}

// MARK: Date mentions

// parseDates 对应 DateMentionTests.parse：2026-11-11 是星期三。
func parseDates(text string) (days []string, rangeText string) {
	result := ParseDateMentions(text, testClock, time.UTC)
	for _, day := range result.Days {
		days = append(days, dayName(day, time.UTC))
	}
	if result.HasRange {
		rangeText = dayName(result.RangeFrom, time.UTC) + "..." + dayName(result.RangeTo, time.UTC)
	}
	return days, rangeText
}

func expectDays(t *testing.T, text string, want ...string) {
	t.Helper()
	got, _ := parseDates(text)
	if !reflect.DeepEqual(got, want) && !(len(got) == 0 && len(want) == 0) {
		t.Errorf("%q: days %v, want %v", text, got, want)
	}
}

func expectRange(t *testing.T, text, want string) {
	t.Helper()
	if _, got := parseDates(text); got != want {
		t.Errorf("%q: range %q, want %q", text, got, want)
	}
}

func TestDateMentionsDays(t *testing.T) {
	expectDays(t, "我在 2026-11-06 那天主要做了什么？", "2026-11-06")
	expectDays(t, "11月6日和11月7号做了什么", "2026-11-06", "2026-11-07")
	expectDays(t, "2026年11月6日的会议", "2026-11-06")
	expectDays(t, "昨天和今天分别做了什么", "2026-11-10", "2026-11-11")
	expectDays(t, "大前天做了什么", "2026-11-08")
	expectDays(t, "what did I do yesterday?", "2026-11-10")
	expectDays(t, "昨日は何をした？", "2026-11-10")
	expectDays(t, "周一做了什么", "2026-11-09")
	expectDays(t, "上周五做了什么", "2026-11-06")
	// 没写年份而日期在将来：指去年。
	expectDays(t, "12月25日做了什么", "2025-12-25")
}

func TestDateMentionsMoreDays(t *testing.T) {
	expectDays(t, "6 天前我在忙什么", "2026-11-05")
	expectDays(t, "3天之前做了什么", "2026-11-08")
	expectDays(t, "What did I do 10 days ago?", "2026-11-01")
	expectDays(t, "5日前に何をした？", "2026-11-06")
	expectDays(t, "What was I doing on the afternoon of November 11th?", "2026-11-11")
	expectDays(t, "what happened on Nov 6, 2026", "2026-11-06")
	expectDays(t, "the 6th of November", "2026-11-06")
	expectDays(t, "先週の金曜日に何をした？", "2026-11-06")
	expectDays(t, "今週の月曜は？", "2026-11-09")
	expectDays(t, "金曜日の午後", "2026-11-06")
	expectDays(t, "What did I do last Friday?", "2026-11-06")
	expectDays(t, "this Monday", "2026-11-09")
	expectDays(t, "on Wednesday", "2026-11-11")
	// 指明了星期几时不再当作一整周。
	expectRange(t, "先週の金曜日に何をした？", "")
	expectRange(t, "这周三做了什么", "")
	// 不是日期的数字与单词。
	expectDays(t, "may I ask about 3 services")
	expectDays(t, "用了 3 天才做完")
}

func TestDateMentionsRanges(t *testing.T) {
	expectRange(t, "这周做了哪些事", "2026-11-09...2026-11-11")
	expectRange(t, "what did I work on last week", "2026-11-02...2026-11-08")
	expectRange(t, "过去 3 天的进展", "2026-11-09...2026-11-11")
	expectRange(t, "上周五做了什么", "")
	expectDays(t, "Lumen 的同步方案是什么？用了 3 个服务")
	expectRange(t, "Lumen 的同步方案是什么？用了 3 个服务", "")
	expectDays(t, "1/2 的概率是多少")
}
