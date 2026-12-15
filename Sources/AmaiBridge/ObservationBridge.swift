import AmaiCore
import AmaiSealing
import AmaiStore
import CoreGraphics
import Foundation

/// 进程内的入库路径：一次感知（`CaptureBatch`）**先封装、再入库**（ADR-0013、ADR-0020）。
///
/// 封装（凭据脱敏、L4 判定、存储上限）由 AmaiSealing 的 `Sealer` 做，产出不含任何未脱敏内容的 `SealedBatch`；
/// 入库由存储层的 `AmaiDatabase.write(_:origin:)` 做（去重、墓碑、一个事务）。这里只把两段接起来，并记下统计。
/// 未脱敏的文字到 `Sealer` 为止，只在内存里。不依赖任何模型：模型不可用、没装、出错都不影响这里。
public actor ObservationBridge {
    public struct Statistics: Sendable, Equatable {
        public var batches = 0
        public var observations = 0
        public var newBlocks = 0
        public var redactions = 0
        /// 因脱敏失败而没有保存的文字段数。
        public var withheldTexts = 0
        /// 写入的辅助功能内容里，因超出存储上限（或读取时就没读完）而标记为截短的份数。
        public var truncatedAXContents = 0
        public var duplicates = 0
        public var tombstoned = 0
        /// 入库时待事后识别的感知数据条数（`ocr_state = deferred`）。
        public var deferredObservations = 0
        /// 事后识别填上结果的感知数据条数，与其中已经不在等待中（用户删除、墓碑）而没有写的条数。
        public var deferredCompleted = 0
        public var deferredGone = 0

        public init() {}
    }

    /// 存储上限（定义在 `Sealer`，这里沿用原来的名字）。
    public static let maxTextBytes = Sealer.maxTextBytes
    public static let maxAXTextBytes = Sealer.maxAXTextBytes
    public static let maxAXBlocks = Sealer.maxAXBlocks
    /// 感知层直接推送的批次（窗口级采集）在 `capture.origin` 里的取值。
    public static let batchOrigin = "batch"

    let store: AmaiDatabase
    /// 这条路径上的封装。图像队列（`WindowBatchIngest`）与事后识别用同一套规则。
    public nonisolated let sealer: Sealer
    private let origin: String
    public private(set) var statistics = Statistics()

    /// - Parameter detector: 本地的 L4 检测。为 nil 时封装出的批次不带规则版本，存储层会把它的内容全部按 L4 保存
    ///   （任何模型都读不到）——没有检测就等于不放行。
    public init(
        store: AmaiDatabase, redactor: any TextRedacting = RuleTextRedactor(),
        detector: (any CloudProhibitionDetecting)? = RuleCloudProhibitionDetector(), origin: String
    ) {
        self.store = store
        self.sealer = Sealer(redactor: redactor, detector: detector)
        self.origin = origin
    }

    /// 先封装，再入库。
    @discardableResult
    public func ingest(_ batch: CaptureBatch) async throws -> WriteOutcome {
        let sealed = sealer.seal(batch)
        return try await ingest(sealed.batch, report: sealed.report)
    }

    /// 入库一个已封装的批次。`report` 是封装时的计数（只用于统计）。
    @discardableResult
    public func ingest(_ batch: SealedBatch, report: Sealer.Report) async throws -> WriteOutcome {
        let outcome = try await store.write(batch, origin: origin)
        switch outcome {
        case .written(let count, let newBlocks):
            statistics.batches += 1
            statistics.observations += count
            statistics.newBlocks += newBlocks
            statistics.redactions += report.redactions
            statistics.withheldTexts += report.withheldTexts
            statistics.truncatedAXContents += report.truncatedAXContents
            statistics.deferredObservations += report.deferredSurfaces
        case .duplicate:
            statistics.duplicates += 1
        case .tombstoned:
            statistics.tombstoned += 1
        }
        return outcome
    }

    /// 本地 L4 检测的规则升级后，把由旧版本检测的、以及没检测过的内容重新检测一遍。
    /// 只改写本地检测给出的结论：用户手动设定的等级与模型给出的 L0–L3 分类不动。
    /// 返回处理的条数。分批进行，可随时取消。应用启动时调用一次：规则收紧后，旧内容不应继续按旧结论对模型可见。
    @discardableResult
    public func recheckCloudProhibition(batchSize: Int = 500) async throws -> Int {
        guard let detector = sealer.detector else { return 0 }
        var processed = 0
        var lastContext: Int64 = 0
        while true {
            try Task.checkCancellation()
            let contexts = try await store.contextsNeedingCloudCheck(version: detector.version, after: lastContext, limit: batchSize)
            guard let final = contexts.last else { break }
            for item in contexts {
                let flagged = item.context.windowTitle.map { detector.isCloudProhibited(text: $0, in: item.context) } ?? false
                try await store.applyContextCloudCheck(id: item.id, titleFlagged: flagged, version: detector.version)
            }
            processed += contexts.count
            lastContext = final.id
        }
        var last: Int64 = 0
        while true {
            try Task.checkCancellation()
            let blocks = try await store.blocksNeedingCloudCheck(version: detector.version, after: last, limit: batchSize)
            guard let final = blocks.last else { return processed }
            var flagged: [Int64] = [], cleared: [Int64] = []
            for block in blocks {
                if detector.isCloudProhibited(text: block.text, in: block.context) { flagged.append(block.id) } else { cleared.append(block.id) }
            }
            try await store.applyCloudCheck(flagged: flagged, cleared: cleared, version: detector.version)
            processed += blocks.count
            last = final.id
        }
    }

    // MARK: - 事后识别

    /// 把事后识别出的文字挂到等待中的感知数据上（`task.targets` 的每一条）。
    ///
    /// 与正常批次走**同一条路径**：经 `Sealer.sealRecognition` 整段脱敏 → 存储上限 → 按各条感知数据自己的上下文做本地 L4 检测，
    /// 再以已封装的补写（`RecognitionCompletion`）入库。脱敏失败时这段文字不保存，记为 `failed`，与正常入库相同。
    /// 坐标须已换成相对窗口完整范围的归一化值（与 `CapturedSurface.text` 的窗口级坐标相同）。
    /// 已经不在等待中的（用户删除、墓碑）不写，计入 `gone`。
    @discardableResult
    public func completeDeferred(_ task: DeferredRecognitionTask, result: OCRResult) async throws -> DeferredCompletionOutcome {
        try await complete(sealer.sealRecognition(result, for: task.targets.map { ($0.observationId, $0.context) }))
    }

    /// 入库已封装的补写。
    @discardableResult
    public func complete(_ completions: [RecognitionCompletion]) async throws -> DeferredCompletionOutcome {
        let outcome = try await store.complete(completions)
        statistics.deferredCompleted += outcome.completed
        statistics.deferredGone += outcome.gone
        statistics.newBlocks += outcome.newBlocks
        // 只有真正写入的才计入脱敏统计（全部都已不在等待中时什么也没写）。
        if outcome.completed > 0 {
            statistics.redactions += completions.reduce(0) { $0 + $1.text.redactionCount }
            statistics.withheldTexts += completions.filter(\.text.withheld).count
        }
        return outcome
    }

    /// 事后识别做不成（那一帧已过期、识别一直失败、按现在的规则已被排除）：如实记下原因，结束等待。没有文字。
    /// - Parameter state: 写进 `ocr_state` 的值，如 `failed:frame-expired`、`skipped:excluded`。
    @discardableResult
    public func completeDeferred(_ task: DeferredRecognitionTask, state: String, only targets: Set<String>? = nil) async throws -> DeferredCompletionOutcome {
        let writes = task.targets.filter { targets?.contains($0.observationId) ?? true }
            .map { DeferredTextWrite(observationId: $0.observationId, ocrState: state) }
        let outcome = try await store.completeDeferredRecognition(writes)
        statistics.deferredCompleted += outcome.completed
        statistics.deferredGone += outcome.gone
        return outcome
    }

    /// 这个面的图像上必须强制遮挡的范围（定义在 `Sealer`，这里沿用原来的名字）。
    public static func secureFieldBoxes(for surface: CapturedSurface) -> [OCRBox]? {
        Sealer.secureFieldBoxes(for: surface)
    }
}

extension ObservationBridge: CaptureBatchSink {
    public func receive(_ batch: CaptureBatch) async throws {
        try await ingest(batch)
    }
}
