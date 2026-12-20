import Foundation

/// 按被测系统的 planner 安排运行（增量 + 日终），在数据全部入库之后"追积压"：
/// `now` 设在最后一条数据之后足够晚，planner 依次给出各段增量与各天的日终，与 App 积压时的行为相同。
///
/// 游标由评测持有，不驱动产品的调度器：运行没有正常结束（超限、失败）时，正式代码不推进游标、下次重试同一段；
/// 这里同样不推进，但同一段最多重试 `retries` 次，之后跳过并计入失败——避免评测卡在一段上。
/// 这是评测自己的规则，换驱动也不变（docs/host-client-architecture.md §9.6）。
///
/// 与 `GenerationDriver`（`NewPipeline.swift`，旧版评测仍在用）是同一个循环，只是每一步经 `SystemUnderTest`。
struct GenerationLoop {
    let sut: any SystemUnderTest
    let engine: GenerationEngine
    let timeZone: TimeZone
    /// `en` 或 `zh-Hans`。
    var language = "zh-Hans"
    /// 单次增量运行覆盖的时长；nil 用产品的默认值。
    var maxIncrementalSpan: TimeInterval?
    /// 一天结束后再等这么久才做日终整理（被测系统的 planner 的设置）。
    let dayCloseGrace: TimeInterval
    var retries = 1
    var log: @Sendable (String) -> Void = { _ in }

    /// 两条游标（与 App 相同的语义）。分天喂数据时在多次 `run` 之间保留。
    struct Cursors: Sendable {
        var incremental: Date?
        var dayClose: Date?
    }

    /// 处理到 `now` 为止 planner 给出的全部运行。
    /// - Parameters:
    ///   - captureTimes: 已入库的感知数据的时间（planner 用来跳过空档）。
    ///   - now: 模拟的当前时刻。要让某一天的日终也跑完，给那天结束之后足够晚的时刻（`dayCloseGrace` 之后）。
    func run(captureTimes: [Date], now: Date, cursors: inout Cursors, label: String) async throws -> [AgentRunStat] {
        let times = captureTimes.sorted()
        guard !times.isEmpty else { return [] }
        var stats: [AgentRunStat] = []
        var attempts: [String: Int] = [:]
        for _ in 0..<500 {
            let nextAfterIncremental = times.first { cursors.incremental == nil || $0 >= cursors.incremental! }
            let nextAfterDayClose = times.first { cursors.dayClose == nil || $0 >= cursors.dayClose! }
            guard let window = try await sut.planGeneration(SUTGenerationPlanRequest(
                now: now, incrementalCursor: cursors.incremental, dayCloseCursor: cursors.dayClose, ingestedUntil: now,
                nextAfterIncremental: nextAfterIncremental, nextAfterDayClose: nextAfterDayClose, timeZone: timeZone.identifier, maxIncrementalSpan: maxIncrementalSpan
            )) else { break }
            let key = "\(window.mode)|\(window.start.timeIntervalSince1970)|\(window.end.timeIntervalSince1970)"
            attempts[key, default: 0] += 1
            var stat = await runOnce(window, now: now, label: label)
            stat.attempt = attempts[key]
            stats.append(stat)
            if stat.status == "completed" || attempts[key]! > retries {
                switch window.mode {
                case "incremental": cursors.incremental = window.end
                case "day_close": cursors.dayClose = window.end
                default: break
                }
            }
        }
        return stats
    }

    /// 某一天的日终可以运行的最早时刻之后一点。
    func afterDayClose(of day: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: day))!
        return end.addingTimeInterval(dayCloseGrace + 60)
    }

    func runOnce(_ window: SUTGenerationWindow, now: Date, label: String) async -> AgentRunStat {
        let started = Date()
        let record = await sut.runGeneration(SUTGenerationRequest(window: window, now: now, engine: engine, language: language, timeZone: timeZone.identifier))
        var stat = AgentRunStat(
            label: label, mode: window.mode, status: record.status, failure: record.failure, steps: record.steps, toolCalls: record.toolCalls,
            invalidToolCalls: record.invalidToolCalls, inputTokens: record.inputTokens, cachedInputTokens: record.cachedInputTokens, outputTokens: record.outputTokens,
            seconds: 0, writesAccepted: record.writesAccepted, writesRejected: record.writesRejected, rejectReasons: record.rejectReasons, error: record.error
        )
        stat.allAttempts = record.allAttempts
        stat.seconds = Date().timeIntervalSince(started)
        let f = DateFormatter()
        f.timeZone = timeZone
        f.dateFormat = "MM-dd HH:mm"
        log("  \(label) \(window.mode) \(f.string(from: window.start))–\(f.string(from: window.end))：\(stat.status)，\(stat.steps) 步，输入 \(stat.inputTokens) token，写入 \(stat.writesAccepted)/\(stat.writesAccepted + stat.writesRejected)，\(Int(stat.seconds)) 秒")
        return stat
    }
}
