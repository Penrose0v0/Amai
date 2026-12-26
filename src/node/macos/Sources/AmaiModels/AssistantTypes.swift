import AmaiCore
import Foundation

/// 回答所依据的一处记忆。由检索的实际结果记录，而不是靠模型自己在回答里引用。
public struct MemorySource: Sendable, Equatable, Hashable, Codable, Identifiable {
    public let category: MemoryCategory
    /// 记忆目录下的相对路径，例如 `work.md`、`daily/2026-11-10.md`。
    public let file: String
    public let section: String?
    /// 内容对应的日期（YYYY-MM-DD）。
    public let date: String?

    public var id: String { "\(file)#\(section ?? "")#\(date ?? "")" }

    public init(category: MemoryCategory, file: String, section: String? = nil, date: String? = nil) {
        self.category = category
        self.file = file
        self.section = section
        self.date = date
    }
}

/// 以前的内置助手留下的一条消息（`HubAssistantArchive`）。
public struct DisplayMessage: Sendable, Equatable, Identifiable {
    public enum Role: String, Sendable, Codable {
        case user
        case assistant
    }

    public let id: UUID
    public let role: Role
    public var text: String
    public var sources: [MemorySource]
    public let createdAt: Date

    public init(id: UUID = UUID(), role: Role, text: String, sources: [MemorySource] = [], createdAt: Date = Date()) {
        self.id = id
        self.role = role
        self.text = text
        self.sources = sources
        self.createdAt = createdAt
    }
}

/// 以前的内置助手的一段对话，在历史列表里的一行。
public struct SessionSummary: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let title: String
    public let updatedAt: Date

    public init(id: UUID, title: String, updatedAt: Date) {
        self.id = id
        self.title = title
        self.updatedAt = updatedAt
    }
}
