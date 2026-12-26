package memorygen

import (
	"context"
	"iter"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 记忆生成的定时运行：规划、游标、兜底时间线、失败退避、云端引擎授权的条件。
// 对应 Tests/AmaiMemoryAgentTests/MemoryGenerationSchedulerTests.swift（16 个）。全部是合成数据，不调用任何真实模型。

// 模型自己结束了，但没读输入、或者想写没写成：不算完成，游标不动，运行记录是失败。
// Swift: MemoryGenerationSchedulerTests.aRunThatEndsWithoutDoingTheTaskDoesNotAdvanceTheCursor
func TestScheduler_aRunThatEndsWithoutDoingTheTaskDoesNotAdvanceTheCursor(t *testing.T) {
	clock := newSGClock(wtAt(41))
	overview := sgOverviewCall(t)
	runOnce := func(database *store.Store, executor toolloop.Executor) Tick {
		return sgScheduler(t, database, clock, sgAgent(executor), sgOptions(func(o *SchedulerOptions) {
			o.InitialBackfill = 24 * time.Hour
		})).RunOnce(wtCtx)
	}
	write := func(evidence string) toolloop.ScriptedCall {
		return toolloop.Call("upsert_activity", wtJSON(t, map[string]any{
			"start": wtTime(5), "end": wtTime(30), "title": "写方案", "privacy_level": 1, "evidence": []string{evidence},
		}))
	}

	// 1. 一个工具都没调用，说了一句"我接下来打算……"就结束。
	database := sgSeeded(t, clock)
	tick := runOnce(database, sgActions(toolloop.FinishWith("我将根据概览构建活动记录。")))
	sgExpectTick(t, tick, sgAgentRun("incomplete", false))
	run := sgLatestRun(t, database)
	if run.Status != store.RunFailed || wtDeref(run.Error) != "task_incomplete:input_not_read" {
		t.Fatalf("run = %s %s", run.Status, wtDeref(run.Error))
	}
	untouched := sgCursor(t, database, IncrementalCursor)

	// 2. 只查了已有的记忆，没有读这段时间的感知数据。
	database = sgSeeded(t, clock)
	tick = runOnce(database, sgActions(
		toolloop.Calls(toolloop.Call("search_memories", wtJSON(t, map[string]any{"keywords": "评审"}))),
		toolloop.FinishWith("没有新的内容。"),
	))
	sgExpectTick(t, tick, sgAgentRun("incomplete", false))

	// 3. 读了输入，写入的证据引用写错（没写成），然后就结束了。
	database = sgSeeded(t, clock)
	tick = runOnce(database, sgActions(toolloop.Calls(overview), toolloop.Calls(write("obs??")), toolloop.FinishWith("我会换一种引用方式再试。")))
	sgExpectTick(t, tick, sgAgentRun("incomplete", false))
	run = sgLatestRun(t, database)
	if run.Status != store.RunFailed || wtDeref(run.Error) != "task_incomplete:unresolved_write" {
		t.Fatalf("run = %s %s", run.Status, wtDeref(run.Error))
	}
	if cursor := sgCursor(t, database, IncrementalCursor); cursor == nil || untouched == nil || !cursor.Equal(*untouched) {
		t.Fatalf("cursor moved: %v (was %v)", cursor, untouched)
	}
	for _, activity := range sgActivities(t, database) {
		if strings.HasPrefix(activity.Origin, "agent:") {
			t.Fatalf("an agent activity was written")
		}
	}

	// 4. 写错之后改对了：完成。
	database = sgSeeded(t, clock)
	tick = runOnce(database, sgActions(toolloop.Calls(overview), toolloop.Calls(write("obs??")), toolloop.Calls(write("o:obs-5")), toolloop.FinishWith("写了一条活动。")))
	sgExpectTick(t, tick, sgAgentRun("completed", true))

	// 5. 读了输入，一次写入都没有：合理的"没有值得记的"，算完成。
	database = sgSeeded(t, clock)
	var runs atomic.Int64
	sgExpectTick(t, runOnce(database, sgFinishing(t, &runs)), sgAgentRun("completed", true))

	// 6. 写入因为"这条不该写"被拒绝（与已有的活动是同一件事），然后结束：也算完成。
	database = sgSeeded(t, clock)
	tick = runOnce(database, sgActions(toolloop.Calls(overview), toolloop.Calls(write("o:obs-5")), toolloop.Calls(write("o:obs-5")), toolloop.FinishWith("已有记录覆盖了这段时间。")))
	sgExpectTick(t, tick, sgAgentRun("completed", true))
	audit, err := database.RunWrites(wtCtx, wtOwner, sgLatestRun(t, database).ID)
	if err != nil || len(audit) == 0 {
		t.Fatalf("audit: %v", err)
	}
	if last := audit[len(audit)-1]; last.Accepted || wtDeref(last.RejectReason) != "duplicate_activity" {
		t.Fatalf("last write = %+v", last)
	}
}

// Swift: MemoryGenerationSchedulerTests.runsAnIncrementalSliceOnceEnoughSettledDataIsInAndAdvancesTheCursorOnlyOnCompletion
func TestScheduler_runsAnIncrementalSliceOnceEnoughSettledDataIsInAndAdvancesTheCursorOnlyOnCompletion(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	var runs atomic.Int64
	scheduler := sgScheduler(t, database, clock, sgAgent(sgFinishing(t, &runs)))

	// 41 分：稳定窗口（3 分钟）之前只有 38 分钟的数据，够一个 20 分钟的间隔。
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("completed", true))
	if runs.Load() != 1 {
		t.Fatalf("runs = %d", runs.Load())
	}
	if cursor := sgCursor(t, database, IncrementalCursor); !sgTimeEqual(cursor, wtAt(38)) {
		t.Fatalf("incremental cursor = %v", cursor)
	}
	// 初始化：游标从回填起点开始（1 小时前），那一天之前视为已做过日终。
	if cursor := sgCursor(t, database, DayCloseCursor); !sgTimeEqual(cursor, wtBase.Add(-3*time.Hour)) {
		t.Fatalf("day-close cursor = %v", cursor)
	}
	if scheduler.Status().AgentRuns != 1 {
		t.Fatalf("agent runs = %d", scheduler.Status().AgentRuns)
	}
	// 剩下的不够一个间隔：不跑。
	sgExpectTick(t, scheduler.RunOnce(wtCtx), Tick{Kind: TickIdle})
	if runs.Load() != 1 {
		t.Fatalf("runs = %d", runs.Load())
	}
}

// 只分类运行中实际读到的感知数据，不预先分类整段时间；没有读取就不分类，兜底时间线也不分类。
// Swift: MemoryGenerationSchedulerTests.onlyWhatTheAgentReadsIsClassified
func TestScheduler_onlyWhatTheAgentReadsIsClassified(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	var observations sgBox[[]string]
	var blocks sgBox[[]int64]
	classification := &ReadClassification{
		Observations: func(_ context.Context, ids []string) {
			observations.Update(func(v []string) []string { return append(v, ids...) })
		},
		Blocks: func(_ context.Context, ids []int64) {
			blocks.Update(func(v []int64) []int64 { return append(v, ids...) })
		},
	}
	reader := sgActions(
		toolloop.Calls(toolloop.Call("get_observation", `{"id":"obs-5"}`)),
		toolloop.Calls(toolloop.Call("search_observations", `{"keywords":"第 7 行","limit":1}`)),
		toolloop.FinishWith("done"),
	)
	sgScheduler(t, database, clock, sgAgent(reader), sgReadClassification(classification)).RunOnce(wtCtx)
	// 读了一条、检索列出一条：只有这两条，而不是这段时间的 38 条。
	distinct := map[string]bool{}
	for _, id := range observations.Get() {
		distinct[id] = true
	}
	if len(distinct) != 2 || !distinct["obs-5"] {
		t.Fatalf("classified observations = %v", observations.Get())
	}
	if len(blocks.Get()) != 0 {
		t.Fatalf("classified blocks = %v", blocks.Get())
	}

	// 不读任何东西的运行：什么都不分类。
	var idle sgBox[int]
	quiet := &ReadClassification{
		Observations: func(context.Context, []string) { idle.Update(func(v int) int { return v + 1 }) },
		Blocks:       func(context.Context, []int64) { idle.Update(func(v int) int { return v + 1 }) },
	}
	sgScheduler(t, sgSeeded(t, clock), clock, sgAgent(sgActions(toolloop.FinishWith("done"))), sgReadClassification(quiet)).RunOnce(wtCtx)
	if idle.Get() != 0 {
		t.Fatalf("classified without reading")
	}

	var fallbackCalls atomic.Int64
	sgScheduler(t, sgSeeded(t, clock), clock, func() Engine { return FallbackEngine("test") }, sgDeps(func(d *SchedulerDependencies) {
		d.ReadClassification = func(context.Context) *ReadClassification {
			fallbackCalls.Add(1)
			return nil
		}
	})).RunOnce(wtCtx)
	if fallbackCalls.Load() != 0 {
		t.Fatalf("the fallback timeline asked for read classification")
	}
}

// 概览只把给出的摘录交去分类。
// Swift: MemoryGenerationSchedulerTests.theOverviewClassifiesOnlyTheExcerptsItShows
func TestScheduler_theOverviewClassifiesOnlyTheExcerptsItShows(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	var blocks sgBox[[]int64]
	classification := &ReadClassification{
		Observations: func(context.Context, []string) {},
		Blocks: func(_ context.Context, ids []int64) {
			blocks.Update(func(v []int64) []int64 { return append(v, ids...) })
		},
	}
	reader := sgActions(
		toolloop.Calls(toolloop.Call("get_perception_overview", `{"from":"2026-10-19 03:00:00","to":"2026-10-19 03:05:00","max_characters":800}`)),
		toolloop.FinishWith("done"),
	)
	sgScheduler(t, database, clock, sgAgent(reader), sgReadClassification(classification)).RunOnce(wtCtx)
	if got := len(blocks.Get()); got == 0 || got >= 41 {
		t.Fatalf("classified blocks = %d", got)
	}
}

// sgPausedStore：0–40 分钟只有被用户暂停的占位采集。
func sgPausedStore(t *testing.T, clock *sgClock) *store.Store {
	t.Helper()
	database := sgOpenStore(t, t.TempDir(), clock)
	for minute := 0; minute <= 40; minute++ {
		reason := "userPaused"
		if _, err := database.Write(wtCtx, store.SealedBatch{Capture: store.CaptureWrite{
			ID: "pause-" + strconv.Itoa(minute), WallTime: wtAt(float64(minute)), MonoTime: uint64(minute)*60*1e9 + 1,
			TriggerKind: "timer", SkipReason: &reason, Origin: "test",
		}}); err != nil {
			t.Fatal(err)
		}
	}
	return database
}

// 暂停期间只有不含内容的占位采集：不调用模型，由规则写下"已暂停记录"，游标照常推进。
// Swift: MemoryGenerationSchedulerTests.aPausedSliceDoesNotCallTheModel
func TestScheduler_aPausedSliceDoesNotCallTheModel(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgPausedStore(t, clock)
	var runs atomic.Int64
	scheduler := sgScheduler(t, database, clock, sgAgent(sgFinishing(t, &runs)), sgShouldRun(func() bool { return false }))
	// 不调用模型，所以不受"现在能不能做重活"的限制。
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgTick(TickNothingToDescribe, ModeIncremental, "", false))
	if runs.Load() != 0 {
		t.Fatalf("the model was called")
	}
	if cursor := sgCursor(t, database, IncrementalCursor); !sgTimeEqual(cursor, wtAt(38)) {
		t.Fatalf("cursor = %v", cursor)
	}
	written := sgActivities(t, database)
	if len(written) != 1 || written[0].Title != "已暂停记录" || written[0].Origin != PrivacyPlaceholderOrigin {
		t.Fatalf("written = %+v", written)
	}
}

// Swift: MemoryGenerationSchedulerTests.aFailedRunLeavesTheCursorAndBacksOff
func TestScheduler_aFailedRunLeavesTheCursorAndBacksOff(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	scheduler := sgScheduler(t, database, clock, sgAgent(sgFailing()))
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("failed", false))
	start := sgCursor(t, database, IncrementalCursor)
	if start == nil || !start.Before(wtAt(0)) {
		t.Fatalf("cursor = %v", start)
	}
	if tick := scheduler.RunOnce(wtCtx); tick.Kind != TickBackingOff {
		t.Fatalf("expected back-off, got %+v", tick)
	}
	if cursor := sgCursor(t, database, IncrementalCursor); !sgTimeEqual(cursor, *start) {
		t.Fatalf("cursor moved")
	}
	status := scheduler.Status()
	// 不是模型调用失败（模型一直在调用不存在的工具）。
	if status.ConsecutiveFailures != 1 || status.LastFailureKind != FailureIncomplete {
		t.Fatalf("status = %+v", status)
	}
}

// sgFailure 是假模型返回的错误：瞬时的是 503，不可重试的是 401（对应 Swift 测试里的 AlwaysFailing.Failure）。
func sgFailure(transient bool) error {
	if transient {
		return &llm.CallError{Kind: llm.KindServer, StatusCode: 503}
	}
	return &llm.CallError{Kind: llm.KindUnauthorized, StatusCode: 401}
}

// sgAlwaysFailing 是每次调用都以同一个错误失败的模型（流式路径）。对应 Swift 测试里的 AlwaysFailing。
type sgAlwaysFailing struct {
	transient bool
	calls     *atomic.Int64
}

func (sgAlwaysFailing) Identifier() string       { return "test:always-failing" }
func (sgAlwaysFailing) SendsDataOffDevice() bool { return false }
func (sgAlwaysFailing) SupportsImages() bool     { return false }
func (sgAlwaysFailing) SupportsTools() bool      { return true }
func (m sgAlwaysFailing) Stream(context.Context, llm.Request) iter.Seq2[llm.Event, error] {
	m.calls.Add(1)
	return func(yield func(llm.Event, error) bool) { yield(nil, sgFailure(m.transient)) }
}
func (sgAlwaysFailing) Prepare(context.Context, llm.Request) {}
func (sgAlwaysFailing) Reset(context.Context)                {}

// 重试用尽的瞬时失败与不可重试的失败进入同样的退避（时长不变），但诊断里分得开。
// Swift: MemoryGenerationSchedulerTests.transientAndPermanentModelFailuresBackOffTheSameButAreToldApart(transient:)
func TestScheduler_transientAndPermanentModelFailuresBackOffTheSameButAreToldApart(t *testing.T) {
	for _, transient := range []bool{true, false} {
		t.Run(strconv.FormatBool(transient), func(t *testing.T) {
			clock := newSGClock(wtAt(41))
			database := sgSeeded(t, clock)
			var calls atomic.Int64
			// 默认的重试判定与次数；只是不真的等。
			config := toolloop.DefaultNativeLoopConfig()
			config.RetryBackoff = 0
			engine := NativeLoopEngine(sgAlwaysFailing{transient: transient, calls: &calls}, "tester", config)
			scheduler := sgScheduler(t, database, clock, func() Engine { return engine })

			sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("failed", false))
			// 瞬时失败重试了两次才放弃；不可重试的失败只调用一次。
			want := int64(1)
			wantKind := FailureNotRetryable
			if transient {
				want, wantKind = 3, FailureRetriesExhausted
			}
			if calls.Load() != want {
				t.Fatalf("calls = %d, want %d", calls.Load(), want)
			}
			status := scheduler.Status()
			if status.LastFailureKind != wantKind || status.ConsecutiveFailures != 1 {
				t.Fatalf("status = %+v", status)
			}
			// 两种失败的退避完全相同：现有的 30 分钟。
			tick := scheduler.RunOnce(wtCtx)
			if tick.Kind != TickBackingOff || !tick.Until.Equal(wtAt(41).Add(30*time.Minute)) {
				t.Fatalf("tick = %+v", tick)
			}
			if calls.Load() != want {
				t.Fatalf("calls = %d after the back-off", calls.Load())
			}
			// 运行记录里也看得出来：重试次数与失败类别（只有类别）。
			diagnostics := wtDeref(sgLatestRun(t, database).Diagnostics)
			retries, category := "0", "unauthorized"
			if transient {
				retries, category = "2", "server_503"
			}
			for _, fragment := range []string{
				`"modelRetries":` + retries,
				`"modelFailureTransient":` + strconv.FormatBool(transient),
				`"modelFailureCategory":"` + category + `"`,
			} {
				if !strings.Contains(diagnostics, fragment) {
					t.Errorf("diagnostics have no %s: %s", fragment, diagnostics)
				}
			}
		})
	}
}

// 合盖期间系统短暂的后台唤醒里，定时器到期：上一次查看之后系统睡过，这一次不启动运行；一直醒着之后才跑。
// Swift: MemoryGenerationSchedulerTests.doesNotStartARunWhenTheSystemSleptSinceTheLastLook
func TestScheduler_doesNotStartARunWhenTheSystemSleptSinceTheLastLook(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	var runs atomic.Int64
	var asleep sgBox[time.Duration]
	asleep.Set(time.Hour)
	var allowed atomic.Bool
	scheduler := sgScheduler(t, database, clock, sgAgent(sgFinishing(t, &runs)),
		sgShouldRun(allowed.Load), sgSleep(asleep.Get))
	// 第一次查看只记下读数（开机以来睡过多久与现在无关）。
	sgExpectTick(t, scheduler.RunOnce(wtCtx), Tick{Kind: TickDeferred})
	allowed.Store(true)
	// 两次查看之间系统睡了 15 分钟：现在可能只醒几秒。
	asleep.Update(func(v time.Duration) time.Duration { return v + 15*time.Minute })
	sgExpectTick(t, scheduler.RunOnce(wtCtx), Tick{Kind: TickDeferred})
	if runs.Load() != 0 {
		t.Fatalf("ran while the system had just slept")
	}
	// 再看时系统一直醒着：照常运行。
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("completed", true))
	if runs.Load() != 1 || scheduler.Status().ConsecutiveFailures != 0 {
		t.Fatalf("runs = %d, status = %+v", runs.Load(), scheduler.Status())
	}
}

// 运行期间系统睡了（合盖）：没做完不算引擎的失败——不计数、不退避，醒着之后重跑同一段时间。
// Swift: MemoryGenerationSchedulerTests.aRunInterruptedBySystemSleepIsNotAFailure
func TestScheduler_aRunInterruptedBySystemSleepIsNotAFailure(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	var asleep sgBox[time.Duration]
	var attempts atomic.Int64
	interrupted := sgScripted(func(_ context.Context, round int, _ []toolloop.Invocation) toolloop.Action {
		if round != 0 {
			return toolloop.FinishWith("")
		}
		attempts.Add(1)
		asleep.Update(func(v time.Duration) time.Duration { return v + 15*time.Minute })
		return toolloop.Calls(toolloop.Call("delete_everything"), toolloop.Call("delete_everything"), toolloop.Call("delete_everything"))
	})
	scheduler := sgScheduler(t, database, clock, sgAgent(interrupted), sgSleep(asleep.Get))
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("failed", false))
	start := sgCursor(t, database, IncrementalCursor)
	if scheduler.Status().ConsecutiveFailures != 0 {
		t.Fatalf("counted as a failure")
	}
	// 没有退避：刚醒的这一次先不跑，下一次重跑同一段。
	sgExpectTick(t, scheduler.RunOnce(wtCtx), Tick{Kind: TickDeferred})
	if attempts.Load() != 1 {
		t.Fatalf("attempts = %d", attempts.Load())
	}
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("failed", false))
	if attempts.Load() != 2 {
		t.Fatalf("attempts = %d", attempts.Load())
	}
	if cursor := sgCursor(t, database, IncrementalCursor); !sgTimeEqual(cursor, *start) {
		t.Fatalf("cursor moved")
	}
	if scheduler.Status().ConsecutiveFailures != 0 {
		t.Fatalf("counted as a failure")
	}
	if backoff, _ := database.GenerationBackoff(wtCtx); backoff != nil {
		t.Fatalf("a back-off was persisted: %+v", backoff)
	}

	// 对照：系统没有睡过的失败照旧计数并退避。
	plain := sgScheduler(t, sgSeeded(t, clock), clock, sgAgent(sgFailing()), sgSleep(func() time.Duration { return time.Hour }))
	sgExpectTick(t, plain.RunOnce(wtCtx), sgAgentRun("failed", false))
	if plain.Status().ConsecutiveFailures != 1 {
		t.Fatalf("not counted")
	}
	if tick := plain.RunOnce(wtCtx); tick.Kind != TickBackingOff {
		t.Fatalf("expected back-off, got %+v", tick)
	}
}

// Swift: MemoryGenerationSchedulerTests.heavyWorkGateDefersAgentRunsButNotTheFallbackTimeline
func TestScheduler_heavyWorkGateDefersAgentRunsButNotTheFallbackTimeline(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	var runs atomic.Int64
	never := sgShouldRun(func() bool { return false })
	deferred := sgScheduler(t, database, clock, sgAgent(sgFinishing(t, &runs)), never)
	sgExpectTick(t, deferred.RunOnce(wtCtx), Tick{Kind: TickDeferred})
	if runs.Load() != 0 {
		t.Fatalf("ran while heavy work was not allowed")
	}

	fallback := sgScheduler(t, database, clock, func() Engine { return FallbackEngine("no model") }, never)
	sgExpectTick(t, fallback.RunOnce(wtCtx), sgTick(TickFallback, ModeIncremental, "", false))
	found := false
	for _, activity := range sgActivities(t, database) {
		found = found || activity.Origin == OverviewPlaceholderOrigin
	}
	if !found {
		t.Fatalf("no overview placeholder was written")
	}
	// 兜底时间线的游标与 Agent 的分开：之后有了模型，同一段仍会交给 Agent。
	if cursor := sgCursor(t, database, FallbackIncrementalCursor); !sgTimeEqual(cursor, wtAt(38)) {
		t.Fatalf("fallback cursor = %v", cursor)
	}
	if cursor := sgCursor(t, database, IncrementalCursor); cursor == nil || !cursor.Before(wtAt(0)) {
		t.Fatalf("agent cursor = %v", cursor)
	}
}

// Swift: MemoryGenerationSchedulerTests.doesNotRunPastTheIngestionWatermark
func TestScheduler_doesNotRunPastTheIngestionWatermark(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	var runs atomic.Int64
	// 供数只写到第一条采集之前一分钟：第一条还没有入库，不跑。
	var ingested sgBox[time.Time]
	ingested.Set(wtAt(-1))
	scheduler := sgScheduler(t, database, clock, sgAgent(sgFinishing(t, &runs)), sgIngested(&ingested))
	sgExpectTick(t, scheduler.RunOnce(wtCtx), Tick{Kind: TickIdle})
	ingested.Set(wtAt(41))
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("completed", true))
}

// Swift: MemoryGenerationSchedulerTests.dayCloseRunsAfterTheDayEndedAndIncrementalCaughtUp
func TestScheduler_dayCloseRunsAfterTheDayEndedAndIncrementalCaughtUp(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	var runs atomic.Int64
	scheduler := sgScheduler(t, database, clock, sgAgent(sgFinishing(t, &runs)))
	scheduler.RunOnce(wtCtx)
	// 第二天 01:00：先把当天剩下的增量做完，再做日终。
	clock.Set(wtBase.Add(22 * time.Hour))
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("completed", true))
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgTick(TickAgentRun, ModeDayClose, "completed", true))
	dayEnd := startOfDay(wtBase, time.UTC).Add(24 * time.Hour)
	if cursor := sgCursor(t, database, DayCloseCursor); !sgTimeEqual(cursor, dayEnd) {
		t.Fatalf("day-close cursor = %v", cursor)
	}
	sgExpectTick(t, scheduler.RunOnce(wtCtx), Tick{Kind: TickIdle})
}

// Swift: MemoryGenerationSchedulerTests.stoppingCancelsTheRunningRunWithoutAdvancingTheCursor
func TestScheduler_stoppingCancelsTheRunningRunWithoutAdvancingTheCursor(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	started := make(chan struct{}, 8)
	slow := sgScripted(func(ctx context.Context, _ int, _ []toolloop.Invocation) toolloop.Action {
		started <- struct{}{}
		select {
		case <-ctx.Done():
		case <-time.After(30 * time.Second):
		}
		// 下一轮开始时宿主发现已被取消。
		return toolloop.Calls()
	})
	scheduler := sgScheduler(t, database, clock, sgAgent(slow))
	scheduler.Start(context.Background())
	<-started
	scheduler.Stop()
	if cursor := sgCursor(t, database, IncrementalCursor); cursor == nil || !cursor.Before(wtAt(0)) {
		t.Fatalf("cursor = %v", cursor)
	}
	last := scheduler.Status().LastTick
	if last == nil || *last != sgAgentRun("cancelled", false) {
		t.Fatalf("last tick = %+v", last)
	}
	if run := sgLatestRun(t, database); run.Status != store.RunCancelled || run.FinishedAt == nil {
		t.Fatalf("run = %+v", run)
	}
}

// MARK: 云端引擎的授权

// Swift: MemoryGenerationSchedulerTests.theCloudEngineIsAuthorizedOnlyWhenEnabledChosenAndConfirmed
func TestScheduler_theCloudEngineIsAuthorizedOnlyWhenEnabledChosenAndConfirmed(t *testing.T) {
	cases := []struct {
		enabled, offDevice   bool
		principal, confirmed string
		want                 string
	}{
		{true, true, "claude-code:opus", "claude-code:opus", "claude-code:opus"},
		{false, true, "claude-code:opus", "claude-code:opus", ""},
		// 确认的是另一个模型：要重新确认。
		{true, true, "claude-code:sonnet", "claude-code:opus", ""},
		{true, true, "anthropic:x", "", ""},
		// 本机引擎不需要授权记录。
		{true, false, "mlx:gemma", "mlx:gemma", ""},
	}
	for _, c := range cases {
		name, ok := DesiredCloudEnginePrincipal(c.enabled, c.offDevice, c.principal, c.confirmed)
		if name != c.want || ok != (c.want != "") {
			t.Errorf("%+v: got %q %v", c, name, ok)
		}
	}
}

func sgGrantPrincipals(t *testing.T, database *store.Store) []string {
	t.Helper()
	grants, err := database.Grants(wtCtx)
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, grant := range grants {
		out = append(out, grant.Principal)
	}
	return out
}

// Swift: MemoryGenerationSchedulerTests.syncWritesTheChosenGrantAndRevokesOthers
func TestScheduler_syncWritesTheChosenGrantAndRevokesOthers(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	if _, err := SyncCloudEngineGrant(wtCtx, database, "claude-code:opus", false, clock.Now()); err != nil {
		t.Fatal(err)
	}
	if got := sgGrantPrincipals(t, database); strings.Join(got, ",") != "engine:claude-code:opus" {
		t.Fatalf("grants = %v", got)
	}
	// 云端引擎因此能读（L4 之外）。
	if detail, err := database.Observation(wtCtx, domain.CloudEngine("claude-code:opus"), "obs-1"); err != nil || detail == nil {
		t.Fatalf("cloud engine cannot read: %v", err)
	}
	revoked, err := SyncCloudEngineGrant(wtCtx, database, "anthropic:model", true, clock.Now())
	if err != nil || strings.Join(revoked, ",") != "claude-code:opus" {
		t.Fatalf("revoked = %v, %v", revoked, err)
	}
	grants, _ := database.Grants(wtCtx)
	if len(grants) != 1 || grants[0].Principal != "engine:anthropic:model" || !grants[0].AllowsImages {
		t.Fatalf("grants = %+v", grants)
	}
	if _, err := SyncCloudEngineGrant(wtCtx, database, "", false, clock.Now()); err != nil {
		t.Fatal(err)
	}
	if got := sgGrantPrincipals(t, database); len(got) != 0 {
		t.Fatalf("grants = %v", got)
	}
	if _, err := database.Observation(wtCtx, domain.CloudEngine("anthropic:model"), "obs-1"); err == nil {
		t.Fatalf("a revoked cloud engine can still read")
	}
}

// 助手不借用引擎授权：旧版为云端助手写下的引擎授权在同步时撤销，助手自己的授权不受引擎同步影响。
// Swift: MemoryGenerationSchedulerTests.engineSyncRevokesTheOldAssistantEngineGrantAndKeepsAssistantGrants
func TestScheduler_engineSyncRevokesTheOldAssistantEngineGrantAndKeepsAssistantGrants(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	if err := database.AuthorizeCloudEngine(wtCtx, "chatgpt:gpt", false, clock.Now()); err != nil {
		t.Fatal(err)
	}
	access := domain.NewAssistantAccess(map[domain.AccessScope]domain.PrivacyLevel{domain.ScopeObservation: domain.Personal})
	if err := database.SyncAssistantGrants(wtCtx, access, clock.Now()); err != nil {
		t.Fatal(err)
	}
	revoked, err := SyncCloudEngineGrant(wtCtx, database, "claude-code:sonnet", false, clock.Now())
	if err != nil || strings.Join(revoked, ",") != "chatgpt:gpt" {
		t.Fatalf("revoked = %v, %v", revoked, err)
	}
	got := map[string]bool{}
	for _, principal := range sgGrantPrincipals(t, database) {
		got[principal] = true
	}
	if len(got) != 2 || !got["engine:claude-code:sonnet"] || !got["assistant"] {
		t.Fatalf("grants = %v", got)
	}
	if _, err := SyncCloudEngineGrant(wtCtx, database, "", false, clock.Now()); err != nil {
		t.Fatal(err)
	}
	if got := sgGrantPrincipals(t, database); strings.Join(got, ",") != "assistant" {
		t.Fatalf("grants = %v", got)
	}
}

// MARK: 识别人物

// 用户发起的识别：用记忆生成的引擎跑一次，不动游标；没有引擎时不运行。
// Swift: PersonToolsTests.swift:identificationRunsOnDemand（PeopleIdentificationSchedulerTests）
func TestPersonTools_identificationRunsOnDemand(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgOpenStore(t, t.TempDir(), clock)
	floor := store.PrivacyFloor{Level: wtL1}
	section := "关系"
	memory, err := database.CreateMemory(wtCtx, store.MemoryWrite{
		Category: "social", Section: &section, Text: "林溪是研究室同学", Privacy: store.InheritedPrivacy(floor),
	}, nil, domain.AuthorImporter(), clock.Now())
	if err != nil {
		t.Fatal(err)
	}
	executor := sgActions(
		toolloop.Calls(toolloop.Call("search_memories", wtJSON(t, map[string]any{"keywords": "林溪"}))),
		toolloop.Calls(toolloop.Call("create_person", wtJSON(t, map[string]any{
			"name": "林溪", "relationship": "研究室同学", "connection": "relationship", "privacy_level": 1,
			"memories": []string{memory.ID},
		}))),
		toolloop.FinishWith("done"),
	)
	scheduler := sgScheduler(t, database, clock, sgAgent(executor))
	got := scheduler.IdentifyPeople(wtCtx)
	want := PeopleIdentification{Kind: PeopleFinished, Completed: true, Status: "completed", Accepted: 1, Rejected: 0}
	if got != want {
		t.Fatalf("identification = %+v", got)
	}
	people, err := database.PeopleOverview(wtCtx, wtOwner)
	if err != nil || len(people) != 1 || people[0].Person.DisplayName != "林溪" || people[0].MemoryCount != 1 {
		t.Fatalf("people = %+v, %v", people, err)
	}
	if sgCursor(t, database, IncrementalCursor) != nil || sgCursor(t, database, DayCloseCursor) != nil {
		t.Fatalf("a cursor was written")
	}

	unavailable := sgScheduler(t, database, clock, func() Engine { return FallbackEngine("disabled") })
	if got := unavailable.IdentifyPeople(wtCtx); got != (PeopleIdentification{Kind: PeopleUnavailable, Reason: "disabled"}) {
		t.Fatalf("identification = %+v", got)
	}
}
