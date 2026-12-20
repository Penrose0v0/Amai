import AmaiCore
import Foundation

// 原来定义在 Swift 主数据库（AmaiStore）里、界面与 Hub 协议客户端仍在用的几项。主数据库归 Hub 之后只剩这些类型。

public enum StoreError: Error, Equatable, Sendable {
    /// 数据库打不开或迁移失败。原文件原样保留，不删除重建：这里是不可重建的主数据。
    case unusable(String)
    /// 外部主体没有授权记录。
    case accessDenied(principal: String, scope: String)
    /// 授权超出允许的范围（例如把 L3 / L4 授予下游 Agent、未经额外确认把 L2 授予下游 Agent、给用户本人设授权）。
    case invalidGrant(String)
    /// 用户删除之后，被删内容在日志文件里的残留没能清掉（有别的连接一直在读）。数据行已经删除，但删除不算完成。
    case residueNotCleared
    /// 用户修改保护：这条活动或记忆由用户创建、修改或确认过，非用户的写入不能改写、撤下、删除或合并它。
    /// `reason` 只含标识与原因，可以原样回给模型。
    case userProtected(id: String, reason: String)
    /// 要修改的记录不存在。
    case notFound(kind: String, id: String)
    /// 来源关联指向的活动、感知数据或内容块不存在（可能已被删除）。
    case linkTargetMissing(kind: String, id: String)
    /// 写入不合法：不允许的关联方向、未知的分区、空的文字、与另一条有效记忆重复等。说明里只有字段名与标识，没有内容。
    case invalidWrite(String)
}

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

/// 窗口元数据里带等级的字段。
public enum ContextField: String, Sendable {
    case app, title
}

extension MemoryCategory {
    /// 长期记忆的分区（不含 daily），按授权与界面列出的顺序。与 Hub 的 `domain` 里的列表相同。
    public static let topicNames = ["general", "work", "goals", "social", "health", "finance"]
}
