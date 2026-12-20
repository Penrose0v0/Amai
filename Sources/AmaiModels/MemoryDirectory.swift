import AmaiCore
import Foundation

/// 记忆分区（Memory Schema v1，ADR-0006）。每个主要分区对应记忆根目录下的一个 Markdown 文件，
/// `daily` 对应 `daily/` 目录。分区也是今后向外部 Agent 授权读取的单位。
public enum MemoryCategory: String, Sendable, CaseIterable, Codable {
    case general
    case work
    case health
    case finance
    case goals
    /// 按人物组织的社交记忆（ADR-0016）。v0.2.x 的 Markdown 布局里没有这个分区，所以不在 `documents` 里；
    /// 主数据库与 0.3.0 的 Markdown 导出（`social.md`）里有。
    case social
    case daily

    /// v0.2.x 记忆目录里的单文件分区（不含 daily），按 Browser 侧栏顺序。升级迁移与旧版 Markdown 读取用它，不含 social。
    public static let documents: [MemoryCategory] = [.general, .work, .health, .finance, .goals]

    /// 单文件分区的相对路径；daily 为 nil。
    public var file: String? {
        self == .daily ? nil : "\(rawValue).md"
    }

    /// 界面与提示中给用户看的名称（简体中文）。文件标题等 Markdown 内容不受影响。
    public var localizedName: String {
        switch self {
        case .general: String(localized: "综合")
        case .work: String(localized: "工作")
        case .health: String(localized: "健康")
        case .finance: String(localized: "财务")
        case .goals: String(localized: "目标")
        case .social: String(localized: "社交")
        case .daily: String(localized: "每日记录")
        }
    }

    /// Markdown 文件标题与内部标识（不直接显示在界面上）。
    public var displayName: String {
        switch self {
        case .general: "General"
        case .work: "Work"
        case .health: "Health"
        case .finance: "Finance"
        case .goals: "Goals"
        case .social: "Social"
        case .daily: "Daily"
        }
    }

    /// 相对路径所属的分区；用户自建的其他文件不属于任何分区。
    public init?(file: String) {
        if file.hasPrefix(MemoryDirectory.dailyDirectory + "/") {
            self = .daily
            return
        }
        // 检索索引按文件路径标分区：导出的 `social.md` 也要认得（`documents` 不含 social）。
        guard let c = MemoryCategory.allCases.first(where: { $0.file == file }) else { return nil }
        self = c
    }
}

/// 记忆目录布局（docs/memory.md §2）。所有路径相对记忆根目录。
public enum MemoryDirectory {
    public static let dailyDirectory = "daily"
    /// 迁移归档等内部文件放在隐藏目录，不参与索引与整理，但保留在磁盘上供恢复。
    public static let archiveDirectory = ".archive"

    public static let directories: [String] = [dailyDirectory]

    /// `daily/YYYY-MM-DD.md`，按给定时区取日期。
    public static func dailyFile(for date: Date, timeZone: TimeZone) -> String {
        "\(dailyDirectory)/\(dayName(for: date, timeZone: timeZone)).md"
    }

    public static func dayName(for date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// `daily/YYYY-MM-DD.md` → 当天 00:00（给定时区）。不是 daily 文件时返回 nil。
    public static func day(ofDailyFile path: String, timeZone: TimeZone) -> Date? {
        guard path.hasPrefix(dailyDirectory + "/"), path.hasSuffix(".md") else { return nil }
        let name = String(path.dropFirst(dailyDirectory.count + 1).dropLast(3))
        let parts = name.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// 默认记忆根目录（2026-10-20 用户确认）：`~/.amai/memory`，可在配置中修改。开发变体是 `~/.amai-dev/memory`（`AmaiInstance`）。
    /// iOS 没有用户主目录，记忆放在 App 自己的 Application Support 里（与其他设备上的记忆相互独立）。
    public static var defaultRootURL: URL {
        #if os(macOS)
        URL(fileURLWithPath: (AmaiInstance.current.defaultMemoryRootPath as NSString).expandingTildeInPath, isDirectory: true)
        #else
        URL.applicationSupportDirectory.appendingPathComponent("Amai/memory", isDirectory: true)
        #endif
    }

    /// 创建目录结构，不创建任何文件。文件在首次需要写入时才生成。
    public static func ensureDirectories(at root: URL) throws {
        for dir in directories {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(dir, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
    }
}

/// 记忆层配置，保存在 `config.json` 的 `memory` 字段。
public struct MemoryConfiguration: Codable, Sendable, Equatable {
    /// 记忆根目录，支持 `~` 开头。
    public var root: String
    /// 记忆语言：之后新写入或修改的记忆内容使用的语言。
    public var language: MemoryLanguage {
        didSet { languageIsExplicit = true }
    }
    /// 配置中是否已有记忆语言。没有时（首次启动）由 App 按系统语言设定一次初始值。不写入配置文件。
    public private(set) var languageIsExplicit: Bool

    /// 正式安装是 `~/.amai/memory`，开发变体是 `~/.amai-dev/memory`（`AmaiInstance.defaultMemoryRootPath`）。
    public static let `default` = MemoryConfiguration(root: AmaiInstance.current.defaultMemoryRootPath)

    public init(root: String, language: MemoryLanguage? = nil) {
        self.root = root
        self.language = language ?? .default
        self.languageIsExplicit = language != nil
    }

    public var rootURL: URL {
        let expanded = (root as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded, isDirectory: true)
    }

    public enum ValidationError: Error, Equatable {
        case emptyRoot
        case relativeRoot(String)
    }

    public func validate() throws {
        let trimmed = root.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw ValidationError.emptyRoot }
        guard trimmed.hasPrefix("/") || trimmed.hasPrefix("~") else { throw ValidationError.relativeRoot(trimmed) }
    }

    private enum CodingKeys: String, CodingKey { case root, language }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        root = try c.decodeIfPresent(String.self, forKey: .root) ?? Self.default.root
        let stored = try? c.decodeIfPresent(MemoryLanguage.self, forKey: .language)
        language = stored ?? .default
        languageIsExplicit = stored != nil
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(root, forKey: .root)
        try c.encode(language, forKey: .language)
    }

    public static func == (a: MemoryConfiguration, b: MemoryConfiguration) -> Bool {
        a.root == b.root && a.language == b.language
    }
}
