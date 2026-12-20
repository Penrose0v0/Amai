import AmaiCore
import AmaiModels
import Foundation

// 人物（ADR-0016）：档案、与记忆的关联、来源、合并与撤销。规则照着 AmaiDatabase+People / +PersonMerge。
extension PreviewData {
    // MARK: - 行

    struct PersonRow: Sendable {
        let id: String
        let seq: Int64
        var displayName: String
        var aliases: [String]
        var attributes: [String: String]
        var status: PersonStatus
        var mergedInto: String?
        let origin: String
        var userEditedAt: Date?
        var privacy: DerivedPrivacyRow
        let createdAt: Date
        var updatedAt: Date

        var protectionReason: String? {
            if origin == WriteAuthor.user.storageValue { return "was created by the user" }
            if userEditedAt != nil { return "was edited by the user" }
            return nil
        }
    }

    struct PersonMemoryRow: Sendable {
        enum State: String, Sendable { case linked, rejected }
        let personId: String
        let memoryId: String
        let state: State
        let createdBy: String
        let createdAt: Date
    }

    /// 人物档案的来源：证据（活动、感知数据、内容块），或一条记忆。
    enum PersonSourceTarget: Sendable, Hashable {
        case evidence(EvidenceTarget)
        case memory(String)

        var kind: String {
            switch self {
            case .evidence(let target): target.kind
            case .memory: "memory"
            }
        }

        var storageId: String {
            switch self {
            case .evidence(let target): target.storageId
            case .memory(let id): id
            }
        }
    }

    struct PersonSourceRow: Sendable {
        let personId: String
        var target: PersonSourceTarget
        var state: LinkState
        let createdBy: String
        let createdAt: Date
    }

    struct MergeRow: Sendable {
        let id: Int64
        var keptId: String
        var mergedId: String
        var status: PersonMergeStatus
        let proposedBy: String
        let reason: String?
        let createdAt: Date
        var resolvedAt: Date?
        /// 合并之前已经并入被合并那份的旧档案：撤销时跟着回去。
        var reparented: [String] = []

        var record: PersonMergeRecord {
            .restored(
                id: id, keptId: keptId, mergedId: mergedId, status: status, proposedBy: proposedBy, reason: reason,
                createdAt: createdAt, resolvedAt: resolvedAt
            )
        }
    }

    // MARK: - 档案

    /// 按标识找档案；被并入的跟到保留的那份。
    func personRow(resolving raw: String) -> PersonRow? {
        var row = people[Self.canonicalId(raw) ?? raw]
        var hops = 0
        while let destination = row?.mergedInto, hops < 8 {
            row = people[destination]
            hops += 1
        }
        return row
    }

    func writablePerson(_ raw: String) throws -> PersonRow {
        let id = Self.canonicalId(raw) ?? raw
        guard let row = people[id] else { throw StoreError.notFound(kind: "person", id: raw) }
        if let destination = row.mergedInto { throw StoreError.invalidWrite("person \(id) was merged into \(destination)") }
        return row
    }

    /// 一份档案与并入它的旧档案，保留的那份在前。
    func family(of id: String) -> [PersonRow] {
        guard let kept = people[id] else { return [] }
        return [kept] + people.values.filter { $0.mergedInto == id }.sorted { $0.seq < $1.seq }
    }

    /// 档案名下的记忆（不含合并掉的）：并入的旧档案名下的也算，用户解除过的不算。
    func linkedMemoryRows(of id: String) -> [MemoryRow] {
        let familyIds = Set(family(of: id).map(\.id))
        let rows = personMemories.filter { familyIds.contains($0.personId) }
        let rejected = Set(rows.filter { $0.state == .rejected }.map(\.memoryId))
        let linked = Set(rows.filter { $0.state == .linked }.map(\.memoryId)).subtracting(rejected)
        return linked.compactMap { memories[$0] }.filter { $0.status != .merged }
    }

    /// 一条记忆关联到的档案（被并入的按保留的那份计；用户解除过的不算）。
    func effectiveOwners(ofMemory memoryId: String) -> [String] {
        let rows = personMemories.filter { $0.memoryId == memoryId && people[$0.personId] != nil }
            .sorted { ($0.createdAt, $0.personId) < ($1.createdAt, $1.personId) }
        func owner(_ row: PersonMemoryRow) -> String { people[row.personId]?.mergedInto ?? row.personId }
        let rejected = Set(rows.filter { $0.state == .rejected }.map(owner))
        var seen = Set<String>()
        return rows.compactMap { row in
            let id = owner(row)
            return rejected.contains(id) || !seen.insert(id).inserted ? nil : id
        }
    }

    /// 档案读取时的等级（AmaiDatabase.effectivePersonLevel）。
    func personLevel(of row: PersonRow, family: [PersonRow]) -> PrivacyLevel? {
        guard row.privacy.basis == .inherited else { return row.privacy.level }
        var level = row.privacy.floor
        for member in family.dropFirst() {
            level = Self.higher(level, member.privacy.floor)
            if member.privacy.basis != .inherited { level = Self.higher(level, member.privacy.level) }
        }
        return Self.higher(level, personSourceLevel(ids: Set(family.map(\.id))))
    }

    func personSourceLevel(ids: Set<String>) -> PrivacyLevel? {
        var level: PrivacyLevel?
        var seen = Set<PersonSourceTarget>()
        for source in personSourceRows where ids.contains(source.personId) && source.state == .valid && seen.insert(source.target).inserted {
            level = Self.higher(level, sourceLevel(source.target))
        }
        return level
    }

    func sourceLevel(_ target: PersonSourceTarget) -> PrivacyLevel? {
        switch target {
        case .evidence(let evidence): evidenceLevel(evidence).level
        case .memory(let id): memories[id] == nil ? nil : level(of: .memory(id))
        }
    }

    public func personRecord(resolving raw: String) -> PersonRecord? {
        guard let row = personRow(resolving: raw) else { return nil }
        let members = family(of: row.id)
        var aliases = row.aliases
        var attributes = row.attributes
        var mergedIds: [String] = []
        for member in members.dropFirst() {
            mergedIds.append(member.id)
            aliases.append(member.displayName)
            aliases += member.aliases
            for (key, value) in member.attributes where attributes[key] == nil { attributes[key] = value }
        }
        return .restored(
            id: row.id, displayName: row.displayName, aliases: PersonName.cleanAliases(aliases, displayName: row.displayName),
            attributes: attributes, status: row.status, mergedInto: row.mergedInto, mergedIds: mergedIds, origin: row.origin,
            userEditedAt: row.userEditedAt, privacyLevel: personLevel(of: row, family: members), privacyBasis: row.privacy.basis,
            createdAt: row.createdAt, updatedAt: row.updatedAt
        )
    }

    // MARK: - 校验

    static func validatedName(_ raw: String) throws -> String {
        let name = PersonName.clean(raw)
        guard !name.isEmpty else { throw StoreError.invalidWrite("person name is empty") }
        guard name.count <= 120 else { throw StoreError.invalidWrite("person name is too long") }
        return name
    }

    static func validatedAliases(_ raw: [String], displayName: String) throws -> [String] {
        let aliases = PersonName.cleanAliases(raw, displayName: displayName)
        guard aliases.count <= 20 else { throw StoreError.invalidWrite("too many aliases") }
        return aliases
    }

    static func validatedAttributes(_ raw: [String: String]) throws -> [String: String] {
        var attributes: [String: String] = [:]
        for (rawKey, rawValue) in raw {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !value.isEmpty else { continue }
            guard key.count <= 40, value.count <= 400 else { throw StoreError.invalidWrite("a person attribute is too long") }
            attributes[key] = value
        }
        guard attributes.count <= 20 else { throw StoreError.invalidWrite("too many person attributes") }
        return attributes
    }

    // MARK: - 写入

    public mutating func createPerson(
        _ person: PersonWrite, sources: [EvidenceTarget] = [], memories linked: [String] = [], by author: WriteAuthor, now: Date = Date()
    ) throws -> PersonRecord {
        try Self.validateMemoryAuthor(author)
        let name = try Self.validatedName(person.displayName)
        let aliases = try Self.validatedAliases(person.aliases, displayName: name)
        let attributes = try Self.validatedAttributes(person.attributes)
        let keys = ([name] + aliases).map(PersonName.key)
        if author == .user {
            deletedPersonNames.subtract(keys)
        } else if deletedPersonNames.contains(PersonName.key(name)) {
            throw StoreError.userProtected(id: "", reason: "the user deleted the profile with this name; it cannot be created again")
        }
        let id = UUID().uuidString
        let privacy: DerivedPrivacyRow = switch person.privacy {
        case .fixed(let verdict): DerivedPrivacyRow(level: verdict.level, basis: verdict.basis, floor: nil)
        case .inherited(let floor): DerivedPrivacyRow(level: nil, basis: .inherited, floor: floor.level)
        }
        people[id] = PersonRow(
            id: id, seq: nextSequence(), displayName: name, aliases: aliases, attributes: attributes, status: .active, mergedInto: nil,
            origin: author.storageValue, userEditedAt: nil, privacy: privacy, createdAt: now, updatedAt: now
        )
        try insertPersonSources(sources, personId: id, by: author, at: now)
        for memory in linked {
            _ = try linkPersonMemory(personId: id, memoryId: memory, by: author, now: now)
            // 新建时给出的记忆同时是这份档案的依据。
            guard let row = memoryRow(resolving: memory) else { throw StoreError.notFound(kind: "memory", id: memory) }
            if let index = personSourceRows.firstIndex(where: { $0.personId == id && $0.target == .memory(row.id) }) {
                personSourceRows[index].state = .valid
            } else {
                personSourceRows.append(PersonSourceRow(
                    personId: id, target: .memory(row.id), state: .valid, createdBy: author.storageValue, createdAt: now
                ))
            }
        }
        guard let record = personRecord(resolving: id) else { throw StoreError.notFound(kind: "person", id: id) }
        return record
    }

    @discardableResult
    private mutating func insertPersonSources(_ sources: [EvidenceTarget], personId: String, by author: WriteAuthor, at time: Date) throws -> Int {
        var added = 0
        for source in sources {
            var target = source
            if case .activity(let raw) = source {
                guard let id = Self.canonicalId(raw) else { throw StoreError.linkTargetMissing(kind: source.kind, id: raw) }
                target = .activity(id)
            }
            guard evidenceLevel(target).exists else { throw StoreError.linkTargetMissing(kind: source.kind, id: source.storageId) }
            if let index = personSourceRows.firstIndex(where: { $0.personId == personId && $0.target == .evidence(target) }) {
                guard personSourceRows[index].state != .valid else { continue }
                personSourceRows[index].state = .valid
            } else {
                personSourceRows.append(PersonSourceRow(
                    personId: personId, target: .evidence(target), state: .valid, createdBy: author.storageValue, createdAt: time
                ))
            }
            added += 1
        }
        return added
    }

    @discardableResult
    public mutating func updatePerson(id raw: String, _ change: PersonChange, by author: WriteAuthor, now: Date = Date()) throws -> Bool {
        try Self.validateMemoryAuthor(author)
        let row = try writablePerson(raw)
        let id = row.id
        let name = try change.displayName.map(Self.validatedName) ?? row.displayName
        // 改了显示名称而没有给别名：旧名称留作别名。
        var aliasInput = change.aliases ?? row.aliases
        if change.aliases == nil, PersonName.key(name) != PersonName.key(row.displayName) { aliasInput.append(row.displayName) }
        var attributeInput = try change.attributes.map(Self.validatedAttributes) ?? row.attributes

        // 整份替换给出的是合并之后看到的别名与属性：由并入的旧档案带来的部分留在旧档案自己那里（AmaiDatabase.updatePerson）。
        var memberUpdates: [(id: String, aliases: [String], attributes: [String: String])] = []
        let members = (change.aliases != nil || change.attributes != nil) ? Array(family(of: id).dropFirst()) : []
        if !members.isEmpty {
            let keptAliasKeys = Set((change.aliases ?? []).map(PersonName.key))
            var inheritedAliasKeys = Set<String>()
            var inheritedAttributes: [String: String] = [:]
            for member in members {
                var memberAliases = member.aliases
                var memberAttributes = member.attributes
                inheritedAliasKeys.insert(PersonName.key(member.displayName))
                if change.aliases != nil { memberAliases.removeAll { !keptAliasKeys.contains(PersonName.key($0)) } }
                inheritedAliasKeys.formUnion(memberAliases.map(PersonName.key))
                if change.attributes != nil {
                    for (key, value) in memberAttributes where row.attributes[key] == nil {
                        if attributeInput[key] == nil {
                            memberAttributes[key] = nil
                        } else if inheritedAttributes[key] == nil {
                            inheritedAttributes[key] = value
                        }
                    }
                }
                if memberAliases != member.aliases || memberAttributes != member.attributes {
                    memberUpdates.append((member.id, memberAliases, memberAttributes))
                }
            }
            if change.aliases != nil { aliasInput.removeAll { inheritedAliasKeys.contains(PersonName.key($0)) } }
            for (key, value) in inheritedAttributes where attributeInput[key] == value { attributeInput[key] = nil }
        }

        let aliases = try Self.validatedAliases(aliasInput + change.addAliases, displayName: name)
        for (key, value) in change.mergeAttributes {
            attributeInput[key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = value
        }
        let attributes = try Self.validatedAttributes(attributeInput)
        let contentChanged = name != row.displayName || aliases != row.aliases || attributes != row.attributes || !memberUpdates.isEmpty
        if contentChanged {
            if author != .user, let reason = row.protectionReason {
                throw StoreError.userProtected(id: id, reason: "person \(id) \(reason) and cannot be rewritten")
            }
            personRevisionRows[id, default: []].append(.restored(
                personId: id, displayName: row.displayName, aliases: row.aliases, attributes: row.attributes,
                changedBy: author.storageValue, changedAt: now
            ))
            people[id]?.displayName = name
            people[id]?.aliases = aliases
            people[id]?.attributes = attributes
            people[id]?.updatedAt = now
            if author == .user { people[id]?.userEditedAt = now }
            for member in memberUpdates {
                people[member.id]?.aliases = member.aliases
                people[member.id]?.attributes = member.attributes
            }
        }
        if contentChanged, author != .user { raisePersonFloor(id: id, to: change.floor) }
        return contentChanged
    }

    private mutating func raisePersonFloor(id: String, to declared: PrivacyFloor) {
        guard let row = people[id] else { return }
        var floor = Self.higher(row.privacy.floor, declared.level)
        if row.privacy.basis == .inherited {
            people[id]?.privacy.floor = floor
            return
        }
        let mix = Self.higher(floor, personSourceLevel(ids: Set(family(of: id).map(\.id))))
        guard mix != nil, Self.rank(mix) > Self.rank(row.privacy.level) else {
            people[id]?.privacy.floor = floor
            return
        }
        if row.privacy.basis != nil { floor = Self.higher(floor, row.privacy.level) }
        people[id]?.privacy.floor = floor
        people[id]?.privacy.basis = .inherited
    }

    mutating func setPersonPrivacy(id raw: String, level: PrivacyLevel) throws {
        let id = try writablePerson(raw).id
        people[id]?.privacy = DerivedPrivacyRow(level: level, basis: .user, floor: nil)
    }

    @discardableResult
    mutating func deletePerson(id raw: String, by author: WriteAuthor) throws -> Bool {
        try Self.validateMemoryAuthor(author)
        guard let row = personRow(resolving: raw) else { return false }
        if author != .user, let reason = row.protectionReason {
            throw StoreError.userProtected(id: row.id, reason: "person \(row.id) \(reason) and cannot be deleted")
        }
        if author == .user {
            for member in family(of: row.id) { deletedPersonNames.formUnion(([member.displayName] + member.aliases).map(PersonName.key)) }
        }
        deletePersonRows(id: row.id)
        return true
    }

    /// 删掉一份档案与并入它的旧档案；关联、来源、修改记录与合并记录随之删除（数据库里是级联删除）。
    mutating func deletePersonRows(id: String) {
        let ids = Set(family(of: id).map(\.id))
        guard !ids.isEmpty else { return }
        for id in ids {
            people[id] = nil
            personRevisionRows[id] = nil
        }
        personMemories.removeAll { ids.contains($0.personId) }
        personSourceRows.removeAll { ids.contains($0.personId) }
        for (mergeId, merge) in mergeRows where ids.contains(merge.keptId) || ids.contains(merge.mergedId) { mergeRows[mergeId] = nil }
    }

    @discardableResult
    public mutating func linkPersonMemory(personId: String, memoryId: String, by author: WriteAuthor, now: Date = Date()) throws -> PersonLinkOutcome {
        try Self.validateMemoryAuthor(author)
        let person = try writablePerson(personId).id
        guard let memory = memoryRow(resolving: memoryId)?.id else { throw StoreError.notFound(kind: "memory", id: memoryId) }
        let familyIds = Set(family(of: person).map(\.id))
        let existing = personMemories.filter { $0.memoryId == memory && familyIds.contains($0.personId) }
        let rejected = existing.contains { $0.state == .rejected }
        if rejected, author != .user {
            throw StoreError.userProtected(
                id: person, reason: "the user removed the association between person \(person) and memory \(memory); it cannot be linked again"
            )
        }
        if !rejected, existing.contains(where: { $0.state == .linked }) { return .alreadyLinked }
        personMemories.removeAll { $0.memoryId == memory && familyIds.contains($0.personId) }
        personMemories.append(PersonMemoryRow(personId: person, memoryId: memory, state: .linked, createdBy: author.storageValue, createdAt: now))
        return .linked
    }

    @discardableResult
    public mutating func unlinkPersonMemory(personId: String, memoryId: String, by author: WriteAuthor, now: Date = Date()) throws -> Bool {
        try Self.validateMemoryAuthor(author)
        let person = try writablePerson(personId).id
        let memory = memoryRow(resolving: memoryId)?.id ?? memoryId
        let familyIds = Set(family(of: person).map(\.id))
        let inScope: (PersonMemoryRow) -> Bool = { $0.memoryId == memory && familyIds.contains($0.personId) }
        let linked = personMemories.filter { inScope($0) && $0.state == .linked }
        guard !linked.isEmpty else { return false }
        if author == .user {
            personMemories.removeAll(where: inScope)
            personMemories.append(PersonMemoryRow(personId: person, memoryId: memory, state: .rejected, createdBy: "user", createdAt: now))
        } else {
            if linked.contains(where: { $0.createdBy == WriteAuthor.user.storageValue }) {
                throw StoreError.userProtected(id: person, reason: "the user linked memory \(memory) to person \(person); the association cannot be removed")
            }
            personMemories.removeAll { inScope($0) && $0.state == .linked }
        }
        return true
    }

    // MARK: - 读取

    func searchPeople(keywords: String?, limit: Int = 50) -> [PersonRecord] {
        let active = people.values.filter { $0.status == .active }
        if let keywords = keywords?.trimmingCharacters(in: .whitespacesAndNewlines), !keywords.isEmpty {
            let phrases = Self.queryPhrases(keywords)
            guard !phrases.isEmpty else { return [] }
            return active
                .compactMap { row -> (PersonRow, Double)? in
                    var texts: [String] = []
                    for member in family(of: row.id) {
                        texts.append(member.displayName)
                        texts += member.aliases
                        texts += member.attributes.sorted { $0.key < $1.key }.map(\.value)
                    }
                    let terms = texts.flatMap { Self.terms($0) }
                    return Self.relevance(terms, phrases: phrases, match: .all).map { (row, $0) }
                }
                .sorted { ($1.1, $0.0.seq) < ($0.1, $1.0.seq) }
                .prefix(limit)
                .compactMap { personRecord(resolving: $0.0.id) }
        }
        return active.sorted { ($0.updatedAt, $0.seq) > ($1.updatedAt, $1.seq) }.prefix(limit).compactMap { personRecord(resolving: $0.id) }
    }

    func peopleOverview() -> [PersonOverview] {
        people.values.filter { $0.status == .active }.compactMap { row -> PersonOverview? in
            guard let record = personRecord(resolving: row.id) else { return nil }
            let active = linkedMemoryRows(of: row.id).filter { $0.status == .active }
            return PersonOverview(person: record, memoryCount: active.count, lastMemoryAt: active.map(\.updatedAt).max())
        }
        .sorted { a, b in (a.lastMemoryAt ?? a.person.updatedAt, a.person.id) > (b.lastMemoryAt ?? b.person.updatedAt, b.person.id) }
    }

    func memories(ofPerson id: String) -> [MemoryRecord]? {
        guard let row = personRow(resolving: id) else { return nil }
        return linkedMemoryRows(of: row.id).map(memoryRecord).sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
    }

    func peopleLinked(to memoryIds: [String]) -> [String: [PersonRecord]] {
        var result: [String: [PersonRecord]] = [:]
        for memoryId in memoryIds {
            guard let memory = memoryRow(resolving: memoryId) else { continue }
            for owner in effectiveOwners(ofMemory: memory.id) {
                if let record = personRecord(resolving: owner) { result[memoryId, default: []].append(record) }
            }
        }
        return result
    }

    func personLinks() -> [String: [String]] {
        var result: [String: [String]] = [:]
        for memoryId in Set(personMemories.filter { $0.state == .linked }.map(\.memoryId)) {
            let owners = effectiveOwners(ofMemory: memoryId)
            if !owners.isEmpty { result[memoryId] = owners }
        }
        return result
    }

    func personSources(id: String) -> [EvidenceLink] {
        guard let row = personRow(resolving: id) else { return [] }
        let familyIds = Set(family(of: row.id).map(\.id))
        var seen = Set<EvidenceTarget>()
        return personSourceRows
            .filter { familyIds.contains($0.personId) }
            .sorted { ($1.createdAt, $0.target.kind, $0.target.storageId) < ($0.createdAt, $1.target.kind, $1.target.storageId) }
            .compactMap { source in
                // 记忆作为来源不在证据列表里（`EvidenceTarget` 没有记忆）：它们在档案的记忆列表里。
                guard case .evidence(let target) = source.target, seen.insert(target).inserted else { return nil }
                return .restored(target: target, role: .key, state: source.state, createdBy: source.createdBy, createdAt: source.createdAt)
            }
    }

    func personRevisions(id: String) -> [PersonRevision] {
        guard let row = personRow(resolving: id) else { return [] }
        return personRevisionRows[row.id] ?? []
    }

    // MARK: - 合并（AmaiDatabase+PersonMerge）

    public mutating func proposePersonMerge(keeping: String, merging: String, reason: String?, by author: WriteAuthor, now: Date = Date()) throws -> PersonMergeRecord {
        try Self.validateMemoryAuthor(author)
        let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let kept = try writablePerson(keeping).id
        let merged = try writablePerson(merging).id
        guard kept != merged else { throw StoreError.invalidWrite("a person cannot be merged into itself") }
        let between: (MergeRow) -> Bool = { ($0.keptId == kept && $0.mergedId == merged) || ($0.keptId == merged && $0.mergedId == kept) }
        if mergeRows.values.contains(where: { between($0) && [.rejected, .undone].contains($0.status) }) {
            throw StoreError.userProtected(id: kept, reason: "the user decided that persons \(kept) and \(merged) are different people")
        }
        if let existing = mergeRows.values.filter({ between($0) && $0.status == .proposed }).min(by: { $0.id < $1.id }) {
            return existing.record
        }
        let id = nextSequence()
        mergeRows[id] = MergeRow(
            id: id, keptId: kept, mergedId: merged, status: .proposed, proposedBy: author.storageValue,
            reason: (reason?.isEmpty ?? true) ? nil : reason, createdAt: now, resolvedAt: nil
        )
        return mergeRows[id]!.record
    }

    mutating func rejectPersonMerge(id: Int64, now: Date = Date()) throws {
        guard mergeRows[id]?.status == .proposed else { throw StoreError.notFound(kind: "person_merge", id: String(id)) }
        mergeRows[id]?.status = .rejected
        mergeRows[id]?.resolvedAt = now
    }

    @discardableResult
    public mutating func mergePeople(keeping: String, merging: String, by author: WriteAuthor, proposal: Int64? = nil, now: Date = Date()) throws -> PersonMergeRecord {
        guard author == .user else { throw StoreError.invalidWrite("only the user can merge people; propose the merge instead") }
        let keptRow = try writablePerson(keeping)
        let mergedRow = try writablePerson(merging)
        let kept = keptRow.id, merged = mergedRow.id
        guard kept != merged else { throw StoreError.invalidWrite("a person cannot be merged into itself") }
        let mergedLevel = personLevel(of: mergedRow, family: family(of: merged))
        let reparented = people.values.filter { $0.mergedInto == merged }.sorted { $0.seq < $1.seq }.map(\.id)
        for id in reparented { people[id]?.mergedInto = kept }
        people[merged]?.status = .merged
        people[merged]?.mergedInto = kept
        people[merged]?.updatedAt = now
        people[kept]?.updatedAt = now
        // 保留的那份等级是给定的：被并入那份此刻的等级更高时抬到同样的等级。
        if keptRow.privacy.basis != .inherited, Self.rank(mergedLevel) > Self.rank(keptRow.privacy.level) {
            people[kept]?.privacy.level = mergedLevel
            if keptRow.privacy.basis == nil { people[kept]?.privacy.basis = mergedRow.privacy.basis }
        }
        let recordId: Int64
        if let proposal, mergeRows[proposal]?.status == .proposed {
            mergeRows[proposal]?.keptId = kept
            mergeRows[proposal]?.mergedId = merged
            mergeRows[proposal]?.status = .merged
            mergeRows[proposal]?.reparented = reparented
            mergeRows[proposal]?.resolvedAt = now
            recordId = proposal
        } else {
            recordId = nextSequence()
            mergeRows[recordId] = MergeRow(
                id: recordId, keptId: kept, mergedId: merged, status: .merged, proposedBy: "user", reason: nil, createdAt: now,
                resolvedAt: now, reparented: reparented
            )
        }
        // 这一对之间其余待确认的建议已经没有意义。
        for (id, row) in mergeRows where row.status == .proposed && id != recordId
            && ((row.keptId == kept && row.mergedId == merged) || (row.keptId == merged && row.mergedId == kept)) {
            mergeRows[id] = nil
        }
        return mergeRows[recordId]!.record
    }

    mutating func undoPersonMerge(id: Int64, now: Date = Date()) throws {
        guard let row = mergeRows[id], row.status == .merged else { throw StoreError.notFound(kind: "person_merge", id: String(id)) }
        guard let destination = people[row.mergedId]?.mergedInto else {
            throw StoreError.invalidWrite("person \(row.mergedId) is no longer merged")
        }
        people[row.mergedId]?.status = .active
        people[row.mergedId]?.mergedInto = nil
        people[row.mergedId]?.updatedAt = now
        for old in row.reparented where people[old]?.status == .merged && people[old]?.mergedInto == destination {
            people[old]?.mergedInto = row.mergedId
        }
        people[destination]?.updatedAt = now
        mergeRows[id]?.status = .undone
        mergeRows[id]?.resolvedAt = now
    }

    public func personMerges(statuses: Set<PersonMergeStatus>, involving person: String?) -> [PersonMergeRecord] {
        guard !statuses.isEmpty else { return [] }
        let id = person.map { Self.canonicalId($0) ?? $0 }
        return mergeRows.values
            .filter { statuses.contains($0.status) && (id == nil || $0.keptId == id || $0.mergedId == id) }
            .sorted { $0.id > $1.id }
            .map(\.record)
    }

    func profilesMerged(into id: String) -> [PersonRecord] {
        guard let kept = personRow(resolving: id) else { return [] }
        return family(of: kept.id).dropFirst().map { row in
            .restored(
                id: row.id, displayName: row.displayName, aliases: PersonName.cleanAliases(row.aliases, displayName: row.displayName),
                attributes: row.attributes, status: row.status, mergedInto: row.mergedInto, mergedIds: [], origin: row.origin,
                userEditedAt: row.userEditedAt, privacyLevel: row.privacy.basis == .inherited ? row.privacy.floor : row.privacy.level,
                privacyBasis: row.privacy.basis, createdAt: row.createdAt, updatedAt: row.updatedAt
            )
        }
    }
}
