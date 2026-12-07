import AmaiCore
import Foundation
import GRDB

/// 内置助手的访问授权（设置 → 助手）：每个范围一个等级上限，没有上限就是禁止访问（2026-12-07 用户决定，取代按分区勾选）。
///
/// 与外部 Agent 是同一套机制：设置保存在 `config.json`，启动与保存时写进授权表（`syncAssistantGrants`），
/// 读取时由存储层按主体 `assistant` 执行——未分类、L3、L4 的内容读不到，上限最高 L2。
/// 这里只规定助手可以授权的范围与上限，不改变记忆生成引擎的权限。
public struct AssistantAccess: Sendable, Equatable {
    /// 助手可以授权的范围：六个记忆主题、活动记录（时间线与每日总结）、屏幕历史（感知数据）。
    public static let scopes: [AccessScope] = AmaiDatabase.memoryCategories.map { .memory($0) } + [.activity, .observation]
    /// 可以选的上限：L0、L1、L2（L2 要在界面上确认）。
    public static let selectableLevels: [PrivacyLevel] = [.shareable, .personal, .sensitive]

    public private(set) var ceilings: [AccessScope: PrivacyLevel]

    public init(_ ceilings: [AccessScope: PrivacyLevel] = [:]) {
        self.ceilings = [:]
        for (scope, level) in ceilings { set(scope, level) }
    }

    /// 新安装的默认值：综合、工作、目标、活动记录、屏幕历史开放到 L1；社交、健康、财务禁止访问。
    public static let `default` = AssistantAccess([
        .memory("general"): .personal, .memory("work"): .personal, .memory("goals"): .personal,
        .activity: .personal, .observation: .personal,
    ])

    /// 从旧版的分区勾选迁移（`assistant.memoryCategories`）：勾选的分区开放到 L1，`daily` 对应活动记录；
    /// 旧版助手总能检索屏幕历史，屏幕历史开放到 L1。不勾的分区禁止访问。
    ///
    /// 不会扩大可读范围：旧版助手读的是 L4 以外的全部（包括未分类与 L3）；新的上限最多 L1，L2 要用户自己在设置里确认。
    /// 一个分区都没勾（或勾的都不认识）时，旧版助手整个不检索、连屏幕历史也不读，迁移后同样什么都不开放。
    public static func migrating(legacyCategories: [String]) -> AssistantAccess {
        var access = AssistantAccess()
        for name in legacyCategories {
            if name == "daily" {
                access.set(.activity, .personal)
            } else if AmaiDatabase.memoryCategories.contains(name) {
                access.set(.memory(name), .personal)
            }
        }
        if !access.ceilings.isEmpty { access.set(.observation, .personal) }
        return access
    }

    public func ceiling(_ scope: AccessScope) -> PrivacyLevel? { ceilings[scope] }

    /// 设一个范围的上限；nil 表示禁止访问。不是助手的范围忽略；高于 L2 的按 L2。
    public mutating func set(_ scope: AccessScope, _ level: PrivacyLevel?) {
        guard Self.scopes.contains(scope) else { return }
        ceilings[scope] = level.map { min($0, PrivacyLevel.maxDelegated) }
    }

    /// 有授权的记忆主题（按 `AmaiDatabase.memoryCategories` 的顺序）。
    public var memoryCategories: [String] {
        AmaiDatabase.memoryCategories.filter { ceilings[.memory($0)] != nil }
    }

    public var grantsActivity: Bool { ceilings[.activity] != nil }

    /// 是否有任何范围开放到了 L2。
    public var grantsSensitive: Bool { ceilings.values.contains { $0 > PrivacyLevel.defaultExternalCeiling } }

    /// 与 `other` 相比，是否有范围新开放或上限变高（云端助手要据此重新确认发送范围）。
    public func widens(from other: AssistantAccess) -> Bool {
        ceilings.contains { scope, level in other.ceilings[scope].map { level > $0 } ?? true }
    }
}

extension AssistantAccess: Codable {
    /// 保存为 `{"memory:work": 1, "activity": 1, …}`：没有出现的范围禁止访问。不认识的范围与等级忽略。
    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode([String: Int].self)
        var access = AssistantAccess()
        for (key, value) in raw {
            guard let scope = AccessScope(storageValue: key), let level = PrivacyLevel(rawValue: value) else { continue }
            access.set(scope, level)
        }
        self = access
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(Dictionary(uniqueKeysWithValues: ceilings.map { ($0.key.storageValue, $0.value.rawValue) }))
    }
}

extension AmaiDatabase {
    /// 让授权表里助手（主体 `assistant`）的授权与设置一致：设置里没有的范围撤销，其余按上限写入。
    /// L2 记为已确认：界面在保存 L2 之前单独确认过（`config.json` 由用户本人修改时同样视为确认）。图像不授权。
    /// 在一个事务里完成，不会出现"撤销了一半"的中间状态。
    public func syncAssistantGrants(_ access: AssistantAccess, now: Date = Date()) async throws {
        let principal = AccessPrincipal.assistant.identifier
        try await writer.write { db in
            let wanted = Set(access.ceilings.keys.map(\.storageValue))
            let existing = try String.fetchAll(db, sql: "SELECT scope FROM access_grant WHERE principal = ?", arguments: [principal])
            for scope in existing where !wanted.contains(scope) {
                try db.execute(sql: "DELETE FROM access_grant WHERE principal = ? AND scope = ?", arguments: [principal, scope])
            }
            for (scope, level) in access.ceilings {
                try db.execute(
                    sql: """
                        INSERT INTO access_grant (principal, scope, max_level, sensitive_confirmed, allows_images, updated_at)
                        VALUES (?, ?, ?, ?, 0, ?)
                        ON CONFLICT(principal, scope) DO UPDATE SET
                            max_level = excluded.max_level, sensitive_confirmed = excluded.sensitive_confirmed,
                            allows_images = 0, updated_at = excluded.updated_at
                        WHERE max_level != excluded.max_level OR sensitive_confirmed != excluded.sensitive_confirmed OR allows_images != 0
                        """,
                    arguments: [principal, scope.storageValue, level.rawValue, level > PrivacyLevel.defaultExternalCeiling, now.timeIntervalSince1970]
                )
            }
        }
    }
}
