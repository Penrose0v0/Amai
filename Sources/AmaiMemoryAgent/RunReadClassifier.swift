import AmaiCore
import Foundation

/// 记忆生成 Agent 读到的感知数据怎样分类（ADR-0015，2026-11-28 收窄的范围）。由调用方注入（App 里是
/// `AmaiPrivacy.PrivacyClassificationService`）；这一层不依赖具体的分类器。
///
/// 两个函数都只处理传入的那些数据里**还没有等级**的部分，已分类的不重复分类——这由分类服务按数据库核对，不靠这里记住。
public struct ReadClassification: Sendable {
    /// 检索命中、被读取的感知数据（`o:…`）。
    public var observations: @Sendable (_ ids: [String]) async -> Void
    /// 概览里给出的摘录（`b:…`）。
    public var blocks: @Sendable (_ ids: [Int64]) async -> Void

    public init(observations: @escaping @Sendable ([String]) async -> Void, blocks: @escaping @Sendable ([Int64]) async -> Void) {
        self.observations = observations
        self.blocks = blocks
    }
}

/// 一次运行里读到的未分类数据的分类队列。
///
/// - 只排入工具**实际返回给模型**的数据：检索结果里列出的条目、`get_observation` 读的那一条、概览里的摘录。
///   不预先分类整段时间；从未被读到的数据保持未分类。
/// - 不阻塞读取：引擎本来就能读 L4 以外的全部内容（含未分类），分类只决定下游能不能看到，以及派生数据的等级下限。
///   派生数据的等级先取模型写入时给出的等级，证据之后分好了再由存储层向上传播（只升不降）。
/// - 合并后串行发出：同一时间只有一个分类请求，排队期间读到的数据并进下一次，批次更满、调用更少。
/// - 运行结束时 `drain` 等队列清空（有上限）：运行记录写完时，这次运行读过的数据大多已经有了等级。
public actor RunReadClassifier {
    private let classification: ReadClassification
    private var queuedObservations: [String] = []
    private var queuedBlocks: [Int64] = []
    private var seenObservations: Set<String> = []
    private var seenBlocks: Set<Int64> = []
    private var worker: Task<Void, Never>?
    public private(set) var requests = 0

    public init(_ classification: ReadClassification) {
        self.classification = classification
    }

    public func noteRead(observations: [String] = [], blocks: [Int64] = []) {
        for id in observations where seenObservations.insert(id).inserted { queuedObservations.append(id) }
        for id in blocks where seenBlocks.insert(id).inserted { queuedBlocks.append(id) }
        guard worker == nil, !queuedObservations.isEmpty || !queuedBlocks.isEmpty else { return }
        worker = Task { await self.work() }
    }

    private func take() -> (observations: [String], blocks: [Int64])? {
        guard !queuedObservations.isEmpty || !queuedBlocks.isEmpty else {
            worker = nil
            return nil
        }
        defer {
            queuedObservations.removeAll()
            queuedBlocks.removeAll()
        }
        return (queuedObservations, queuedBlocks)
    }

    private func work() async {
        while let next = take() {
            if Task.isCancelled { continue }
            requests += 1
            if !next.observations.isEmpty { await classification.observations(next.observations) }
            if !next.blocks.isEmpty { await classification.blocks(next.blocks) }
        }
    }

    /// 等排队的分类做完，最多 `timeout` 秒；到时不再等（进行中的请求继续，结果之后照常写回）。
    public func drain(timeout: TimeInterval) async {
        guard let worker else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await worker.value }
            group.addTask { try? await Deadline.sleep(for: .seconds(timeout)) }
            await group.next()
            group.cancelAll()
        }
    }
}
