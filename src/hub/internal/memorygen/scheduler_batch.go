package memorygen

import (
	"context"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 一批的大小：内容多的时候分小批。
//
// # Swift 怎样
//
// 只按时间分批（Planner：约 20 分钟一批，积压时最多 2 小时），不看这段时间里有多少内容。没做完时游标不动，
// 下一次从同一处开始、到那时已稳定的时刻为止，所以失败之后一批只会更大。模型连不上时这样没有问题；因为内容太多而超出预算时，
// 越失败越难做完（2027-01-01 晚上：21 → 52 → 83 → 104 分钟，连续五次没做完）。
//
// # Go 怎样
//
//   - **先看内容多少**：一批里不同的内容（文字与辅助功能各算一份）到了 MaxIncrementalContents，就在下一份新内容出现的时刻切断。
//     200 份的依据是一个日常实例 727 次增量运行的数量统计：不超过 200 份的 556 次里没有一次超出 60 万 token，
//     超出的 38 次都在 200 份以上。
//   - **超出步数、预算或时间之后减半**：下一次的起点落在一次没做完的运行的范围里时，这一批最多是那次的一半；再超出就再减半，
//     到 MinIncrementalSpan 为止。起点走出那段范围之后恢复平常的大小。依据是运行记录（agent_run），不另存状态，重启之后照样有效。
//   - 一批做完游标就前进，紧接着做下一批（SchedulerOptions.BacklogDelay）。
//
// 一件事被切在两批里时，后一批用 upsert_activity 延续前一批写下的那条（提示词里原来就有的规则）。
// 日终与"识别人物"不分批：它们整理的是一整天、全部的记忆，切开就不是同一个任务了。兜底时间线不调用模型，也不分。

// limitBatch 把一次增量运行的终点提前到合适的大小；不需要时原样不动。
func (s *Scheduler) limitBatch(ctx context.Context, run *Run) error {
	if run.Mode != ModeIncremental {
		return nil
	}
	minimum := s.options.MinIncrementalSpan
	end := run.End
	if limit := s.options.MaxIncrementalContents; limit > 0 {
		full, err := s.deps.Store.ContentLimitTime(ctx, run.Start, end, limit)
		if err != nil {
			return err
		}
		if full != nil {
			end = earlier(end, later(*full, run.Start.Add(minimum)))
		}
	}
	exceeded, err := s.deps.Store.ShortestExceededRun(ctx, string(ModeIncremental), run.Start)
	if err != nil {
		return err
	}
	if exceeded > 0 {
		end = earlier(end, run.Start.Add(max(exceeded/2, minimum)))
	}
	if end.Before(run.End) {
		s.logger().Info("memory generation batch limited", "minutes", int(end.Sub(run.Start).Minutes()),
			"plannedMinutes", int(run.End.Sub(run.Start).Minutes()), "afterExceededRun", exceeded > 0)
		run.End = end
	}
	return nil
}

// canRetrySmaller：这次没做完是因为一批太大，而且下一次会更小。
func (s *Scheduler) canRetrySmaller(run Run, status toolloop.RunStatus) bool {
	switch status {
	case toolloop.StatusBudget, toolloop.StatusMaxSteps, toolloop.StatusTimeout:
		return run.Mode == ModeIncremental && run.End.Sub(run.Start) > s.options.MinIncrementalSpan
	default:
		return false
	}
}

func earlier(a, b time.Time) time.Time {
	if b.Before(a) {
		return b
	}
	return a
}

func later(a, b time.Time) time.Time {
	if b.After(a) {
		return b
	}
	return a
}
