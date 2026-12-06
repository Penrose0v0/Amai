import AmaiCore
import AmaiMemory
import AmaiStore
import CryptoKit
import Foundation
import os

// MARK: - 报告与初始等级

/// 一次导入的结果。只有数量、位置与耗时，不含任何内容。
public struct ImportReport: Sendable, Equatable {
    public struct Tally: Sendable, Equatable {
        /// 这次新写入的行。
        public var created = 0
        /// 已有、这次更新了内容的行（只有活动：按标识覆盖）。
        public var updated = 0
        /// 已有、与输入一致的行。
        public var unchanged = 0
        /// 输入里已经没有、这次从数据库删掉的行。
        public var removed = 0

        public init() {}

        /// 导入之后数据库里对应这份输入的行数。
        public var total: Int { created + updated + unchanged }
    }

    /// 有效的长期记忆（系统区块里的条目）。
    public var memories = Tally()
    /// "变更记录"里的条目：存为撤下（retired）的记忆。
    public var history = Tally()
    /// 笔记：区块之外的用户内容、日终摘要、区块里无法识别的内容。
    public var notes = Tally()
    public var activities = Tally()
    /// 这次实际处理的文件数，与输入没有变化、直接跳过的文件数。
    public var filesImported = 0
    public var filesUnchanged = 0
    /// 跳过与无法解析的位置（文件与行号）。输入没有变化的文件，上一次的问题会原样重报。
    public var issues: [MigrationIssue] = []
    public var duration: TimeInterval = 0

    public init() {}

    /// 没有进入数据库的内容：往返校验会把它们报告为差异（记忆目录里不归迁移管的文件除外，见 `MigrationIssue.Kind.unsupportedFile`）。
    public var notImported: [MigrationIssue] {
        issues.filter { Self.notImportedKinds.contains($0.kind) }
    }

    /// 没有按条目读懂、按原文存成笔记的位置。内容没有丢。
    public var preservedAsNotes: [MigrationIssue] {
        issues.filter { Self.preservedKinds.contains($0.kind) }
    }

    static let notImportedKinds: Set<MigrationIssue.Kind> = [
        .invalidUTF8, .unsupportedFile, .unreadableFile, .invalidSegment, .tombstoned, .historyConflict,
    ]
    static let preservedKinds: Set<MigrationIssue.Kind> = [
        .malformedBlock, .markerInCodeFence, .strayMarker, .unrecognizedBlockContent, .nonCanonicalEntry, .duplicateEntry,
        .emptySection, .timelineEntryDiffers,
    ]
}

/// 导入时的隐私等级：**未分类**（2026-11-27 用户决定，ADR-0015 第三次调整；取代 D21 按分区给的临时等级）。
///
/// 等级按内容实际披露的信息判断，不按分区或话题；旧记忆里的未分类内容由按需分类处理（`AmaiPrivacy.PrivacyClassificationService`）：
/// 下游 Agent 读到时先分类再交付，分类之前对下游不可见。依据记为 `rule:migration`，表示"导入时没有分类"。
/// Amai 自己（用户本人、本机与已授权的云端引擎）不受影响：引擎可以读未分类的内容。
public enum MemoryMigrationPrivacy {
    public static let basis = PrivacyBasis.rule("migration")
    static let unclassified = PrivacyVerdict(level: nil, basis: basis)

    public static func memory(category: String) -> PrivacyVerdict { unclassified }
    public static func note(category: String) -> PrivacyVerdict { unclassified }
    public static let activity = unclassified
    public static let digest = unclassified
    public static let dailyUserNote = unclassified
}

// MARK: - 导入

/// 把现有的 Markdown 记忆与旧版活动片段导入主数据库（refactor-plan §9"记忆迁移"第 2 步）。
///
/// - **只读**：不删除、移动或改写记忆目录与旧片段目录里的任何文件。
/// - **幂等、可续跑**：同一份输入重复导入不产生新行，标识不变；中途失败后再运行，从停下的文件继续。
/// - **以输入为准**：输入变了（并行期旧管线仍在写 Markdown），数据库里由导入产生、且导入之后没有被改过的行跟着变——
///   Markdown 里已经没有的条目会从数据库删掉。因此**切换到以数据库为真相之后不得再运行导入**。
///   用户或 Agent 在数据库里改过的行不会被导入删除或覆盖。
/// - **不丢内容**：系统区块里读得懂的条目成为记忆，其余每一个字节都按原文成为笔记；存不进数据库的（非 UTF-8）
///   如实报告，不做近似处理。
///
/// 去向：
///
/// | Markdown / 旧片段 | 数据库 |
/// |---|---|
/// | 分区文件系统区块里的条目 | `memory`（`origin = import`），文字、小节、结构化字段、来源日期原样保留；旧的 `kind:` 忽略 |
/// | "变更记录"里的条目 | `memory`，`status = retired`（保留为历史，不是有效记忆） |
/// | 系统区块之外的内容 | `note`（分区或 `daily:<日期>`），逐字节保留 |
/// | 区块里不是系统条目的内容 | `note`，逐字节保留，版式里记下它在区块中的位置 |
/// | 日终摘要 | `note`（`daily:<日期>`，`origin = import:digest`，`NoteRecord.isDayDigest` 为真） |
/// | `segments.json` 的片段 | `activity`，沿用原 UUID，`origin = legacy:extraction` |
/// | daily 时间线里有、片段里没有的条目 | 按 Markdown 重建的 `activity`（只有时间、标题、摘要、置信度）|
///
/// 旧记忆只有来源日期：保留在 `source_days`，不为它们建立来源关联（把记忆关联到当天的所有活动，会在用户删除那一天时
/// 连带删掉记忆）。旧片段的 `observations` 在新库里没有对应的感知数据，同样不建关联：旧活动只有时间范围，没有证据。
public struct MemoryImporter: Sendable {
    public enum ImportError: Error, Equatable {
        /// 记忆目录不存在。不当作"所有文件都被删了"处理。
        case rootMissing
    }

    public let root: URL
    public let extracted: URL?
    private let database: AmaiDatabase
    private let ledger: MemoryMigrationLedger
    private let timeZone: TimeZone
    private let log = AmaiLog.logger("memory.import")
    /// 测试用：每次写数据库之前调用（参数是这是第几次写），抛错即模拟中途失败。
    /// 包内可见：升级迁移（AmaiUpgrade）的故障注入测试要在导入中途打断它。
    package var beforeWrite: (@Sendable (Int) throws -> Void)?

    static let legacyAuthor = WriteAuthor.system("legacy:extraction")

    /// - Parameters:
    ///   - root: 记忆目录。
    ///   - extracted: 旧片段目录（`<应用数据目录>/extracted`）；没有时 daily 时间线里的条目全部按 Markdown 重建。
    ///   - ledger: 迁移台账（对应关系与文件版式），导出与校验要用同一个。
    ///   - timeZone: daily 里的"HH:mm"按哪个时区理解。应与写下这些文件时的时区一致。
    public init(
        root: URL, extracted: URL?, database: AmaiDatabase, ledger: MemoryMigrationLedger, timeZone: TimeZone = .current
    ) {
        self.root = root
        self.extracted = extracted
        self.database = database
        self.ledger = ledger
        self.timeZone = timeZone
    }

    public func run() async throws -> ImportReport {
        let started = Date()
        var state = State()
        let inventory = try inventory()
        for path in inventory.unsupported {
            state.report.issues.append(MigrationIssue(kind: .unsupportedFile, file: path))
        }
        var visited: Set<String> = []
        let kinds = AmaiDatabase.memoryCategories.map(MigrationFileKind.category).filter { inventory.files.contains($0.relativePath) }
            + inventory.days.sorted().map(MigrationFileKind.daily)
        for kind in kinds {
            try Task.checkCancellation()
            visited.insert(kind.relativePath)
            try await importFile(kind, hasMarkdown: inventory.files.contains(kind.relativePath), state: &state)
        }
        // 上次导入过、现在已经不存在的文件。
        for row in try ledger.files() where !visited.contains(row.path) {
            try Task.checkCancellation()
            try await forget(row.path, state: &state)
        }
        state.report.duration = Date().timeIntervalSince(started)
        let report = state.report
        log.info("""
            import finished: files \(report.filesImported) imported, \(report.filesUnchanged) unchanged; \
            memories \(report.memories.total), history \(report.history.total), notes \(report.notes.total), \
            activities \(report.activities.total); issues \(report.issues.count)
            """)
        return report
    }

    // MARK: - 输入

    private struct Inventory {
        /// 迁移处理的 Markdown 文件（相对路径）。
        var files: Set<String> = []
        /// 有 daily 文件或旧片段的日期。
        var days: Set<String> = []
        var unsupported: [String] = []
    }

    private func inventory() throws -> Inventory {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else { throw ImportError.rootMissing }
        var inventory = Inventory()
        // 隐藏文件与隐藏目录（.archive、.conflicts、.DS_Store）不属于记忆内容。
        for path in MemoryMigrationFiles.regularFiles(in: root, includingHidden: false) {
            switch MigrationFileKind(relativePath: path) {
            case .category?:
                inventory.files.insert(path)
            case .daily(let day)?:
                inventory.files.insert(path)
                inventory.days.insert(day)
            case nil:
                inventory.unsupported.append(path)
            }
        }
        if let extracted, let names = try? fm.contentsOfDirectory(atPath: extracted.path) {
            for name in names where MigrationSchema.isDay(name) && fm.fileExists(atPath: segmentsURL(day: name, in: extracted).path) {
                inventory.days.insert(name)
            }
        }
        return inventory
    }

    private func segmentsURL(day: String, in extracted: URL) -> URL {
        extracted.appendingPathComponent(day, isDirectory: true).appendingPathComponent("segments.json")
    }

    /// 与 `ExtractionStore` 的写法一致：日期是 ISO 8601。
    static func decodeSegments(_ data: Data) -> [ActivitySegment]? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode([ActivitySegment].self, from: data)
    }

    // MARK: - 一个文件

    private struct State {
        var report = ImportReport()
        var writes = 0
    }

    private func bump(_ state: inout State) throws {
        state.writes += 1
        try beforeWrite?(state.writes)
    }

    private func importFile(_ kind: MigrationFileKind, hasMarkdown: Bool, state: inout State) async throws {
        let path = kind.relativePath
        var markdown: Data?
        if hasMarkdown {
            // 读不出来：不动上一次导入的结果，也不当作文件被删了。
            guard let data = try? Data(contentsOf: root.appendingPathComponent(path)) else {
                state.report.issues.append(MigrationIssue(kind: .unreadableFile, file: path))
                return
            }
            markdown = data
        }
        var segmentsData: Data?
        var segmentsPath: String?
        if case .daily(let day) = kind, let extracted {
            let url = segmentsURL(day: day, in: extracted)
            if FileManager.default.fileExists(atPath: url.path) {
                let relative = "extracted/\(day)/segments.json"
                guard let data = try? Data(contentsOf: url) else {
                    state.report.issues.append(MigrationIssue(kind: .unreadableFile, file: relative))
                    return
                }
                segmentsData = data
                segmentsPath = relative
            }
        }
        let sourceHash = markdown.map(SchemaMigration.sha256)
        let fingerprint = SchemaMigration.sha256(Data("md:\(sourceHash ?? "-") seg:\(segmentsData.map(SchemaMigration.sha256) ?? "-")".utf8))
        let previous = try ledger.records(path: path)
        let presence = try await presence(for: kind)

        if let row = try ledger.file(path), row.complete, row.fingerprint == fingerprint, Self.allPresent(previous, presence) {
            for record in previous {
                switch record.kind {
                case .memory: state.report.memories.unchanged += 1
                case .history: state.report.history.unchanged += 1
                case .note: state.report.notes.unchanged += 1
                case .activity: state.report.activities.unchanged += 1
                }
            }
            state.report.issues += row.issues.compactMap { stored in
                MigrationIssue.Kind(rawValue: stored.kind).map { MigrationIssue(kind: $0, file: stored.file, line: stored.line) }
            }
            state.report.filesUnchanged += 1
            return
        }

        let document = markdown.map { MigrationDocument.parse($0, kind: kind, timeZone: timeZone) }
        var plan: Plan
        switch kind {
        case .category(let name):
            plan = Self.plan(category: name, document: document ?? MigrationDocument())
        case .daily(let day):
            var segments: [ActivitySegment]?
            var early: [MigrationIssue] = []
            if let segmentsData, let segmentsPath {
                segments = Self.decodeSegments(segmentsData)
                if segments == nil { early.append(MigrationIssue(kind: .segmentsUnreadable, file: segmentsPath)) }
            }
            plan = try self.plan(day: day, document: document, segments: segments, segmentsPath: segmentsPath)
            plan.issues = early + plan.issues
        }
        try await apply(plan, kind: kind, fingerprint: fingerprint, sourceHash: sourceHash, previous: previous, presence: presence, state: &state)
    }

    // MARK: - 计划

    private struct PlannedMemory {
        var key: String
        var item: MemoryItem
        var isHistory: Bool
        var line: Int
    }

    private struct PlannedNote {
        var key: String
        var body: String
        var privacy: PrivacyVerdict
        var author: NoteAuthor
    }

    private struct PlannedActivity {
        var write: ActivityWrite
        var provider: String
        var key: String { write.id ?? "" }
    }

    /// 一个文件要在数据库里对应成什么：行与版式。
    private struct Plan {
        let file: String
        var layout = MigrationFileLayout()
        var memories: [PlannedMemory] = []
        var notes: [PlannedNote] = []
        var activities: [PlannedActivity] = []
        var issues: [MigrationIssue] = []
        private var occurrences: [String: Int] = [:]

        init(file: String) {
            self.file = file
        }

        /// 同样的内容在一个文件里出现多次时，用"第几次出现"区分。
        mutating func unique(_ base: String) -> String {
            let count = occurrences[base, default: 0]
            occurrences[base] = count + 1
            return count == 0 ? base : "\(base)#\(count)"
        }

        /// 一段原文对应的笔记。不是合法 UTF-8 时存不进去（笔记接口只接受字符串）：记下问题，返回 nil。
        mutating func note(_ fragment: MigrationFragment, privacy: PrivacyVerdict, author: NoteAuthor = .importer) -> String? {
            guard let body = MigrationText.strictUTF8(fragment.bytes) else {
                issues.append(MigrationIssue(kind: .invalidUTF8, file: file, line: fragment.line))
                return nil
            }
            // 日终摘要与用户笔记的键分开：正文相同也是两条不同的笔记。
            let key = unique((author == .importedDigest ? "d:" : "n:") + SchemaMigration.sha256(fragment.bytes))
            notes.append(PlannedNote(key: key, body: body, privacy: privacy, author: author))
            return key
        }

        mutating func appendUser(_ fragment: MigrationFragment, privacy: PrivacyVerdict) {
            layout.parts.append(note(fragment, privacy: privacy).map { .note(key: $0) } ?? .missing)
        }
    }

    static func memoryKey(_ item: MemoryItem, history: Bool) -> String {
        var hasher = SHA256()
        func feed(_ text: String) {
            hasher.update(data: Data(text.utf8))
            hasher.update(data: Data([0]))
        }
        feed(item.section == nil ? "0" : "1")
        feed(item.section ?? "")
        feed(item.text)
        for (key, value) in item.attributes.sorted(by: { $0.key < $1.key }) {
            feed(key)
            feed(value)
        }
        feed("|")
        item.sources.forEach(feed)
        return (history ? "h:" : "m:") + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func containsSectionHeader(_ bytes: Data) -> Bool {
        String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline)
            .contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("### ") }
    }

    private static func plan(category: String, document: MigrationDocument) -> Plan {
        var plan = Plan(file: MigrationFileKind.category(category).relativePath)
        plan.issues = document.issues
        let privacy = MemoryMigrationPrivacy.note(category: category)
        for part in document.parts {
            switch part {
            case .scaffold(let data):
                plan.layout.parts.append(.scaffold(data))
            case .user(let fragment):
                plan.appendUser(fragment, privacy: privacy)
            case .memory(let block):
                var layout = MigrationFileLayout.MemoryBlock(endsWithNewline: block.layout.endsWithNewline)
                var anchor = MigrationFileLayout.Anchor.start
                var section: String?
                var seenLine = false
                for element in block.elements {
                    switch element {
                    case .section(let name, let meta, _):
                        anchor = .section(name)
                        section = name
                        seenLine = true
                        if !MemorySchema.isHistory(name), !layout.sections.contains(where: { MigrationText.identical($0.name, name) }) {
                            layout.sections.append(MigrationFileLayout.Section(name: name, meta: meta))
                        }
                    case .item(let parsed):
                        let history = MemorySchema.isHistory(parsed.item.section)
                        var key = memoryKey(parsed.item, history: history)
                        if history { key = plan.unique(key) }
                        plan.memories.append(PlannedMemory(key: key, item: parsed.item, isHistory: history, line: parsed.line))
                        anchor = .item(key)
                        seenLine = true
                    case .foreign(let fragment, _):
                        if let key = plan.note(fragment, privacy: privacy) {
                            // 带小节标题的片段（没有条目的小节）放在所在小节的末尾，不跟在某一条后面。
                            let place = seenLine && Self.containsSectionHeader(fragment.bytes) ? .sectionEnd(section) : anchor
                            layout.foreign.append(MigrationFileLayout.Foreign(noteKey: key, anchor: place))
                        }
                    }
                }
                plan.layout.parts.append(.memory(layout))
            case .digest, .timeline:
                break
            }
        }
        return plan
    }

    private func plan(day: String, document: MigrationDocument?, segments: [ActivitySegment]?, segmentsPath: String?) throws -> Plan {
        let path = MigrationFileKind.daily(day).relativePath
        var plan = Plan(file: path)
        plan.issues = document?.issues ?? []

        // 另一天已经导入过同一个标识：活动的标识全局唯一，后来的不再写入。
        func claimedElsewhere(_ id: String) throws -> Bool {
            try ledger.records(kind: .activity, targetID: id).contains { $0.path != path }
        }

        var byID: [UUID: ActivitySegment] = [:]
        var order: [UUID] = []
        for segment in segments ?? [] {
            if let existing = byID[segment.id] {
                plan.issues.append(MigrationIssue(kind: .duplicateSegmentID, file: segmentsPath ?? path))
                // `segments.json` 按标识覆盖更新：重复时较新的那个是当前的。
                if segment.updatedAt >= existing.updatedAt { byID[segment.id] = segment }
            } else {
                byID[segment.id] = segment
                order.append(segment.id)
            }
        }
        var imported: Set<UUID> = []
        for id in order {
            guard let segment = byID[id] else { continue }
            guard segment.timeRange.end >= segment.timeRange.start else {
                plan.issues.append(MigrationIssue(kind: .invalidSegment, file: segmentsPath ?? path))
                continue
            }
            if try claimedElsewhere(id.uuidString) {
                plan.issues.append(MigrationIssue(kind: .duplicateSegmentID, file: segmentsPath ?? path))
                continue
            }
            imported.insert(id)
            plan.activities.append(PlannedActivity(
                write: ActivityWrite(
                    id: id.uuidString, day: day, start: segment.timeRange.start, end: segment.timeRange.end,
                    title: segment.title, summary: segment.summary, category: segment.category.rawValue, apps: segment.apps,
                    confidence: segment.confidence, status: .closed, privacy: .fixed(MemoryMigrationPrivacy.activity)
                ),
                provider: segment.provider
            ))
        }

        for part in document?.parts ?? [] {
            switch part {
            case .scaffold(let data):
                plan.layout.parts.append(.scaffold(data))
            case .user(let fragment):
                plan.appendUser(fragment, privacy: MemoryMigrationPrivacy.dailyUserNote)
            case .digest(let digest):
                let key = digest.body.flatMap { plan.note($0, privacy: MemoryMigrationPrivacy.digest, author: .importedDigest) }
                plan.layout.parts.append(.digest(noteKey: key, endsWithNewline: digest.layout.endsWithNewline))
            case .timeline(let block):
                var layout = MigrationFileLayout.TimelineBlock(endsWithNewline: block.layout.endsWithNewline)
                var anchor = MigrationFileLayout.Anchor.start
                func keep(_ raw: String, line: Int, in plan: inout Plan) {
                    let fragment = MigrationFragment(bytes: Data((raw + "\n").utf8), line: line)
                    if let key = plan.note(fragment, privacy: MemoryMigrationPrivacy.dailyUserNote) {
                        layout.foreign.append(MigrationFileLayout.Foreign(noteKey: key, anchor: anchor))
                    }
                }
                for element in block.elements {
                    switch element {
                    case .entry(let entry):
                        let id = entry.segment.id
                        if imported.contains(id), let segment = byID[id] {
                            let shown = TimelineBlock.includes(segment)
                            if shown { anchor = .activity(id.uuidString) }
                            if !shown || !MigrationText.matches(segment, raw: entry.raw, timeZone: timeZone) {
                                // Markdown 里的写法与片段不一致（旧的渲染结果，或用户在区块里改过）：活动以片段为准，这一版按原文留下。
                                plan.issues.append(MigrationIssue(kind: .timelineEntryDiffers, file: path, line: entry.line))
                                keep(entry.raw, line: entry.line, in: &plan)
                            }
                        } else if try byID[id] != nil || claimedElsewhere(id.uuidString) {
                            plan.issues.append(MigrationIssue(kind: .duplicateSegmentID, file: path, line: entry.line))
                            keep(entry.raw, line: entry.line, in: &plan)
                        } else {
                            // 片段数据已经不在了：Markdown 是这条活动仅存的记录，按它重建。
                            let segment = entry.segment
                            plan.issues.append(MigrationIssue(kind: .timelineEntryReconstructed, file: path, line: entry.line))
                            plan.activities.append(PlannedActivity(
                                write: ActivityWrite(
                                    id: id.uuidString, day: day, start: segment.timeRange.start, end: segment.timeRange.end,
                                    title: segment.title, summary: segment.summary, category: segment.category.rawValue,
                                    confidence: segment.confidence, status: .closed, privacy: .fixed(MemoryMigrationPrivacy.activity)
                                ),
                                provider: segment.provider
                            ))
                            anchor = .activity(id.uuidString)
                        }
                    case .foreign(let fragment, _):
                        if let key = plan.note(fragment, privacy: MemoryMigrationPrivacy.dailyUserNote) {
                            layout.foreign.append(MigrationFileLayout.Foreign(noteKey: key, anchor: anchor))
                        }
                    }
                }
                plan.layout.parts.append(.timeline(layout))
            case .memory:
                break
            }
        }
        return plan
    }

    // MARK: - 数据库里已有的行

    private struct Presence {
        var memories: [String: MemoryRecord] = [:]
        var notes: [String: NoteRecord] = [:]
        var activities: [String: ActivityRecord] = [:]

        func has(_ record: MemoryMigrationLedger.Record) -> Bool {
            switch record.kind {
            case .memory, .history: memories[record.targetID] != nil
            case .note: notes[record.targetID] != nil
            case .activity: activities[record.targetID] != nil
            }
        }
    }

    private func presence(for kind: MigrationFileKind) async throws -> Presence {
        var presence = Presence()
        for note in try await database.notes(scope: kind.noteScope, as: .owner) { presence.notes[note.id] = note }
        switch kind {
        case .category(let name):
            for memory in try await MemoryMigrationFiles.memories(in: name, database: database) { presence.memories[memory.id] = memory }
        case .daily(let day):
            for activity in try await MemoryMigrationFiles.activities(on: day, database: database) { presence.activities[activity.id] = activity }
        }
        return presence
    }

    private static func isPresent(_ record: MemoryMigrationLedger.Record, _ presence: Presence) -> Bool {
        switch record.kind {
        case .memory: presence.memories[record.targetID] != nil
        case .history: presence.memories[record.targetID].map { $0.status != .active } ?? false
        case .note: presence.notes[record.targetID] != nil
        case .activity: presence.activities[record.targetID] != nil
        }
    }

    private static func allPresent(_ records: [MemoryMigrationLedger.Record], _ presence: Presence) -> Bool {
        records.allSatisfy { isPresent($0, presence) }
    }

    /// 由导入写入、之后没有被任何人改过的行。只有这样的行，导入才会在输入变化时删除。
    private static func untouched(_ memory: MemoryRecord) -> Bool {
        memory.origin == WriteAuthor.importer.storageValue && !memory.isUserProtected && memory.updatedAt == memory.createdAt
    }

    /// 导入写入笔记时用的两种来源：用户内容与日终摘要。
    private static let noteOrigins: Set<String> = [NoteAuthor.importer.rawValue, NoteAuthor.importedDigest.rawValue]

    private static func untouched(_ note: NoteRecord) -> Bool {
        noteOrigins.contains(note.origin) && note.updatedAt == note.createdAt
    }

    private static func untouched(_ activity: ActivityRecord) -> Bool {
        activity.origin == legacyAuthor.storageValue && activity.userEditedAt == nil
    }

    // MARK: - 写入

    private func apply(
        _ plan: Plan, kind: MigrationFileKind, fingerprint: String, sourceHash: String?,
        previous: [MemoryMigrationLedger.Record], presence initial: Presence, state: inout State
    ) async throws {
        let path = kind.relativePath
        var presence = initial
        var issues = plan.issues
        try ledger.beginFile(path: path, fingerprint: fingerprint, sourceSHA256: sourceHash, layout: plan.layout)

        // 1. 输入里已经没有的行。先删后建：同一条记忆只改了来源日期时，新旧两行的文字相同，
        //    先建会被存储层当成同一条并回旧行，随后的删除就把它删没了。
        let wanted = Set(plan.memories.map(\.key) + plan.notes.map(\.key) + plan.activities.map(\.key))
        var kept: [String: MemoryMigrationLedger.Record] = [:]
        for record in previous {
            if wanted.contains(record.key), presence.has(record) {
                kept[record.key] = record
            } else {
                try await discard(record, presence: &presence, issues: &issues, state: &state)
            }
        }

        // 2. 记忆。
        var claimed = Set(kept.values.filter { $0.kind == .memory || $0.kind == .history }.map(\.targetID))
        var memoryIDs: [String: String] = [:]
        if case .category(let category) = kind {
            for planned in plan.memories {
                if let record = kept[planned.key] {
                    memoryIDs[planned.key] = record.targetID
                    if planned.isHistory, let existing = presence.memories[record.targetID], existing.status == .active {
                        // 上次停在"已创建、还没撤下"。
                        try bump(&state)
                        try await database.retireMemory(id: existing.id, by: .importer, now: existing.createdAt)
                    }
                    if planned.isHistory { state.report.history.unchanged += 1 } else { state.report.memories.unchanged += 1 }
                    continue
                }
                guard let written = try await write(planned, category: category, claimed: claimed, issues: &issues, state: &state) else { continue }
                try ledger.put(MemoryMigrationLedger.Record(
                    path: path, key: planned.key, kind: planned.isHistory ? .history : .memory, targetID: written.id, adopted: written.foreign
                ))
                if planned.isHistory {
                    try bump(&state)
                    try await database.retireMemory(id: written.id, by: .importer, now: written.createdAt)
                }
                claimed.insert(written.id)
                memoryIDs[planned.key] = written.id
                switch (planned.isHistory, written.created) {
                case (true, true): state.report.history.created += 1
                case (true, false): state.report.history.unchanged += 1
                case (false, true): state.report.memories.created += 1
                case (false, false): state.report.memories.unchanged += 1
                }
            }
            // 由导入写入、现在不对应任何条目的记忆（台账丢失或上次中断留下的）。
            for memory in try await MemoryMigrationFiles.memories(in: category, database: database)
            where !claimed.contains(memory.id) && Self.untouched(memory) && memory.status != .merged {
                try bump(&state)
                if try await database.deleteMemory(id: memory.id, by: .importer) { state.report.memories.removed += 1 }
            }
        }

        // 3. 笔记。上次中断时已经写入、还没来得及记进台账的，按正文认领，不重复创建。
        let claimedNotes = Set(kept.values.filter { $0.kind == .note }.map(\.targetID))
        var spare = presence.notes.values
            .filter { Self.noteOrigins.contains($0.origin) && !claimedNotes.contains($0.id) }
            .sorted { ($0.position, $0.id) < ($1.position, $1.id) }
        for planned in plan.notes {
            if kept[planned.key] != nil {
                state.report.notes.unchanged += 1
                continue
            }
            let id: String
            if let index = spare.firstIndex(where: {
                $0.origin == planned.author.rawValue && MigrationText.identical($0.body, planned.body) && $0.privacyLevel == planned.privacy.level
            }) {
                id = spare.remove(at: index).id
                state.report.notes.unchanged += 1
            } else {
                try bump(&state)
                id = try await database.createNote(scope: kind.noteScope, body: planned.body, privacy: planned.privacy, by: planned.author)
                state.report.notes.created += 1
            }
            try ledger.put(MemoryMigrationLedger.Record(path: path, key: planned.key, kind: .note, targetID: id))
        }
        for note in spare where Self.untouched(note) {
            try bump(&state)
            if try await database.deleteNote(id: note.id, by: .importer) { state.report.notes.removed += 1 }
        }

        // 4. 活动：按标识新建或覆盖。
        var plannedActivities: Set<String> = []
        for planned in plan.activities {
            plannedActivities.insert(planned.key)
            try bump(&state)
            let outcome = try await database.upsertActivity(planned.write, by: Self.legacyAuthor)
            switch outcome {
            case .created: state.report.activities.created += 1
            case .updated: state.report.activities.updated += 1
            case .unchanged: state.report.activities.unchanged += 1
            case .userEditKept:
                state.report.activities.unchanged += 1
                issues.append(MigrationIssue(kind: .databaseRowModified, file: path))
            case .tombstoned:
                issues.append(MigrationIssue(kind: .tombstoned, file: path))
                if kept[planned.key] != nil { try ledger.removeRecord(path: path, key: planned.key) }
                continue
            }
            try ledger.put(MemoryMigrationLedger.Record(
                path: path, key: planned.key, kind: .activity, targetID: planned.key, detail: planned.provider
            ))
        }
        if case .daily = kind {
            for activity in presence.activities.values.sorted(by: { $0.id < $1.id })
            where !plannedActivities.contains(activity.id) && Self.untouched(activity) {
                try bump(&state)
                if try await database.deleteActivity(id: activity.id, by: Self.legacyAuthor) { state.report.activities.removed += 1 }
            }
        }

        // 5. 小节内的先后与文件一致。
        if case .category(let category) = kind {
            try await reorder(category: category, plan: plan, ids: memoryIDs, state: &state)
        }

        try ledger.completeFile(path: path, issues: issues.map {
            MemoryMigrationLedger.StoredIssue(kind: $0.kind.rawValue, file: $0.file, line: $0.line)
        })
        state.report.issues += issues
        state.report.filesImported += 1
    }

    private struct WrittenMemory {
        var id: String
        var createdAt: Date
        /// 这次新建的（否则是认领了已有的行）。
        var created: Bool
        /// 认领的是一条不归导入管的行（别人写的、或导入之后被改过的）：之后不会删除它。
        var foreign: Bool
    }

    /// 写入一条记忆。存储层发现同分区已有文字相同的有效记忆时不会新建，这里分三种情况处理：
    /// 上次中断留下的同一条（认领）、导入写的但内容已经不同（删掉重建）、别人写的（认领但不归导入管）。
    private func write(
        _ planned: PlannedMemory, category: String, claimed: Set<String>, issues: inout [MigrationIssue], state: inout State
    ) async throws -> WrittenMemory? {
        let item = planned.item
        let write = MemoryWrite(
            category: category, section: item.section, text: item.text, attributes: item.attributes, sourceDays: item.sources,
            privacy: .fixed(MemoryMigrationPrivacy.memory(category: category))
        )
        let stamp = Date()
        try bump(&state)
        let creation = try await database.createMemory(write, by: .importer, now: stamp)
        guard creation.alreadyExisted else { return WrittenMemory(id: creation.id, createdAt: stamp, created: true, foreign: false) }
        guard !claimed.contains(creation.id), let existing = try await database.memory(id: creation.id, as: .owner) else {
            issues.append(MigrationIssue(kind: .duplicateEntry, file: MigrationFileKind.category(category).relativePath, line: planned.line))
            return nil
        }
        let same = MigrationText.identical(existing.section, item.section) && MigrationText.identical(existing.attributes, item.attributes)
            && MigrationText.identical(existing.sourceDays, item.sources)
        if Self.untouched(existing) {
            if same { return WrittenMemory(id: existing.id, createdAt: existing.createdAt, created: false, foreign: false) }
            try bump(&state)
            try await database.deleteMemory(id: existing.id, by: .importer)
            let again = Date()
            try bump(&state)
            let recreated = try await database.createMemory(write, by: .importer, now: again)
            return WrittenMemory(id: recreated.id, createdAt: again, created: true, foreign: false)
        }
        if planned.isHistory {
            // 存储层没有"直接写入一条已撤下的记忆"的接口；与别人的有效记忆同文时，这条历史存不进去。
            issues.append(MigrationIssue(kind: .historyConflict, file: MigrationFileKind.category(category).relativePath, line: planned.line))
            return nil
        }
        if existing.origin == WriteAuthor.importer.storageValue || !same {
            issues.append(MigrationIssue(kind: .databaseRowModified, file: MigrationFileKind.category(category).relativePath, line: planned.line))
        }
        return WrittenMemory(id: existing.id, createdAt: existing.createdAt, created: false, foreign: true)
    }

    /// 删掉一条对应关系，以及它指向的行——前提是那一行由导入写入、之后没有人改过。
    private func discard(
        _ record: MemoryMigrationLedger.Record, presence: inout Presence, issues: inout [MigrationIssue], state: inout State
    ) async throws {
        switch record.kind {
        case .memory, .history:
            if let memory = presence.memories[record.targetID], !record.adopted {
                // 历史条目在创建后立即撤下，两次写入用的是同一个时间，所以同样满足"没有被改过"。
                if Self.untouched(memory) {
                    try bump(&state)
                    if try await database.deleteMemory(id: memory.id, by: .importer) {
                        if record.kind == .history { state.report.history.removed += 1 } else { state.report.memories.removed += 1 }
                    }
                    presence.memories[memory.id] = nil
                } else {
                    issues.append(MigrationIssue(kind: .databaseRowModified, file: record.path))
                }
            }
        case .note:
            if let note = presence.notes[record.targetID] {
                if Self.untouched(note) {
                    try bump(&state)
                    if try await database.deleteNote(id: note.id, by: .importer) { state.report.notes.removed += 1 }
                    presence.notes[note.id] = nil
                } else {
                    issues.append(MigrationIssue(kind: .databaseRowModified, file: record.path))
                }
            }
        case .activity:
            if let activity = presence.activities[record.targetID] {
                if Self.untouched(activity) {
                    try bump(&state)
                    if try await database.deleteActivity(id: activity.id, by: Self.legacyAuthor) { state.report.activities.removed += 1 }
                    presence.activities[activity.id] = nil
                } else {
                    issues.append(MigrationIssue(kind: .databaseRowModified, file: record.path))
                }
            }
        }
        try ledger.removeRecord(path: record.path, key: record.key)
    }

    /// 让每个小节里导入的记忆按文件里的先后排列。输入变化后重建的行会排到小节末尾，这里把它放回原位。
    private func reorder(category: String, plan: Plan, ids: [String: String], state: inout State) async throws {
        let current = try await MemoryMigrationFiles.memories(in: category, database: database)
        let wanted = plan.memories.compactMap { ids[$0.key] }
        let rank = Dictionary(wanted.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        var bySection: [[UInt8]?: [MemoryRecord]] = [:]
        for memory in current where rank[memory.id] != nil {
            bySection[memory.section.map { Array($0.utf8) }, default: []].append(memory)
        }
        for group in bySection.values {
            // 查询结果已经按小节内的顺序排好。
            let now = group.map(\.id)
            let target = group.map(\.id).sorted { rank[$0, default: 0] < rank[$1, default: 0] }
            guard now != target, let first = group.first else { continue }
            try bump(&state)
            try await database.reorderMemories(category: category, section: first.section, orderedIds: target, by: .importer)
        }
    }

    /// 一个上次导入过、现在已经不存在的文件：删掉由它导入、之后没有被改过的行。
    private func forget(_ path: String, state: inout State) async throws {
        guard let kind = MigrationFileKind(relativePath: path) else {
            try ledger.removeFile(path: path)
            return
        }
        var presence = try await presence(for: kind)
        var issues: [MigrationIssue] = []
        for record in try ledger.records(path: path) {
            try await discard(record, presence: &presence, issues: &issues, state: &state)
        }
        try ledger.removeFile(path: path)
        state.report.issues += issues
    }
}

// MARK: - 共用的读取

/// 导入、导出与归档共用的文件与数据库读取。
enum MemoryMigrationFiles {
    /// 目录下全部普通文件的相对路径，按路径排序。符号链接不跟随，也不算普通文件。
    /// `includingHidden` 为 false 时跳过以 "." 开头的文件与目录（连同目录里的全部内容）。
    static func regularFiles(in root: URL, includingHidden: Bool) -> [String] {
        // 用相对路径的枚举：按绝对路径截前缀在 /var 与 /private/var 这样的符号链接下会对不上。
        guard let enumerator = FileManager.default.enumerator(atPath: root.path) else { return [] }
        var files: [String] = []
        while let path = enumerator.nextObject() as? String {
            let name = path.split(separator: "/").last.map(String.init) ?? path
            if !includingHidden, name.hasPrefix(".") {
                enumerator.skipDescendants()
                continue
            }
            if enumerator.fileAttributes?[.type] as? FileAttributeType == .typeRegular { files.append(path) }
        }
        return files.sorted()
    }

    /// 一个分区的全部记忆（含撤下与被合并的），按小节与小节内的顺序。以用户本人的身份读取。
    static func memories(in category: String, database: AmaiDatabase) async throws -> [MemoryRecord] {
        var query = MemoryQuery()
        query.categories = [category]
        query.statuses = Set(MemoryStatus.allCases)
        query.limit = Int(Int32.max)
        return try await database.searchMemories(query, as: .owner)
    }

    static func activities(on day: String?, database: AmaiDatabase) async throws -> [ActivityRecord] {
        var query = ActivityQuery()
        query.day = day
        query.limit = Int(Int32.max)
        return try await database.searchActivities(query, as: .owner)
    }
}
