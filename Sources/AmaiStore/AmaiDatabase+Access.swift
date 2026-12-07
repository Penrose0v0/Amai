import AmaiCore
import Foundation
import GRDB

/// 一个主体在某个范围内能看到什么。由授权表算出，再变成查询条件。
enum Visibility: Equatable, Sendable {
    /// 用户本人：全部。
    case everything
    /// Amai 自己的引擎（本机或云端）：L4 之外的全部，包括尚未做 L0–L3 分类的内容。
    case engine
    /// 下游 Agent：已分类、且等级不超过 `level` 的内容。
    case downstream(level: Int)

    /// 加在 WHERE 里的条件；`column` 是等级列。
    func condition(_ column: String) -> (sql: String, arguments: StatementArguments) {
        switch self {
        case .everything:
            ("1", StatementArguments())
        case .engine:
            ("(\(column) IS NULL OR \(column) <= \(PrivacyLevel.maxEngineReadable.rawValue))", StatementArguments())
        case .downstream(let level):
            ("(\(column) IS NOT NULL AND \(column) <= ?)", [level])
        }
    }

    /// 同一条规则的内存版本，用于已经取出来的行（上下文字段、内容块）。
    func allows(_ level: Int?) -> Bool {
        switch self {
        case .everything: true
        case .engine: level.map { $0 <= PrivacyLevel.maxEngineReadable.rawValue } ?? true
        case .downstream(let ceiling): level.map { $0 <= ceiling } ?? false
        }
    }
}

extension AmaiDatabase {
    /// 访问规则（ADR-0015）：
    /// - 用户本人：全部可读；
    /// - Amai 自己的引擎：L4 之外的全部，包括尚未分类的内容。本机的不需要授权记录（内容不离开设备）；
    ///   云端的必须有用户选择它作为引擎时写下的授权记录；
    /// - 下游 Agent（外部 Agent 与内置助手）：必须有对应范围的授权记录；只读得到已分类的内容，上限默认不超过 L1，记录了额外授权时不超过 L2。
    static func visibility(for principal: AccessPrincipal, scope: AccessScope, in db: Database) throws -> Visibility {
        switch principal {
        case .owner:
            return .everything
        case .onDevice:
            return .engine
        case .cloudEngine:
            guard try grantRow(principal, .engine, in: db) != nil else {
                throw StoreError.accessDenied(principal: principal.identifier, scope: AccessScope.engine.storageValue)
            }
            return .engine
        case .external, .assistant:
            guard let grant = try grantRow(principal, scope, in: db) else {
                throw StoreError.accessDenied(principal: principal.identifier, scope: scope.storageValue)
            }
            // 上限在读取时再算一遍：即使授权表里的值被改大了，没有额外授权的下游 Agent 也不会超过 L1，任何情况下都不超过 L2。
            let confirmed: Bool = grant["sensitive_confirmed"]
            let ceiling = confirmed ? PrivacyLevel.maxDelegated.rawValue : PrivacyLevel.defaultExternalCeiling.rawValue
            return .downstream(level: min(grant["max_level"], ceiling))
        }
    }

    private static func grantRow(_ principal: AccessPrincipal, _ scope: AccessScope, in db: Database) throws -> Row? {
        try Row.fetchOne(
            db, sql: "SELECT max_level, sensitive_confirmed, allows_images FROM access_grant WHERE principal = ? AND scope = ?",
            arguments: [principal.identifier, scope.storageValue]
        )
    }

    /// 这个主体能不能取图像。图像外发需要独立的授权，默认关闭：云端引擎看它的引擎授权，下游 Agent 看感知数据范围的授权。
    static func imagesAllowed(for principal: AccessPrincipal, in db: Database) throws -> Bool {
        switch principal {
        case .owner, .onDevice:
            return true
        case .cloudEngine:
            return try grantRow(principal, .engine, in: db).map { $0["allows_images"] as Bool } ?? false
        case .external, .assistant:
            return try grantRow(principal, .observation, in: db).map { $0["allows_images"] as Bool } ?? false
        }
    }

    /// 用户选择一个云端模型作为 Amai 的记忆生成引擎（或助手）：记录这次授权。之后它可以处理 L4 之外的全部内容。
    /// - Parameter allowsImages: 是否允许把图像发给它。默认关闭。
    public func authorizeCloudEngine(_ name: String, allowsImages: Bool = false, now: Date = Date()) async throws {
        try await writeGrant(
            principal: .cloudEngine(name), scope: .engine, maxLevel: .maxEngineReadable, sensitiveConfirmed: false,
            allowsImages: allowsImages, now: now
        )
    }

    public func revokeCloudEngine(_ name: String) async throws {
        try await removeGrant(principal: .cloudEngine(name), scope: .engine)
    }

    /// 给一个**下游 Agent**（外部 Agent 或内置助手）设置某个范围的授权。
    /// - `sensitiveConfirmed`：授予 L2 时必须为 true（"L2 的外发需要额外授权"）。
    /// - `allowsImages`：图像外发，默认关闭。
    /// 用户本人与本机引擎不需要授权；云端引擎用 `authorizeCloudEngine`。
    public func setGrant(
        principal: AccessPrincipal, scope: AccessScope, maxLevel: PrivacyLevel,
        sensitiveConfirmed: Bool = false, allowsImages: Bool = false, now: Date = Date()
    ) async throws {
        guard principal.isDownstream else {
            throw StoreError.invalidGrant("grants are for downstream agents; \(principal.identifier) does not take one")
        }
        if scope == .engine {
            throw StoreError.invalidGrant("the engine scope is reserved for Amai's own cloud engine")
        }
        if maxLevel > PrivacyLevel.maxDelegated {
            throw StoreError.invalidGrant("level \(maxLevel.rawValue) is never open to downstream agents")
        }
        if maxLevel > PrivacyLevel.defaultExternalCeiling, !sensitiveConfirmed {
            throw StoreError.invalidGrant("granting level \(maxLevel.rawValue) to a downstream agent needs explicit confirmation")
        }
        try await writeGrant(
            principal: principal, scope: scope, maxLevel: maxLevel, sensitiveConfirmed: sensitiveConfirmed,
            allowsImages: allowsImages, now: now
        )
    }

    private func writeGrant(
        principal: AccessPrincipal, scope: AccessScope, maxLevel: PrivacyLevel, sensitiveConfirmed: Bool, allowsImages: Bool, now: Date
    ) async throws {
        try await writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO access_grant (principal, scope, max_level, sensitive_confirmed, allows_images, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(principal, scope) DO UPDATE SET
                        max_level = excluded.max_level, sensitive_confirmed = excluded.sensitive_confirmed,
                        allows_images = excluded.allows_images, updated_at = excluded.updated_at
                    """,
                arguments: [
                    principal.identifier, scope.storageValue, maxLevel.rawValue, sensitiveConfirmed, allowsImages,
                    now.timeIntervalSince1970,
                ]
            )
        }
    }

    public func removeGrant(principal: AccessPrincipal, scope: AccessScope) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "DELETE FROM access_grant WHERE principal = ? AND scope = ?",
                arguments: [principal.identifier, scope.storageValue]
            )
        }
    }

    public func grants() async throws -> [AccessGrant] {
        try await writer.read { db in
            try Row.fetchAll(
                db, sql: "SELECT principal, scope, max_level, sensitive_confirmed, allows_images FROM access_grant ORDER BY principal, scope"
            ).compactMap { row in
                guard let level = PrivacyLevel(rawValue: row["max_level"]) else { return nil }
                return AccessGrant(
                    principal: row["principal"], scope: row["scope"], maxLevel: level,
                    sensitiveConfirmed: row["sensitive_confirmed"], allowsImages: row["allows_images"]
                )
            }
        }
    }
}
