import AmaiBridge
import AmaiCore
import AmaiPerception
import AmaiStore
import Foundation

/// P1 的真实环境验证：用应用实际采集到的画面跑一遍"原始缓冲 → 识别 → 脱敏 → 分类 → 主数据库"。
/// 原始缓冲只读（只调用读取接口）；结果写到调用方指定的目录。只打印数量、耗时与字节数，不打印任何屏幕内容。
enum IngestVerification {
    /// 给识别器加上计时。
    final class TimedRecognizer: TextRecognizer, @unchecked Sendable {
        private let inner = VisionTextRecognizer()
        private let lock = NSLock()
        private var samples: [Double] = []
        private var lines = 0

        func recognize(jpeg: Data) async throws -> OCRResult {
            let started = DispatchTime.now().uptimeNanoseconds
            let result = try await inner.recognize(jpeg: jpeg)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
            lock.withLock {
                samples.append(elapsed)
                lines += result.lines.count
            }
            return result
        }

        var summary: (count: Int, p50: Double, p95: Double, max: Double, total: Double, lines: Int) {
            lock.withLock {
                let sorted = samples.sorted()
                guard !sorted.isEmpty else { return (0, 0, 0, 0, 0, 0) }
                return (
                    sorted.count, sorted[sorted.count / 2], sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))],
                    sorted[sorted.count - 1], sorted.reduce(0, +), lines
                )
            }
        }
    }

    static func run(rawPath: String?, storeDirectory: URL, hours: Double) async throws {
        let raw = try rawPath.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) } ?? AmaiPaths.standard().raw
        guard FileManager.default.fileExists(atPath: raw.path) else { fail("没有找到原始缓冲：\(raw.path)") }
        // RawSpool 的初始化只统计字节数；清理只发生在写入与改配置时，这里都不会调用。
        let spool = try RawSpool(root: raw, limits: .default)
        let database = try AmaiDatabase(directory: storeDirectory)
        let recognizer = TimedRecognizer()
        let bridge = ObservationBridge(store: database, origin: LegacySpoolFeeder.origin)
        var options = LegacySpoolFeeder.Options()
        options.backfill = hours * 3600
        options.dutyCycle = 1
        options.maxRecognitionsPerRun = 200
        let feeder = LegacySpoolFeeder(
            dependencies: .init(reader: SpoolReader(spool: spool), ocr: recognizer, bridge: bridge, store: database),
            options: options
        )
        let started = Date()
        var runs = 0
        var totals = LegacySpoolFeeder.RunReport()
        while true {
            let report = await feeder.runOnce()
            runs += 1
            totals.batches += report.batches
            totals.recognized += report.recognized
            totals.reused += report.reused
            totals.expired += report.expired
            totals.failed += report.failed
            totals.stoppedAtPending = report.stoppedAtPending
            FileHandle.standardError.write(Data("  第 \(runs) 轮：批次 \(totals.batches)，识别 \(totals.recognized)，沿用 \(totals.reused)\n".utf8))
            if !report.hitBudget { break }
        }
        let elapsed = Date().timeIntervalSince(started)
        let ocr = recognizer.summary
        let stats = try await database.statistics()
        let bridgeStats = await bridge.statistics
        print("范围            最近 \(hours) 小时，共 \(runs) 轮，用时 \(String(format: "%.1f", elapsed)) 秒")
        print("批次            \(totals.batches)（识别 \(totals.recognized) 帧，沿用 \(totals.reused) 帧，过期 \(totals.expired)，识别失败 \(totals.failed)\(totals.stoppedAtPending ? "；停在一个仍在写入的分段前" : "")）")
        print("文字识别        p50 \(Int(ocr.p50)) ms，p95 \(Int(ocr.p95)) ms，最长 \(Int(ocr.max)) ms，合计 \(String(format: "%.1f", ocr.total / 1000)) 秒，平均每帧 \(ocr.count > 0 ? ocr.lines / ocr.count : 0) 行")
        print("脱敏            替换 \(bridgeStats.redactions) 处，因脱敏失败未保存 \(bridgeStats.withheldTexts) 段")
        print("采集批次        \(stats.captures)（被隐私策略跳过 \(stats.skippedCaptures)）")
        print("感知数据        \(stats.observations)（有文字 \(stats.observationsWithText)）")
        print("上下文          \(stats.contexts)")
        print("提取结果        \(stats.contents) 份")
        print("内容块          \(stats.blocks) 个，\(stats.blockBytes) 字节；引用 \(stats.blockReferences) 次")
        print("内容块等级      L0 \(stats.blocksByLevel[0]) · L1 \(stats.blocksByLevel[1]) · L2 \(stats.blocksByLevel[2]) · L3 \(stats.blocksByLevel[3]) · L4 \(stats.blocksByLevel[4]) · 未分类 \(stats.unclassifiedBlocks)")
        print("全文索引        \(stats.indexBytes.map { "\($0) 字节" } ?? "未知")")
        print("数据库文件      \(stats.fileBytes.map { "\($0) 字节" } ?? "未知")")
        if stats.observationsWithText > 0, stats.blockReferences > 0 {
            print("提取结果去重率  \(String(format: "%.1f%%", 100 * (1 - Double(stats.contents) / Double(stats.observationsWithText))))")
            print("内容块去重率    \(String(format: "%.1f%%", 100 * (1 - Double(stats.blocks) / Double(stats.blockReferences))))")
        }
        if let first = stats.earliest, let last = stats.latest, last > first {
            let span = last.timeIntervalSince(first) / 3600
            print("覆盖时长        \(String(format: "%.2f", span)) 小时；每小时 \(Int(Double(stats.fileBytes ?? 0) / span)) 字节（含索引）")
        }
        // 检索的冒烟检查：只报告耗时与条数，不输出内容。
        for principal in [AccessPrincipal.owner, .onDevice("verify")] {
            var query = ObservationQuery()
            query.limit = 50
            let t = DispatchTime.now().uptimeNanoseconds
            let hits = try await database.searchObservations(query, as: principal)
            print("检索（无关键词，\(principal.identifier)）  \(hits.count) 条，\(String(format: "%.1f", Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)) ms")
        }
        // 引擎（本机或云端）能处理的范围：L4 之外的全部，含尚未分类的内容。下游 Agent 在分类之前什么都读不到。
        try await database.authorizeCloudEngine("verify")
        try await database.setGrant(principal: .external("verify"), scope: .observation, maxLevel: .personal)
        var query = ObservationQuery()
        query.limit = 500
        let all = try await database.searchObservations(query, as: .owner)
        let t = DispatchTime.now().uptimeNanoseconds
        let engine = try await database.searchObservations(query, as: .cloudEngine("verify"))
        let engineMs = Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6
        let downstream = try await database.searchObservations(query, as: .external("verify"))
        func bytes(_ hits: [ObservationHit]) -> Int { hits.reduce(0) { $0 + $1.visibleBytes } }
        print("云端引擎可见      \(engine.count) / \(all.count) 条，文字 \(bytes(engine)) / \(bytes(all)) 字节（\(String(format: "%.1f", engineMs)) ms）")
        print("下游 Agent（L1 授权）可见  \(downstream.count) 条，文字 \(bytes(downstream)) 字节（分类之前应为 0）")
        try await database.revokeCloudEngine("verify")
        try await database.removeGrant(principal: .external("verify"), scope: .observation)
        print("完整性检查      \(try await database.integrityProblems().isEmpty ? "通过" : "发现问题")")
    }
}
