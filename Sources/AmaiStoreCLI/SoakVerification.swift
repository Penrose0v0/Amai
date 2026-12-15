import AmaiBridge
import AmaiCore
import AmaiPerception
import AmaiSealing
import AmaiStore
import ApplicationServices
import Foundation
import GRDB

/// 新感知路径的真实环境验证：在**隔离的数据目录**里用真实屏幕跑几分钟，一直写到主数据库。
/// 与日常使用的实例互不影响：不读写它的配置、原始缓冲、主数据库与记忆。
/// 只打印数量、耗时与字节数；隔离目录由调用方在结束后删除。
///
/// 两种数据来源：
/// - `spool`：事件触发 → 截图 → 原始缓冲；采集结束后再从原始缓冲读出来识别、入库（`LegacySpoolFeeder`）。
/// - `windows`：事件触发 → 窗口清单 → 截图 → 涂黑 → 逐窗口识别与辅助功能 → 批次 → Bridge → 主数据库，采集的同时入库。
enum SoakVerification {
    static func run(
        root: URL, minutes: Double, trigger: ScreenCaptureConfiguration.Trigger,
        source: ObservationConfiguration.Source, recognitionHeight: Int?, deferRecognition: Bool = false
    ) async throws {
        guard ScreenRecordingPermission.isGranted() else { fail("当前进程没有屏幕录制权限，无法做真实环境验证") }
        let paths = AmaiPaths(root: root)
        var configuration = PerceptionConfiguration.default
        configuration.screen.trigger = trigger
        if let recognitionHeight { configuration.screen.recognitionHeight = recognitionHeight }
        try configuration.validate()
        let coordinator = try PerceptionCoordinator(paths: paths, configuration: configuration)
        let database = try AmaiDatabase(directory: paths.store)
        switch source {
        case .spool:
            try await runSpool(coordinator: coordinator, database: database, minutes: minutes, trigger: trigger)
        case .windows:
            try await runWindows(
                coordinator: coordinator, database: database, minutes: minutes, trigger: trigger,
                recognitionHeight: configuration.screen.recognitionHeight, deferRecognition: deferRecognition
            )
        }
        try await printStore(database)
    }

    static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
            + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
    }

    /// 进程的内存峰值（常驻内存，MB）。
    static func peakMemoryMB() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_maxrss) / 1_048_576
    }

    /// 把日志文件并回主文件之后主文件的大小：运行几分钟时文件大小主要是还没合并的日志，直接比不出两种来源的差别。
    static func checkpointedBytes(directory: URL) -> Int64? {
        let path = directory.appendingPathComponent(AmaiDatabase.databaseFileName).path
        guard let queue = try? DatabaseQueue(path: path),
              (try? queue.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)") }) != nil
        else { return nil }
        return try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64
    }

    static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))]
    }

    // MARK: - spool

    private static func runSpool(
        coordinator: PerceptionCoordinator, database: AmaiDatabase, minutes: Double,
        trigger: ScreenCaptureConfiguration.Trigger
    ) async throws {
        let recognizer = IngestVerification.TimedRecognizer()
        let bridge = ObservationBridge(store: database, origin: LegacySpoolFeeder.origin)
        var options = LegacySpoolFeeder.Options()
        options.dutyCycle = 1
        options.maxRecognitionsPerRun = 500
        let feeder = LegacySpoolFeeder(
            dependencies: .init(reader: SpoolReader(spool: coordinator.spool), ocr: recognizer, bridge: bridge, store: database),
            options: options
        )

        let cpuBefore = cpuSeconds()
        let started = Date()
        await coordinator.start()
        try await Task.sleep(for: .seconds(minutes * 60))
        let status = await coordinator.status()
        // 停止会收尾写入中的视频分段，之后的画面才读得到。
        await coordinator.stop()
        let captureSeconds = Date().timeIntervalSince(started)
        let captureCPU = cpuSeconds() - cpuBefore

        let ingestStarted = Date()
        var report = LegacySpoolFeeder.RunReport()
        repeat {
            report = await feeder.runOnce()
        } while report.hitBudget
        let ingestSeconds = Date().timeIntervalSince(ingestStarted)
        let ingestCPU = cpuSeconds() - cpuBefore - captureCPU

        let ocr = recognizer.summary
        print("数据来源        spool；触发方式 \(trigger.rawValue)，采集 \(String(format: "%.0f", captureSeconds)) 秒")
        printCapture(status, seconds: captureSeconds)
        print("采集阶段 CPU    \(String(format: "%.2f", captureCPU)) 秒 = 单核 \(String(format: "%.1f%%", 100 * captureCPU / captureSeconds))（含截图、涂黑、编码、事件轮询）")
        print("提取阶段 CPU    \(String(format: "%.2f", ingestCPU)) 秒（采集结束后读原始缓冲、识别、入库；用时 \(String(format: "%.1f", ingestSeconds)) 秒）")
        print("文字识别        \(ocr.count) 次，p50 \(Int(ocr.p50)) ms，p95 \(Int(ocr.p95)) ms，合计 \(String(format: "%.1f", ocr.total / 1000)) 秒，平均每帧 \(ocr.count > 0 ? ocr.lines / ocr.count : 0) 行")
    }

    // MARK: - windows

    /// 给识别器加上进程 CPU 的计量：识别调用期间整个进程用掉的 CPU。识别是串行的、也是最重的一块，
    /// 所以这个数近似"提取阶段"的 CPU（同一时间里采集阶段的开销也被算了进来，偏高）。
    final class MeteredRecognizer: TextRecognizer, @unchecked Sendable {
        private let inner = VisionTextRecognizer()
        private let lock = NSLock()
        private var cpu = 0.0
        private var lines = 0

        func recognize(jpeg: Data) async throws -> OCRResult {
            let before = SoakVerification.cpuSeconds()
            defer { lock.withLock { cpu += SoakVerification.cpuSeconds() - before } }
            let result = try await inner.recognize(jpeg: jpeg)
            lock.withLock { lines += result.lines.count }
            return result
        }

        var totals: (cpu: Double, lines: Int) { lock.withLock { (cpu, lines) } }
    }

    /// 数一数交给下游的批次：只有数量。
    actor CountingSink: CaptureBatchSink {
        private let inner: ObservationBridge
        private(set) var excludedWindows = 0
        private(set) var batchesWithExclusions = 0
        private(set) var focusedWindows = 0
        private(set) var secureFieldKnown = 0
        private(set) var secureFieldUnknown = 0
        private(set) var secureFields = 0
        private(set) var visibleFractions: [Double] = []

        init(inner: ObservationBridge) { self.inner = inner }

        func receive(_ batch: CaptureBatch) async throws {
            excludedWindows += batch.excludedWindowCount
            if batch.excludedWindowCount > 0 { batchesWithExclusions += 1 }
            for surface in batch.surfaces where surface.scope == .window {
                if surface.isFocused { focusedWindows += 1 }
                if let window = surface.window { visibleFractions.append(window.visibleFraction) }
                if let frames = surface.secureFieldFrames {
                    secureFieldKnown += 1
                    secureFields += frames.count
                } else {
                    secureFieldUnknown += 1
                }
            }
            try await inner.receive(batch)
        }
    }

    private static func runWindows(
        coordinator: PerceptionCoordinator, database: AmaiDatabase, minutes: Double,
        trigger: ScreenCaptureConfiguration.Trigger, recognitionHeight: Int, deferRecognition: Bool
    ) async throws {
        let bridge = ObservationBridge(store: database, origin: ObservationBridge.batchOrigin)
        let sink = CountingSink(inner: bridge)
        let recognizer = MeteredRecognizer()
        // --defer-recognition：模拟整段时间都在省电 / 助手占用，窗口全部记为待事后识别。
        await coordinator.setBatchSink(sink, shouldRecognize: { !deferRecognition }, recognizer: recognizer)
        // 等识别器预热完（进程内第一次识别要加载模型）再开始计时与采集。应用里它在启动时就开始预热。
        await coordinator.flushPendingBatches()

        let cpuBefore = cpuSeconds()
        let started = Date()
        await coordinator.start()
        try await Task.sleep(for: .seconds(minutes * 60))
        let status = await coordinator.status()
        // 先把排着队的批次送完，再停（停止会丢弃还没处理完的批次）。
        await coordinator.flushPendingBatches()
        let stats = await coordinator.windowCaptureStats()
        await coordinator.stop()
        let seconds = Date().timeIntervalSince(started)
        let totalCPU = cpuSeconds() - cpuBefore
        let extractionCPU = recognizer.totals.cpu

        let perBatch = stats.windowsPerBatch.map(Double.init)
        let bridgeStats = await bridge.statistics
        print("数据来源        windows；触发方式 \(trigger.rawValue)，运行 \(String(format: "%.0f", seconds)) 秒；识别用截图的高度上限 \(recognitionHeight)；辅助功能权限 \(AXIsProcessTrusted() ? "有" : "无")")
        printCapture(status, seconds: seconds)
        print("每批窗口数      p50 \(Int(percentile(perBatch, 0.5)))，最大 \(Int(perBatch.max() ?? 0))；窗口级的面共 \(stats.windowSurfaces) 个，其中焦点窗口 \(await sink.focusedWindows)；可见比例 p50 \(String(format: "%.2f", percentile(await sink.visibleFractions, 0.5)))")
        print("被排除的窗口    \(await sink.excludedWindows) 个次（\(await sink.batchesWithExclusions) 批）；窗口列表读不到 \(stats.windowListFailures) 次；丢弃画面 \(stats.discardedFrames) 张")
        print("文字识别        重做 \(stats.ocrFresh)，沿用 \(stats.ocrReused)，积压推迟 \(stats.ocrBacklog)，推迟 \(stats.ocrDeferred)（其中指向同一画面 \(stats.ocrDeferredShared)，无法补做 \(stats.ocrUnrecoverable)），失败 \(stats.ocrFailed)；p50 \(Int(percentile(stats.ocrMilliseconds, 0.5))) ms，p95 \(Int(percentile(stats.ocrMilliseconds, 0.95))) ms，合计 \(String(format: "%.1f", stats.ocrMilliseconds.reduce(0, +) / 1000)) 秒，平均每次 \(stats.ocrFresh > 0 ? recognizer.totals.lines / stats.ocrFresh : 0) 行")
        print("辅助功能        读取 \(stats.axFresh)（另有读不到 \(stats.axUnavailable)），沿用 \(stats.axReused)，预算跳过 \(stats.axBudgetSkipped)，解除配对 \(stats.axUnpaired)；p50 \(Int(percentile(stats.axMilliseconds, 0.5))) ms，p95 \(Int(percentile(stats.axMilliseconds, 0.95))) ms，合计 \(String(format: "%.1f", stats.axMilliseconds.reduce(0, +) / 1000)) 秒")
        print("密码框          位置已知的面 \(await sink.secureFieldKnown)（共 \(await sink.secureFields) 个密码框），未知的面 \(await sink.secureFieldUnknown)")
        print("批次            交给下游 \(stats.batches)（其中隐私跳过 \(stats.skipBatches)），队列满丢弃 \(stats.droppedBatches)，控制操作丢弃 \(stats.discardedBatches)，下游拒收 \(stats.sinkFailures)")
        print("CPU             合计 \(String(format: "%.2f", totalCPU)) 秒 = 单核 \(String(format: "%.1f%%", 100 * totalCPU / seconds))")
        print("提取阶段 CPU    \(String(format: "%.2f", extractionCPU)) 秒（识别调用期间进程用掉的 CPU，近似值，偏高）")
        print("采集阶段 CPU    \(String(format: "%.2f", totalCPU - extractionCPU)) 秒 = 单核 \(String(format: "%.1f%%", 100 * (totalCPU - extractionCPU) / seconds))（截图、涂黑、缩放、编码、裁剪、辅助功能、事件轮询、入库；近似值，偏低）")
        print("脱敏            \(bridgeStats.redactions) 处；因脱敏失败未保存 \(bridgeStats.withheldTexts) 段；辅助功能内容被截短 \(bridgeStats.truncatedAXContents) 份")

        // 事后识别：停止之后分段已收尾，从旧原始缓冲读那一帧补上。
        let pending = try await database.deferredRecognitionCounts()
        guard pending.observations > 0 else { return }
        let lateRecognizer = MeteredRecognizer()
        var options = DeferredRecognizer.Options()
        options.dutyCycle = 1
        options.maxRecognitionsPerRun = 500
        options.batchSize = 500
        let deferred = DeferredRecognizer(
            dependencies: .init(reader: SpoolReader(spool: coordinator.spool), ocr: lateRecognizer, sink: bridge, sealer: bridge.sealer),
            options: options
        )
        let lateStarted = Date()
        var report = DeferredRecognizer.RunReport()
        repeat {
            report = await deferred.runOnce()
        } while report.hitBudget
        let totals = await deferred.totals
        let left = try await database.deferredRecognitionCounts()
        print("事后识别        待识别 \(pending.observations) 条（需识别 \(pending.recognitions) 次）；识别 \(totals.recognized) 次、填上 \(totals.completed) 条，帧已过期 \(totals.expired)，放弃 \(totals.failed)，待重试 \(totals.retrying)，帧仍在写入 \(totals.pendingFrames)；剩余 \(left.observations) 条；用时 \(String(format: "%.1f", Date().timeIntervalSince(lateStarted))) 秒，识别 CPU \(String(format: "%.2f", lateRecognizer.totals.cpu)) 秒，平均每次 \(totals.recognized > 0 ? lateRecognizer.totals.lines / totals.recognized : 0) 行")
    }

    // MARK: - 共用的输出

    private static func printCapture(_ status: PerceptionStatus, seconds: Double) {
        print("采集状态        \(status.state.rawValue)；截图 \(status.screen.captured) 帧（其中画面重复 \(status.screen.duplicates)），跳过 \(status.screen.skipped)，失败 \(status.screen.failures)，显示器 \(status.screen.displays) 块")
        print("每分钟截图      \(String(format: "%.1f", Double(status.screen.captured) / max(1, Double(status.screen.displays)) / (seconds / 60)))（每块显示器）")
        print("原始缓冲        \(status.spoolBytes) 字节")
    }

    private static func printStore(_ database: AmaiDatabase) async throws {
        let stats = try await database.statistics()
        func rate(_ unique: Int, _ references: Int) -> String {
            references > 0 ? String(format: "%.1f%%", 100 * (1 - Double(unique) / Double(references))) : "—"
        }
        let ocrBlocks = stats.blocks - stats.axBlocks
        let ocrReferences = stats.blockReferences - stats.axBlockReferences
        let ocrContents = stats.contents - stats.axContents
        print("入库            批次 \(stats.captures)（其中隐私跳过 \(stats.skippedCaptures)），感知数据 \(stats.observations)（有识别文字 \(stats.observationsWithText)，有辅助功能内容 \(stats.observationsWithAX)）")
        print("识别内容        提取结果 \(ocrContents) 份（去重率 \(rate(ocrContents, stats.observationsWithText))）；内容块 \(ocrBlocks) 个、\(stats.blockBytes - stats.axBlockBytes) 字节，引用 \(ocrReferences) 次（去重率 \(rate(ocrBlocks, ocrReferences))）")
        print("辅助功能内容    提取结果 \(stats.axContents) 份（去重率 \(rate(stats.axContents, stats.observationsWithAX))）；内容块 \(stats.axBlocks) 个、\(stats.axBlockBytes) 字节，引用 \(stats.axBlockReferences) 次（去重率 \(rate(stats.axBlocks, stats.axBlockReferences))）")
        print("内容块等级      L4 \(stats.blocksByLevel[4])，未分类 \(stats.unclassifiedBlocks)")
        print("数据库          \(stats.fileBytes ?? 0) 字节（含日志文件；全文索引 \(stats.indexBytes ?? 0) 字节）")
        if let directory = database.directory, let compacted = checkpointedBytes(directory: directory) {
            print("数据库（合并日志后） \(compacted) 字节")
        }
        print("内存峰值        \(String(format: "%.0f", peakMemoryMB())) MB（进程常驻内存的最大值，含识别模型）")
        for kind in CaptureTrigger.Kind.allCases {
            var query = ObservationQuery()
            query.triggerKind = kind.rawValue
            query.limit = 10_000
            let hits = try await database.searchObservations(query, as: .owner)
            let count = hits.reduce(0) { $0 + $1.count }
            if count > 0 { print("触发原因        \(kind.rawValue)：\(count) 条感知数据") }
        }
        print("完整性检查      \(try await database.integrityProblems().isEmpty ? "通过" : "发现问题")")
    }
}
