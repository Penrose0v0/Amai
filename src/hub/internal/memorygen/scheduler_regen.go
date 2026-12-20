package memorygen

import (
	"context"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 晚到的数据的补做（ADR-0021 第 7 条）。**临时行为，等补做算法定稿。**
//
// # Swift 怎样
//
// 没有这种情况：采集与入库在同一个进程里，数据只按时间顺序到达；晚到的只有事后识别的补写，入库水位已经挡住
// （MemoryGenerationScheduler.swift:281-283）。规划器假设游标之前不会再有新数据。
//
// # Go 怎样
//
// 一台设备离线之后补传，它的数据落在记忆生成的增量游标之前。存储层在摄入时把这些时间记入 pending_regeneration
// （store.recordLateRange，reason = late-capture）。调度器：
//
//   - 每次查看都读出待补做的范围（Scheduler.PendingRegenerations / SchedulerStatus.PendingRegenerations，对外可见）。
//   - 开关 SchedulerOptions.ProvisionalLateDataRegeneration 开启（默认）、引擎是 Agent、**并且正常的计划这一次没有要跑的**
//     （游标之后的新数据优先，判断顺序与 Swift 完全相同）时，安排一次补做运行：
//   - 补做运行**就是现有的增量 / 日终运行**：同样的 Task、提示词、工具、预算与写入规则，只是时间范围落在游标之前。
//     没有新的提示词或写入规则。已经写过的活动与记忆由现有的写入校验处理（与已有活动大段重叠的被拒绝、
//     文字相同的记忆并入已有的那条），与 Swift 里"运行没做完、重跑同一段"的情形相同。
//     - 晚到数据的范围：从最早的一条开始，按增量运行的切法取一段——至多 MaxIncrementalSpan、不跨本地日、
//     不越过增量游标（那之后归正常的计划）、不越过入库水位与稳定窗口（与正常的增量运行相同的 horizon）。
//     - 运行**成功之后**（Outcome.AdvancesCursor）才调用 store.CoverPendingRegenerations 移除被覆盖的部分；
//     失败、取消、没做完、被系统睡眠打断时范围原样保留，进程重启后照样从数据库里读出来。
//     - 补做的那一天如果已经做过日终（日终游标已经越过那一天的开始），在同一个事务里记下"这一天要重新做日终"
//     （reason = day-close）；没做过日终的，正常的日终会处理到它，不重复记。
//     - "重新做日终"的范围：那一天的晚到数据都补做完、那一天已经结束并过了宽限期、入库水位越过当天结束时，
//     按现有的日终运行重跑 [当天开始, 次日开始)；成功之后由 store.ResolvePendingDayClose 移除。日终游标不动。
//   - 开关关闭、或引擎是兜底时间线：范围只累积，不运行（兜底时间线的游标与 Agent 的分开，晚到数据不补写占位）。
//   - 补做与正常运行一样受退避、ShouldRun、系统睡眠与互斥限制；失败同样计入退避。
//
// # 差别
//
// Swift 没有补做。开关关闭时与 Swift 的行为相同（游标之前的数据不再处理），只是范围对外可见。
// 补做运行重新读一遍已经处理过的那段时间（至多两小时），模型会看到已有的活动与记忆；它与 Swift 里重跑一段时间的
// 区别只在于这段时间里多了晚到的数据。这个做法是否合适要等补做算法定稿与评测（docs/host-client-architecture.md §5.6）。

// regenerationRun 是一次补做运行：要跑的范围，以及成功之后怎样移除待补做的范围。
type regenerationRun struct {
	run Run
	// dayClose 为真：这是"重新做日终"，成功之后移除从 run.Start 开始的 day-close 行。
	dayClose bool
}

// chooseRegeneration 选下一次补做运行；没有可以现在跑的时返回 nil。纯函数。
//
//   - planned 非 nil（正常的计划这一次有要跑的）时不补做：游标之后的新数据优先。
//   - 先补晚到的数据（按开始时间，最早的先）；某一天的晚到数据都补做完之后才重新做那一天的日终。
//   - incremental 是 Agent 的增量游标；ingested 是已经与待事后识别取小的入库水位。
func chooseRegeneration(
	planned *Run, pending []store.PendingRegeneration, now, incremental, ingested time.Time,
	config PlannerConfig, location *time.Location,
) *regenerationRun {
	if planned != nil || len(pending) == 0 {
		return nil
	}
	// 与 Planner.NextRun 相同的 horizon：稳定窗口与入库水位取小。再不越过增量游标：那之后归正常的计划。
	horizon := now.Add(-config.SettleDelay)
	if ingested.Before(horizon) {
		horizon = ingested
	}
	if incremental.Before(horizon) {
		horizon = incremental
	}
	for _, row := range pending {
		if row.Reason == store.PendingReasonDayClose {
			continue
		}
		start := row.Start
		end := start.Add(config.MaxIncrementalSpan)
		if dayEnd := nextDay(startOfDay(start, location), location); dayEnd.Before(end) {
			end = dayEnd
		}
		if horizon.Before(end) {
			end = horizon
		}
		if !end.After(start) {
			// 还没有入库完整（或还在稳定窗口里）：这一行与它之后的都等下一次。
			return nil
		}
		return &regenerationRun{run: Run{Mode: ModeIncremental, Start: start, End: end}}
	}
	for _, row := range pending {
		if row.Reason != store.PendingReasonDayClose {
			continue
		}
		dayStart, dayEnd := row.Start, row.End
		if now.Before(dayEnd.Add(config.DayCloseGrace)) || ingested.Before(dayEnd) {
			continue
		}
		// 那一天还有晚到的数据没补做：先补完（上面的循环没有选中它们，说明它们现在还不能跑）。
		if hasLateRows(pending, dayStart, dayEnd) {
			continue
		}
		return &regenerationRun{run: Run{Mode: ModeDayClose, Start: dayStart, End: dayEnd}, dayClose: true}
	}
	return nil
}

// hasLateRows 报告 [from, to) 里还有没有晚到数据的待补做范围。
func hasLateRows(pending []store.PendingRegeneration, from, to time.Time) bool {
	for _, row := range pending {
		if row.Reason != store.PendingReasonDayClose && row.Start.Before(to) && !row.End.Before(from) {
			return true
		}
	}
	return false
}

// resolveRegeneration 在一次补做运行**成功之后**移除它覆盖的待补做范围。startedAt 是那次运行开始的时间：
// 运行开始之后才到达的数据不算被覆盖（store.CoverPendingRegenerations）。
// followUp 为真、并且那一天已经做过日终时，记下"这一天要重新做日终"。
func (s *Scheduler) resolveRegeneration(ctx context.Context, regeneration *regenerationRun, startedAt time.Time, followUp bool) error {
	db := s.deps.Store
	run := regeneration.run
	if regeneration.dayClose {
		_, err := db.ResolvePendingDayClose(ctx, run.Start)
		return err
	}
	var day *store.PendingDayClose
	if followUp {
		location := s.location()
		dayStart := startOfDay(run.Start, location)
		dayClose, err := db.Cursor(ctx, DayCloseCursor)
		if err != nil {
			return err
		}
		// 日终游标越过了这一天的开始：这一天的日终已经做过，要重新做一次。
		if dayClose != nil && dayClose.After(dayStart) {
			day = &store.PendingDayClose{Start: dayStart, End: nextDay(dayStart, location)}
		}
	}
	coverage, err := db.CoverPendingRegenerations(ctx, run.Start, run.End, startedAt, day, s.now())
	if err != nil {
		return err
	}
	s.logger().Info("late data regeneration covered",
		"removed", coverage.Removed, "trimmed", coverage.Trimmed, "dayCloseFollowUp", coverage.FollowUpAdded)
	return nil
}
