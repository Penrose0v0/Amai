import AmaiCore
import AmaiModels
import Foundation

/// `config.json` 中的 `mcp` 配置（ADR-0008）。默认关闭；启用后只开放综合、工作、目标，
/// daily（时间线）、健康、财务要用户自己加入 `categories`。
public struct MCPConfiguration: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var categories: [MemoryCategory]

    public static let defaultCategories: [MemoryCategory] = [.general, .work, .goals]
    public static let `default` = MCPConfiguration(enabled: false, categories: defaultCategories)

    public init(enabled: Bool, categories: [MemoryCategory]) {
        self.enabled = enabled
        self.categories = categories
    }

    private enum CodingKeys: String, CodingKey { case enabled, categories }

    /// 缺字段补默认值；不认识的分区名忽略，不让一处拼写错误导致整个配置失效。
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        let names = try c.decodeIfPresent([String].self, forKey: .categories)
        categories = names.map { $0.compactMap(MemoryCategory.init(rawValue:)) } ?? Self.defaultCategories
    }
}
