import AmaiCore
import Foundation
import GRDB

// 记忆管理界面与 JSON 导出需要、而现有读取接口没有的几个查询（refactor-plan P6）。
// 全部只读，只给用户本人（`AccessPrincipal.owner`）：它们跨越分区与日期，或者返回历史行，
// 按下游授权逐个范围过滤没有意义；其他主体一律得到 `StoreError.accessDenied`。

/// 一个内容块作为证据时的样子：块的文字与等级，以及最近一次出现在哪条感知数据里（界面据此跳转）。
public struct BlockEvidence: Sendable, Equatable {
    public let blockId: Int64
    public let text: String
    public let privacyLevel: PrivacyLevel?
    /// 引用这个块的感知数据里最近的一条；块已经没有任何感知数据引用时为 nil。
    public let observationId: String?
    public let wallTime: Date?
    public let appName: String?
    public let windowTitle: String?
}

extension AmaiDatabase {
    /// 一个内容块与它最近出现的那条感知数据。块不存在时返回 nil。只给用户本人。
    public func blockEvidence(id: Int64, as principal: AccessPrincipal) async throws -> BlockEvidence? {
        try Self.requireOwner(principal, scope: "block_evidence")
        return try await writer.read { db in
            guard let block = try Row.fetchOne(
                db, sql: "SELECT id, text, privacy_level FROM block WHERE id = ?", arguments: [id]
            ) else { return nil }
            let latest = try Row.fetchOne(
                db,
                sql: """
                    SELECT o.id, o.wall_time, x.app_name, x.window_title
                    FROM content_block cb
                    JOIN observation o ON o.text_content_id = cb.content_id OR o.ax_content_id = cb.content_id
                    JOIN context x ON x.id = o.context_id
                    WHERE cb.block_id = ?
                    ORDER BY o.wall_time DESC LIMIT 1
                    """,
                arguments: [id]
            )
            return BlockEvidence(
                blockId: block["id"], text: block["text"],
                privacyLevel: (block["privacy_level"] as Int?).flatMap(PrivacyLevel.init(rawValue:)),
                observationId: latest?["id"],
                wallTime: (latest?["wall_time"] as Double?).map(Date.init(timeIntervalSince1970:)),
                appName: latest?["app_name"], windowTitle: latest?["window_title"]
            )
        }
    }

    /// 此前被合并进 `id` 的那些记忆（`status = merged`）。删除 `id` 时它们会一并删除，界面在确认前列出数量。只给用户本人。
    public func memoriesMerged(into id: String, as principal: AccessPrincipal) async throws -> [MemoryRecord] {
        try Self.requireOwner(principal, scope: "memory_merged")
        return try await writer.read { db in
            try Row.fetchAll(
                db, sql: "SELECT * FROM memory WHERE merged_into = ? ORDER BY seq", arguments: [id]
            ).map(Self.memoryRecord)
        }
    }

    /// 全部范围的笔记（各分区与每一天），按范围、顺序。只给用户本人（用于导出）。
    public func allNotes(as principal: AccessPrincipal) async throws -> [NoteRecord] {
        try Self.requireOwner(principal, scope: "note")
        return try await writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM note ORDER BY scope, position, id").compactMap { row in
                guard let scope = NoteScope(storageValue: row["scope"]) else { return nil }
                return NoteRecord(
                    id: row["id"], scope: scope, body: String(decoding: row["body"] as Data, as: UTF8.self),
                    position: row["position"], origin: row["origin"],
                    privacyLevel: (row["privacy_level"] as Int?).flatMap(PrivacyLevel.init(rawValue:)),
                    privacyBasis: (row["privacy_basis"] as String?).flatMap(PrivacyBasis.init(storageValue:)),
                    createdAt: Date(timeIntervalSince1970: row["created_at"]),
                    updatedAt: Date(timeIntervalSince1970: row["updated_at"])
                )
            }
        }
    }

    /// 全部来源关联，按起点分组（关键证据在前）。只有标识、角色与状态，不含证据的内容。只给用户本人（用于导出）。
    public func allEvidenceLinks(as principal: AccessPrincipal) async throws -> [DerivedRef: [EvidenceLink]] {
        try Self.requireOwner(principal, scope: "link")
        return try await writer.read { db in
            var result: [DerivedRef: [EvidenceLink]] = [:]
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT from_kind, from_id, to_kind, to_id, role, state, created_by, created_at FROM link
                    ORDER BY from_kind, from_id, role = 'key' DESC, created_at, to_kind, to_id
                    """
            )
            for row in rows {
                let fromId: String = row["from_id"]
                let source: DerivedRef
                switch row["from_kind"] as String {
                case "memory": source = .memory(fromId)
                case "activity": source = .activity(fromId)
                default: continue
                }
                guard let target = EvidenceTarget(kind: row["to_kind"], storageId: row["to_id"]),
                      let role = LinkRole(rawValue: row["role"]), let state = LinkState(rawValue: row["state"])
                else { continue }
                result[source, default: []].append(EvidenceLink(
                    target: target, role: role, state: state, createdBy: row["created_by"],
                    createdAt: Date(timeIntervalSince1970: row["created_at"])
                ))
            }
            return result
        }
    }
}
