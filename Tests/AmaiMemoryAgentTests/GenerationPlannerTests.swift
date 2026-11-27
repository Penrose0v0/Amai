import Foundation
import Testing
@testable import AmaiMemoryAgent

@Suite struct GenerationPlannerTests {
    private let planner: GenerationPlanner = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return GenerationPlanner(calendar: calendar)
    }()

    /// 2026-10-19T00:00:00Z 之后的第几小时。
    private func hour(_ h: Double) -> Date { Date(timeIntervalSince1970: 1_792_368_000 + h * 3600) }

    /// 测试里的简写：`ingested` 缺省为"现在"（入库没有滞后）。
    private func next(
        now: Double, cursor: Double?, closed: Double? = nil, ingested: Double? = nil, nextData: Double?, nextForClose: Double?
    ) -> GenerationRun? {
        planner.nextRun(
            now: hour(now), incrementalCursor: cursor.map(hour), dayCloseCursor: closed.map(hour),
            ingestedUntil: hour(ingested ?? now), nextAfterIncremental: nextData.map(hour), nextAfterDayClose: nextForClose.map(hour)
        )
    }

    @Test func nothingToDoWithoutData() {
        #expect(next(now: 10, cursor: nil, nextData: nil, nextForClose: nil) == nil)
    }

    @Test func firstIncrementalRunStartsAtTheEarliestData() {
        // 结束在"现在减去稳定等待"。
        #expect(next(now: 10, cursor: nil, nextData: 9, nextForClose: 9) == GenerationRun(mode: .incremental, start: hour(9), end: hour(10).addingTimeInterval(-180)))
    }

    @Test func waitsUntilEnoughNewDataHasAccumulated() {
        // 游标之后只有 10 分钟的数据：不到一个间隔。
        #expect(next(now: 10, cursor: 9.8, nextData: 9.85, nextForClose: 9) == nil)
        // 没有新数据。
        #expect(next(now: 12, cursor: 10, nextData: nil, nextForClose: 9) == nil)
    }

    @Test func backlogIsProcessedInBoundedChunks() {
        #expect(next(now: 20, cursor: 9, nextData: 9.01, nextForClose: 9) == GenerationRun(mode: .incremental, start: hour(9), end: hour(11)))
    }

    /// 入库滞后于墙钟（画面要等视频分段收尾，省电时还会推迟）：增量运行不越过已入库的时刻，晚到的数据不会被漏掉。
    @Test func neverRunsPastWhatHasBeenIngested() {
        // 现在 10:30，库里只到 10:18。
        let run = next(now: 10.5, cursor: 9.5, ingested: 10.3, nextData: 9.6, nextForClose: 9)
        #expect(run == GenerationRun(mode: .incremental, start: hour(9.5), end: hour(10.3)))
        // 入库停在游标处（省电推迟）：等。
        #expect(next(now: 14, cursor: 10, ingested: 10, nextData: nil, nextForClose: 9) == nil)
        // 日终同样要等那一天全部入库。
        #expect(next(now: 26, cursor: 23.9, ingested: 23.9, nextData: nil, nextForClose: 9) == nil)
    }

    @Test func incrementalRunsDoNotCrossMidnight() {
        // 游标在 23:00，现在是第二天 01:00：这一次只到 24:00。
        #expect(next(now: 25, cursor: 23, nextData: 23.1, nextForClose: 9) == GenerationRun(mode: .incremental, start: hour(23), end: hour(24)))
        // 离午夜只剩 5 分钟的数据也要处理掉（不然日终永远等不到）。
        let tail = planner.nextRun(
            now: hour(25), incrementalCursor: hour(24).addingTimeInterval(-300), dayCloseCursor: nil,
            ingestedUntil: hour(25), nextAfterIncremental: hour(24).addingTimeInterval(-200), nextAfterDayClose: hour(9)
        )
        #expect(tail?.mode == .incremental)
        #expect(tail?.end == hour(24))
    }

    @Test func dayCloseRunsAfterTheDayIsFullyProcessed() {
        // 增量已处理到第二天 00:00，过了宽限期：做第一天的日终。
        #expect(next(now: 24.6, cursor: 24, nextData: 24.1, nextForClose: 9) == GenerationRun(mode: .dayClose, start: hour(0), end: hour(24)))
        // 宽限期内先不做。
        #expect(next(now: 24.2, cursor: 24, nextData: nil, nextForClose: 9)?.mode != .dayClose)
        // 增量还没处理完那一天：先做增量。
        #expect(next(now: 26, cursor: 20, nextData: 20.1, nextForClose: 9)?.mode == .incremental)
    }

    /// 那一天之后再没有数据（电脑关了几天）：增量追到最后一条数据就算处理完，日终照常进行。
    @Test func dayCloseStillHappensWhenNoLaterDataExists() {
        #expect(next(now: 80, cursor: 18, nextData: nil, nextForClose: 9) == GenerationRun(mode: .dayClose, start: hour(0), end: hour(24)))
    }

    @Test func eachDayIsClosedOnceAndInOrder() {
        // 第一天已做完日终；第二天的数据已处理完：做第二天的日终。
        #expect(next(now: 49, cursor: 48, closed: 24, nextData: 48.2, nextForClose: 25) == GenerationRun(mode: .dayClose, start: hour(24), end: hour(48)))
        // 第二天还没结束：不重复做第一天。
        #expect(next(now: 30, cursor: 29.9, closed: 24, nextData: 29.92, nextForClose: 25) == nil)
    }

    /// 离开一周后回来：直接从下一条数据开始，不为空档里的每两小时、每一天各空跑一次。
    @Test func longGapsWithoutDataAreSkipped() {
        // 第 1 天 18:00 之后没有数据，第 8 天 09:00 才又有；第 1 天的日终已做。
        let run = next(now: 178, cursor: 18, closed: 24, nextData: 177, nextForClose: 177)
        #expect(run?.mode == .incremental)
        #expect(run?.start == hour(177))
        // 日终也直接跳到下一个有数据的那一天（第 8 天），它还没结束，所以现在没有日终可做。
        #expect(next(now: 177.5, cursor: 177.4, closed: 24, nextData: nil, nextForClose: 177) == nil)
    }

    /// 运行失败时游标不动：下一次得到同一段。
    @Test func failedRunsAreRetriedWithTheSameRange() {
        let first = next(now: 12, cursor: 10, nextData: 10.1, nextForClose: 9)
        #expect(first == next(now: 12, cursor: 10, nextData: 10.1, nextForClose: 9))
        #expect(first?.start == hour(10))
    }
}
