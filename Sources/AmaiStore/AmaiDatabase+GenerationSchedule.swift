import AmaiCore
import Foundation
import GRDB

// 记忆生成的调度（`GenerationPlanner` 的调用方）需要的几个只读量。只有时间，不含内容；不经过访问主体
//（调度不读任何内容，读内容的是之后那次运行，它带着自己的主体）。

extension AmaiDatabase {
    /// 不早于 `time` 的第一次采集的时间（含隐私跳过与空闲的采集：它们也是这段时间的记录）；没有为 nil。
    public func firstCaptureTime(atOrAfter time: Date) async throws -> Date? {
        try await writer.read { db in
            try Double.fetchOne(
                db, sql: "SELECT MIN(wall_time) FROM capture WHERE wall_time >= ?", arguments: [time.timeIntervalSince1970]
            ).map(Date.init(timeIntervalSince1970:))
        }
    }

    /// [from, to) 里有没有真正采到内容的采集：没有被暂停或隐私策略跳过，并且至少留下了一条感知数据。
    /// 记忆生成用它判断一段时间值不值得调用模型（2026-11-30：暂停的几个小时里每 20 分钟一次空跑）。
    public func hasRecordedContent(from: Date, to: Date) async throws -> Bool {
        try await writer.read { db in
            try Bool.fetchOne(
                db,
                sql: """
                    SELECT EXISTS(
                        SELECT 1 FROM capture c
                        WHERE c.wall_time >= ? AND c.wall_time < ? AND c.skip_reason IS NULL
                          AND EXISTS(SELECT 1 FROM observation o WHERE o.capture_id = c.id)
                    )
                    """,
                arguments: [from.timeIntervalSince1970, to.timeIntervalSince1970]
            ) ?? false
        }
    }

    /// 最早一条还在等事后识别的感知数据的时间；没有为 nil。
    /// 那之后的感知数据还缺文字：记忆生成不应越过它，否则补上的文字永远不会被处理。
    public func earliestPendingDeferredRecognition() async throws -> Date? {
        try await writer.read { db in
            try Double.fetchOne(db, sql: "SELECT MIN(wall_time) FROM deferred_ocr").map(Date.init(timeIntervalSince1970:))
        }
    }
}
