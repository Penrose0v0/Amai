// 不整体引入 AmaiCore：它有一个名为 `Observation` 的类型，会挡住 `@Observable` 宏展开时用到的 Observation 模块。
import enum AmaiCore.PrivacyLevel
import AmaiStore
import Foundation

/// 人物（ADR-0016）用到的主数据库操作。和记忆的那些一样：读取一律以 `AccessPrincipal.owner` 进行，
/// 写入一律记为 `WriteAuthor.user`；用户修改保护、"同名不等于同一个人"、合并只能由用户确认，都由存储层执行。
///
/// 作为 `MemoryManagementEnvironment.people` 注入；为 nil 时（测试、旧路径）社交分类仍按小节显示，记忆详情里没有"相关人物"。
public struct PeopleEnvironment: Sendable {
    // 读取
    /// 全部有效的人物，连同关联记忆的数量与最近变化的时间；最近有动静的在前。
    public var overview: @Sendable () async throws -> [PersonOverview]
    /// 一份档案。传入被并入的旧标识时返回保留的那份（返回的 `id` 即去向）；不存在时为 nil。
    public var person: @Sendable (_ id: String) async throws -> PersonRecord?
    /// 一个人关联的记忆（有效的与已撤下的，任何分类），新的在前；档案不存在时为 nil。
    public var memories: @Sendable (_ personId: String) async throws -> [MemoryRecord]?
    /// 若干条记忆各自关联的人物；没有关联的记忆不在结果里。
    public var linkedPeople: @Sendable (_ memoryIds: [String]) async throws -> [String: [PersonRecord]]
    /// 每条有关联的记忆关联到哪些人（标识）。用来分出"尚未关联人物"的记忆。
    public var links: @Sendable () async throws -> [String: [String]]
    /// 档案本身的来源证据，新的在前。
    public var sources: @Sendable (_ personId: String) async throws -> [EvidenceLink]
    /// 档案每次修改之前的样子，从旧到新。
    public var revisions: @Sendable (_ personId: String) async throws -> [PersonRevision]
    /// 按名称、别名与属性里的词检索，最相关的在前。
    public var search: @Sendable (_ keywords: String) async throws -> [PersonRecord]
    /// 合并建议与合并记录，新的在前；`involving` 为 nil 表示全部。
    public var merges: @Sendable (_ statuses: Set<PersonMergeStatus>, _ involving: String?) async throws -> [PersonMergeRecord]
    /// 此前并入这份档案的旧档案（各自合并之前的名称）。
    public var mergedProfiles: @Sendable (_ personId: String) async throws -> [PersonRecord]

    // 写入
    /// 新建一份档案，并可同时关联若干条记忆。
    public var create: @Sendable (PersonWrite, _ memories: [String]) async throws -> PersonRecord
    public var update: @Sendable (_ id: String, PersonChange) async throws -> Bool
    /// 删除档案。关联的记忆保留。
    public var delete: @Sendable (_ id: String) async throws -> Bool
    public var setPrivacy: @Sendable (_ id: String, PrivacyLevel) async throws -> Void
    public var link: @Sendable (_ personId: String, _ memoryId: String) async throws -> PersonLinkOutcome
    public var unlink: @Sendable (_ personId: String, _ memoryId: String) async throws -> Bool
    /// 把 `merging` 并入 `keeping`；`proposal` 是被确认的那条建议。
    public var merge: @Sendable (_ keeping: String, _ merging: String, _ proposal: Int64?) async throws -> PersonMergeRecord
    public var undoMerge: @Sendable (_ mergeId: Int64) async throws -> Void
    public var rejectMerge: @Sendable (_ mergeId: Int64) async throws -> Void

    /// 让记忆生成的模型读一遍已有的记忆、识别其中的人物并建立关联。由 App 接到 Agent 的运行上；
    /// 成功时返回 nil，失败时返回一句已经本地化、可以直接显示的说明。为 nil 时界面不提供这个入口。
    public var identify: (@Sendable () async -> String?)?

    public init(
        overview: @escaping @Sendable () async throws -> [PersonOverview],
        person: @escaping @Sendable (_ id: String) async throws -> PersonRecord?,
        memories: @escaping @Sendable (_ personId: String) async throws -> [MemoryRecord]?,
        linkedPeople: @escaping @Sendable (_ memoryIds: [String]) async throws -> [String: [PersonRecord]],
        links: @escaping @Sendable () async throws -> [String: [String]],
        sources: @escaping @Sendable (_ personId: String) async throws -> [EvidenceLink],
        revisions: @escaping @Sendable (_ personId: String) async throws -> [PersonRevision],
        search: @escaping @Sendable (_ keywords: String) async throws -> [PersonRecord],
        merges: @escaping @Sendable (_ statuses: Set<PersonMergeStatus>, _ involving: String?) async throws -> [PersonMergeRecord],
        mergedProfiles: @escaping @Sendable (_ personId: String) async throws -> [PersonRecord],
        create: @escaping @Sendable (PersonWrite, _ memories: [String]) async throws -> PersonRecord,
        update: @escaping @Sendable (_ id: String, PersonChange) async throws -> Bool,
        delete: @escaping @Sendable (_ id: String) async throws -> Bool,
        setPrivacy: @escaping @Sendable (_ id: String, PrivacyLevel) async throws -> Void,
        link: @escaping @Sendable (_ personId: String, _ memoryId: String) async throws -> PersonLinkOutcome,
        unlink: @escaping @Sendable (_ personId: String, _ memoryId: String) async throws -> Bool,
        merge: @escaping @Sendable (_ keeping: String, _ merging: String, _ proposal: Int64?) async throws -> PersonMergeRecord,
        undoMerge: @escaping @Sendable (_ mergeId: Int64) async throws -> Void,
        rejectMerge: @escaping @Sendable (_ mergeId: Int64) async throws -> Void,
        identify: (@Sendable () async -> String?)? = nil
    ) {
        self.overview = overview
        self.person = person
        self.memories = memories
        self.linkedPeople = linkedPeople
        self.links = links
        self.sources = sources
        self.revisions = revisions
        self.search = search
        self.merges = merges
        self.mergedProfiles = mergedProfiles
        self.create = create
        self.update = update
        self.delete = delete
        self.setPrivacy = setPrivacy
        self.link = link
        self.unlink = unlink
        self.merge = merge
        self.undoMerge = undoMerge
        self.rejectMerge = rejectMerge
        self.identify = identify
    }

    /// 真实实现：包一层主数据库。`identify` 留空，由 App 接上。
    public static func database(_ database: AmaiDatabase) -> PeopleEnvironment {
        PeopleEnvironment(
            overview: { try await database.peopleOverview(as: .owner) },
            person: { try await database.person(id: $0, as: .owner) },
            memories: { try await database.memories(ofPerson: $0, as: .owner) },
            linkedPeople: { try await database.people(linkedTo: $0, as: .owner) },
            links: { try await database.personLinks(as: .owner) },
            sources: { try await database.personSources(id: $0, as: .owner) },
            revisions: { try await database.personRevisions(id: $0, as: .owner) },
            search: { keywords in
                var query = PersonQuery()
                query.keywords = keywords
                query.limit = 50
                return try await database.searchPeople(query, as: .owner)
            },
            merges: { statuses, person in try await database.personMerges(statuses: statuses, involving: person, as: .owner) },
            mergedProfiles: { try await database.profilesMerged(into: $0, as: .owner) },
            create: { person, memories in try await database.createPerson(person, memories: memories, by: .user) },
            update: { id, change in try await database.updatePerson(id: id, change, by: .user) },
            delete: { try await database.deletePerson(id: $0, by: .user) },
            setPrivacy: { id, level in try await database.setPersonPrivacy(id: id, level: level) },
            link: { person, memory in try await database.linkPersonMemory(personId: person, memoryId: memory, by: .user) },
            unlink: { person, memory in try await database.unlinkPersonMemory(personId: person, memoryId: memory, by: .user) },
            merge: { keeping, merging, proposal in
                try await database.mergePeople(keeping: keeping, merging: merging, by: .user, proposal: proposal)
            },
            undoMerge: { try await database.undoPersonMerge(id: $0) },
            rejectMerge: { try await database.rejectPersonMerge(id: $0) }
        )
    }
}
