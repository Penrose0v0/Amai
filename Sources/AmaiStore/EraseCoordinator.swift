import AmaiCore
import Foundation
import os

/// 删除一个时间段在所有存储里的数据（docs/memory.md §7）：设备上的原始缓冲、内存里还没入库的东西、主数据库（含只以它们为证据的
/// 活动与记忆），以及助手检索索引里随之失效的正文。原来写在 `AppModel.eraseEverything` 里（host-client-architecture P16）；
/// 顺序、错误处理与日志原样搬过来。各存储由调用方以步骤注入，这里只决定**顺序**——顺序有正确性含义：
///
/// 1. 先删设备上的原始缓冲（失败就整个停下，什么都没删）。
/// 2. 主数据库可用时：进行中的记忆生成先停下（取消，游标不动），它不应在删除的同时读到、引用将被删除的数据；
///    进行中的分类同理：取消，不把将被删除的内容的等级写回。
/// 3. 丢掉内存里沿用的识别结果、图像队列里还没脱敏的画面，再删库并留下墓碑：正在处理的批次提交时会被丢弃。
/// 4. 主数据库删完之后报错（残留没清干净）时，行已经删掉：检索索引照样要清，再把错误报出去。
/// 5. 删完（无论成败）之后按设置恢复记忆生成。
public struct EraseCoordinator: Sendable {
    public struct Steps: Sendable {
        /// 设备上的原始缓冲。没有采集器时为 nil。
        public var eraseDevice: (@Sendable (Date, Date) async throws -> Void)?
        /// 主数据库的删除。主数据库不可用时为 nil：这时只删设备上的数据。
        public var eraseStore: (@Sendable (Date, Date) async throws -> EraseReport)?
        /// 停下进行中的记忆生成；返回它原来是否在运行（是则删完之后恢复）。
        public var pauseGeneration: @Sendable () async -> Bool
        /// 删完之后恢复记忆生成。不等待它完成。
        public var resumeGeneration: @Sendable () -> Void
        public var cancelClassification: @Sendable () async -> Void
        /// 丢掉内存里还没入库的东西，按顺序执行（旧缓冲供数沿用的识别结果、图像队列）。
        public var forgetPending: [@Sendable () async -> Void]
        /// 清理随删除失效的派生索引（助手的检索索引）。
        public var scrubIndexes: @Sendable () async throws -> Void

        public init(
            eraseDevice: (@Sendable (Date, Date) async throws -> Void)?, eraseStore: (@Sendable (Date, Date) async throws -> EraseReport)?,
            pauseGeneration: @escaping @Sendable () async -> Bool, resumeGeneration: @escaping @Sendable () -> Void,
            cancelClassification: @escaping @Sendable () async -> Void, forgetPending: [@Sendable () async -> Void],
            scrubIndexes: @escaping @Sendable () async throws -> Void
        ) {
            self.eraseDevice = eraseDevice
            self.eraseStore = eraseStore
            self.pauseGeneration = pauseGeneration
            self.resumeGeneration = resumeGeneration
            self.cancelClassification = cancelClassification
            self.forgetPending = forgetPending
            self.scrubIndexes = scrubIndexes
        }
    }

    public let steps: Steps

    public init(steps: Steps) {
        self.steps = steps
    }

    /// 返回主数据库的删除结果（主数据库不可用时为空）。
    @discardableResult
    public func erase(from start: Date, to end: Date) async throws -> EraseReport {
        if let eraseDevice = steps.eraseDevice {
            try await eraseDevice(start, end)
        }
        var report = EraseReport()
        guard let eraseStore = steps.eraseStore else { return report }
        let resume = await steps.pauseGeneration()
        await steps.cancelClassification()
        defer { if resume { steps.resumeGeneration() } }
        for forget in steps.forgetPending { await forget() }
        var failure: (any Error)?
        do {
            report = try await eraseStore(start, end)
        } catch {
            failure = error
        }
        // 随时间段一并删除的活动与记忆，正文还在助手的检索索引里：同一个编排里清掉。
        do {
            try await steps.scrubIndexes()
        } catch {
            AmaiLog.logger("app").error("recall index cleanup after erase failed: \(String(describing: type(of: error)), privacy: .public)")
            failure = failure ?? error
        }
        if let failure { throw failure }
        return report
    }
}
