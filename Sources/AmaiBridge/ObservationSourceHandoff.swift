import AmaiCore
import AmaiStore
import Foundation

/// 两种数据来源（`ObservationConfiguration.Source`）之间的衔接。
///
/// 两者不能同时写同一段时间：窗口级采集的每一次截图也照旧写进旧原始缓冲（旧抽取管线还在用），
/// 如果 `LegacySpoolFeeder` 同时在读，同一个画面就会以整屏与窗口两种形式各入库一次。
/// 所以任一时刻只有一路在供数，切换（改配置后重启）时按下面的规则接上：
///
/// - **改成 `windows`**：启动时记下切换时刻（只在这一轮切换的第一次启动时记，写在主数据库的游标里）。
///   切换之前留在旧原始缓冲里、还没读完的画面，由 `LegacySpoolFeeder` 继续读完——但只读到切换时刻为止
///   （`BoundedPerceptionReader`），之后的画面归窗口级采集。没有空档，也没有重复。
/// - **改回 `spool`**：启动时把旧原始缓冲的水位前移到窗口级批次最后写到的时间。在那之前的画面已经以窗口的形式入库，
///   不再读；在那之后（例如退出前最后几秒截到、还没来得及识别的）仍在旧原始缓冲里，照常补上。
///
/// 残留的边界情况：旧原始缓冲的时间戳只到秒。与最后一个窗口级批次落在同一秒、却晚于它的画面会被当作已经入库；
/// 窗口级采集运行期间因为识别积压而整批丢掉的批次，切换回去之后不会从旧缓冲补回来。
public enum ObservationSourceHandoff {
    /// 切换到窗口级采集的时刻，存在主数据库的游标里。
    public static let cutoverCursor = "windows-cutover"

    /// 以 `windows` 为数据来源启动时调用（在开始采集之前）。返回切换时刻：旧原始缓冲里只有早于它的画面还归旧的供数方式。
    public static func beginWindowsSource(store: AmaiDatabase, now: Date = Date()) async throws -> Date {
        let spoolCursor = try await store.cursor(LegacySpoolFeeder.cursorName)
        if let existing = try await store.cursor(cutoverCursor), (spoolCursor ?? .distantPast) <= existing {
            // 上一次启动就已经是窗口级采集：切换时刻不变。
            return existing
        }
        // 第一次切过来，或者中间改回过 `spool`（它的水位已经越过了上一次的切换时刻）。
        try await store.setCursor(cutoverCursor, to: now, now: now)
        return now
    }

    /// 把切换之前留在旧原始缓冲里的画面读完。`feeder` 的读取器必须是 `BoundedPerceptionReader`（上界为切换时刻）。
    /// 返回 true 表示已经没有可读的；false 表示还有画面暂时读不了（所在分段还没收尾、识别失败待重试、被要求推迟），过一会儿再调。
    @discardableResult
    public static func drainSpool(_ feeder: LegacySpoolFeeder) async -> Bool {
        while true {
            let report = await feeder.runOnce()
            if report.hitBudget { continue }
            return !(report.stoppedAtPending || report.waitingToRetry || report.deferred)
        }
    }

    /// 以 `spool` 为数据来源启动时调用（在 `LegacySpoolFeeder.start()` 之前）：水位不早于窗口级批次最后写到的时间。
    public static func beginSpoolSource(store: AmaiDatabase, now: Date = Date()) async throws {
        guard let lastBatch = try await store.latestCaptureTime(origin: ObservationBridge.batchOrigin) else { return }
        let cursor = try await store.cursor(LegacySpoolFeeder.cursorName)
        if lastBatch > (cursor ?? .distantPast) {
            try await store.setCursor(LegacySpoolFeeder.cursorName, to: lastBatch, now: now)
        }
    }
}

/// 只读到某个时刻为止的读取器：晚于 `until` 的事件对下游不存在。
public struct BoundedPerceptionReader: PerceptionReading {
    public let base: any PerceptionReading
    public let until: Date

    public init(base: any PerceptionReading, until: Date) {
        self.base = base
        self.until = until
    }

    public func events(after: Date, until: Date) async throws -> [PerceptionEvent] {
        let bound = min(until, self.until)
        guard bound > after else { return [] }
        return try await base.events(after: after, until: bound)
    }

    public func frame(payloadRef: String, frameIndex: Int, maxHeight: Int) async -> FrameAvailability {
        await base.frame(payloadRef: payloadRef, frameIndex: frameIndex, maxHeight: maxHeight)
    }
}
