import AmaiCore
import Foundation

/// v0.3 升级留下的旧数据与备份所在的目录（`UpgradeRemnants`）。记忆目录属于用户（可在配置里改），其余在应用的数据目录下。
public struct UpgradePaths: Sendable, Equatable {
    /// `~/Library/Application Support/Amai`：升级备份、迁移日志在这里。
    public var support: URL
    public var memory: URL
    /// 旧架构的抽取结果（`extracted/<日期>/segments.json`）。
    public var extracted: URL
    /// 主数据库所在目录。
    public var store: URL
    public var config: URL

    public init(support: URL, memory: URL, extracted: URL, store: URL, config: URL) {
        self.support = support
        self.memory = memory
        self.extracted = extracted
        self.store = store
        self.config = config
    }

    public init(paths: AmaiPaths, memory: URL) {
        self.init(support: paths.root, memory: memory, extracted: paths.extracted, store: paths.store, config: paths.config)
    }
}
