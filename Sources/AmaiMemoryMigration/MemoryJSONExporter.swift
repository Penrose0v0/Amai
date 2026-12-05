import AmaiCore
import AmaiStore
import Foundation

/// 一次 JSON 导出的结果：写到了哪里、各有多少条。
public struct JSONExportReport: Sendable, Equatable {
    public let file: URL
    public let memories: Int
    public let activities: Int
    public let notes: Int
    public let bytes: Int
}

/// 把主数据库里的全部有效记忆、活动、笔记与人物档案导出为一个 JSON 文件（refactor-plan §7 D4/D5）。
///
/// - 以用户本人的身份读取（`AccessPrincipal.owner`）：导出的是用户自己的数据，包含全部等级。
/// - 每条带等级与等级的由来、写入者（`origin`）、来源日期，以及来源关联的**标识**（指向哪条活动、感知数据或内容块，
///   角色与是否仍然有效）。**不含感知数据的原文**：内容块与屏幕文字一律不写出。
/// - 只写本地文件，不经过任何外发。UTF-8，键按字典序排列，同样的数据导出两次逐字节相同（除了导出时间）。
/// - 不覆盖已有文件：同名文件存在时另起名字。
public struct MemoryJSONExporter: Sendable {
    public static let formatName = "amai-memory-export"
    public static let formatVersion = 1

    private let database: AmaiDatabase
    private let pageSize: Int

    public init(database: AmaiDatabase, pageSize: Int = 500) {
        self.database = database
        self.pageSize = max(1, pageSize)
    }

    /// 写到 `directory` 下一个以导出时间命名的新文件。
    public func write(to directory: URL, now: Date = Date(), timeZone: TimeZone = .current) async throws -> JSONExportReport {
        let document = try await snapshot(now: now)
        let data = try Self.encode(document)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let stem = "amai-memory-" + Self.fileStamp(now, timeZone: timeZone)
        var target = directory.appendingPathComponent(stem + ".json")
        var suffix = 2
        while fm.fileExists(atPath: target.path) {
            target = directory.appendingPathComponent("\(stem)-\(suffix).json")
            suffix += 1
        }
        // 先写同目录下的临时文件，再移到目标名：中途失败不会留下写了一半的文件；
        // 移动在目标已存在时失败，不会覆盖同时出现的同名文件。
        let temporary = directory.appendingPathComponent(".\(stem)-\(UUID().uuidString).tmp")
        try data.write(to: temporary)
        do {
            try fm.moveItem(at: temporary, to: target)
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
        return JSONExportReport(
            file: target, memories: document.memories.count, activities: document.activities.count,
            notes: document.notes.count, bytes: data.count
        )
    }

    /// 导出内容的字节，不写磁盘。
    public func render(now: Date = Date()) async throws -> Data {
        try Self.encode(try await snapshot(now: now))
    }

    static func encode(_ document: Document) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(Self.timestamp(date))
        }
        var data = try encoder.encode(document)
        data.append(0x0A)
        return data
    }

    // MARK: - 读取

    func snapshot(now: Date) async throws -> Document {
        let links = try await database.allEvidenceLinks(as: .owner)

        var memories: [MemoryRecord] = []
        var query = MemoryQuery()
        query.statuses = [.active]
        query.limit = pageSize
        while true {
            query.offset = memories.count
            let page = try await database.searchMemories(query, as: .owner)
            memories += page
            if page.count < pageSize { break }
        }
        let order = Dictionary(uniqueKeysWithValues: AmaiDatabase.memoryCategories.enumerated().map { ($1, $0) })
        memories.sort {
            (order[$0.category] ?? .max, $0.section ?? "", $0.position, $0.id)
                < (order[$1.category] ?? .max, $1.section ?? "", $1.position, $1.id)
        }

        var activities: [ActivityRecord] = []
        var activityQuery = ActivityQuery()
        activityQuery.limit = pageSize
        while true {
            activityQuery.offset = activities.count
            let page = try await database.searchActivities(activityQuery, as: .owner)
            activities += page
            if page.count < pageSize { break }
        }
        activities.sort { ($0.start, $0.id) < ($1.start, $1.id) }

        let notes = try await database.allNotes(as: .owner)

        // 人物档案（ADR-0016）：档案本身、它关联的有效记忆的标识、档案的来源。按标识排序，输出稳定。
        var people: [Person] = []
        for overview in try await database.peopleOverview(as: .owner).sorted(by: { $0.person.id < $1.person.id }) {
            let linked = (try await database.memories(ofPerson: overview.person.id, as: .owner) ?? [])
                .filter { $0.status == .active }.map(\.id).sorted()
            people.append(Person(
                overview.person, memories: linked, evidence: try await database.personSources(id: overview.person.id, as: .owner)
            ))
        }

        return Document(
            format: Self.formatName, version: Self.formatVersion, exportedAt: now,
            memories: memories.map { Memory($0, evidence: links[.memory($0.id)] ?? []) },
            activities: activities.map { Activity($0, evidence: links[.activity($0.id)] ?? []) },
            notes: notes.map(Note.init),
            people: people
        )
    }

    // MARK: - 格式

    struct Document: Encodable {
        let format: String
        let version: Int
        let exportedAt: Date
        let memories: [Memory]
        let activities: [Activity]
        let notes: [Note]
        /// 人物档案。2026-12-06 加入；之前导出的文件没有这个键。
        let people: [Person]
    }

    /// 一份人物档案：身份信息、关联的有效记忆（标识，指向 `memories` 里的条目）与档案自己的来源。
    struct Person: Encodable {
        let id: String
        let name: String
        let aliases: [String]
        let attributes: [String: String]
        /// 并入这份档案的旧档案的标识。
        let mergedIds: [String]
        let origin: String
        let userEditedAt: Date?
        let privacy: Privacy
        let createdAt: Date
        let updatedAt: Date
        let memories: [String]
        let evidence: [Evidence]

        init(_ record: PersonRecord, memories: [String], evidence: [EvidenceLink]) {
            id = record.id
            name = record.displayName
            aliases = record.aliases
            attributes = record.attributes
            mergedIds = record.mergedIds
            origin = record.origin
            userEditedAt = record.userEditedAt
            privacy = Privacy(record.privacyLevel, record.privacyBasis)
            createdAt = record.createdAt
            updatedAt = record.updatedAt
            self.memories = memories
            self.evidence = evidence.map(Evidence.init)
        }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id)
            try c.encode(name, forKey: .name)
            try c.encode(aliases, forKey: .aliases)
            try c.encode(attributes, forKey: .attributes)
            try c.encode(mergedIds, forKey: .mergedIds)
            try c.encode(origin, forKey: .origin)
            try c.encode(userEditedAt, forKey: .userEditedAt)
            try c.encode(privacy, forKey: .privacy)
            try c.encode(createdAt, forKey: .createdAt)
            try c.encode(updatedAt, forKey: .updatedAt)
            try c.encode(memories, forKey: .memories)
            try c.encode(evidence, forKey: .evidence)
        }

        enum CodingKeys: String, CodingKey {
            case id, name, aliases, attributes, mergedIds, origin, userEditedAt, privacy, createdAt, updatedAt, memories, evidence
        }
    }

    /// 等级与它的由来。`level` 为 null 表示未分类；显式写出，不省略。
    struct Privacy: Encodable {
        let level: Int?
        let basis: String?

        init(_ level: PrivacyLevel?, _ basis: PrivacyBasis?) {
            self.level = level?.rawValue
            self.basis = basis?.storageValue
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(level, forKey: .level)
            try container.encode(basis, forKey: .basis)
        }

        enum CodingKeys: String, CodingKey { case level, basis }
    }

    /// 一条来源关联：只有终点的种类与标识，没有终点的内容。
    struct Evidence: Encodable {
        let kind: String
        let id: String
        let role: String
        let state: String

        init(_ link: EvidenceLink) {
            switch link.target {
            case .activity(let id): (kind, self.id) = ("activity", id)
            case .observation(let id): (kind, self.id) = ("observation", id)
            case .block(let id): (kind, self.id) = ("block", String(id))
            }
            role = link.role.rawValue
            state = link.state.rawValue
        }
    }

    struct Memory: Encodable {
        let id: String
        let category: String
        let section: String?
        let text: String
        let attributes: [String: String]
        let sourceDays: [String]
        let origin: String
        let confirmedAt: Date?
        let userEditedAt: Date?
        let privacy: Privacy
        let createdAt: Date
        let updatedAt: Date
        let evidence: [Evidence]

        init(_ record: MemoryRecord, evidence: [EvidenceLink]) {
            id = record.id
            category = record.category
            section = record.section
            text = record.text
            attributes = record.attributes
            sourceDays = record.sourceDays
            origin = record.origin
            confirmedAt = record.confirmedAt
            userEditedAt = record.userEditedAt
            privacy = Privacy(record.privacyLevel, record.privacyBasis)
            createdAt = record.createdAt
            updatedAt = record.updatedAt
            self.evidence = evidence.map(Evidence.init)
        }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id)
            try c.encode(category, forKey: .category)
            try c.encode(section, forKey: .section)
            try c.encode(text, forKey: .text)
            try c.encode(attributes, forKey: .attributes)
            try c.encode(sourceDays, forKey: .sourceDays)
            try c.encode(origin, forKey: .origin)
            try c.encode(confirmedAt, forKey: .confirmedAt)
            try c.encode(userEditedAt, forKey: .userEditedAt)
            try c.encode(privacy, forKey: .privacy)
            try c.encode(createdAt, forKey: .createdAt)
            try c.encode(updatedAt, forKey: .updatedAt)
            try c.encode(evidence, forKey: .evidence)
        }

        enum CodingKeys: String, CodingKey {
            case id, category, section, text, attributes, sourceDays, origin, confirmedAt, userEditedAt, privacy, createdAt, updatedAt, evidence
        }
    }

    struct Activity: Encodable {
        let id: String
        let day: String
        let start: Date
        let end: Date
        let title: String
        let summary: String
        let category: String
        let apps: [String]
        let confidence: Double?
        let origin: String
        let status: String
        let userEditedAt: Date?
        let privacy: Privacy
        let createdAt: Date
        let updatedAt: Date
        let evidence: [Evidence]

        init(_ record: ActivityRecord, evidence: [EvidenceLink]) {
            id = record.id
            day = record.day
            start = record.start
            end = record.end
            title = record.title
            summary = record.summary
            category = record.category
            apps = record.apps
            confidence = record.confidence
            origin = record.origin
            status = record.status.rawValue
            userEditedAt = record.userEditedAt
            privacy = Privacy(record.privacyLevel, record.privacyBasis)
            createdAt = record.createdAt
            updatedAt = record.updatedAt
            self.evidence = evidence.map(Evidence.init)
        }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id)
            try c.encode(day, forKey: .day)
            try c.encode(start, forKey: .start)
            try c.encode(end, forKey: .end)
            try c.encode(title, forKey: .title)
            try c.encode(summary, forKey: .summary)
            try c.encode(category, forKey: .category)
            try c.encode(apps, forKey: .apps)
            try c.encode(confidence, forKey: .confidence)
            try c.encode(origin, forKey: .origin)
            try c.encode(status, forKey: .status)
            try c.encode(userEditedAt, forKey: .userEditedAt)
            try c.encode(privacy, forKey: .privacy)
            try c.encode(createdAt, forKey: .createdAt)
            try c.encode(updatedAt, forKey: .updatedAt)
            try c.encode(evidence, forKey: .evidence)
        }

        enum CodingKeys: String, CodingKey {
            case id, day, start, end, title, summary, category, apps, confidence, origin, status, userEditedAt, privacy, createdAt, updatedAt, evidence
        }
    }

    struct Note: Encodable {
        let id: String
        let scope: String
        let body: String
        let origin: String
        let isDayDigest: Bool
        let privacy: Privacy
        let createdAt: Date
        let updatedAt: Date

        init(_ record: NoteRecord) {
            id = record.id
            scope = record.scope.storageValue
            body = record.body
            origin = record.origin
            isDayDigest = record.isDayDigest
            privacy = Privacy(record.privacyLevel, record.privacyBasis)
            createdAt = record.createdAt
            updatedAt = record.updatedAt
        }
    }

    // MARK: - 时间

    /// ISO 8601，UTC，带毫秒：与时区设置无关，导出结果稳定。
    static func timestamp(_ date: Date) -> String {
        var style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        style.timeZone = TimeZone(identifier: "UTC")!
        return style.format(date)
    }

    static func fileStamp(_ date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d%02d%02d-%02d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }
}
