package memorygen

import (
	"context"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 端到端（Go 内）：脚本化的假模型（llmtest）经原生循环（NativeLoopEngine：外发闸门 + agent.NativeLoopExecutor）
// 由调度器驱动完整的增量运行与日终运行，写进临时目录里的真实数据库。不调用任何真实模型或网络。
// Swift 没有一一对应的测试：这是 MemoryGenerationTaskTests 的端到端用例与 MemoryGenerationSchedulerTests 的组合，
// 换成了真正的模型调用路径（ChatModel → 原生循环）。

// e2eStep 是一次运行里第几轮模型调用（已有的 assistant 消息数），以及这次运行的种类。
func e2eStep(request llm.Request) (mode Mode, step int) {
	mode = ModeIncremental
	if len(request.Messages) > 0 && strings.HasPrefix(request.Messages[0].Text, taskPromptDayCloseHead) {
		mode = ModeDayClose
	}
	for _, message := range request.Messages {
		if message.Role == llm.RoleAssistant {
			step++
		}
	}
	return mode, step
}

// e2eLastTool 是最近一条工具结果的文字。
func e2eLastTool(request llm.Request) string {
	for i := len(request.Messages) - 1; i >= 0; i-- {
		if request.Messages[i].Role == llm.RoleTool {
			return request.Messages[i].Text
		}
	}
	return ""
}

// e2eModel：增量运行读概览、写一条活动（声明等级 0，证据是 L1 的感知数据）；日终运行查当天的活动、写一条引用它的记忆。
func e2eModel(t *testing.T) *llmtest.Model {
	return llmtest.New(func(_ context.Context, _ int, request llm.Request) llmtest.Turn {
		mode, step := e2eStep(request)
		switch {
		case mode == ModeIncremental && step == 0:
			return llmtest.Turn{Events: llmtest.Call("get_perception_overview", wtJSON(t, map[string]any{"from": wtTime(0), "to": wtTime(60)}), "c0")}
		case mode == ModeIncremental && step == 1 && strings.Contains(request.Messages[0].Text, wtTime(-19)):
			// 只在第一次增量运行（从回填起点开始的那一段）里写活动。
			return llmtest.Turn{Events: llmtest.Call("upsert_activity", wtJSON(t, map[string]any{
				"start": wtTime(0), "end": wtTime(30), "title": "编写数据迁移方案", "privacy_level": 0,
				"evidence": []string{"o:obs-5", "o:obs-6"},
			}), "c1")}
		case mode == ModeDayClose && step == 0:
			return llmtest.Turn{Events: llmtest.Call("search_activities", wtJSON(t, map[string]any{"from": wtTime(0), "to": wtTime(24 * 60)}), "d0")}
		case mode == ModeDayClose && step == 1:
			match := wtActivityIDPattern.FindStringSubmatch(e2eLastTool(request))
			if match == nil {
				return llmtest.Turn{Events: llmtest.Say("没有找到活动。")}
			}
			return llmtest.Turn{Events: llmtest.Call("create_memory", wtJSON(t, map[string]any{
				"category": "work", "section": "Amai", "text": "在为 Amai 编写数据迁移方案", "privacy_level": 0,
				"evidence": []string{"a:" + match[1]},
			}), "d1")}
		default:
			return llmtest.Turn{Events: llmtest.Say("完成。")}
		}
	}, llmtest.WithIdentifier("test:e2e"))
}

func e2eEngine(model llm.Model) func() Engine {
	config := toolloop.DefaultNativeLoopConfig()
	config.RetryBackoff = 0
	return func() Engine { return NativeLoopEngine(model, "", config) }
}

func TestEndToEnd_incrementalAndDayCloseRunsThroughTheNativeLoop(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	model := e2eModel(t)
	scheduler := sgScheduler(t, database, clock, e2eEngine(model))

	// 增量运行。
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("completed", true))
	if cursor := sgCursor(t, database, IncrementalCursor); !sgTimeEqual(cursor, wtAt(38)) {
		t.Fatalf("incremental cursor = %v", cursor)
	}
	run := sgLatestRun(t, database)
	if run.Status != store.RunCompleted || run.Mode != "incremental" || run.Executor != "native-loop" ||
		wtDeref(run.Model) != "test:e2e" || run.Steps != 3 || run.FinishedAt == nil || run.Error != nil {
		t.Fatalf("run = %+v", run)
	}
	if run.RangeStart == nil || !run.RangeStart.Equal(wtAt(-19)) || run.RangeEnd == nil || !run.RangeEnd.Equal(wtAt(38)) {
		t.Fatalf("run range = %v – %v", run.RangeStart, run.RangeEnd)
	}
	// 运行记录里的系统提示摘要就是实际发给模型的那一份（原样通过闸门：本机模型）。
	requests := model.Requests()
	if len(requests) == 0 || wtDeref(run.PromptDigest) != sha256Hex(requests[0].System) {
		t.Fatalf("prompt digest differs from the system prompt that was sent")
	}
	activities := sgActivities(t, database)
	if len(activities) != 1 {
		t.Fatalf("activities = %+v", activities)
	}
	activity := activities[0]
	if activity.Title != "编写数据迁移方案" || activity.Origin != "agent:"+run.ID || activity.Day != "2026-10-19" ||
		!activity.Start.Equal(wtAt(0)) || !activity.End.Equal(wtAt(30)) {
		t.Fatalf("activity = %+v", activity)
	}
	// 等级继承：声明 0，证据是 L1 → L1。
	if !wtLevelIs(activity.PrivacyLevel, domain.Personal) || activity.PrivacyBasis == nil || *activity.PrivacyBasis != domain.BasisInherited {
		t.Fatalf("activity level = %v basis = %v", activity.PrivacyLevel, activity.PrivacyBasis)
	}
	links := wtEvidence(t, database, store.ActivityRef(activity.ID))
	if len(links) == 0 {
		t.Fatalf("the activity has no evidence")
	}
	for _, link := range links {
		if link.Role != store.LinkKey || link.State != store.LinkValid || link.CreatedBy != "agent:"+run.ID {
			t.Fatalf("link = %+v", link)
		}
	}
	audit := tkAudit(t, database, run.ID)
	if len(audit) != 1 || !wtSameWrite(audit[0], wtWrite("activity", activity.ID, "create", true, "")) {
		t.Fatalf("audit = %s", wtAuditText(audit))
	}

	// 第二天 01:00：先做完当天剩下的增量（一段至多两小时；之后当天没有数据了），再做日终。
	clock.Set(wtBase.Add(22 * time.Hour))
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("completed", true))
	dayEnd := startOfDay(wtBase, time.UTC).Add(24 * time.Hour)
	if cursor := sgCursor(t, database, IncrementalCursor); !sgTimeEqual(cursor, wtAt(38).Add(2*time.Hour)) {
		t.Fatalf("incremental cursor = %v", cursor)
	}
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgTick(TickAgentRun, ModeDayClose, "completed", true))
	if cursor := sgCursor(t, database, DayCloseCursor); !sgTimeEqual(cursor, dayEnd) {
		t.Fatalf("day-close cursor = %v", cursor)
	}
	dayRun := sgLatestRun(t, database)
	if dayRun.Mode != "day_close" || dayRun.Status != store.RunCompleted {
		t.Fatalf("day-close run = %+v", dayRun)
	}
	memories := tkMemories(t, database)
	if len(memories) != 1 {
		t.Fatalf("memories = %+v", memories)
	}
	memory := memories[0]
	if memory.Category != "work" || wtDeref(memory.Section) != "Amai" || memory.Origin != "agent:"+dayRun.ID {
		t.Fatalf("memory = %+v", memory)
	}
	// 记忆从关键证据（那条活动，L1）继承等级。
	if !wtLevelIs(memory.PrivacyLevel, domain.Personal) {
		t.Fatalf("memory level = %v", memory.PrivacyLevel)
	}
	if !wtSameTargets(wtEvidence(t, database, store.MemoryRef(memory.ID)), store.ActivityTarget(activity.ID)) {
		t.Fatalf("memory evidence is wrong")
	}
	if got := scheduler.Status(); got.AgentRuns != 3 || got.ConsecutiveFailures != 0 {
		t.Fatalf("status = %+v", got)
	}
	sgExpectTick(t, scheduler.RunOnce(wtCtx), Tick{Kind: TickIdle})
}

// 模型调用失败：运行记为失败，游标不动，退避写进数据库。
func TestEndToEnd_aFailedModelDoesNotAdvanceTheCursor(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	model := llmtest.New(func(context.Context, int, llm.Request) llmtest.Turn {
		return llmtest.Turn{Err: &llm.CallError{Kind: llm.KindBadRequest, StatusCode: 400}}
	})
	scheduler := sgScheduler(t, database, clock, e2eEngine(model))
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("failed", false))
	if cursor := sgCursor(t, database, IncrementalCursor); cursor == nil || !cursor.Before(wtAt(0)) {
		t.Fatalf("cursor = %v", cursor)
	}
	run := sgLatestRun(t, database)
	if run.Status != store.RunFailed || wtDeref(run.Error) != "model_error" {
		t.Fatalf("run = %+v", run)
	}
	backoff, err := database.GenerationBackoff(wtCtx)
	if err != nil || backoff == nil || backoff.LastFailureKind != string(FailureNotRetryable) || backoff.ConsecutiveFailures != 1 {
		t.Fatalf("backoff = %+v, %v", backoff, err)
	}
	if len(sgActivities(t, database)) != 0 {
		t.Fatalf("a failed run wrote activities")
	}
}

// 停止调度器：正在等模型的运行被取消，运行记录写成 cancelled，游标不动，不计失败。
func TestEndToEnd_stoppingCancelsAModelCall(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	called := make(chan struct{}, 8)
	model := llmtest.New(func(ctx context.Context, _ int, _ llm.Request) llmtest.Turn {
		called <- struct{}{}
		return llmtest.Turn{Delay: time.Minute, Events: llmtest.Say("太晚了")}
	})
	scheduler := sgScheduler(t, database, clock, e2eEngine(model))
	scheduler.Start(context.Background())
	<-called
	scheduler.Stop()
	run := sgLatestRun(t, database)
	if run.Status != store.RunCancelled || run.FinishedAt == nil {
		t.Fatalf("run = %+v", run)
	}
	if cursor := sgCursor(t, database, IncrementalCursor); cursor == nil || !cursor.Before(wtAt(0)) {
		t.Fatalf("cursor = %v", cursor)
	}
	if backoff, _ := database.GenerationBackoff(wtCtx); backoff != nil {
		t.Fatalf("a cancelled run backed off: %+v", backoff)
	}
	if last := scheduler.Status().LastTick; last == nil || *last != sgAgentRun("cancelled", false) {
		t.Fatalf("last tick = %+v", last)
	}
}

// 运行期间系统睡了：模型调用的失败不计入退避，醒着之后重跑同一段并完成。
func TestEndToEnd_aRunInterruptedBySystemSleepIsRetriedWithoutBackOff(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	var asleep sgBox[time.Duration]
	var failNext atomic.Bool
	failNext.Store(true)
	scripted := e2eModel(t)
	model := llmtest.New(func(ctx context.Context, call int, request llm.Request) llmtest.Turn {
		if failNext.CompareAndSwap(true, false) {
			// 合盖：连接在睡眠里断了。
			asleep.Update(func(v time.Duration) time.Duration { return v + 20*time.Minute })
			return llmtest.Turn{Err: &llm.CallError{Kind: llm.KindNetwork}}
		}
		return scriptedTurn(ctx, scripted, request)
	}, llmtest.WithIdentifier("test:e2e"))
	config := toolloop.DefaultNativeLoopConfig()
	config.RetryBackoff = 0
	config.MaxModelRetries = 0
	scheduler := sgScheduler(t, database, clock, func() Engine { return NativeLoopEngine(model, "", config) }, sgSleep(asleep.Get))
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("failed", false))
	if scheduler.Status().ConsecutiveFailures != 0 {
		t.Fatalf("counted as a failure")
	}
	if backoff, _ := database.GenerationBackoff(wtCtx); backoff != nil {
		t.Fatalf("backed off: %+v", backoff)
	}
	// 刚醒的这一次先不跑；之后重跑同一段并完成。
	sgExpectTick(t, scheduler.RunOnce(wtCtx), Tick{Kind: TickDeferred})
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("completed", true))
	if len(sgActivities(t, database)) != 1 {
		t.Fatalf("activities = %d", len(sgActivities(t, database)))
	}
}

// scriptedTurn 把请求交给另一个脚本模型，取出它的一轮。
func scriptedTurn(ctx context.Context, model *llmtest.Model, request llm.Request) llmtest.Turn {
	var turn llmtest.Turn
	for event, err := range model.Stream(ctx, request) {
		if err != nil {
			turn.Err = err
			break
		}
		turn.Events = append(turn.Events, event)
	}
	return turn
}

// 云端模型经外发闸门：发给模型的工具结果里的凭据被替换。引擎授权存在时才运行。
func TestEndToEnd_aCloudModelReceivesScreenedToolResults(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	secret := "sk-ant-api03-" + strings.Repeat("a1B2c3D4", 6)
	section := "Amai"
	if _, err := database.CreateMemory(wtCtx, store.MemoryWrite{
		Category: "work", Section: &section, Text: "部署用的密钥是 " + secret, Privacy: store.InheritedPrivacy(store.PrivacyFloor{Level: wtL1}),
	}, nil, domain.AuthorImporter(), clock.Now()); err != nil {
		t.Fatal(err)
	}
	model := llmtest.New(func(_ context.Context, _ int, request llm.Request) llmtest.Turn {
		switch _, step := e2eStep(request); step {
		case 0:
			return llmtest.Turn{Events: llmtest.Call("search_memories", wtJSON(t, map[string]any{"keywords": "密钥"}), "m0")}
		case 1:
			return llmtest.Turn{Events: llmtest.Call("get_perception_overview", wtJSON(t, map[string]any{"from": wtTime(0), "to": wtTime(60)}), "m1")}
		default:
			return llmtest.Turn{Events: llmtest.Say("完成。")}
		}
	}, llmtest.WithIdentifier("cloud:model"), llmtest.OffDevice())
	engine := e2eEngine(model)

	// 没有确认过发送范围：不调用模型，改跑兜底时间线。
	unconfirmed := sgScheduler(t, database, clock, func() Engine { return engine().Confirmed("") })
	sgExpectTick(t, unconfirmed.RunOnce(wtCtx), sgTick(TickFallback, ModeIncremental, "", false))
	if len(model.Requests()) != 0 {
		t.Fatalf("an unconfirmed cloud model was called")
	}

	if _, err := SyncCloudEngineGrant(wtCtx, database, "cloud:model", false, clock.Now()); err != nil {
		t.Fatal(err)
	}
	confirmed := sgScheduler(t, database, clock, func() Engine { return engine().Confirmed("cloud:model") })
	sgExpectTick(t, confirmed.RunOnce(wtCtx), sgAgentRun("completed", true))
	requests := model.Requests()
	if len(requests) < 2 {
		t.Fatalf("requests = %d", len(requests))
	}
	toolText := e2eLastTool(requests[1])
	if !strings.Contains(toolText, "部署用的密钥是") {
		t.Fatalf("the memory was not returned: %s", toolText)
	}
	if strings.Contains(toolText, secret) {
		t.Fatalf("the credential reached the cloud model")
	}
	if run := sgLatestRun(t, database); run.Status != store.RunCompleted {
		t.Fatalf("run = %+v", run)
	}
}
