import AmaiCore
import Foundation

/// 事后识别经 Host 时的接收方（`RecognitionCompletionSink`）：等待中的任务记在发件箱的 `deferred` 表里（设备侧；
/// 阶段 1 时记在主数据库的 `deferred_ocr`），补写与补做识别后的画面作为记录写进发件箱，经上传器交给 Host。
///
/// 与进程内（`ObservationBridge`）的差别：
/// - 补写只看设备上的等待：Host 上的那条感知数据如果已被删除或在墓碑里，Host 回"因墓碑丢弃 / 面已不在"，这里事先不知道，
///   所以 `DeferredCompletionOutcome.completed` 是"交出去的条数"，`newBlocks` 恒为 0（新增的内容块在 Host 上才知道）。
/// - 画面是第二条补写：带着同样的文字与画面，Host 对已补上的面只附图（`ImageIngestOutcome` 因此只能是 `.stored` 或 `.withheld`，
///   同屏复用由 Host 判断）。最近补上的面的补写留在内存里（有上限）；进程重启之后才来的附图没有文字可带，跳过。
public actor OutboxRecognitionSink: RecognitionCompletionSink {
    public let outbox: Outbox
    private let appended: @Sendable () -> Void
    /// 补做识别后的画面要不要交出去（同 `OutboxBatchIngest` 的开关）。
    private let storesImages: @Sendable () -> Bool
    /// 刚交出去的补写（面 → 补写与时间），给随后的附图用。
    private var recent: [String: (completion: RecognitionCompletion, wallTime: Date)] = [:]
    private var recentOrder: [String] = []
    private let recentLimit = 256

    public init(outbox: Outbox, storesImages: @escaping @Sendable () -> Bool = { true }, appended: @escaping @Sendable () -> Void = {}) {
        self.outbox = outbox
        self.storesImages = storesImages
        self.appended = appended
    }

    public func pendingRecognitions(now: Date, limit: Int) async throws -> [DeferredRecognitionTask] {
        try outbox.pendingRecognitions(now: now, limit: limit)
    }

    public func postponeRecognition(observationId: String, attempts: Int, retryAfter: Date) async throws {
        try outbox.postponeRecognition(observationId: observationId, attempts: attempts, retryAfter: retryAfter)
    }

    public func complete(_ completions: [RecognitionCompletion]) async throws -> DeferredCompletionOutcome {
        var outcome = DeferredCompletionOutcome()
        for (completion, wallTime) in try outbox.complete(completions) {
            guard let wallTime else {
                outcome.gone += 1
                continue
            }
            outcome.completed += 1
            remember(completion, wallTime)
        }
        if outcome.completed > 0 { appended() }
        return outcome
    }

    public func attachImage(_ image: SealedImage, to observationId: String) async throws -> ImageIngestOutcome {
        guard storesImages(), var entry = recent[observationId] else { return .skipped }
        entry.completion.image = image
        switch try outbox.appendRecognitionImage(entry.completion, wallTime: entry.wallTime) {
        case .erased: return .skipped
        case .appended:
            appended()
            if case .withheld(let reason) = image { return .withheld(reason) }
            return .stored
        }
    }

    private func remember(_ completion: RecognitionCompletion, _ wallTime: Date) {
        if recent[completion.surfaceId] == nil { recentOrder.append(completion.surfaceId) }
        recent[completion.surfaceId] = (completion, wallTime)
        while recentOrder.count > recentLimit {
            recent.removeValue(forKey: recentOrder.removeFirst())
        }
    }
}
