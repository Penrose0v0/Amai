import AmaiCore
import Foundation
import GRDB

// 异步 L0–L3 隐私分类的存储部分（refactor-plan §13「异步隐私分类器」）。
//
// 顺序：L4 检测 → 永久脱敏 → 去重与持久化（Bridge 同步完成）→ **异步** L0–L3 分类（这里提供队列与批次读取）。
// 分类与记忆生成解耦：分类器是 Bridge 的独立后台任务，失败只让内容保持未分类，不影响写入与记忆生成。
//
// "还有什么没分类"不另存：它就是等级为 NULL、且不是用户设定的内容块与上下文字段——由数据本身推出，不会与数据不一致。
// 这里只另存每个上下文的**重试状态**（失败次数、下次重试时间、最近一次失败的种类）。这张表可以清空重建：
// 清空的后果只是失败过的上下文立刻再试一次。
//
// L4（本地检测或用户设定）与用户手动设定的内容不进队列：前者等级为 4，后者依据为 user。

/// 一个等待分类的上下文（一组窗口元数据）。
public struct PendingPrivacyContext: Sendable, Equatable {
    public let contextId: Int64
    /// 失败过几次（没有失败过为 0）。
    public let attempts: Int
}

/// 交给分类器的一个窗口：上下文元数据、需要分类的字段，以及按出现顺序排列的内容块。
///
/// 内容块分两种：`pending` 的需要分类；其余是同一上下文里已经有 L0–L3 等级的块，只作为上下文给模型看，不回写。
/// L4 的块一律不在这里（不给任何模型）。窗口标题是 L4 时 `windowTitle` 为 nil。
public struct PrivacyClassificationWindow: Sendable, Equatable {
    public struct Block: Sendable, Equatable {
        public let id: Int64
        /// `ocr_line` | `ax_node` | `vlm_paragraph`
        public let kind: String
        public let text: String
        public let pending: Bool

        public init(id: Int64, kind: String, text: String, pending: Bool) {
            self.id = id
            self.kind = kind
            self.text = text
            self.pending = pending
        }
    }

    public let contextId: Int64
    /// 这个上下文最近的一条感知数据。回写应用与标题的等级时用它（`setContextPrivacy` 以感知数据定位上下文）。
    public let observationId: String
    public let appName: String?
    public let bundleId: String?
    public let windowTitle: String?
    /// 应用字段需要分类（"用了这个应用"）。
    public let needsApp: Bool
    /// 窗口标题需要分类。
    public let needsTitle: Bool
    /// 内容确实属于这个应用（有窗口级的感知数据）。为 false 时内容来自整块显示器，可能混有其他窗口。
    public let contentBelongsToApp: Bool
    public let blocks: [Block]
    /// 这个上下文里还有多少需要分类的块没有放进这一批（超出单批上限的部分，下一轮再做）。
    public let remainingPending: Int

    public init(
        contextId: Int64, observationId: String, appName: String?, bundleId: String?, windowTitle: String?,
        needsApp: Bool, needsTitle: Bool, contentBelongsToApp: Bool, blocks: [Block], remainingPending: Int = 0
    ) {
        self.contextId = contextId
        self.observationId = observationId
        self.appName = appName
        self.bundleId = bundleId
        self.windowTitle = windowTitle
        self.needsApp = needsApp
        self.needsTitle = needsTitle
        self.contentBelongsToApp = contentBelongsToApp
        self.blocks = blocks
        self.remainingPending = remainingPending
    }

    public var pendingBlockIds: [Int64] { blocks.filter(\.pending).map(\.id) }
    /// 需要分类的条目数（内容块 + 字段）。
    public var pendingCount: Int { pendingBlockIds.count + (needsApp ? 1 : 0) + (needsTitle ? 1 : 0) }
}

/// 分类队列的概况（只有数量）。
public struct PrivacyClassificationStatus: Sendable, Equatable {
    /// 有未分类内容的上下文数（含正在退避的）。
    public var pendingContexts = 0
    /// 未分类、且不是用户设定的内容块数（不含 L4）。
    public var pendingBlocks = 0
    /// 未分类的应用字段与窗口标题数。
    public var pendingFields = 0
    /// 失败过、正在退避等待重试的上下文数。
    public var backingOff = 0
    /// 失败次数达到上限、按长间隔重试的上下文数。
    public var parked = 0
    /// 已有 L0–L3 等级的内容块数（不含 L4）。
    public var classifiedBlocks = 0

    public init() {}
}

extension AmaiDatabase {
    /// 分类队列的表与索引。由 `v1-observations` 迁移创建（主数据库在真实机器上尚未创建，集中在这一处，便于合并）。
    static let privacyClassificationSchemaSQL = """
        -- 异步 L0–L3 分类的重试状态。只记失败过的上下文：没有行表示没有失败过。
        -- 哪些内容需要分类不存在这里（由 block / context 的等级为 NULL 推出）。可清空重建。
        -- last_error 只有失败的种类（timeout、unparseable、incomplete、model_error 等），不含内容。
        CREATE TABLE privacy_class_retry (
            context_id INTEGER PRIMARY KEY NOT NULL REFERENCES context(id) ON DELETE CASCADE,
            attempts INTEGER NOT NULL,
            retry_after REAL NOT NULL,
            last_error TEXT NOT NULL,
            classifier TEXT,
            updated_at REAL NOT NULL
        );
        -- 按需分类的记录（Memory 层生成活动记录前、下游 Agent 读到未分类数据时）：触发来源、数量、耗时、token、结果。
        -- 只有数量与种类，不含内容。trigger: memory-generation | downstream:<工具>；outcome: ok | partial | failed | unauthorized | unavailable。
        CREATE TABLE privacy_classification_event (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            at REAL NOT NULL,
            trigger TEXT NOT NULL,
            principal TEXT,
            classifier TEXT,
            contexts INTEGER NOT NULL,
            requested INTEGER NOT NULL,
            classified INTEGER NOT NULL,
            joined INTEGER NOT NULL DEFAULT 0,
            outcome TEXT NOT NULL,
            error TEXT,
            latency_ms INTEGER NOT NULL,
            input_tokens INTEGER NOT NULL DEFAULT 0,
            output_tokens INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX privacy_classification_event_at ON privacy_classification_event(at);
        -- 找"还有未分类内容块的上下文"时只扫未分类的块。
        CREATE INDEX block_unclassified ON block(context_id)
            WHERE privacy_level IS NULL AND (privacy_basis IS NULL OR privacy_basis != 'user');
        """

    /// 上下文"需要分类"的条件（`x` 是 context 的别名）。三处共用：待分类的上下文、概况、批次。
    static let contextPendingSQL = """
        ((x.app_level IS NULL AND (x.app_basis IS NULL OR x.app_basis != 'user') AND (x.app_name IS NOT NULL OR x.bundle_id IS NOT NULL))
         OR (x.window_title IS NOT NULL AND x.title_level IS NULL AND (x.title_basis IS NULL OR x.title_basis != 'user'))
         OR EXISTS (SELECT 1 FROM block b WHERE b.context_id = x.id AND b.privacy_level IS NULL
                    AND (b.privacy_basis IS NULL OR b.privacy_basis != 'user')))
        """

    static let blockPendingSQL = "b.privacy_level IS NULL AND (b.privacy_basis IS NULL OR b.privacy_basis != 'user')"

    // MARK: - 队列

    /// 现在可以分类的上下文：有未分类的内容块或字段、且不在退避中。最近出现过的优先（新内容先能被下游读到，积压之后再补）。
    ///
    /// 只给同一个包里的分类流程（Bridge）用，与 `blocksNeedingCloudCheck` 同一约定：不经访问主体。
    package func pendingPrivacyContexts(now: Date, limit: Int) async throws -> [PendingPrivacyContext] {
        guard limit > 0 else { return [] }
        return try await writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT x.id, COALESCE(r.attempts, 0) AS attempts
                    FROM context x LEFT JOIN privacy_class_retry r ON r.context_id = x.id
                    WHERE (r.context_id IS NULL OR r.retry_after <= ?)
                      AND EXISTS (SELECT 1 FROM observation o WHERE o.context_id = x.id)
                      AND \(Self.contextPendingSQL)
                    ORDER BY (SELECT MAX(o.wall_time) FROM observation o WHERE o.context_id = x.id) DESC, x.id DESC
                    LIMIT ?
                    """,
                arguments: [now.timeIntervalSince1970, limit]
            ).map { PendingPrivacyContext(contextId: $0["id"], attempts: $0["attempts"]) }
        }
    }

    /// 读出一个上下文交给分类器的内容：最多 `maxPendingBlocks` 个待分类的块（按出现顺序，先入库的先做），
    /// 加上最多 `maxContextBlocks` 个已有 L0–L3 等级的块作为上下文。L4 的块与 L4 的标题不返回。
    /// 上下文已不存在（被删除）或已经没有要分类的东西时返回 nil。
    package func privacyClassificationWindow(
        contextId: Int64, maxPendingBlocks: Int, maxContextBlocks: Int, restrict: PrivacyBlockRestriction = .none
    ) async throws -> PrivacyClassificationWindow? {
        try await writer.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT x.app_name, x.bundle_id, x.window_title, x.app_level, x.app_basis, x.title_level, x.title_basis,
                           (SELECT o.id FROM observation o WHERE o.context_id = x.id ORDER BY o.wall_time DESC LIMIT 1) AS observation_id,
                           EXISTS (SELECT 1 FROM observation o WHERE o.context_id = x.id AND o.scope = 'window') AS in_window
                    FROM context x WHERE x.id = ?
                    """,
                arguments: [contextId]
            ), let observationId: String = row["observation_id"] else { return nil }
            let appName: String? = row["app_name"], bundleId: String? = row["bundle_id"], title: String? = row["window_title"]
            let appLevel: Int? = row["app_level"], appBasis: String? = row["app_basis"]
            let titleLevel: Int? = row["title_level"], titleBasis: String? = row["title_basis"]
            let needsApp = appLevel == nil && appBasis != "user" && (appName != nil || bundleId != nil)
            let needsTitle = title != nil && titleLevel == nil && titleBasis != "user"
            // 只取某些感知数据里出现过的块（检索命中、被读取的那几条），或指定的块（概览里给出的摘录）。
            let (scopeSQL, scopeArguments) = restrict.blockCondition()
            let pendingTotal = try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM block b WHERE b.context_id = ? AND \(Self.blockPendingSQL) AND \(scopeSQL)",
                arguments: [contextId] + scopeArguments
            ) ?? 0
            let pending = try Row.fetchAll(
                db,
                sql: "SELECT b.id, b.kind, b.text FROM block b WHERE b.context_id = ? AND \(Self.blockPendingSQL) AND \(scopeSQL) ORDER BY b.id LIMIT ?",
                arguments: [contextId] + scopeArguments + [max(0, maxPendingBlocks)]
            ).map { PrivacyClassificationWindow.Block(id: $0["id"], kind: $0["kind"], text: $0["text"], pending: true) }
            guard needsApp || needsTitle || !pending.isEmpty else { return nil }
            // 上下文块：离待分类的块最近的那些（id 相邻 ≈ 同一次提取里的相邻行）。只取已有 L0–L3 等级的：L4 不给模型。
            var context: [PrivacyClassificationWindow.Block] = []
            if maxContextBlocks > 0 {
                let anchor = pending.first?.id ?? Int64.max
                context = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT b.id, b.kind, b.text FROM block b
                        WHERE b.context_id = ? AND b.privacy_level BETWEEN 0 AND 3
                        ORDER BY ABS(b.id - ?) LIMIT ?
                        """,
                    arguments: [contextId, anchor == Int64.max ? 0 : anchor, maxContextBlocks]
                ).map { PrivacyClassificationWindow.Block(id: $0["id"], kind: $0["kind"], text: $0["text"], pending: false) }
            }
            return PrivacyClassificationWindow(
                contextId: contextId, observationId: observationId, appName: appName, bundleId: bundleId,
                // L4 的标题（本地检测或用户设定）不给模型。
                windowTitle: titleLevel == PrivacyLevel.cloudProhibited.rawValue ? nil : title,
                needsApp: needsApp, needsTitle: needsTitle, contentBelongsToApp: row["in_window"],
                blocks: (pending + context).sorted { $0.id < $1.id },
                remainingPending: max(0, pendingTotal - pending.count)
            )
        }
    }

    /// 记下一次失败：失败次数加一，`retryAfter` 之前不再取出。`error` 只是失败的种类，不含内容。
    package func recordPrivacyClassificationFailure(
        contextIds: [Int64], error: String, classifier: String, retryAfter: @Sendable (_ attempts: Int) -> Date, now: Date
    ) async throws {
        guard !contextIds.isEmpty else { return }
        try await writer.write { db in
            for id in contextIds {
                // 上下文可能刚被用户删除：外键会拒绝写入，跳过即可。
                guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM context WHERE id = ?)", arguments: [id]) == true else { continue }
                let attempts = (try Int.fetchOne(db, sql: "SELECT attempts FROM privacy_class_retry WHERE context_id = ?", arguments: [id]) ?? 0) + 1
                try db.execute(
                    sql: """
                        INSERT INTO privacy_class_retry (context_id, attempts, retry_after, last_error, classifier, updated_at)
                        VALUES (?, ?, ?, ?, ?, ?)
                        ON CONFLICT(context_id) DO UPDATE SET attempts = excluded.attempts, retry_after = excluded.retry_after,
                            last_error = excluded.last_error, classifier = excluded.classifier, updated_at = excluded.updated_at
                        """,
                    arguments: [id, attempts, retryAfter(attempts).timeIntervalSince1970, error, classifier, now.timeIntervalSince1970]
                )
            }
        }
    }

    /// 一个上下文这次分类完整成功：清掉它的重试状态。
    package func clearPrivacyClassificationFailures(contextIds: [Int64]) async throws {
        guard !contextIds.isEmpty else { return }
        try await writer.write { db in
            for id in contextIds { try db.execute(sql: "DELETE FROM privacy_class_retry WHERE context_id = ?", arguments: [id]) }
        }
    }

    /// 清空全部重试状态（换了分类器、或用户要求立即重试）。
    package func resetPrivacyClassificationRetries() async throws {
        try await writer.write { db in try db.execute(sql: "DELETE FROM privacy_class_retry") }
    }

    /// 清掉不是这个分类器记下的重试状态（换了模型或提示词版本之后，包括跨重启）。
    package func resetPrivacyClassificationRetries(except classifier: String) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM privacy_class_retry WHERE classifier IS NOT ?", arguments: [classifier])
        }
    }

    // MARK: - 复用

    /// 不调用模型、复用已有分类的两种情形（都只填未分类、非用户设定的字段，依据是模型依据，存储层的"只升不降"同样适用）：
    ///
    /// 1. **同一上下文里的同一段文字**：内容块按"上下文 + 文字 + 位置"去重，同一行文字换了位置是另一个块。
    ///    同一上下文里已有文字完全相同、等级是模型或用户给的 L0–L3 的块时，沿用其中最高的等级。
    ///    （不跨上下文复用：ADR-0015 "去重不共享权限"。）
    /// 2. **同一个应用**：同一 bundle id 与应用名的其他上下文已有模型或用户给的应用等级时，沿用其中最高的。
    ///    "用了这个应用"的敏感程度取决于应用本身，不取决于窗口标题。
    ///
    /// 窗口标题不复用：上下文本来就是按"应用 + 标题"唯一的，同一个标题在同一个应用里就是同一个上下文。
    /// 返回填上等级的条目数。等级变化在同一个事务里传播到派生数据。
    @discardableResult
    package func reusePrivacyClassifications(contextIds: [Int64]) async throws -> Int {
        guard !contextIds.isEmpty else { return 0 }
        return try await writer.write { db in
            var touched: [PrivacyChange] = []
            for contextId in contextIds {
                let reusable = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT b.id, MAX(s.privacy_level) AS level,
                               MAX(CASE WHEN s.privacy_basis LIKE 'auto:llm:%' THEN s.privacy_basis END) AS basis
                        FROM block b JOIN block s ON s.context_id = b.context_id AND s.text = b.text AND s.id != b.id
                        WHERE b.context_id = ? AND \(Self.blockPendingSQL)
                          AND s.privacy_level BETWEEN 0 AND 3 AND (s.privacy_basis = 'user' OR s.privacy_basis LIKE 'auto:llm:%')
                        GROUP BY b.id
                        """,
                    arguments: [contextId]
                )
                for row in reusable {
                    let id: Int64 = row["id"], level: Int = row["level"]
                    let basis: String = row["basis"] ?? PrivacyBasis.model(Self.reuseOfUserChoice).storageValue
                    try db.execute(
                        sql: "UPDATE block SET privacy_level = ?, privacy_basis = ? WHERE id = ? AND privacy_level IS NULL",
                        arguments: [level, basis, id]
                    )
                    if db.changesCount > 0 { touched.append(.block(id)) }
                }
                if let app = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT MAX(s.app_level) AS level, MAX(CASE WHEN s.app_basis LIKE 'auto:llm:%' THEN s.app_basis END) AS basis,
                               (SELECT o.id FROM observation o WHERE o.context_id = x.id LIMIT 1) AS observation_id
                        FROM context x JOIN context s ON s.id != x.id AND s.bundle_id IS x.bundle_id AND s.app_name IS x.app_name
                        WHERE x.id = ? AND x.app_level IS NULL AND (x.app_basis IS NULL OR x.app_basis != 'user')
                          AND s.app_level BETWEEN 0 AND 3 AND (s.app_basis = 'user' OR s.app_basis LIKE 'auto:llm:%')
                        """,
                    arguments: [contextId]
                ), let level: Int = app["level"] {
                    let basis: String = app["basis"] ?? PrivacyBasis.model(Self.reuseOfUserChoice).storageValue
                    try db.execute(
                        sql: "UPDATE context SET app_level = ?, app_basis = ? WHERE id = ? AND app_level IS NULL",
                        arguments: [level, basis, contextId]
                    )
                    if db.changesCount > 0, let observationId: String = app["observation_id"] {
                        touched.append(.observationContext(observationId: observationId))
                    }
                }
            }
            _ = try Self.propagatePrivacy(from: touched, in: db)
            return touched.count
        }
    }

    /// 从用户设定的等级复用而来的分类，依据记为 `auto:llm:reuse-user`：它仍是自动分类（只升不降），但可以看出由来。
    static let reuseOfUserChoice = "reuse-user"

    // MARK: - 概况

    /// 分类队列的概况。只有数量，可以给界面与日志。
    public func privacyClassificationStatus(now: Date = Date(), maxAttempts: Int) async throws -> PrivacyClassificationStatus {
        try await writer.read { db in
            var status = PrivacyClassificationStatus()
            status.pendingContexts = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM context x WHERE \(Self.contextPendingSQL)") ?? 0
            status.pendingBlocks = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM block b WHERE \(Self.blockPendingSQL)") ?? 0
            status.pendingFields = try Int.fetchOne(
                db,
                sql: """
                    SELECT (SELECT COUNT(*) FROM context WHERE app_level IS NULL AND (app_basis IS NULL OR app_basis != 'user')
                                AND (app_name IS NOT NULL OR bundle_id IS NOT NULL))
                         + (SELECT COUNT(*) FROM context WHERE window_title IS NOT NULL AND title_level IS NULL
                                AND (title_basis IS NULL OR title_basis != 'user'))
                    """
            ) ?? 0
            status.backingOff = try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM privacy_class_retry WHERE retry_after > ? AND attempts < ?",
                arguments: [now.timeIntervalSince1970, maxAttempts]
            ) ?? 0
            status.parked = try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM privacy_class_retry WHERE attempts >= ?", arguments: [maxAttempts]
            ) ?? 0
            status.classifiedBlocks = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM block WHERE privacy_level BETWEEN 0 AND 3") ?? 0
            return status
        }
    }
}
