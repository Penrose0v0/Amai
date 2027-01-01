package memorygen

import (
	"context"
	"strconv"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 一批的大小（scheduler_batch.go）：内容多时切小，超限之后减半，做完一批前进一批。

// sbOneStep 让每次运行只有一步：调用了工具又没有结束的运行以 max_steps 停下。
func sbOneStep(o *SchedulerOptions) {
	o.Task.IncrementalBudgets.MaxSteps = 1
}

// sbNeverEnding 每一步都在读，从不结束。
func sbNeverEnding(t *testing.T) *toolloop.ScriptedExecutor {
	call := sgOverviewCall(t)
	return sgScripted(func(context.Context, int, []toolloop.Invocation) toolloop.Action { return toolloop.Calls(call) })
}

func sbRange(t *testing.T, run store.AgentRunRecord) (from, to float64) {
	t.Helper()
	if run.RangeStart == nil || run.RangeEnd == nil {
		t.Fatalf("the run has no range: %+v", run)
	}
	return run.RangeStart.Sub(wtBase).Minutes(), run.RangeEnd.Sub(wtBase).Minutes()
}

// 密集的内容分成几批：每批不超过上限，首尾相接，不漏一段；内容稀疏时还是一批。
func TestBatch_denseContentIsSplitWithoutGaps(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock) // 每分钟一份不同的内容。
	var runs atomic.Int64
	scheduler := sgScheduler(t, database, clock, sgAgent(sgFinishing(t, &runs)), sgOptions(func(o *SchedulerOptions) {
		o.MaxIncrementalContents = 10
		o.InitialBackfill = 41 * time.Minute // 从第 0 分钟开始。
	}))
	previous := 0.0
	for _, want := range []float64{10, 20, 30} {
		if want == 30 {
			// 剩下的 18 分钟不够一个间隔：和平常一样等更多的数据，到了再切。
			sgExpectTick(t, scheduler.RunOnce(wtCtx), Tick{Kind: TickIdle})
			clock.Set(wtAt(44))
		}
		sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("completed", true))
		from, to := sbRange(t, sgLatestRun(t, database))
		if from != previous || to != want {
			t.Fatalf("batch = %v – %v, want %v – %v", from, to, previous, want)
		}
		if cursor := sgCursor(t, database, IncrementalCursor); !sgTimeEqual(cursor, wtAt(want)) {
			t.Fatalf("cursor = %v, want minute %v", cursor, want)
		}
		previous = want
	}
	sgExpectTick(t, scheduler.RunOnce(wtCtx), Tick{Kind: TickIdle})
	if runs.Load() != 3 {
		t.Fatalf("runs = %d", runs.Load())
	}

	sparse := sgSeeded(t, clock)
	sgExpectTick(t, sgScheduler(t, sparse, clock, sgAgent(sgFinishing(t, &runs))).RunOnce(wtCtx), sgAgentRun("completed", true))
	if _, to := sbRange(t, sgLatestRun(t, sparse)); to != 41 {
		t.Fatalf("sparse contents were split at minute %v", to)
	}
}

// 2027-01-01 的情形：没做完之后新的数据还在来，下一批却更小；很快重试；重启之后仍然记得；做完之后逐步恢复平常的大小。
func TestBatch_anExceededRunIsHalvedNotGrown(t *testing.T) {
	clock := newSGClock(wtAt(43))
	dir := t.TempDir()
	database := sgOpenStore(t, dir, clock)
	for minute := 0; minute <= 120; minute++ {
		n := strconv.Itoa(minute)
		wtObserve(t, database, float64(minute), "obs-"+n, []wtLine{{"第 " + n + " 行 迁移方案", wtL1}}, wtTitle("Plan.md"))
	}
	options := sgOptions(func(o *SchedulerOptions) { sbOneStep(o); o.InitialBackfill = 43 * time.Minute })
	scheduler := sgScheduler(t, database, clock, sgAgent(sbNeverEnding(t)), options)
	for _, want := range []float64{40, 20, 10} {
		sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("max_steps", false))
		if from, to := sbRange(t, sgLatestRun(t, database)); from != 0 || to != want {
			t.Fatalf("batch = %v – %v, want 0 – %v", from, to, want)
		}
		tick := scheduler.RunOnce(wtCtx)
		if tick.Kind != TickBackingOff || !tick.Until.Equal(clock.Now().Add(2*time.Minute)) {
			t.Fatalf("expected a short wait, got %+v", tick)
		}
		clock.Set(clock.Now().Add(10 * time.Minute))
	}
	if status := scheduler.Status(); status.ConsecutiveFailures != 3 {
		t.Fatalf("failures = %d", status.ConsecutiveFailures)
	}

	// 重启，这一次做得完：从减半的大小开始，一批接一批，走出没做完的范围之后不再限制。
	if err := database.Close(); err != nil {
		t.Fatal(err)
	}
	database = sgOpenStore(t, dir, clock)
	restarted := sgScheduler(t, database, clock, sgAgent(sgScripted(finishAfterReading(t))), sgOptions(func(o *SchedulerOptions) {}))
	previous := 0.0
	// now = 73，已稳定到 70。
	for _, want := range []float64{5, 10, 20, 40, 70} {
		sgExpectTick(t, restarted.RunOnce(wtCtx), sgAgentRun("completed", true))
		if from, to := sbRange(t, sgLatestRun(t, database)); from != previous || to != want {
			t.Fatalf("batch = %v – %v, want %v – %v", from, to, previous, want)
		}
		previous = want
	}
	if status := restarted.Status(); status.ConsecutiveFailures != 0 {
		t.Fatalf("status = %+v", status)
	}
}

func finishAfterReading(t *testing.T) toolloop.Script {
	call := sgOverviewCall(t)
	return func(_ context.Context, round int, _ []toolloop.Invocation) toolloop.Action {
		if round == 0 {
			return toolloop.Calls(call)
		}
		return toolloop.FinishWith("done")
	}
}

// 已经是最小的一批还没做完：不再缩小，按平常的时长退避，游标不动，不丢数据。
func TestBatch_theSmallestBatchBacksOffAsBefore(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	scheduler := sgScheduler(t, database, clock, sgAgent(sbNeverEnding(t)), sgOptions(func(o *SchedulerOptions) {
		sbOneStep(o)
		o.InitialBackfill = 41 * time.Minute
		o.MaxIncrementalContents, o.MinIncrementalSpan = 1, 5*time.Minute
	}))
	for range 2 {
		sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("max_steps", false))
		if from, to := sbRange(t, sgLatestRun(t, database)); from != 0 || to != 5 {
			t.Fatalf("batch = %v – %v", from, to)
		}
		tick := scheduler.RunOnce(wtCtx)
		if tick.Kind != TickBackingOff || !tick.Until.Equal(clock.Now().Add(30*time.Minute)) {
			t.Fatalf("tick = %+v", tick)
		}
		clock.Set(clock.Now().Add(31 * time.Minute))
	}
	if cursor := sgCursor(t, database, IncrementalCursor); !sgTimeEqual(cursor, wtAt(0)) {
		t.Fatalf("cursor = %v", cursor)
	}
}

// 补做晚到的数据同样分批：每批只移除自己覆盖的那一段。
func TestBatch_lateDataIsRegeneratedInBatches(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := rgCaughtUp(t, t.TempDir(), clock)
	rgLate(t, database, 10.5, "late-1")
	rgLate(t, database, 30.5, "late-2")
	clock.Set(wtAt(42))
	var runs atomic.Int64
	scheduler := sgScheduler(t, database, clock, sgAgent(sgFinishing(t, &runs)), sgOptions(func(o *SchedulerOptions) { o.MaxIncrementalContents = 12 }))
	covered := 0
	for len(rgPending(t, database)) > 0 {
		tick := scheduler.RunOnce(wtCtx)
		if tick.Kind != TickAgentRun || !tick.Regeneration || !tick.Advanced {
			t.Fatalf("tick = %+v with %d pending", tick, len(rgPending(t, database)))
		}
		if covered++; covered > 5 {
			t.Fatalf("the ranges never end: %+v", rgPending(t, database))
		}
	}
	if covered != 2 {
		t.Fatalf("batches = %d", covered)
	}
	if cursor := sgCursor(t, database, IncrementalCursor); !sgTimeEqual(cursor, wtAt(38)) {
		t.Fatalf("a regeneration moved the cursor: %v", cursor)
	}
}

// 一件事被切在两批里：后一批查到前一批写下的那条，延续它，仍然是一条活动。
func TestBatch_anActivityAcrossTwoBatchesStaysOne(t *testing.T) {
	clock := newSGClock(wtAt(41))
	database := sgSeeded(t, clock)
	overview, batch := sgOverviewCall(t), 0
	writer := sgScripted(func(_ context.Context, round int, results []toolloop.Invocation) toolloop.Action {
		from, to := float64(batch*20), float64(batch*20+20)
		switch round {
		case 0:
			return toolloop.Calls(overview, toolloop.Call("search_activities", wtJSON(t, map[string]any{"from": wtTime(from - 20), "to": wtTime(to)})))
		case 1:
			arguments := map[string]any{
				"title": "修改迁移方案", "summary": "改到第 " + strconv.Itoa(int(to)) + " 行",
				"start": wtTime(0), "end": wtTime(to), "status": "open", "privacy_level": 1,
				"evidence": []string{"o:obs-" + strconv.Itoa(int(from)+5)},
			}
			if match := wtActivityIDPattern.FindStringSubmatch(results[1].Text); match != nil {
				arguments["id"] = match[1]
			}
			return toolloop.Calls(toolloop.Call("upsert_activity", wtJSON(t, arguments)))
		default:
			if results[0].Outcome != toolloop.OutcomeOK {
				t.Errorf("batch %d: %s", batch, results[0].Text)
			}
			batch++
			return toolloop.FinishWith("done")
		}
	})
	scheduler := sgScheduler(t, database, clock, sgAgent(writer), sgOptions(func(o *SchedulerOptions) {
		o.MaxIncrementalContents, o.InitialBackfill = 20, 41*time.Minute
	}))
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("completed", true))
	clock.Set(wtAt(43)) // 已稳定到 40 分钟，第二批够一个间隔。
	sgExpectTick(t, scheduler.RunOnce(wtCtx), sgAgentRun("completed", true))
	activities := sgActivities(t, database)
	if len(activities) != 1 || !activities[0].Start.Equal(wtAt(0)) || !activities[0].End.Equal(wtAt(40)) {
		t.Fatalf("activities = %+v", activities)
	}
}
