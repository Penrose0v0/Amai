package memorygen

import "time"

// PlannerConfig 对应 GenerationPlanner.Configuration（GenerationPlanner.swift:31-43）。
type PlannerConfig struct {
	// 两次增量运行之间至少积累多长时间的数据。
	IncrementalInterval time.Duration
	// 不处理最近这么久的数据：正在进行的活动还会延续，过早写入会反复改写。
	SettleDelay time.Duration
	// 一次增量运行最多覆盖多长时间。积压很多时分成多次，每次的上下文与预算都有界。
	MaxIncrementalSpan time.Duration
	// 一天结束后再等这么久才做日终整理（等最后一段增量先完成）。
	DayCloseGrace time.Duration
}

// DefaultPlannerConfig 是 Swift 的默认值：20 分钟、3 分钟、2 小时、30 分钟。
func DefaultPlannerConfig() PlannerConfig {
	return PlannerConfig{
		IncrementalInterval: 20 * time.Minute,
		SettleDelay:         3 * time.Minute,
		MaxIncrementalSpan:  2 * time.Hour,
		DayCloseGrace:       30 * time.Minute,
	}
}

// Planner 决定"现在该不该运行、运行哪一段"。纯逻辑：不读数据库、不看时钟，状态都由调用方给出。
// 对应 GenerationPlanner（GenerationPlanner.swift:30-98）。
//
// 两条游标：增量游标（已处理到的时刻）与日终游标（已完成日终整理的最后一天的结束时刻）。
// 运行成功后由调用方把对应的游标推进到 Run.End；失败则不动，下次得到同一段。
type Planner struct {
	Config PlannerConfig
	// "一天"按这个时区划分。Swift 用 Calendar.current；Go 侧由调度器从 Host 的设置给出。nil 按 time.Local。
	Location *time.Location
}

// NewPlanner 用默认配置创建。
func NewPlanner(location *time.Location) Planner {
	return Planner{Config: DefaultPlannerConfig(), Location: location}
}

func (p Planner) location() *time.Location {
	if p.Location == nil {
		return time.Local
	}
	return p.Location
}

// startOfDay 对应 Calendar.startOfDay(for:)：当地这一天的第一个时刻。
// 午夜落在夏令时的空档里时（例如 America/Havana 在 00:00 拨到 01:00），这一天从切换的那一刻开始；
// 午夜出现两次时（在 01:00 拨回 00:00），取前一次。
func startOfDay(t time.Time, location *time.Location) time.Time {
	local := t.In(location)
	wall := time.Date(local.Year(), local.Month(), local.Day(), 0, 0, 0, 0, time.UTC).Unix()
	before, after := offsetsAround(wall, location)
	if instant, ok := resolveWall(wall, before, after, location); ok {
		return instant
	}
	// 空档：第一个时刻是切换本身，落在 [wall-after, wall-before) 里，二分找出偏移变化的那一秒。
	lo, hi := wall-int64(after), wall-int64(before)
	for hi-lo > 1 {
		mid := lo + (hi-lo)/2
		if zoneOffset(mid, location) == before {
			lo = mid
		} else {
			hi = mid
		}
	}
	return time.Unix(hi, 0).In(location)
}

// nextDay 对应 calendar.date(byAdding: .day, value: 1, to:)：日历上加一天，保留当地的钟点（含小数秒）。
// 结果落在空档里时按切换前的偏移换算（向后推过空档），出现两次时取前一次；Go 的 time.Date 在这两种情形下
// 不保证取哪个偏移，所以不用 AddDate。
func nextDay(t time.Time, location *time.Location) time.Time {
	local := t.In(location)
	wall := time.Date(local.Year(), local.Month(), local.Day()+1, local.Hour(), local.Minute(), local.Second(), 0, time.UTC).Unix()
	before, after := offsetsAround(wall, location)
	instant, ok := resolveWall(wall, before, after, location)
	if !ok {
		instant = time.Unix(wall-int64(before), 0)
	}
	return instant.Add(time.Duration(local.Nanosecond())).In(location)
}

// zoneOffset 是 location 在某个时刻（Unix 秒）的 UTC 偏移（秒）。
func zoneOffset(unix int64, location *time.Location) int {
	_, offset := time.Unix(unix, 0).In(location).Zone()
	return offset
}

// offsetsAround 给出某个当地钟点（按 UTC 写成的 Unix 秒）附近、切换前与切换后的偏移。
// 两次切换至少相隔几周，前后各看 36 小时足以覆盖任何偏移（-12 到 +14 小时）与一次切换。
func offsetsAround(wall int64, location *time.Location) (before, after int) {
	const span = 36 * 3600
	return zoneOffset(wall-span, location), zoneOffset(wall+span, location)
}

// resolveWall 把当地钟点换成时刻。两种偏移都成立（钟点出现两次）时取前一次；都不成立（空档）时 ok 为假。
func resolveWall(wall int64, before, after int, location *time.Location) (time.Time, bool) {
	// 前一次是较大偏移对应的时刻；切换前后的偏移哪个大取决于是拨快还是拨慢，所以两个都试，取较早的那个。
	candidates := []int{before, after}
	if after > before {
		candidates = []int{after, before}
	}
	for _, offset := range candidates {
		instant := wall - int64(offset)
		if zoneOffset(instant, location) == offset {
			return time.Unix(instant, 0).In(location), true
		}
	}
	return time.Time{}, false
}

// NextRun 对应 GenerationPlanner.nextRun（GenerationPlanner.swift:60-97）。没有要做的运行时返回 nil。
//
//   - incrementalCursor：增量运行已处理到的时刻；从未运行过为 nil。
//   - dayCloseCursor：已完成日终整理的最后一天的结束时刻；从未做过为 nil（Swift 的函数体同样没有用到它，
//     日终的判断只看 nextAfterDayClose）。
//   - ingestedUntil：感知数据已经入库到的时刻（入库水位）。增量运行不能越过它。
//   - nextAfterIncremental：增量游标之后第一条感知数据的时间；没有为 nil。
//   - nextAfterDayClose：日终游标（含）之后第一条感知数据的时间；没有为 nil。
func (p Planner) NextRun(
	now time.Time, incrementalCursor, dayCloseCursor *time.Time,
	ingestedUntil time.Time, nextAfterIncremental, nextAfterDayClose *time.Time,
) *Run {
	_ = dayCloseCursor
	location := p.location()
	// GenerationPlanner.swift:64：horizon = min(now - settleDelay, ingestedUntil)。
	horizon := now.Add(-p.Config.SettleDelay)
	if ingestedUntil.Before(horizon) {
		horizon = ingestedUntil
	}

	// 1. 日终优先：下一个有数据、还没做日终的那一天已经结束、过了宽限期，而且增量已经处理完那一天
	// （GenerationPlanner.swift:66-79）。
	if nextAfterDayClose != nil {
		dayStart := startOfDay(*nextAfterDayClose, location)
		dayEnd := nextDay(dayStart, location)
		if !now.Before(dayEnd.Add(p.Config.DayCloseGrace)) && !ingestedUntil.Before(dayEnd) {
			// 增量处理完这一天：游标过了当天结束，或者游标之后、当天之内已经没有数据了。
			// Swift 的 processed 是 incrementalCursor ?? .distantPast。
			processed := incrementalCursor != nil && !incrementalCursor.Before(dayEnd)
			remaining := nextAfterIncremental != nil && nextAfterIncremental.Before(dayEnd)
			if processed || (incrementalCursor != nil && !remaining) {
				return &Run{Mode: ModeDayClose, Start: dayStart, End: dayEnd}
			}
		}
	}

	// 2. 增量：从下一条未处理的数据开始，到"已入库且已稳定"的时刻，不超过单次上限，也不跨过一天的边界
	// （跨天的部分留给下一次，让日终能插进来）（GenerationPlanner.swift:81-96）。
	if nextAfterIncremental == nil {
		return nil
	}
	next := *nextAfterIncremental
	// 游标与下一条数据之间隔了很久（没有采集的空档）：从下一条数据开始，不为空档空跑。
	start := next
	if incrementalCursor != nil {
		start = *incrementalCursor
	}
	if next.Sub(start) > p.Config.IncrementalInterval {
		start = next
	}
	end := start.Add(p.Config.MaxIncrementalSpan)
	if horizon.Before(end) {
		end = horizon
	}
	reachedBoundary := end.Before(horizon)
	if dayEnd := nextDay(startOfDay(start, location), location); !dayEnd.After(end) {
		end = dayEnd
		reachedBoundary = true
	}
	if !end.After(start) || !next.Before(end) {
		return nil
	}
	// 数据还不够一个间隔时先等，除非这一段已经到了一天的尽头或在追积压（那样等下去也不会有更多数据）。
	if end.Sub(start) < p.Config.IncrementalInterval && !reachedBoundary {
		return nil
	}
	return &Run{Mode: ModeIncremental, Start: start, End: end}
}
