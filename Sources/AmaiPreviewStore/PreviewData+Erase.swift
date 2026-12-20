import AmaiCore
import AmaiModels
import Foundation

// 删除一个时间段，以及只以被删内容为证据的活动、记忆与人物档案（docs/memory.md §7）。
// 规则照着 AmaiDatabase+Lifecycle.erase / +DerivedLifecycle。
extension PreviewData {
    /// 失去来源的派生数据与人物档案。
    struct SourceLoss {
        var affected = Set<DerivedRef>()
        var affectedPeople = Set<String>()
    }

    /// 删除的结果：主数据库的计数，与一并删除、保留下来的条目（标题或文字）。
    public struct Erasure: Sendable {
        /// 与主数据库相同的删除计数（界面的"删除时间段"显示它）。
        public var report = EraseReport()
        var deletedActivities: [String] = []
        var deletedMemories: [String] = []
        var retainedActivities: [String] = []
        var retainedMemories: [String] = []
        var deletedPeople: [String] = []
    }

    /// 指向 `targets` 的关联（以及人物档案的来源）标成"来源已删除"。失去的证据的等级并进下限：
    /// 派生数据的等级保持失效前的值，不因来源消失而降低。要在终点被删之前调用，等级才算得出来。
    mutating func invalidateLinks(to targets: Set<EvidenceTarget>, loss: inout SourceLoss) {
        guard !targets.isEmpty else { return }
        for index in personSourceRows.indices {
            guard case .evidence(let target) = personSourceRows[index].target, targets.contains(target),
                  personSourceRows[index].state == .valid
            else { continue }
            let person = personSourceRows[index].personId
            foldIntoPersonFloor(evidenceLevel(target).level, personId: person)
            personSourceRows[index].state = .sourceDeleted
            loss.affectedPeople.insert(person)
        }
        for (source, rows) in links {
            var changed = rows
            for index in changed.indices where changed[index].state == .valid && targets.contains(changed[index].target) {
                loss.affected.insert(source)
                if changed[index].role == .key, let lost = evidenceLevel(changed[index].target).level {
                    updatePrivacy(of: source) { $0.floor = Self.higher($0.floor, lost) }
                }
                changed[index].state = .sourceDeleted
            }
            links[source] = changed
        }
    }

    /// 失去的来源的等级并进档案的下限：档案的等级保持失效前的值。
    private mutating func foldIntoPersonFloor(_ lost: PrivacyLevel?, personId: String) {
        guard let lost, let floor = people[personId]?.privacy.floor else {
            if let lost, people[personId] != nil { people[personId]?.privacy.floor = lost }
            return
        }
        people[personId]?.privacy.floor = max(floor, lost)
    }

    mutating func deleteActivityRow(id: String, loss: inout SourceLoss) {
        invalidateLinks(to: [.activity(id)], loss: &loss)
        links[.activity(id)] = nil
        activities[id] = nil
    }

    /// 删掉一条记忆与合并进它的记忆。返回以它们为依据的人物档案。
    @discardableResult
    mutating func deleteMemoryRows(id: String) -> Set<String> {
        guard memories[id] != nil else { return [] }
        var family: Set<String> = [id]
        var frontier: Set<String> = [id]
        while !frontier.isEmpty {
            let next = Set(memories.values.filter { $0.mergedInto.map(frontier.contains) ?? false }.map(\.id)).subtracting(family)
            family.formUnion(next)
            frontier = next
        }
        // 以这些记忆为依据的人物档案：等级并进下限、来源标成已删除；与人物的关联随记忆删除。
        var people = Set<String>()
        for index in personSourceRows.indices {
            guard case .memory(let memory) = personSourceRows[index].target, family.contains(memory),
                  personSourceRows[index].state == .valid
            else { continue }
            let person = personSourceRows[index].personId
            foldIntoPersonFloor(level(of: .memory(memory)), personId: person)
            personSourceRows[index].state = .sourceDeleted
            people.insert(person)
        }
        personMemories.removeAll { family.contains($0.memoryId) }
        for memory in family {
            links[.memory(memory)] = nil
            memoryRevisionRows[memory] = nil
            memories[memory] = nil
        }
        return people
    }

    private func itemText(_ source: DerivedRef) -> String? {
        switch source {
        case .activity(let id): activities[id]?.title
        case .memory(let id): memories[id]?.text
        }
    }

    private static func ordered(_ sources: Set<DerivedRef>) -> [DerivedRef] {
        sources.sorted { a, b in
            if kind(of: a) != kind(of: b) { return kind(of: a) == "activity" }
            return a.id < b.id
        }
    }

    /// 关键证据全部失效的活动与记忆一并删除（活动在前：它被删之后，引用它的记忆才进入检查的范围）；
    /// 然后是只来自被删内容、名下也没有记忆的人物档案。
    private mutating func removeUnsupportedDerivedData(after loss: inout SourceLoss, into erasure: inout Erasure) {
        var deleted = Set<DerivedRef>()
        var peopleLosingMemories = Set<String>()
        var changed = true
        while changed {
            changed = false
            for source in Self.ordered(loss.affected.subtracting(deleted)) {
                let keys = (links[source] ?? []).filter { $0.role == .key }
                guard !keys.isEmpty, keys.allSatisfy({ $0.state == .sourceDeleted }) else { continue }
                switch source {
                case .activity(let id):
                    if let text = itemText(source) { erasure.deletedActivities.append(text) }
                    deleteActivityRow(id: id, loss: &loss)
                case .memory(let id):
                    if let text = itemText(source) { erasure.deletedMemories.append(text) }
                    peopleLosingMemories.formUnion(deleteMemoryRows(id: id))
                }
                deleted.insert(source)
                changed = true
            }
        }
        for source in Self.ordered(loss.affected.subtracting(deleted)) {
            guard let text = itemText(source) else { continue }
            switch source {
            case .activity: erasure.retainedActivities.append(text)
            case .memory: erasure.retainedMemories.append(text)
            }
        }
        for candidate in loss.affectedPeople.union(peopleLosingMemories).sorted() {
            guard let row = personRow(resolving: candidate), row.protectionReason == nil else { continue }
            let familyIds = Set(family(of: row.id).map(\.id))
            let sources = personSourceRows.filter { familyIds.contains($0.personId) }
            guard !sources.isEmpty, sources.allSatisfy({ $0.state == .sourceDeleted }), linkedMemoryRows(of: row.id).isEmpty else { continue }
            erasure.deletedPeople.append(row.displayName)
            deletePersonRows(id: row.id)
        }
    }

    /// 删除一个时间段（含两端）里的全部采集，并留下墓碑：之后与它重叠的活动不再写入。
    @discardableResult
    public mutating func erase(from start: Date, to requestedEnd: Date, now: Date = Date()) -> Erasure {
        // 墓碑只覆盖过去。
        let end = min(requestedEnd, now)
        guard end >= start else { return Erasure() }
        tombstones.append(Tombstone(start: start, end: end))
        var erasure = Erasure()
        var loss = SourceLoss()
        let inRange = observations.values.filter { $0.wallTime >= start && $0.wallTime <= end }
        erasure.report.observations = inRange.count
        let contentIds = Set(inRange.flatMap(\.contentIds))
        let contextIds = Set(inRange.map(\.contextId))
        invalidateLinks(to: Set(inRange.map { .observation($0.id) }), loss: &loss)
        let deletedCaptures = Set(captures.values.filter { $0.wallTime >= start && $0.wallTime <= end }.map(\.id))
        erasure.report.captures = deletedCaptures.count
        for id in deletedCaptures { captures[id] = nil }
        for (id, row) in observations where deletedCaptures.contains(row.captureId) { observations[id] = nil }
        let stillUsed = Set(observations.values.flatMap(\.contentIds))
        for contentId in contentIds.subtracting(stillUsed).sorted() {
            guard let content = contents.removeValue(forKey: contentId) else { continue }
            contentKeys = contentKeys.filter { $0.value != contentId }
            let referenced = Set(contents.values.flatMap(\.blockIds))
            for blockId in Set(content.blockIds).subtracting(referenced).sorted() {
                invalidateLinks(to: [.block(blockId)], loss: &loss)
                if let block = blocks.removeValue(forKey: blockId) { blockKeys[block.key] = nil }
                erasure.report.blocks += 1
            }
        }
        // 窗口标题也是内容：没有任何引用的上下文一并删除。
        for contextId in contextIds
        where !observations.values.contains(where: { $0.contextId == contextId })
            && !contents.values.contains(where: { $0.contextId == contextId })
            && !blocks.values.contains(where: { $0.contextId == contextId }) {
            contexts[contextId] = nil
            contextKeys = contextKeys.filter { $0.value != contextId }
        }
        // 时间范围完全落在被删时间段里的活动一并删除，不管它有没有证据关联。
        for row in activities.values.filter({ $0.start >= start && $0.end <= end }).sorted(by: { $0.seq < $1.seq }) {
            erasure.deletedActivities.append(row.title)
            deleteActivityRow(id: row.id, loss: &loss)
        }
        removeUnsupportedDerivedData(after: &loss, into: &erasure)
        return erasure
    }
}
