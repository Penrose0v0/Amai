import AmaiCore
import AmaiModels
import Foundation

// 活动记录、长期记忆、笔记与来源关联。规则照着 AmaiDatabase+Activities / +Memories / +Notes / +Links / +DerivedPrivacy。
extension PreviewData {
    // MARK: - 行

    /// 派生数据的等级：`basis` 为 `inherited` 时等级在读取时算出（下限与有效的关键证据取高），否则就是 `level`。
    struct DerivedPrivacyRow: Sendable {
        var level: PrivacyLevel?
        var basis: PrivacyBasis?
        var floor: PrivacyLevel?
    }

    struct ActivityRow: Sendable {
        let id: String
        let seq: Int64
        var day: String
        var start: Date
        var end: Date
        var title: String
        var summary: String
        var category: String
        var apps: [String]
        var confidence: Double?
        let origin: String
        var status: ActivityStatus
        var userEditedAt: Date?
        var privacy: DerivedPrivacyRow
        let createdAt: Date
        var updatedAt: Date
        var topics: ActivityTopics?
    }

    struct MemoryRow: Sendable {
        let id: String
        let seq: Int64
        let category: String
        var section: String?
        var text: String
        var attributes: [String: String]
        var sourceDays: [String]
        var position: Int
        var status: MemoryStatus
        var mergedInto: String?
        let origin: String
        var confirmedAt: Date?
        var userEditedAt: Date?
        var privacy: DerivedPrivacyRow
        let createdAt: Date
        var updatedAt: Date

        /// 用户建的、改过的、确认过的记忆，Amai 不再改动（AmaiDatabase.protectionReason）。
        var protectionReason: String? {
            if origin == WriteAuthor.user.storageValue { return "was created by the user" }
            if userEditedAt != nil { return "was edited by the user" }
            if confirmedAt != nil { return "was confirmed by the user" }
            return nil
        }
    }

    struct LinkRow: Sendable {
        let target: EvidenceTarget
        var role: LinkRole
        var state: LinkState
        let createdBy: String
        let createdAt: Date
    }

    struct NoteRow: Sendable {
        let id: String
        let scope: NoteScope
        var body: String
        let position: Int
        let origin: String
        var level: PrivacyLevel?
        var basis: PrivacyBasis?
        let createdAt: Date
        var updatedAt: Date
    }

    // MARK: - 等级

    static func higher(_ a: PrivacyLevel?, _ b: PrivacyLevel?) -> PrivacyLevel? {
        switch (a, b) {
        case (nil, let b): b
        case (let a, nil): a
        case (let a?, let b?): max(a, b)
        }
    }

    /// 未分类排在最低。
    static func rank(_ level: PrivacyLevel?) -> Int { level?.rawValue ?? -1 }

    /// 一个证据的等级（AmaiDatabase.targetMix）：内容块取它自己的；感知数据取它的内容块与应用、标题里最高的；活动取它自己的。
    /// 终点不存在时 `exists` 为 false。
    func evidenceLevel(_ target: EvidenceTarget) -> (exists: Bool, level: PrivacyLevel?) {
        switch target {
        case .activity(let id):
            guard activities[id] != nil else { return (false, nil) }
            return (true, level(of: .activity(id)))
        case .block(let id):
            guard let block = blocks[id] else { return (false, nil) }
            return (true, block.level)
        case .observation(let id):
            guard let row = observations[id], let context = contexts[row.contextId] else { return (false, nil) }
            var level: PrivacyLevel?
            if context.hasApp { level = Self.higher(level, context.appLevel) }
            if context.windowTitle != nil { level = Self.higher(level, context.titleLevel) }
            for contentId in row.contentIds {
                for block in blockRows(of: contentId) { level = Self.higher(level, block.level) }
            }
            return (true, level)
        }
    }

    static func kind(of ref: DerivedRef) -> String {
        switch ref {
        case .activity: "activity"
        case .memory: "memory"
        }
    }

    func privacyRow(of ref: DerivedRef) -> DerivedPrivacyRow? {
        switch ref {
        case .activity(let id): activities[id]?.privacy
        case .memory(let id): memories[id]?.privacy
        }
    }

    mutating func updatePrivacy(of ref: DerivedRef, _ change: (inout DerivedPrivacyRow) -> Void) {
        switch ref {
        case .activity(let id): if activities[id] != nil { change(&activities[id]!.privacy) }
        case .memory(let id): if memories[id] != nil { change(&memories[id]!.privacy) }
        }
    }

    /// 关键证据的等级（只算有效的关联）。
    func keyEvidenceLevel(of ref: DerivedRef) -> PrivacyLevel? {
        var level: PrivacyLevel?
        for link in links[ref] ?? [] where link.role == .key && link.state == .valid {
            level = Self.higher(level, evidenceLevel(link.target).level)
        }
        return level
    }

    /// 读取时的等级。
    func level(of ref: DerivedRef) -> PrivacyLevel? {
        guard let row = privacyRow(of: ref) else { return nil }
        guard row.basis == .inherited else { return row.level }
        return Self.higher(row.floor, keyEvidenceLevel(of: ref))
    }

    /// 新建的行：写入给定的等级，或把声明的等级记为下限（AmaiDatabase.applyInitialPrivacy）。
    static func initialPrivacy(_ privacy: DerivedPrivacy) -> DerivedPrivacyRow {
        switch privacy {
        case .fixed(let verdict): DerivedPrivacyRow(level: verdict.level, basis: verdict.basis, floor: nil)
        case .inherited(let floor): DerivedPrivacyRow(level: nil, basis: .inherited, floor: floor.level)
        }
    }

    /// Amai 改写已有的行之后（AmaiDatabase.applyRewritePrivacy）。返回等级是否变化。
    @discardableResult
    mutating func applyRewritePrivacy(_ privacy: DerivedPrivacy, to ref: DerivedRef) -> Bool {
        guard let row = privacyRow(of: ref) else { return false }
        let before = level(of: ref)
        switch privacy {
        case .fixed(let verdict):
            if row.basis == .inherited || row.basis == .user { return false }
            if row.level == .cloudProhibited, !verdict.basis.isCloudCheck { return false }
            updatePrivacy(of: ref) { $0.level = verdict.level; $0.basis = verdict.basis }
        case .inherited(let floor):
            var newFloor = Self.higher(row.floor, floor.level)
            if row.basis == .inherited {
                updatePrivacy(of: ref) { $0.floor = newFloor }
                break
            }
            let mix = Self.higher(newFloor, keyEvidenceLevel(of: ref))
            guard mix != nil, Self.rank(mix) > Self.rank(row.level) else {
                updatePrivacy(of: ref) { $0.floor = newFloor }
                return false
            }
            if row.basis != nil { newFloor = Self.higher(newFloor, row.level) }
            updatePrivacy(of: ref) { $0.floor = newFloor; $0.basis = .inherited }
        }
        return level(of: ref) != before
    }

    /// 用户手动设定等级：之后不再随来源变化，此前的下限一并取代。
    public mutating func setUserPrivacy(of ref: DerivedRef, level: PrivacyLevel) throws {
        guard privacyRow(of: ref) != nil else { throw StoreError.notFound(kind: Self.kind(of: ref), id: ref.id) }
        updatePrivacy(of: ref) { $0 = DerivedPrivacyRow(level: level, basis: .user, floor: nil) }
    }

    // MARK: - 来源关联（AmaiDatabase+Links）

    @discardableResult
    mutating func insertLinks(_ writes: [LinkWrite], from source: DerivedRef, by author: WriteAuthor, now: Date) throws -> Int {
        var changed = 0
        for write in writes {
            let target = try existingTarget(write.target, from: source)
            var list = links[source] ?? []
            if let index = list.firstIndex(where: { $0.target == target }) {
                let upgrade = write.role == .key && list[index].role != .key
                let revive = list[index].state != .valid
                guard upgrade || revive else { continue }
                list[index].state = .valid
                if upgrade { list[index].role = .key }
            } else {
                list.append(LinkRow(target: target, role: write.role, state: .valid, createdBy: author.storageValue, createdAt: now))
            }
            links[source] = list
            changed += 1
        }
        return changed
    }

    private func existingTarget(_ target: EvidenceTarget, from source: DerivedRef) throws -> EvidenceTarget {
        switch target {
        case .activity(let raw):
            if case .activity = source { throw StoreError.invalidWrite("an activity cannot cite another activity") }
            guard let id = Self.canonicalId(raw), activities[id] != nil else { throw StoreError.linkTargetMissing(kind: target.kind, id: raw) }
            return .activity(id)
        case .observation(let id):
            guard observations[id] != nil else { throw StoreError.linkTargetMissing(kind: target.kind, id: id) }
        case .block(let id):
            guard blocks[id] != nil else { throw StoreError.linkTargetMissing(kind: target.kind, id: String(id)) }
        }
        return target
    }

    /// 一条活动或记忆的全部证据：关键证据在前，再按时间（AmaiDatabase.evidence）。合并掉的记忆按保留的那条读。
    public func evidence(of source: DerivedRef) -> EvidenceList? {
        let resolved: DerivedRef
        switch source {
        case .activity(let raw):
            guard let id = Self.canonicalId(raw), activities[id] != nil else { return nil }
            resolved = .activity(id)
        case .memory(let raw):
            guard let row = memoryRow(resolving: raw) else { return nil }
            resolved = .memory(row.id)
        }
        let rows = (links[resolved] ?? []).sorted { a, b in
            ((a.role == .key ? 0 : 1), a.createdAt, a.target.kind, a.target.storageId)
                < ((b.role == .key ? 0 : 1), b.createdAt, b.target.kind, b.target.storageId)
        }
        return .restored(
            links: rows.map { .restored(target: $0.target, role: $0.role, state: $0.state, createdBy: $0.createdBy, createdAt: $0.createdAt) },
            hiddenCount: 0
        )
    }

    // MARK: - 活动（AmaiDatabase+Activities）

    /// 活动与人物的标识是 UUID：大小写不同的写法归到同一个标识上。
    static func canonicalId(_ raw: String) -> String? { UUID(uuidString: raw)?.uuidString }

    func activityRecord(_ row: ActivityRow) -> ActivityRecord {
        .restored(
            id: row.id, day: row.day, start: row.start, end: row.end, title: row.title, summary: row.summary, category: row.category,
            apps: row.apps, confidence: row.confidence, origin: row.origin, status: row.status, userEditedAt: row.userEditedAt,
            privacyLevel: level(of: .activity(row.id)), privacyBasis: row.privacy.basis, createdAt: row.createdAt, updatedAt: row.updatedAt,
            topics: row.topics
        )
    }

    /// 用户设定的类别；nil 表示撤掉设定（预览里没有模型来重新判断，回到"尚未判断"）。
    public mutating func setActivityTopics(id: String, categories: [String]?) throws {
        guard activities[id] != nil else { throw StoreError.notFound(kind: "activity", id: id) }
        activities[id]?.topics = categories.map { ActivityTopics(categories: $0, byUser: true) }
    }

    public mutating func upsertActivity(
        _ activity: ActivityWrite, links writes: [LinkWrite] = [], by author: WriteAuthor, now: Date = Date()
    ) throws -> ActivityWriteOutcome {
        let id: String
        if let raw = activity.id {
            guard let canonical = Self.canonicalId(raw) else { throw StoreError.invalidWrite("activity id is not a UUID") }
            id = canonical
        } else {
            id = UUID().uuidString
        }
        guard activity.end >= activity.start else { throw StoreError.invalidWrite("activity ends before it starts") }
        guard !activity.category.isEmpty else { throw StoreError.invalidWrite("activity category is empty") }
        let ref = DerivedRef.activity(id)
        let isUser = author == .user

        guard let existing = activities[id] else {
            if !isUser, overlapsTombstone(from: activity.start, to: activity.end) { return .tombstoned }
            activities[id] = ActivityRow(
                id: id, seq: nextSequence(), day: activity.day, start: activity.start, end: activity.end, title: activity.title,
                summary: activity.summary, category: activity.category, apps: activity.apps, confidence: activity.confidence,
                origin: author.storageValue, status: activity.status, userEditedAt: nil,
                privacy: Self.initialPrivacy(activity.privacy), createdAt: now, updatedAt: now
            )
            try insertLinks(writes, from: ref, by: author, now: now)
            return .created(id: id)
        }

        let protected = !isUser && (existing.origin == WriteAuthor.user.storageValue || existing.userEditedAt != nil)
        // 受保护时时间范围只能延长，不能缩短。
        let start = protected ? min(existing.start, activity.start) : activity.start
        let end = protected ? max(existing.end, activity.end) : activity.end
        if !isUser, overlapsTombstone(from: start, to: end) { return .tombstoned }
        let rangeChanged = start != existing.start || end != existing.end
        let sameText = existing.title == activity.title && existing.summary == activity.summary && existing.category == activity.category

        if protected {
            if rangeChanged {
                activities[id]?.start = start
                activities[id]?.end = end
            }
            let added = try insertLinks(writes, from: ref, by: author, now: now)
            if rangeChanged || added > 0 { activities[id]?.updatedAt = now }
            if sameText { return rangeChanged || added > 0 ? .updated(id: id) : .unchanged(id: id) }
            return .userEditKept(
                id: id,
                reason: "activity \(id) was edited by the user: its title, summary and category were kept; only the time range and evidence links can be extended"
            )
        }

        let sameRest = existing.day == activity.day && existing.apps == activity.apps && existing.confidence == activity.confidence
            && existing.status == activity.status
        let fieldsChanged = rangeChanged || !sameText || !sameRest
        if fieldsChanged {
            activities[id]?.day = activity.day
            activities[id]?.start = start
            activities[id]?.end = end
            activities[id]?.title = activity.title
            activities[id]?.summary = activity.summary
            activities[id]?.category = activity.category
            activities[id]?.apps = activity.apps
            activities[id]?.confidence = activity.confidence
            activities[id]?.status = activity.status
        }
        let added = try insertLinks(writes, from: ref, by: author, now: now)
        var levelChanged = false
        if isUser {
            if fieldsChanged { activities[id]?.userEditedAt = now }
        } else {
            levelChanged = applyRewritePrivacy(activity.privacy, to: ref)
        }
        guard fieldsChanged || added > 0 || levelChanged else { return .unchanged(id: id) }
        activities[id]?.updatedAt = now
        return .updated(id: id)
    }

    @discardableResult
    public mutating func deleteActivity(id raw: String, by author: WriteAuthor) throws -> Bool {
        guard let id = Self.canonicalId(raw), let row = activities[id] else { return false }
        if author != .user {
            if row.origin == WriteAuthor.user.storageValue {
                throw StoreError.userProtected(id: id, reason: "activity \(id) was created by the user and cannot be deleted")
            }
            if row.userEditedAt != nil {
                throw StoreError.userProtected(id: id, reason: "activity \(id) was edited by the user and cannot be deleted")
            }
        }
        var loss = SourceLoss()
        deleteActivityRow(id: id, loss: &loss)
        return true
    }

    public func activity(id raw: String) -> ActivityRecord? {
        guard let id = Self.canonicalId(raw), let row = activities[id] else { return nil }
        return activityRecord(row)
    }

    func searchActivities(_ query: ActivityQuery) -> [ActivityRecord] {
        guard query.limit > 0 else { return [] }
        var phrases: [[String]] = []
        if let keywords = query.keywords?.trimmingCharacters(in: .whitespacesAndNewlines), !keywords.isEmpty {
            phrases = Self.queryPhrases(keywords)
            if phrases.isEmpty { return [] }
        }
        return activities.values
            .filter { row in
                if let from = query.from, row.end < from { return false }
                if let to = query.to, row.start > to { return false }
                if let day = query.day, row.day != day { return false }
                if !query.categories.isEmpty, !query.categories.contains(row.category) { return false }
                if !phrases.isEmpty, Self.relevance(Self.terms(row.title, row.summary), phrases: phrases, match: query.match) == nil {
                    return false
                }
                return true
            }
            .sorted { ($0.start, $0.seq) > ($1.start, $1.seq) }
            .dropFirst(max(0, query.offset)).prefix(query.limit)
            .map(activityRecord)
    }

    // MARK: - 记忆（AmaiDatabase+Memories）

    static func validateMemoryAuthor(_ author: WriteAuthor) throws {
        if case .system = author { throw StoreError.invalidWrite("memories can only be written by the user, an agent run or an import") }
    }

    func memoryRecord(_ row: MemoryRow) -> MemoryRecord {
        .restored(
            id: row.id, category: row.category, section: row.section, text: row.text, attributes: row.attributes,
            sourceDays: row.sourceDays, position: row.position, status: row.status, mergedInto: row.mergedInto, origin: row.origin,
            confirmedAt: row.confirmedAt, userEditedAt: row.userEditedAt, privacyLevel: level(of: .memory(row.id)),
            privacyBasis: row.privacy.basis, createdAt: row.createdAt, updatedAt: row.updatedAt
        )
    }

    /// 按标识找记忆；合并掉的跟到保留的那条。
    func memoryRow(resolving id: String) -> MemoryRow? {
        var row = memories[id]
        var hops = 0
        while let destination = row?.mergedInto, hops < 8 {
            row = memories[destination]
            hops += 1
        }
        return row
    }

    private func writableMemory(_ id: String) throws -> MemoryRow {
        guard let row = memories[id] else { throw StoreError.notFound(kind: "memory", id: id) }
        if let destination = row.mergedInto { throw StoreError.invalidWrite("memory \(id) was merged into \(destination)") }
        return row
    }

    private func nextPosition(category: String, section: String?) -> Int {
        (memories.values.filter { $0.category == category && $0.section == section }.map(\.position).max() ?? -1) + 1
    }

    private mutating func insertRevision(of row: MemoryRow, by author: WriteAuthor, at time: Date) {
        memoryRevisionRows[row.id, default: []].append(.restored(
            memoryId: row.id, text: row.text, attributes: row.attributes, section: row.section, status: row.status,
            changedBy: author.storageValue, changedAt: time
        ))
    }

    private static func union(_ a: [String], _ b: [String]) -> [String] {
        var seen = Set(a)
        return a + b.filter { seen.insert($0).inserted }
    }

    public mutating func createMemory(_ memory: MemoryWrite, links writes: [LinkWrite] = [], by author: WriteAuthor, now: Date = Date()) throws -> MemoryCreation {
        try Self.validateMemoryAuthor(author)
        guard MemoryCategory.topicNames.contains(memory.category) else { throw StoreError.invalidWrite("unknown memory category") }
        guard !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw StoreError.invalidWrite("memory text is empty") }
        if memory.section?.isEmpty == true { throw StoreError.invalidWrite("section is an empty string; pass nil for no section") }
        if let existing = memories.values
            .filter({ $0.category == memory.category && $0.status == .active && $0.text == memory.text })
            .min(by: { $0.seq < $1.seq }) {
            memories[existing.id]?.sourceDays = Self.union(existing.sourceDays, memory.sourceDays)
            try insertLinks(writes, from: .memory(existing.id), by: author, now: now)
            return .restored(id: existing.id, alreadyExisted: true)
        }
        let id = Self.newIdentifier(prefix: "m-") { memories[$0] != nil }
        memories[id] = MemoryRow(
            id: id, seq: nextSequence(), category: memory.category, section: memory.section, text: memory.text,
            attributes: memory.attributes, sourceDays: memory.sourceDays,
            position: nextPosition(category: memory.category, section: memory.section), status: .active, mergedInto: nil,
            origin: author.storageValue, confirmedAt: nil, userEditedAt: nil, privacy: Self.initialPrivacy(memory.privacy),
            createdAt: now, updatedAt: now
        )
        try insertLinks(writes, from: .memory(id), by: author, now: now)
        return .restored(id: id, alreadyExisted: false)
    }

    @discardableResult
    public mutating func updateMemory(id: String, _ change: MemoryChange, by author: WriteAuthor, now: Date = Date()) throws -> Bool {
        try Self.validateMemoryAuthor(author)
        if let text = change.text, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw StoreError.invalidWrite("memory text is empty")
        }
        if case .moved(let section) = change.section, section?.isEmpty == true {
            throw StoreError.invalidWrite("section is an empty string; pass nil for no section")
        }
        let row = try writableMemory(id)
        let text = change.text ?? row.text
        var section = row.section
        if case .moved(let to) = change.section { section = to }
        let attributes = change.attributes ?? row.attributes
        let textChanged = text != row.text
        let sectionChanged = section != row.section
        let contentChanged = textChanged || sectionChanged || attributes != row.attributes
        if contentChanged {
            if author != .user, let reason = row.protectionReason {
                throw StoreError.userProtected(id: id, reason: "memory \(id) \(reason) and cannot be rewritten")
            }
            if textChanged, row.status == .active,
               let duplicate = memories.values.first(where: { $0.category == row.category && $0.status == .active && $0.text == text && $0.id != id }) {
                throw StoreError.invalidWrite("memory \(duplicate.id) in the same category already has exactly this text; merge the two instead")
            }
            insertRevision(of: row, by: author, at: now)
            let position = sectionChanged ? nextPosition(category: row.category, section: section) : row.position
            memories[id]?.text = text
            memories[id]?.section = section
            memories[id]?.attributes = attributes
            memories[id]?.position = position
            memories[id]?.updatedAt = now
            if author == .user { memories[id]?.userEditedAt = now }
        }
        if contentChanged, author != .user {
            applyRewritePrivacy(.inherited(floor: change.floor), to: .memory(id))
        }
        return contentChanged
    }

    @discardableResult
    public mutating func retireMemory(id: String, by author: WriteAuthor, now: Date = Date()) throws -> Bool {
        try Self.validateMemoryAuthor(author)
        let row = try writableMemory(id)
        guard row.status != .retired else { return false }
        if author != .user, let reason = row.protectionReason {
            throw StoreError.userProtected(id: id, reason: "memory \(id) \(reason) and cannot be retired")
        }
        insertRevision(of: row, by: author, at: now)
        memories[id]?.status = .retired
        memories[id]?.updatedAt = now
        if author == .user { memories[id]?.userEditedAt = now }
        return true
    }

    @discardableResult
    public mutating func deleteMemory(id: String, by author: WriteAuthor) throws -> Bool {
        try Self.validateMemoryAuthor(author)
        guard let row = memories[id] else { return false }
        if author != .user, let reason = row.protectionReason {
            throw StoreError.userProtected(id: id, reason: "memory \(id) \(reason) and cannot be deleted")
        }
        deleteMemoryRows(id: id)
        return true
    }

    public mutating func confirmMemory(id: String, now: Date = Date()) throws {
        _ = try writableMemory(id)
        memories[id]?.confirmedAt = now
    }

    public mutating func mergeMemories(keeping: String, merging: [String], by author: WriteAuthor, now: Date = Date()) throws {
        try Self.validateMemoryAuthor(author)
        guard !merging.isEmpty, Set(merging).count == merging.count, !merging.contains(keeping) else {
            throw StoreError.invalidWrite("merge needs one memory to keep and a distinct, non-empty list of others")
        }
        let kept = try writableMemory(keeping)
        guard kept.status == .active else { throw StoreError.invalidWrite("memory \(keeping) is not active and cannot absorb other memories") }
        let others = try merging.map(writableMemory)
        if author != .user {
            for row in [kept] + others {
                if let reason = row.protectionReason { throw StoreError.userProtected(id: row.id, reason: "memory \(row.id) \(reason) and cannot be merged") }
            }
        }
        var days = kept.sourceDays
        for row in others {
            insertRevision(of: row, by: author, at: now)
            // 证据并到保留的那条上：它已经有的终点只在需要时升为关键证据。
            var keptLinks = links[.memory(keeping)] ?? []
            for link in links[.memory(row.id)] ?? [] {
                if let index = keptLinks.firstIndex(where: { $0.target == link.target }) {
                    if link.role == .key { keptLinks[index].role = .key }
                } else {
                    keptLinks.append(link)
                }
            }
            links[.memory(keeping)] = keptLinks
            links[.memory(row.id)] = nil
            // 与人物的关联、以它为依据的人物档案，同样并到保留的那条上；保留的那条已经有同一个人的行时以它为准。
            for index in personMemories.indices where personMemories[index].memoryId == row.id {
                let person = personMemories[index].personId
                if !personMemories.contains(where: { $0.memoryId == keeping && $0.personId == person }) {
                    personMemories.append(PersonMemoryRow(
                        personId: person, memoryId: keeping, state: personMemories[index].state,
                        createdBy: personMemories[index].createdBy, createdAt: personMemories[index].createdAt
                    ))
                }
            }
            personMemories.removeAll { $0.memoryId == row.id }
            for source in personSourceRows where source.target == .memory(row.id) {
                if !personSourceRows.contains(where: { $0.personId == source.personId && $0.target == .memory(keeping) }) {
                    var moved = source
                    moved.target = .memory(keeping)
                    personSourceRows.append(moved)
                }
            }
            personSourceRows.removeAll { $0.target == .memory(row.id) }
            memories[row.id]?.status = .merged
            memories[row.id]?.mergedInto = keeping
            memories[row.id]?.updatedAt = now
            for (id, other) in memories where other.mergedInto == row.id { memories[id]?.mergedInto = keeping }
            days = Self.union(days, row.sourceDays)
        }
        memories[keeping]?.sourceDays = days
        memories[keeping]?.updatedAt = now
        if author == .user { memories[keeping]?.userEditedAt = now }
    }

    func memory(id: String) -> MemoryRecord? {
        memoryRow(resolving: id).map(memoryRecord)
    }

    public func searchMemories(_ query: MemoryQuery) -> [MemoryRecord] {
        let categories = query.categories.isEmpty ? MemoryCategory.topicNames : query.categories
        guard query.limit > 0, !query.statuses.isEmpty else { return [] }
        var phrases: [[String]] = []
        if let keywords = query.keywords?.trimmingCharacters(in: .whitespacesAndNewlines), !keywords.isEmpty {
            phrases = Self.queryPhrases(keywords)
            if phrases.isEmpty { return [] }
        }
        let candidates = memories.values.filter { row in
            categories.contains(row.category) && query.statuses.contains(row.status) && (query.section == nil || row.section == query.section)
        }
        let ordered: [MemoryRow]
        if !phrases.isEmpty {
            ordered = candidates
                .compactMap { row in
                    Self.relevance(Self.terms(row.text, row.section), phrases: phrases, match: query.match).map { (row, $0) }
                }
                .sorted { ($1.1, $0.0.seq) < ($0.1, $1.0.seq) }
                .map(\.0)
        } else {
            switch query.order {
            case .structure:
                ordered = candidates.sorted { a, b in
                    (a.category, a.section == nil ? 0 : 1, a.section ?? "", a.position, a.seq)
                        < (b.category, b.section == nil ? 0 : 1, b.section ?? "", b.position, b.seq)
                }
            case .recentlyUpdated:
                ordered = candidates.sorted { ($0.updatedAt, $0.seq) > ($1.updatedAt, $1.seq) }
            }
        }
        return ordered.dropFirst(max(0, query.offset)).prefix(query.limit).map(memoryRecord)
    }

    public func memoryRevisions(id: String) -> [MemoryRevision] {
        memoryRevisionRows[id] ?? []
    }

    func memoriesMerged(into id: String) -> [MemoryRecord] {
        memories.values.filter { $0.mergedInto == id }.sorted { $0.seq < $1.seq }.map(memoryRecord)
    }

    // MARK: - 笔记（AmaiDatabase+Notes）

    public mutating func createNote(scope: NoteScope, body: String, privacy: PrivacyVerdict? = nil, by author: NoteAuthor, now: Date = Date()) throws -> String {
        if case .category(let name) = scope, !MemoryCategory.topicNames.contains(name) {
            throw StoreError.invalidWrite("unknown memory category")
        }
        if NoteAuthor.isDigestOrigin(author.rawValue), case .category = scope {
            throw StoreError.invalidWrite("a day digest belongs to a day, not to a memory category")
        }
        let id = Self.newIdentifier(prefix: "n-") { noteRows[$0] != nil }
        let position = (noteRows.values.filter { $0.scope == scope }.map(\.position).max() ?? -1) + 1
        noteRows[id] = NoteRow(
            id: id, scope: scope, body: body, position: position, origin: author.rawValue, level: privacy?.level,
            basis: privacy?.basis, createdAt: now, updatedAt: now
        )
        return id
    }

    mutating func updateNote(id: String, body: String, now: Date = Date()) throws {
        guard noteRows[id] != nil else { throw StoreError.notFound(kind: "note", id: id) }
        noteRows[id]?.body = body
        noteRows[id]?.updatedAt = now
    }

    mutating func deleteNote(id: String) -> Bool {
        noteRows.removeValue(forKey: id) != nil
    }

    mutating func setNotePrivacy(id: String, level: PrivacyLevel) throws {
        guard noteRows[id] != nil else { throw StoreError.notFound(kind: "note", id: id) }
        noteRows[id]?.level = level
        noteRows[id]?.basis = .user
    }

    public func notes(scope: NoteScope) -> [NoteRecord] {
        noteRows.values.filter { $0.scope == scope }.sorted { ($0.position, $0.id) < ($1.position, $1.id) }.map { row in
            .restored(
                id: row.id, scope: row.scope, body: row.body, position: row.position, origin: row.origin, privacyLevel: row.level,
                privacyBasis: row.basis, createdAt: row.createdAt, updatedAt: row.updatedAt
            )
        }
    }
}
