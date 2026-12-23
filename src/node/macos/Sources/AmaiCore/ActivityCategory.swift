import Foundation

/// 活动分类。初始集合，定稿前允许调整（docs/architecture.md §3）。
public enum ActivityCategory: String, Codable, Sendable, CaseIterable {
    case work
    case research
    case communication
    case reading
    case entertainment
    case idle
    case other
}
