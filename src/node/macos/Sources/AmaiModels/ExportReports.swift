import Foundation

// Markdown / JSON 导出的结果（导出在 Hub 上做，界面显示这些报告）。

/// 一次导出的结果。只有路径与数量。
public struct ExportReport: Sendable, Equatable {
    public struct Conflict: Sendable, Equatable {
        public enum Reason: String, Sendable, Equatable {
            /// 文件在上一次导出之后被外部改过。
            case modifiedExternally
            /// 目标位置已有一个不是由导出生成的文件。
            case notCreatedByExport
            /// 目标位置的文件读不出来。
            case unreadable
        }

        /// 相对导出目录。
        public let path: String
        public let reason: Reason
        /// 这次本来要写入的内容放在这里（`.conflicts/` 下），供界面向用户展示两个版本的差别；读不出目标文件时为 nil。
        public let pending: URL?
    }

    public struct Replacement: Sendable, Equatable {
        public let path: String
        /// 被替换掉的用户版本另存在这里（`.conflicts/` 下），不会被之后的导出覆盖或删除。
        public let userCopy: URL
    }

    /// 新写入或内容有更新的文件。
    public var written: [String] = []
    /// 内容与目标文件已经一致。
    public var unchanged: [String] = []
    /// 没有覆盖的文件：用户的版本原样留在原处。调用方据此提示用户。
    public var conflicts: [Conflict] = []
    /// 用户同意替换的文件。
    public var replaced: [Replacement] = []
    /// 没能加上系统区块的文件：原文件里没有这个区块，而它的用户内容里有区块标记或没有合上的代码块，
    /// 在后面加一个区块会让整个文件被读成另一个样子（现有的写入代码之后会因此改到用户的内容）。
    /// 这些文件里只有用户内容，数据库里对应的记忆或活动没有写进去；用户改好文件里的标记之后才会写。
    public var suppressedBlocks: [String] = []
    public var memories = 0
    public var activities = 0
    public var notes = 0
    public var duration: TimeInterval = 0

    public init() {}
}

extension ExportReport {
    /// 导出目录里存放冲突文件（这次本来要写的版本、被替换掉的用户版本）的子目录。
    public static let conflictsDirectory = ".conflicts"

    public enum ExportError: Error, Equatable {
        /// 另存用户版本失败：没有替换原文件。
        case userCopyFailed(String)
    }
}

/// 一次 JSON 导出的结果：写到了哪里、各有多少条。
public struct JSONExportReport: Sendable, Equatable {
    public let file: URL
    public let memories: Int
    public let activities: Int
    public let notes: Int
    public let bytes: Int
}

// 导出报告的逐字段构造（`restored`）（`package`：只给本仓库的其他 target 用）。阶段 4 的读路径在 Client 上落盘 Host 渲染的导出，
// 报告沿用同一批类型交给不变的界面代码（host-client-architecture §8.7）。

extension ExportReport.Conflict {
    package static func restored(path: String, reason: Reason, pending: URL?) -> Self {
        Self(path: path, reason: reason, pending: pending)
    }
}

extension ExportReport.Replacement {
    package static func restored(path: String, userCopy: URL) -> Self {
        Self(path: path, userCopy: userCopy)
    }
}

extension JSONExportReport {
    package static func restored(file: URL, memories: Int, activities: Int, notes: Int, bytes: Int) -> Self {
        Self(file: file, memories: memories, activities: activities, notes: notes, bytes: bytes)
    }
}
