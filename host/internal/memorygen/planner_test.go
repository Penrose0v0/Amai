package memorygen

import (
	"testing"
	"time"
)

// 移植自 Tests/AmaiMemoryAgentTests/GenerationPlannerTests.swift（11 个）。测试名保留 Swift 的测试名：
// TestGenerationPlanner_<名字>。日历按 UTC。

// plannerHour 是 2026-10-19T00:00:00Z 之后的第几小时（GenerationPlannerTests.swift:13）。按 Swift 的 Double 运算求秒数。
func plannerHour(h float64) time.Time { return vecTime(1_792_368_000 + h*3600) }

func plannerHourPtr(h *float64) *time.Time {
	if h == nil {
		return nil
	}
	t := plannerHour(*h)
	return &t
}

func hp(h float64) *float64 { return &h }

// plannerNext 是测试里的简写：ingested 缺省为"现在"（入库没有滞后）（GenerationPlannerTests.swift:16-23）。
func plannerNext(now float64, cursor, closed, ingested, nextData, nextForClose *float64) *Run {
	ingestedAt := plannerHour(now)
	if ingested != nil {
		ingestedAt = plannerHour(*ingested)
	}
	return NewPlanner(time.UTC).NextRun(plannerHour(now), plannerHourPtr(cursor), plannerHourPtr(closed), ingestedAt,
		plannerHourPtr(nextData), plannerHourPtr(nextForClose))
}

func expectRun(t *testing.T, got *Run, mode Mode, start, end time.Time) {
	t.Helper()
	if got == nil || got.Mode != mode || !got.Start.Equal(start) || !got.End.Equal(end) {
		t.Errorf("run = %+v, want %s %v – %v", got, mode, start, end)
	}
}

func expectNoRun(t *testing.T, got *Run) {
	t.Helper()
	if got != nil {
		t.Errorf("run = %+v, want none", got)
	}
}

// GenerationPlannerTests.nothingToDoWithoutData（:25-27）
func TestGenerationPlanner_nothingToDoWithoutData(t *testing.T) {
	expectNoRun(t, plannerNext(10, nil, nil, nil, nil, nil))
}

// GenerationPlannerTests.firstIncrementalRunStartsAtTheEarliestData（:29-32）：结束在"现在减去稳定等待"。
func TestGenerationPlanner_firstIncrementalRunStartsAtTheEarliestData(t *testing.T) {
	expectRun(t, plannerNext(10, nil, nil, nil, hp(9), hp(9)), ModeIncremental, plannerHour(9), plannerHour(10).Add(-180*time.Second))
}

// GenerationPlannerTests.waitsUntilEnoughNewDataHasAccumulated（:34-39）
func TestGenerationPlanner_waitsUntilEnoughNewDataHasAccumulated(t *testing.T) {
	// 游标之后只有 10 分钟的数据：不到一个间隔。
	expectNoRun(t, plannerNext(10, hp(9.8), nil, nil, hp(9.85), hp(9)))
	// 没有新数据。
	expectNoRun(t, plannerNext(12, hp(10), nil, nil, nil, hp(9)))
}

// GenerationPlannerTests.backlogIsProcessedInBoundedChunks（:41-43）
func TestGenerationPlanner_backlogIsProcessedInBoundedChunks(t *testing.T) {
	expectRun(t, plannerNext(20, hp(9), nil, nil, hp(9.01), hp(9)), ModeIncremental, plannerHour(9), plannerHour(11))
}

// GenerationPlannerTests.neverRunsPastWhatHasBeenIngested（:46-54）：入库滞后于墙钟时，增量运行不越过已入库的时刻。
func TestGenerationPlanner_neverRunsPastWhatHasBeenIngested(t *testing.T) {
	// 现在 10:30，库里只到 10:18。
	expectRun(t, plannerNext(10.5, hp(9.5), nil, hp(10.3), hp(9.6), hp(9)), ModeIncremental, plannerHour(9.5), plannerHour(10.3))
	// 入库停在游标处（省电推迟）：等。
	expectNoRun(t, plannerNext(14, hp(10), nil, hp(10), nil, hp(9)))
	// 日终同样要等那一天全部入库。
	expectNoRun(t, plannerNext(26, hp(23.9), nil, hp(23.9), nil, hp(9)))
}

// GenerationPlannerTests.incrementalRunsDoNotCrossMidnight（:56-66）
func TestGenerationPlanner_incrementalRunsDoNotCrossMidnight(t *testing.T) {
	// 游标在 23:00，现在是第二天 01:00：这一次只到 24:00。
	expectRun(t, plannerNext(25, hp(23), nil, nil, hp(23.1), hp(9)), ModeIncremental, plannerHour(23), plannerHour(24))
	// 离午夜只剩 5 分钟的数据也要处理掉（不然日终永远等不到）。
	cursor := plannerHour(24).Add(-300 * time.Second)
	next := plannerHour(24).Add(-200 * time.Second)
	forClose := plannerHour(9)
	tail := NewPlanner(time.UTC).NextRun(plannerHour(25), &cursor, nil, plannerHour(25), &next, &forClose)
	if tail == nil || tail.Mode != ModeIncremental || !tail.End.Equal(plannerHour(24)) {
		t.Errorf("tail = %+v", tail)
	}
}

// GenerationPlannerTests.dayCloseRunsAfterTheDayIsFullyProcessed（:68-75）
func TestGenerationPlanner_dayCloseRunsAfterTheDayIsFullyProcessed(t *testing.T) {
	// 增量已处理到第二天 00:00，过了宽限期：做第一天的日终。
	expectRun(t, plannerNext(24.6, hp(24), nil, nil, hp(24.1), hp(9)), ModeDayClose, plannerHour(0), plannerHour(24))
	// 宽限期内先不做。
	if run := plannerNext(24.2, hp(24), nil, nil, nil, hp(9)); run != nil && run.Mode == ModeDayClose {
		t.Errorf("day close inside the grace period: %+v", run)
	}
	// 增量还没处理完那一天：先做增量。
	if run := plannerNext(26, hp(20), nil, nil, hp(20.1), hp(9)); run == nil || run.Mode != ModeIncremental {
		t.Errorf("run = %+v, want incremental", run)
	}
}

// GenerationPlannerTests.dayCloseStillHappensWhenNoLaterDataExists（:78-80）：
// 那一天之后再没有数据（电脑关了几天）：增量追到最后一条数据就算处理完，日终照常进行。
func TestGenerationPlanner_dayCloseStillHappensWhenNoLaterDataExists(t *testing.T) {
	expectRun(t, plannerNext(80, hp(18), nil, nil, nil, hp(9)), ModeDayClose, plannerHour(0), plannerHour(24))
}

// GenerationPlannerTests.eachDayIsClosedOnceAndInOrder（:82-87）
func TestGenerationPlanner_eachDayIsClosedOnceAndInOrder(t *testing.T) {
	// 第一天已做完日终；第二天的数据已处理完：做第二天的日终。
	expectRun(t, plannerNext(49, hp(48), hp(24), nil, hp(48.2), hp(25)), ModeDayClose, plannerHour(24), plannerHour(48))
	// 第二天还没结束：不重复做第一天。
	expectNoRun(t, plannerNext(30, hp(29.9), hp(24), nil, hp(29.92), hp(25)))
}

// GenerationPlannerTests.longGapsWithoutDataAreSkipped（:90-98）：离开一周后回来，直接从下一条数据开始。
func TestGenerationPlanner_longGapsWithoutDataAreSkipped(t *testing.T) {
	// 第 1 天 18:00 之后没有数据，第 8 天 09:00 才又有；第 1 天的日终已做。
	run := plannerNext(178, hp(18), hp(24), nil, hp(177), hp(177))
	if run == nil || run.Mode != ModeIncremental || !run.Start.Equal(plannerHour(177)) {
		t.Errorf("run = %+v", run)
	}
	// 日终也直接跳到下一个有数据的那一天（第 8 天），它还没结束，所以现在没有日终可做。
	expectNoRun(t, plannerNext(177.5, hp(177.4), hp(24), nil, nil, hp(177)))
}

// GenerationPlannerTests.failedRunsAreRetriedWithTheSameRange（:101-105）：运行失败时游标不动，下一次得到同一段。
func TestGenerationPlanner_failedRunsAreRetriedWithTheSameRange(t *testing.T) {
	first := plannerNext(12, hp(10), nil, nil, hp(10.1), hp(9))
	second := plannerNext(12, hp(10), nil, nil, hp(10.1), hp(9))
	if first == nil || second == nil || *first != *second || !first.Start.Equal(plannerHour(10)) {
		t.Errorf("first = %+v, second = %+v", first, second)
	}
}
