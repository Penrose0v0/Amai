import AmaiCore
import Foundation
import GRDB

/// 选取待分类内容块的范围。
public enum PrivacyBlockRestriction: Sendable, Equatable {
    /// 上下文里全部未分类的块。
    case none
    /// 只取这些感知数据（的文字与辅助功能内容）里出现的块：下游检索命中的那几条。
    case observations([String])
    /// 只取这些内容块：记忆生成 Agent 在概览里实际看到的摘录。
    case blocks([Int64])

    func blockCondition() -> (String, StatementArguments) {
        // 块与感知数据属于同一个上下文。写成不相关的行值 IN：子查询只算一次（这些感知数据里的几百个块）。
        // 原来的相关子查询（`WHERE o.context_id = b.context_id`）对上下文里每个未分类的块都把整个上下文的感知数据扫一遍：
        // 真实数据（84 个上下文、20 万个块）上 40 条感知数据要 30 秒，现在是毫秒级，结果相同（2026-11-28）。
        let inContents = { (observationFilter: String) in
            """
            (b.id, b.context_id) IN (SELECT cb.block_id, o.context_id FROM observation o
                                     JOIN content_block cb ON cb.content_id IN (o.text_content_id, o.ax_content_id)
                                     WHERE \(observationFilter))
            """
        }
        switch self {
        case .none:
            return ("1", [])
        case .observations(let ids):
            guard !ids.isEmpty else { return ("0", []) }
            return (inContents("o.id IN (\(ids.map { _ in "?" }.joined(separator: ",")))"), StatementArguments(ids))
        case .blocks(let ids):
            guard !ids.isEmpty else { return ("0", []) }
            return ("b.id IN (\(ids.map { _ in "?" }.joined(separator: ",")))", StatementArguments(ids))
        }
    }
}

/// 一次按需分类的记录（只有数量）。
public struct PrivacyClassificationEvent: Sendable, Equatable {
    public enum Outcome: String, Sendable {
        /// 请求的条目全部分好了。
        case ok
        /// 有一部分没有分好（漏项、部分批次失败）：没分好的保持未分类、不交付。
        case partial
        /// 全部失败（超时、格式错误、模型出错）。
        case failed
        /// 用户没有授权这个云端模型处理这些数据：没有调用。
        case unauthorized
        /// 没有可用的分类器（Memory 层没有配置云端模型、本机没有合格的模型）：没有调用。
        case unavailable
    }

    public var at: Date
    public var trigger: String
    public var principal: String?
    public var classifier: String?
    public var contexts: Int
    public var requested: Int
    public var classified: Int
    /// 并发请求命中同一批数据时，等待已有分类、没有重复调用模型的上下文数。
    public var joined: Int
    public var outcome: Outcome
    public var error: String?
    public var latencyMilliseconds: Int
    public var inputTokens: Int
    public var outputTokens: Int
    /// 命中缓存的输入 token（包含在 `inputTokens` 里）。
    public var cachedInputTokens: Int

    public init(
        at: Date = Date(), trigger: String, principal: String? = nil, classifier: String? = nil, contexts: Int, requested: Int,
        classified: Int, joined: Int = 0, outcome: Outcome, error: String? = nil, latencyMilliseconds: Int,
        inputTokens: Int = 0, outputTokens: Int = 0, cachedInputTokens: Int = 0
    ) {
        self.cachedInputTokens = cachedInputTokens
        self.at = at
        self.trigger = trigger
        self.principal = principal
        self.classifier = classifier
        self.contexts = contexts
        self.requested = requested
        self.classified = classified
        self.joined = joined
        self.outcome = outcome
        self.error = error
        self.latencyMilliseconds = latencyMilliseconds
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }
}

/// 一段时间里按需分类的概况：触发次数、延迟、token、失败率。按触发来源分组。
public struct PrivacyClassificationStats: Sendable, Equatable {
    public struct Group: Sendable, Equatable {
        public var trigger: String
        public var events = 0
        public var failed = 0
        public var partial = 0
        public var skipped = 0
        public var requested = 0
        public var classified = 0
        public var joined = 0
        public var latencyP50 = 0
        public var latencyP95 = 0
        public var inputTokens = 0
        public var outputTokens = 0
        public var cachedInputTokens = 0
    }

    public var groups: [Group] = []
}

extension AmaiDatabase {
    /// 只开写入、不执行迁移：给需要写回分类结果的旁路进程（对外 MCP）用。schema 必须与这个版本一致，否则抛 `StoreError.unusable`
    /// ——旁路进程不应替应用升级数据库，也不能往它不认识的 schema 里写。
    public static func openExistingForWriting(directory: URL) throws -> AmaiDatabase {
        let path = directory.appendingPathComponent(databaseFileName).path
        guard FileManager.default.fileExists(atPath: path) else { throw StoreError.unusable("missing") }
        do {
            var configuration = configuration()
            // 应用同时在写：等锁而不是立即失败。
            configuration.busyMode = .timeout(5)
            let pool = try DatabasePool(path: path, configuration: configuration)
            let applied = try pool.read { db in try migrator.appliedIdentifiers(db) }
            guard applied == Set(migrationNames) else { throw StoreError.unusable("schema") }
            return AmaiDatabase(existing: pool, directory: directory)
        } catch let error as StoreError {
            throw error
        } catch {
            throw StoreError.unusable(String(describing: type(of: error)))
        }
    }

    /// 用户是否已授权这个云端模型作为 Amai 的引擎处理数据（`authorizeCloudEngine`）。
    public func isCloudEngineAuthorized(_ name: String) async throws -> Bool {
        try await writer.read { db in
            try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM access_grant WHERE principal = ? AND scope = ?)",
                arguments: [AccessPrincipal.cloudEngine(name).identifier, AccessScope.engine.storageValue]
            ) ?? false
        }
    }

    /// 这些感知数据里还有未分类内容（块、应用、标题）的上下文。不经访问主体：只给按需分类流程用，结果不交给任何外部主体。
    package func unclassifiedContextIds(observations ids: [String]) async throws -> [Int64] {
        guard !ids.isEmpty else { return [] }
        let restriction = PrivacyBlockRestriction.observations(ids)
        return try await unclassifiedContextIds(
            observationFilter: "o.id IN (\(ids.map { _ in "?" }.joined(separator: ",")))", arguments: StatementArguments(ids),
            restriction: restriction
        )
    }

    /// 这些感知数据里**命中关键词**、还没有等级的块（按用户本人的视角，只给按需分类用，结果不交给外部主体）。
    ///
    /// 下游检索要求关键词命中一个它看得见的块（`searchObservations`），所以检索前先把这些块分好，结果才能交付；
    /// 按窗口限量分类时，命中的块常常不在前几十块里（2026-11-28 实测：每个窗口限 40 块时下游只拿到 27% 的结果）。
    /// 任意一个短语命中即可。`neighbors` 另外带上同一份内容里与命中的块标识相差不超过这么多的块（摘录以命中的行为中心向两边取），
    /// 已有等级的不重复。最多 `limit` 个，按块的标识排序。
    public func pendingBlocksMatching(_ keywords: String, inObservations ids: [String], neighbors: Int = 0, limit: Int) async throws -> [Int64] {
        guard !ids.isEmpty, limit > 0 else { return [] }
        let phrases = SearchTerms.queryPhrases(keywords)
        guard !phrases.isEmpty else { return [] }
        return try await writer.read { db in
            try Int64.fetchAll(
                db,
                sql: """
                    WITH candidate AS (
                        SELECT DISTINCT cb.content_id, b.id, b.privacy_level, b.privacy_basis FROM observation o
                        JOIN content_block cb ON cb.content_id IN (o.text_content_id, o.ax_content_id)
                        JOIN block b ON b.id = cb.block_id AND b.context_id = o.context_id
                        WHERE o.id IN (\(ids.map { _ in "?" }.joined(separator: ",")))
                    ), matched AS (
                        SELECT content_id, id FROM candidate WHERE id IN (SELECT rowid FROM block_fts WHERE block_fts MATCH ?)
                    )
                    SELECT DISTINCT b.id FROM candidate b
                    WHERE \(Self.blockPendingSQL)
                      AND EXISTS (SELECT 1 FROM matched m WHERE m.content_id = b.content_id AND ABS(m.id - b.id) <= ?)
                    ORDER BY b.id LIMIT ?
                    """,
                arguments: StatementArguments(ids) + [Self.matchExpression(phrases, match: .any), max(0, neighbors), limit]
            )
        }
    }

    /// 这些内容块所在、还有未分类内容（这些块本身，或上下文的应用、标题）的上下文：记忆生成 Agent 在概览里看到的摘录。
    package func unclassifiedContextIds(blocks ids: [Int64]) async throws -> [Int64] {
        guard !ids.isEmpty else { return [] }
        return try await unclassifiedContextIds(
            observationFilter: "o.context_id IN (SELECT context_id FROM block WHERE id IN (\(ids.map { _ in "?" }.joined(separator: ","))))",
            arguments: StatementArguments(ids), restriction: .blocks(ids)
        )
    }

    private func unclassifiedContextIds(observationFilter: String, arguments: StatementArguments, restriction: PrivacyBlockRestriction) async throws -> [Int64] {
        let (blockScope, blockArguments) = restriction.blockCondition()
        return try await writer.read { db in
            try Int64.fetchAll(
                db,
                sql: """
                    SELECT x.id FROM context x
                    WHERE x.id IN (SELECT o.context_id FROM observation o WHERE \(observationFilter))
                      AND (((x.app_level IS NULL AND (x.app_basis IS NULL OR x.app_basis != 'user') AND (x.app_name IS NOT NULL OR x.bundle_id IS NOT NULL))
                            OR (x.window_title IS NOT NULL AND x.title_level IS NULL AND (x.title_basis IS NULL OR x.title_basis != 'user')))
                           OR EXISTS (SELECT 1 FROM block b WHERE b.context_id = x.id AND \(Self.blockPendingSQL) AND \(blockScope)))
                    ORDER BY x.id
                    """,
                arguments: arguments + blockArguments
            )
        }
    }

    // MARK: - 记录

    package func recordPrivacyClassificationEvent(_ event: PrivacyClassificationEvent) async throws {
        try await writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO privacy_classification_event
                        (at, trigger, principal, classifier, contexts, requested, classified, joined, outcome, error, latency_ms, input_tokens, output_tokens,
                         cached_input_tokens)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    event.at.timeIntervalSince1970, event.trigger, event.principal, event.classifier, event.contexts, event.requested,
                    event.classified, event.joined, event.outcome.rawValue, event.error, event.latencyMilliseconds,
                    event.inputTokens, event.outputTokens, event.cachedInputTokens,
                ]
            )
        }
    }

    /// 按需分类的概况。`trigger` 的前缀（`downstream:` 之后的工具名）合并成一组。
    public func privacyClassificationStats(since: Date) async throws -> PrivacyClassificationStats {
        try await writer.read { db in
            let rows = try Row.fetchAll(
                db, sql: "SELECT * FROM privacy_classification_event WHERE at >= ? ORDER BY at", arguments: [since.timeIntervalSince1970]
            )
            var groups: [String: PrivacyClassificationStats.Group] = [:]
            var latencies: [String: [Int]] = [:]
            for row in rows {
                let trigger: String = row["trigger"]
                let key = trigger.hasPrefix("downstream:") ? "downstream" : trigger
                var group = groups[key] ?? .init(trigger: key)
                let outcome: String = row["outcome"]
                group.events += 1
                if outcome == "failed" { group.failed += 1 }
                if outcome == "partial" { group.partial += 1 }
                if outcome == "unauthorized" || outcome == "unavailable" { group.skipped += 1 }
                group.requested += row["requested"] as Int
                group.classified += row["classified"] as Int
                group.joined += row["joined"] as Int
                group.inputTokens += row["input_tokens"] as Int
                group.outputTokens += row["output_tokens"] as Int
                group.cachedInputTokens += row["cached_input_tokens"] as Int
                groups[key] = group
                latencies[key, default: []].append(row["latency_ms"])
            }
            for (key, values) in latencies {
                let sorted = values.sorted()
                groups[key]?.latencyP50 = sorted[(sorted.count - 1) / 2]
                groups[key]?.latencyP95 = sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))]
            }
            return PrivacyClassificationStats(groups: groups.values.sorted { $0.trigger < $1.trigger })
        }
    }
}

extension AmaiDatabase {
    /// 这个主体有没有某个范围的授权（不看等级）。下游 API 用它决定要不要为这次请求做按需分类：没有授权的请求反正会被拒绝。
    public func hasAccess(_ principal: AccessPrincipal, scope: AccessScope) async throws -> Bool {
        try await writer.read { db in try Self.visibilityIfGranted(for: principal, scope: scope, in: db) != nil }
    }
}

// MARK: - 派生数据（记忆、活动、笔记）的按需分类

/// 需要按需分类的一条派生数据。
public enum DerivedClassificationTarget: Sendable, Hashable {
    case memory(String)
    case activity(String)
    case note(String)

    public var key: String {
        switch self {
        case .memory(let id): "memory:\(id)"
        case .activity(let id): "activity:\(id)"
        case .note(let id): "note:\(id)"
        }
    }
}

/// 交给分类器的派生数据：正文与它所在的位置（分区 / 小节，或日期）。
public struct DerivedClassificationItem: Sendable, Equatable {
    public let target: DerivedClassificationTarget
    public let text: String
    /// 分组与上下文：同一组放进同一个"窗口"给模型看。
    public let context: String
}

extension AmaiDatabase {
    /// 这些派生数据里还没有分类的（等级为空、不是用户设定的）。不经访问主体：只给按需分类流程用。
    package func unclassifiedDerived(_ targets: [DerivedClassificationTarget]) async throws -> [DerivedClassificationItem] {
        guard !targets.isEmpty else { return [] }
        let pending = "privacy_level IS NULL AND (privacy_basis IS NULL OR privacy_basis != 'user')"
        return try await writer.read { db in
            var items: [DerivedClassificationItem] = []
            for target in targets {
                switch target {
                case .memory(let id):
                    if let row = try Row.fetchOne(db, sql: "SELECT text, category, section FROM memory WHERE id = ? AND \(pending)", arguments: [id]) {
                        let section: String? = row["section"]
                        items.append(.init(target: target, text: row["text"], context: "memory · \(row["category"] as String)" + (section.map { " / \($0)" } ?? "")))
                    }
                case .activity(let id):
                    if let row = try Row.fetchOne(db, sql: "SELECT title, summary, day FROM activity WHERE id = ? AND \(pending)", arguments: [id]) {
                        let title: String = row["title"], summary: String = row["summary"]
                        items.append(.init(target: target, text: summary.isEmpty ? title : "\(title)：\(summary)", context: "activity · \(row["day"] as String)"))
                    }
                case .note(let id):
                    if let row = try Row.fetchOne(db, sql: "SELECT body, scope FROM note WHERE id = ? AND \(pending)", arguments: [id]) {
                        items.append(.init(target: target, text: row["body"], context: "note · \(row["scope"] as String)"))
                    }
                }
            }
            return items
        }
    }

    /// 写回按需分类的结果。记忆与活动按模型声明的等级处理（`.inherited(floor:)`：只升不降、不低于关键证据、用户设定的不动）；
    /// 笔记没有证据，只在仍未分类、且不是用户设定时写入，依据是分类器（`auto:llm:<分类器>`）。返回写入的条数。
    package func applyDerivedClassification(_ levels: [DerivedClassificationTarget: PrivacyLevel], basis: PrivacyBasis) async throws -> Int {
        guard !levels.isEmpty else { return 0 }
        return try await writer.write { db in
            var written = 0
            for (target, level) in levels where PrivacyLevel.semanticLevels.contains(level.rawValue) {
                switch target {
                case .memory(let id), .activity(let id):
                    let ref: DerivedRef = if case .memory = target { .memory(id) } else { .activity(id) }
                    // 只处理仍未分类的行：已有等级的（用户、模型、规则）不由按需分类改动。
                    let unclassified = try Bool.fetchOne(
                        db, sql: "SELECT privacy_level IS NULL AND (privacy_basis IS NULL OR privacy_basis != 'user') FROM \(ref.kind) WHERE id = ?",
                        arguments: [id]
                    ) ?? false
                    guard unclassified else { continue }
                    _ = try Self.applyRewritePrivacy(.inherited(floor: PrivacyFloor(level: level)), to: ref, in: db)
                    if case .activity = target { try Self.propagatePrivacy(from: [.activity(id)], in: db) }
                    written += 1
                case .note(let id):
                    try db.execute(
                        sql: "UPDATE note SET privacy_level = ?, privacy_basis = ? WHERE id = ? AND privacy_level IS NULL AND (privacy_basis IS NULL OR privacy_basis != 'user')",
                        arguments: [level.rawValue, basis.storageValue, id]
                    )
                    written += db.changesCount
                }
            }
            return written
        }
    }
}
