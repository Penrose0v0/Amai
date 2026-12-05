import Foundation

/// 记忆生成的运行模式（ADR-0013）：同一个 Agent、同样的访问权限，侧重点不同。前两种由定时计划安排，第三种由用户发起。
public enum GenerationMode: String, Sendable, Codable, CaseIterable {
    /// 增量：处理最近一段时间的感知数据，主要维护活动记录；长期记忆只在有明确依据时写。
    case incremental
    /// 日终：覆盖完整的一天，主要生成、更新与合并长期记忆。
    case dayClose = "day_close"
    /// 识别人物（ADR-0016）：不处理新的感知数据，把已有的长期记忆关联到人物档案。不在定时计划里，由用户在界面上发起。
    case people
}

/// 一次待执行的运行。
public struct GenerationRun: Sendable, Equatable {
    public let mode: GenerationMode
    public let start: Date
    public let end: Date

    public init(mode: GenerationMode, start: Date, end: Date) {
        self.mode = mode
        self.start = start
        self.end = end
    }
}

/// 决定"现在该不该运行、运行哪一段"。纯逻辑：不读数据库、不看时钟，状态都由调用方给出，便于测试与续跑。
///
/// 两条游标：增量游标（已处理到的时刻）与日终游标（已完成日终整理的最后一天的结束时刻）。
/// 运行成功后由调用方把对应的游标推进到 `GenerationRun.end`；失败则不动，下次得到同一段。
public struct GenerationPlanner: Sendable, Equatable {
    public struct Configuration: Sendable, Equatable {
        /// 两次增量运行之间至少积累多长时间的数据。
        public var incrementalInterval: TimeInterval = 20 * 60
        /// 不处理最近这么久的数据：正在进行的活动还会延续，过早写入会反复改写。
        public var settleDelay: TimeInterval = 3 * 60
        /// 一次增量运行最多覆盖多长时间。积压很多时分成多次，每次的上下文与预算都有界。
        public var maxIncrementalSpan: TimeInterval = 2 * 3600
        /// 一天结束后再等这么久才做日终整理（等最后一段增量先完成）。
        public var dayCloseGrace: TimeInterval = 30 * 60

        public init() {}
    }

    public var configuration: Configuration
    public var calendar: Calendar

    public init(configuration: Configuration = Configuration(), calendar: Calendar = .current) {
        self.configuration = configuration
        self.calendar = calendar
    }

    /// - Parameters:
    ///   - incrementalCursor: 增量运行已处理到的时刻；从未运行过为 nil。
    ///   - dayCloseCursor: 已完成日终整理的最后一天的结束时刻；从未做过为 nil。
    ///   - ingestedUntil: 感知数据已经入库到的时刻（供数水位）。入库比采集晚——画面要等视频分段收尾才读得到，
    ///     省电时还会推迟几小时——增量运行不能越过它，否则晚到的数据永远不会被处理。
    ///   - nextAfterIncremental: 增量游标之后第一条感知数据的时间；没有为 nil。
    ///   - nextAfterDayClose: 日终游标（含）之后第一条感知数据的时间；没有为 nil。
    ///     这两个值让长时间没有数据的空档（电脑关了一周）被直接跳过，而不是为每两小时、每一天各空跑一次。
    public func nextRun(
        now: Date, incrementalCursor: Date?, dayCloseCursor: Date?,
        ingestedUntil: Date, nextAfterIncremental: Date?, nextAfterDayClose: Date?
    ) -> GenerationRun? {
        let horizon = min(now.addingTimeInterval(-configuration.settleDelay), ingestedUntil)

        // 1. 日终优先：下一个有数据、还没做日终的那一天已经结束、过了宽限期，而且增量已经处理完那一天。
        if let pending = nextAfterDayClose {
            let dayStart = calendar.startOfDay(for: pending)
            if let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart),
               now >= dayEnd.addingTimeInterval(configuration.dayCloseGrace),
               ingestedUntil >= dayEnd {
                // 增量处理完这一天：游标过了当天结束，或者游标之后、当天之内已经没有数据了。
                let processed = incrementalCursor ?? .distantPast
                let remaining = nextAfterIncremental.map { $0 < dayEnd } ?? false
                if processed >= dayEnd || (incrementalCursor != nil && !remaining) {
                    return GenerationRun(mode: .dayClose, start: dayStart, end: dayEnd)
                }
            }
        }

        // 2. 增量：从下一条未处理的数据开始，到"已入库且已稳定"的时刻，不超过单次上限，也不跨过一天的边界
        //（跨天的部分留给下一次，让日终能插进来）。
        guard let next = nextAfterIncremental else { return nil }
        // 游标与下一条数据之间隔了很久（没有采集的空档）：从下一条数据开始，不为空档空跑。
        var start = incrementalCursor ?? next
        if next.timeIntervalSince(start) > configuration.incrementalInterval { start = next }
        var end = min(horizon, start.addingTimeInterval(configuration.maxIncrementalSpan))
        var reachedBoundary = end < horizon
        if let dayEnd = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: start)), dayEnd <= end {
            end = dayEnd
            reachedBoundary = true
        }
        guard end > start, next < end else { return nil }
        // 数据还不够一个间隔时先等，除非这一段已经到了一天的尽头或在追积压（那样等下去也不会有更多数据）。
        guard end.timeIntervalSince(start) >= configuration.incrementalInterval || reachedBoundary else { return nil }
        return GenerationRun(mode: .incremental, start: start, end: end)
    }
}
