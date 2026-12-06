import AmaiCore
import AmaiMemory
import AmaiStore
import Foundation

/// 升级涉及的目录。记忆目录属于用户（可在配置里改），其余在应用的数据目录下。
public struct UpgradePaths: Sendable, Equatable {
    /// `~/Library/Application Support/Amai`：备份、迁移日志都放在这里。
    public var support: URL
    public var memory: URL
    /// 旧架构的抽取结果（`extracted/<日期>/segments.json`）。迁移只读它。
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

    public var databaseFile: URL { store.appendingPathComponent(AmaiDatabase.databaseFileName) }
}

/// 旧架构（v0.2.1 及更早）留下的、需要迁入主数据库的数据。只有数量，不含任何内容。
public struct LegacyData: Sendable, Equatable {
    /// 记忆目录里的 Markdown 文件数（不含 `.archive/` 等隐藏目录）。
    public var memoryFiles: Int
    /// `extracted/` 下有片段文件的日期数。
    public var extractedDays: Int

    public init(memoryFiles: Int = 0, extractedDays: Int = 0) {
        self.memoryFiles = memoryFiles
        self.extractedDays = extractedDays
    }

    public var isEmpty: Bool { memoryFiles == 0 && extractedDays == 0 }

    /// 只列目录、不读文件内容。目录不存在视为没有。
    public static func scan(memory: URL, extracted: URL) -> LegacyData {
        let fm = FileManager.default
        var files = 0
        // 记忆目录本身可以是一个符号链接（比如指到同步盘里）：按 URL 枚举不会跟过去，会把它看成空的。
        let memory = memory.resolvingSymlinksInPath()
        if let enumerator = fm.enumerator(at: memory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for case let url as URL in enumerator where url.pathExtension == "md" {
                if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { files += 1 }
            }
        }
        var days = 0
        for day in (try? fm.contentsOfDirectory(at: extracted, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        where fm.fileExists(atPath: day.appendingPathComponent("segments.json").path) {
            days += 1
        }
        return LegacyData(memoryFiles: files, extractedDays: days)
    }
}

/// 启动时这份安装处在哪种状态（v0.3.0 起只有新架构，旧数据经应用内迁移进入主数据库）。
///
/// 判定只看两件事：主数据库里"数据库是记忆的真相"的标记，和磁盘上有没有旧架构的数据。
/// 被中断的迁移由 `UpgradeMigration` 在判定之前先恢复，所以这里不需要知道迁移日志。
public enum InstallationState: Sendable, Equatable {
    /// 没有标记，也没有旧数据：全新安装。建库后直接写标记。
    case fresh
    /// 没有标记，但有旧的 Markdown 记忆或抽取结果：需要先迁移。迁移完成之前不记录、不生成记忆。
    case needsMigration(LegacyData)
    /// 标记已写：已经在新架构上。
    case current(since: Date)
    /// 主数据库文件存在但打不开。不当作全新安装，也不在它上面迁移：原文件原样保留，交给用户处理。
    case databaseUnusable

    /// - Parameters:
    ///   - databaseExists: 主数据库文件是否存在。
    ///   - marker: 数据库能打开时读到的标记；打不开或不存在时为 nil。
    ///   - databaseOpened: 数据库是否成功打开（不存在时传 false）。
    public static func resolve(databaseExists: Bool, databaseOpened: Bool, marker: Date?, legacy: LegacyData) -> InstallationState {
        if databaseExists, !databaseOpened { return .databaseUnusable }
        if let marker { return .current(since: marker) }
        return legacy.isEmpty ? .fresh : .needsMigration(legacy)
    }

    /// 读磁盘判定。数据库文件存在时会打开它（与应用正常启动时一样执行 schema 迁移）；不存在时不创建。
    /// 返回打开的数据库，调用方接着用，避免再开一次。
    public static func detect(_ paths: UpgradePaths) -> (state: InstallationState, database: AmaiDatabase?) {
        let exists = FileManager.default.fileExists(atPath: paths.databaseFile.path)
        let database = exists ? try? AmaiDatabase(directory: paths.store) : nil
        // 标记读不出来与打不开同样处理：不能把一个读不了的库当成"还没切换"再迁移一遍。
        var readable = database != nil
        var marker: Date?
        if let database {
            do { marker = try database.memoryTruthSwitchedAt() } catch { readable = false }
        }
        let state = resolve(
            databaseExists: exists, databaseOpened: readable, marker: marker,
            legacy: LegacyData.scan(memory: paths.memory, extracted: paths.extracted)
        )
        return (state, readable ? database : nil)
    }
}
