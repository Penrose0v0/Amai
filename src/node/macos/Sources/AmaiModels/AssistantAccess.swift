import AmaiCore
import Foundation

/// 助手（Amai Agent，ADR-0030）的访问授权（设置 → 助手）：每个范围一个等级上限，没有上限就是禁止访问（2026-12-07 用户决定，取代按分区勾选）。
///
/// 对 Hub 来说它是一个外部 Agent：设置就是 Hub 授权表里 `principal` 的授权，几台设备上的 App 读写的是同一份（ADR-0026）；
/// 读取时由存储层执行——未分类、L3、L4 的内容读不到，上限最高 L2。
/// 这里只规定助手可以授权的范围与上限，不改变记忆生成引擎的权限。
public struct AssistantAccess: Sendable, Equatable {
    /// 助手作为 MCP 客户端的名称，与它在授权表里的主体。
    public static let client = "amai-agent"
    public static let principal = AccessPrincipal.external("mcp:\(client)")

    /// 助手可以授权的范围：六个记忆主题、活动记录（时间线与每日总结）、屏幕历史（感知数据）。
    public static let scopes: [AccessScope] = MemoryCategory.topicNames.map { .memory($0) } + [.activity, .observation]
    /// 可以选的上限：L0、L1、L2（L2 要在界面上确认）。
    public static let selectableLevels: [PrivacyLevel] = [.shareable, .personal, .sensitive]

    public private(set) var ceilings: [AccessScope: PrivacyLevel]

    public init(_ ceilings: [AccessScope: PrivacyLevel] = [:]) {
        self.ceilings = [:]
        for (scope, level) in ceilings { set(scope, level) }
    }

    /// 还没有授权过时建议的一份（保存之前要用户确认）：综合、工作、目标、活动记录、屏幕历史开放到 L1；社交、健康、财务禁止访问。
    public static let `default` = AssistantAccess([
        .memory("general"): .personal, .memory("work"): .personal, .memory("goals"): .personal,
        .activity: .personal, .observation: .personal,
    ])

    public func ceiling(_ scope: AccessScope) -> PrivacyLevel? { ceilings[scope] }

    /// 设一个范围的上限；nil 表示禁止访问。不是助手的范围忽略；高于 L2 的按 L2。
    public mutating func set(_ scope: AccessScope, _ level: PrivacyLevel?) {
        guard Self.scopes.contains(scope) else { return }
        ceilings[scope] = level.map { min($0, PrivacyLevel.maxDelegated) }
    }

    /// 与 `other` 相比，是否有范围新开放或上限变高（界面据此先确认）。
    public func widens(from other: AssistantAccess) -> Bool {
        ceilings.contains { scope, level in other.ceilings[scope].map { level > $0 } ?? true }
    }
}
