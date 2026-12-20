// 不整体引入 AmaiCore：它有一个名为 `Observation` 的类型，会挡住 `@Observable` 宏展开时用到的 Observation 模块。
import enum AmaiCore.PrivacyLevel
import AmaiModels
import Foundation

// 人物（ADR-0016）在界面上的状态：人物列表、人物页、合并建议、档案的草稿与各种确认。
// 这里只有数据的形状与不依赖存储的整理；读写在 `MemoryPageModel+People.swift`。
//
// 界面不推断任何关系：谁关联了哪条记忆、两份档案是不是同一个人，都只看存储层返回的内容，
// 不拿名字去比对文字——同名不等于同一个人，同一个人也可能有好几种称呼。

/// 一条待确认的合并建议，连同它说的两份档案（都还有效时才会出现在界面上）。
public struct PersonMergeSuggestion: Sendable, Equatable, Identifiable {
    public let merge: PersonMergeRecord
    /// 建议里保留的那份。用户确认时可以改成保留另一份。
    public let kept: PersonRecord
    public let merged: PersonRecord

    public var id: Int64 { merge.id }
}

/// 一次已经完成的合并：被并入的旧档案当时的名称（读不出来时为 nil）。
public struct PersonMergeEntry: Sendable, Equatable, Identifiable {
    public let merge: PersonMergeRecord
    public let name: String?

    public var id: Int64 { merge.id }
}

/// 人物页的全部内容。
public struct PersonPage: Sendable, Equatable {
    public let person: PersonRecord
    /// 关联的记忆（任何分类，有效的与已撤下的），新的在前。
    public let memories: [MemoryRecord]
    /// 档案本身（名称、别名、属性）的来源证据。每条记忆另有自己的证据。
    public let evidence: [EvidenceItem]
    /// 每次修改之前的样子，从旧到新。
    public let revisions: [PersonRevision]
    /// 并入这份档案的旧档案，新的在前。
    public let merges: [PersonMergeEntry]
}

public enum PersonPagePhase: Sendable, Equatable {
    case none, loading
    case loaded(PersonPage)
}

/// 等用户确认的一件事。每一种都有自己的说明（`PersonPromptText`）。
public enum PersonPrompt: Sendable, Equatable {
    /// 确认一条合并建议。
    case merge(PersonMergeSuggestion)
    case undoMerge(PersonMergeEntry, person: PersonRecord)
    /// 解除一条记忆与一个人的关联。
    case unlink(person: PersonRecord, memory: MemoryRecord)
    case delete(PersonRecord, memoryCount: Int)
    /// 让模型从已有的记忆里识别人物；`count` 是还没有关联人物的社交记忆数。
    case identify(count: Int)
}

/// "识别人物"的进度。
public enum PersonIdentification: Sendable, Equatable {
    case idle, running
    /// 做完了：一句结果（关联了多少条，或者没有找到）。留在原处，直到离开社交分类或再做一次。
    case finished(String)
    /// 没有完成；说明是 App 给的、已经本地化的一句话。
    case failed(String)
}

/// 新建或编辑一份人物档案时的草稿。
public struct PersonEditor: Sendable, Equatable {
    public enum Mode: Sendable, Equatable {
        /// `linking`：新建之后顺手关联的那条记忆（从记忆详情里新建时）。
        case create(linking: String?)
        case edit(id: String)
    }

    public struct Alias: Sendable, Equatable, Identifiable {
        public let id: UUID
        public var text: String

        public init(id: UUID = UUID(), text: String = "") {
            self.id = id
            self.text = text
        }
    }

    public let mode: Mode
    public var name: String
    public var aliases: [Alias]
    /// 推荐的几项（关系、机构、职务、所在地、联系方式、备注），按 `PersonAttribute.recommended` 的键。
    public var recommended: [String: String]
    /// 其余自己起名的项。
    public var custom: [MemoryEditor.Field]
    /// 只在新建时使用：用户自己选的等级，默认 L1。已有档案的等级在人物页上单独调整。
    public var level: PrivacyLevel
    public internal(set) var error: MemoryUIError?
    public internal(set) var isSaving = false

    /// 编辑前的档案：没有改动的部分不写入，免得无谓地留下一条修改记录。
    let original: PersonRecord?

    public var isCreating: Bool {
        if case .create = mode { return true }
        return false
    }

    init(creatingLinkedTo memoryId: String?) {
        mode = .create(linking: memoryId)
        name = ""
        aliases = []
        recommended = [:]
        custom = []
        level = .personal
        original = nil
    }

    init(editing person: PersonRecord) {
        mode = .edit(id: person.id)
        name = person.displayName
        aliases = person.aliases.map { Alias(text: $0) }
        recommended = person.attributes.filter { PersonAttribute.recommended.contains($0.key) }
        custom = person.attributes.keys.sorted().filter { !PersonAttribute.recommended.contains($0) }
            .map { MemoryEditor.Field(key: $0, value: person.attributes[$0] ?? "") }
        level = person.privacyLevel ?? .personal
        original = person
    }

    /// 别名：去掉空的、与名称相同的、彼此重复的（规则与存储层相同）。
    func aliasList() -> [String] {
        PersonName.cleanAliases(aliases.map(\.text), displayName: PersonName.clean(name))
    }

    /// 全部信息项：空的值不写入（等于去掉这一项）；名字为空的行忽略；两行用了同一个名字时报错。
    func attributes() throws -> [String: String] {
        var result: [String: String] = [:]
        for key in PersonAttribute.recommended {
            let value = (recommended[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { result[key] = value }
        }
        var seen = Set(PersonAttribute.recommended)
        for field in custom {
            // 存储层把键存成小写，这里先按同样的规则比较，免得"Team"和"team"被当成两项。
            let key = field.key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { continue }
            guard seen.insert(key).inserted else { throw MemoryUIError.duplicateField }
            let value = field.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { result[key] = value }
        }
        return result
    }
}

/// "合并其他人物…"的面板：先选另一份档案，再决定合并之后用哪个名称。
public struct PersonMergePicker: Sendable, Equatable {
    /// 发起合并的这份档案（人物页上的那个人）。
    public let person: PersonRecord
    public var query = ""
    /// 选中的另一份档案；nil 时还在列表里挑。
    public internal(set) var target: PersonRecord?
    /// 合并之后保留哪一份的名称（另一份的名称成为别名）。
    public var keepsCurrentName = true
    public internal(set) var isWorking = false
    public internal(set) var error: MemoryUIError?
}

/// 记忆页里与人物有关的全部状态。
public struct PeopleState: Sendable, Equatable {
    /// 全部有效的人物，最近有动静的在前。
    public internal(set) var overview: [PersonOverview] = []
    /// 待确认的合并建议（只在社交分类里读取）。
    public internal(set) var suggestions: [PersonMergeSuggestion] = []
    /// 每条有关联的记忆关联到哪些人。
    public internal(set) var links: [String: [String]] = [:]
    /// 社交分类里检索到的人物，最相关的在前。
    public internal(set) var matches: [PersonOverview] = []
    /// 正在看的那个人；nil 时社交分类显示人物列表。
    public internal(set) var selectedId: String?
    public internal(set) var page = PersonPagePhase.none
    /// 详情里选中的那条记忆关联的人物。
    public internal(set) var linked: [PersonRecord] = []

    /// 人物页上三处默认收起的内容是否展开：已撤下的记忆、档案的来源证据、档案的修改记录。换一个人时收起。
    public var showsHistory = false
    public var showsEvidence = false
    public var showsRevisions = false

    public var editor: PersonEditor?
    public var mergePicker: PersonMergePicker?
    public internal(set) var prompt: PersonPrompt?
    public internal(set) var identification = PersonIdentification.idle
}

// MARK: - 整理

/// 人物页的内容组织。和 `MemoryOrganizer` 一样只用已有的字段（分类、小节、状态），不调用模型。
enum PersonOrganizer {
    struct Sections: Equatable {
        /// 社交分类里"关系""重要交流""约定"三个小节的记忆。
        var relationships: [MemoryRecord] = []
        var conversations: [MemoryRecord] = []
        var commitments: [MemoryRecord] = []
        /// 工作分类的记忆，按项目。
        var projects: [MemoryOrganizer.Group] = []
        /// 其余分类的记忆，以及社交分类里不属于上面三个小节的。
        var other: [MemoryRecord] = []
        /// 已撤下的。
        var history: [MemoryRecord] = []

        var isEmpty: Bool {
            relationships.isEmpty && conversations.isEmpty && commitments.isEmpty && projects.isEmpty && other.isEmpty && history.isEmpty
        }
    }

    /// 把一个人关联的记忆分到各节里，节内保持传入的顺序（新的在前）。
    /// 小节按 `MemoryOrganizer.knownSections("social")` 认：三种语言的写法都算同一个小节。
    static func sections(_ memories: [MemoryRecord]) -> Sections {
        let known = MemoryOrganizer.knownSections("social")
        var result = Sections()
        var work: [MemoryRecord] = []
        for record in memories {
            guard record.status == .active else {
                if record.status == .retired { result.history.append(record) }
                continue
            }
            switch record.category {
            case "social":
                let key = record.section.flatMap { name in known.first { $0.names.contains(name) }?.key }
                switch key {
                case "relationships": result.relationships.append(record)
                case "conversations": result.conversations.append(record)
                case "commitments": result.commitments.append(record)
                default: result.other.append(record)
                }
            case "work": work.append(record)
            default: result.other.append(record)
            }
        }
        result.projects = MemoryOrganizer.projects(work)
        return result
    }

    struct AttributeRow: Equatable, Identifiable {
        let key: String
        let label: String
        let value: String
        var id: String { key }
    }

    /// 基本信息：推荐的几项按固定顺序在前、用界面语言的名称；其余的按字母顺序、名称原样显示。
    static func attributeRows(_ attributes: [String: String]) -> [AttributeRow] {
        let recommended = PersonAttribute.recommended.compactMap { key in
            attributes[key].map { AttributeRow(key: key, label: attributeLabel(key), value: $0) }
        }
        let custom = attributes.keys.sorted().filter { !PersonAttribute.recommended.contains($0) }
            .map { AttributeRow(key: $0, label: $0, value: attributes[$0] ?? "") }
        return (recommended + custom).filter { !$0.value.isEmpty }
    }

    static func attributeLabel(_ key: String) -> String {
        switch key {
        case PersonAttribute.relationship: String(localized: "关系")
        case PersonAttribute.organization: String(localized: "机构")
        case PersonAttribute.role: String(localized: "职务")
        case PersonAttribute.location: String(localized: "所在地")
        case PersonAttribute.contact: String(localized: "联系方式")
        case PersonAttribute.note: String(localized: "备注")
        default: key
        }
    }

    /// 列表里名称下面的一行："导师 · 东都大学"。两项都没有时为 nil。
    static func subtitle(_ person: PersonRecord) -> String? {
        let parts = [PersonAttribute.relationship, PersonAttribute.organization].compactMap { key -> String? in
            guard let value = person.attributes[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 受用户保护的原因；不受保护时为空。
    static func protectionReasons(_ person: PersonRecord) -> [String] {
        var reasons: [String] = []
        if person.origin == WriteAuthor.user.storageValue { reasons.append(String(localized: "你建的")) }
        if person.userEditedAt != nil { reasons.append(String(localized: "你改过")) }
        return reasons
    }

    /// "合并其他人物…"里按输入筛选：名称、别名与各项信息里含有这段文字的。只是筛选已经列出来的档案，不做任何判断。
    static func filter(_ people: [PersonOverview], query: String) -> [PersonOverview] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return people }
        return people.filter { overview in
            (overview.person.names + Array(overview.person.attributes.values)).contains { $0.localizedCaseInsensitiveContains(needle) }
        }
    }
}
