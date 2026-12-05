import AmaiCore
import Foundation

// 人物（ADR-0016）：记忆系统里的一级对象。一个人有稳定的标识（UUID）、显示名称、别名与结构化属性；
// 关于这个人的事实仍然是长期记忆，经 `person_memory` 关联到人物——一条记忆可以关联多个人，任何分区的记忆都可以关联。

public enum PersonStatus: String, Sendable {
    case active
    /// 被并入另一份档案，`mergedInto` 指向保留的那份。行保留：撤销合并时原样恢复。
    case merged
}

/// 新建一份人物档案。
public struct PersonWrite: Sendable, Equatable {
    public var displayName: String
    public var aliases: [String]
    /// 结构化属性。键是小写的短词；推荐的键见 `PersonAttribute`，其余的键原样保存与显示。
    public var attributes: [String: String]
    /// Agent 只能用 `.inherited(floor:)` 声明 L0–L3（存储层再与来源证据的等级取高）；用户新建时可以直接给定。
    public var privacy: DerivedPrivacy

    public init(displayName: String, aliases: [String] = [], attributes: [String: String] = [:], privacy: DerivedPrivacy) {
        self.displayName = displayName
        self.aliases = aliases
        self.attributes = attributes
        self.privacy = privacy
    }
}

/// 对一份人物档案的修改。没有给出的字段保持不变。
///
/// 别名与属性各有两种给法：`aliases` / `attributes` 是修改后的完整内容（界面的编辑器用）；
/// `addAliases` / `mergeAttributes` 是增量（Agent 用：遇到新的称呼加一个别名、补一个属性，不必先读出再整份写回）。
/// 两种都给时先替换、再叠加增量。
public struct PersonChange: Sendable, Equatable {
    public var displayName: String?
    public var aliases: [String]?
    public var attributes: [String: String]?
    /// 在现有别名之后追加（已有的不重复）。
    public var addAliases: [String]
    /// 写入或覆盖这些键，其余的键不动；值为空表示去掉这个键。
    public var mergeAttributes: [String: String]
    /// 非用户的改写并入档案的下限（等级只升不降）；用户自己的修改不改变等级。
    public var floor: PrivacyFloor

    public init(
        displayName: String? = nil, aliases: [String]? = nil, attributes: [String: String]? = nil,
        addAliases: [String] = [], mergeAttributes: [String: String] = [:], floor: PrivacyFloor = .none
    ) {
        self.displayName = displayName
        self.aliases = aliases
        self.attributes = attributes
        self.addAliases = addAliases
        self.mergeAttributes = mergeAttributes
        self.floor = floor
    }
}

/// 推荐的属性键。界面按这个顺序显示，并给出各语言的名称；其他键排在后面、原样显示。
public enum PersonAttribute {
    /// 与用户的关系（"导师""同事""妹妹"）。
    public static let relationship = "relationship"
    public static let organization = "organization"
    public static let role = "role"
    public static let location = "location"
    public static let contact = "contact"
    public static let note = "note"

    public static let recommended = [relationship, organization, role, location, contact, note]
}

public struct PersonRecord: Sendable, Equatable, Identifiable {
    /// 稳定标识（UUID）。创建时生成，之后不变；被并入另一份档案之后仍然可以用它查到保留的那份。
    public let id: String
    public let displayName: String
    /// 别名，不含显示名称。并入这份档案的旧档案的名称与别名也在这里。
    public let aliases: [String]
    /// 结构化属性。并入的旧档案里有而这份没有的键也在这里。
    public let attributes: [String: String]
    public let status: PersonStatus
    public let mergedInto: String?
    /// 并入这份档案的旧档案的标识。
    public let mergedIds: [String]
    public let origin: String
    public let userEditedAt: Date?
    public let privacyLevel: PrivacyLevel?
    public let privacyBasis: PrivacyBasis?
    public let createdAt: Date
    public let updatedAt: Date

    /// 受用户修改保护：非用户的写入不能改写或删除这份档案（仍可以给它关联记忆、补充来源）。
    public var isUserProtected: Bool {
        origin == WriteAuthor.user.storageValue || userEditedAt != nil
    }

    /// 显示名称与全部别名。
    public var names: [String] { [displayName] + aliases }
}

/// 一次修改**之前**的档案。`changedBy` 与 `changedAt` 是把它替换掉的那次修改。
public struct PersonRevision: Sendable, Equatable {
    public let personId: String
    public let displayName: String
    public let aliases: [String]
    public let attributes: [String: String]
    public let changedBy: String
    public let changedAt: Date
}

public struct PersonQuery: Sendable, Equatable {
    /// 名称、别名或属性里的词；nil 表示列出全部，最近有变化的在前。
    public var keywords: String?
    public var match: ObservationQuery.Match = .all
    public var limit = 50
    public var offset = 0

    public init() {}
}

/// 人物列表里的一行：档案加上关联记忆的概况（只数访问主体看得到的有效记忆）。
public struct PersonOverview: Sendable, Equatable, Identifiable {
    public let person: PersonRecord
    public let memoryCount: Int
    /// 关联的记忆里最近一次变化的时间；没有关联记忆时为 nil。
    public let lastMemoryAt: Date?

    public var id: String { person.id }

    public init(person: PersonRecord, memoryCount: Int, lastMemoryAt: Date?) {
        self.person = person
        self.memoryCount = memoryCount
        self.lastMemoryAt = lastMemoryAt
    }
}

/// 关联一条记忆的结果。
public enum PersonLinkOutcome: Sendable, Equatable {
    case linked
    case alreadyLinked
}

public enum PersonMergeStatus: String, Sendable, CaseIterable {
    /// Agent 提出、等用户确认。
    case proposed
    /// 已合并（用户确认或用户自己发起）。
    case merged
    /// 用户否决了这条建议：这两份档案是不同的人，之后不再提出。
    case rejected
    /// 合并之后被用户撤销：同样视为"不同的人"。
    case undone
}

/// 一条合并建议或合并记录。
public struct PersonMergeRecord: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let keptId: String
    public let mergedId: String
    public let status: PersonMergeStatus
    public let proposedBy: String
    /// 提出的理由（Agent 写的一句话）。是内容：只有用户本人读得到。
    public let reason: String?
    public let createdAt: Date
    public let resolvedAt: Date?
}

/// 名称的比较。只用来**提示可能是同一个人**（新建时列出同名的已有档案、让写入方明确表态），
/// 以及记住用户删除过的名称；从不据此自动合并或关联——同名不等于同一个人。
public enum PersonName {
    /// 比较用的键：兼容分解、不分大小写、去掉全部空白。
    public static func key(_ name: String) -> String {
        String(
            name.precomposedStringWithCompatibilityMapping.lowercased()
                .unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
                .map(Character.init)
        )
    }

    /// 清理一个名称：去掉首尾空白，把中间连续的空白并成一个空格。
    public static func clean(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// 清理一组别名：去掉空的、与显示名称相同的、彼此重复的（按 `key` 比较），保持顺序。
    public static func cleanAliases(_ aliases: [String], displayName: String) -> [String] {
        var seen: Set<String> = [key(displayName)]
        return aliases.map(clean).filter { !$0.isEmpty && seen.insert(key($0)).inserted }
    }
}
