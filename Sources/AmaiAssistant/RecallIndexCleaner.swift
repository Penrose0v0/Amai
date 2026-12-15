import AmaiCore
import AmaiMemory
import AmaiStore
import Foundation

/// 用户删除数据之后清理助手的检索索引（`index/assistant-recall.sqlite`）。
///
/// 索引里有记忆与活动的正文、分词与向量。`DatabaseMemorySource.sync` 只在助手被使用时运行，
/// 所以删除不能等它：删除的编排与应用启动时都调用这里，把主数据库已经没有的记录从索引里删掉，
/// 再重建全文索引、截断 WAL，让被删内容不再留在索引文件里（与主数据库的 `scrubDeletedContent` 同一标准）。
///
/// 不依赖助手的配置：没有选模型、没有任何授权时也能清理。只删不加——哪些记录该进索引仍由
/// `DatabaseMemorySource.sync` 按助手的授权决定；没被删除的块原样保留（连同向量），检索结果不变。
public struct RecallIndexCleaner: Sendable {
    private let database: AmaiDatabase
    private let index: MemoryIndex
    private let log = AmaiLog.logger("assistant.memory")

    public init(database: AmaiDatabase, index: MemoryIndex) {
        self.database = database
        self.index = index
    }

    /// 返回从索引里删掉的记录数。清不干净（WAL 截不断）时抛错；主数据库的删除在此之前已经完成，不受影响。
    /// - Parameter compactingFile: 另外重写索引文件，清掉旧版本留在空闲页里的内容。启动时用。
    @discardableResult
    public func scrubDeleted(compactingFile: Bool = false) async throws -> Int {
        // 先读主数据库、再删索引：读到的一定是删除之后的状态。
        let ids = try await database.derivedRecordIds(as: .owner)
        // 标识的写法与 `DatabaseMemorySource.sync` 相同。
        let existing = Set(ids.memories.map { "m:" + $0 }).union(ids.activities.map { "a:" + $0 })
        let removed = try await index.removeRecords(notIn: existing)
        try await index.scrubDeletedContent(compactingFile: compactingFile)
        if removed > 0 { log.info("recall index scrubbed: \(removed) deleted records removed") }
        return removed
    }
}
