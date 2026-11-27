import AmaiCore
import AmaiMemory
import AmaiStore
import Foundation
import os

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

/// 把主数据库里的长期记忆、活动与笔记导出为 Markdown（refactor-plan §5.4）。数据库是真相，导出是单向的。
///
/// 目录结构与文件格式沿用现有约定，区块与条目用现有的渲染代码写出，导出的文件能被现有的解析代码读回：
/// `general.md`、`work.md`、`goals.md`、`social.md`、`health.md`、`finance.md`、`daily/yyyy-MM-dd.md`。
///
/// - 只导出有效（active）的记忆；条目注释里带稳定标识 `id:m-…`，来源日期照旧写在 `src:`。
/// - "变更记录"里只有导入时带进来的旧记录（原样写回）。导入之后撤下或合并掉的记忆不写进 Markdown：
///   它们的历史在数据库的 `memory_revision` 里，现有"变更记录"那种带原因的一句话无法从中还原。
/// - 活动沿用 `seg:<UUID>`；空闲与隐私跳过的活动不写（与现有时间线相同）。
/// - 笔记按原文写回：导入来的笔记按迁移台账里的版式放回原来的位置；之后新增的笔记接在文件末尾。
/// - 以用户本人的身份读取（`AccessPrincipal.owner`）：导出的是用户自己的文件，包含全部等级的内容。
///
/// **不覆盖用户的修改**：写入前比对目标文件与上一次导出写下的内容（哈希在迁移台账的 `export_file` 表）。
/// 文件被外部改过、或目标位置已有一个不是导出生成的文件时，不动它，把这次要写的内容放到
/// `<导出目录>/.conflicts/<相对路径>`，并在报告里列出。用户同意替换之后（`run(replacing:)`），
/// 先把用户的版本另存到 `.conflicts/<文件名>.user-<时间>.md`（核对哈希，永不覆盖），再写入导出的内容。
public struct MemoryExporter: Sendable {
    public static let conflictsDirectory = ".conflicts"

    public let root: URL
    private let database: AmaiDatabase
    private let ledger: MemoryMigrationLedger
    private let language: MemoryLanguage
    private let timeZone: TimeZone
    private let log = AmaiLog.logger("memory.export")

    public enum ExportError: Error, Equatable {
        /// 另存用户版本失败：没有替换原文件。
        case userCopyFailed(String)
    }

    public init(
        database: AmaiDatabase, root: URL, language: MemoryLanguage, ledger: MemoryMigrationLedger, timeZone: TimeZone = .current
    ) {
        self.database = database
        self.root = root
        self.language = language
        self.ledger = ledger
        self.timeZone = timeZone
    }

    /// 导出到 `root`。
    /// - Parameters:
    ///   - replacing: 用户已经同意替换的文件（相对路径，来自上一次报告的 `conflicts`）。
    ///   - replacingImportedSources: 目标文件与**导入时读到的那个文件**逐字节相同时直接替换，不算冲突。
    ///     切换时第一次向记忆目录导出要用它：那些文件的全部内容已经在数据库里（由往返校验确认），
    ///     替换不会丢掉任何用户修改。默认关闭；导入之后又被改过的文件仍然按冲突处理。
    public func run(replacing: Set<String> = [], replacingImportedSources: Bool = false, now: Date = Date()) async throws -> ExportReport {
        let started = Date()
        let rendered = try await render()
        var report = ExportReport()
        report.suppressedBlocks = rendered.suppressedBlocks
        report.memories = rendered.memories
        report.activities = rendered.activities
        report.notes = rendered.notes
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let rootKey = root.resolvingSymlinksInPath().path
        let conflicts = root.appendingPathComponent(Self.conflictsDirectory, isDirectory: true)

        for path in rendered.files.keys.sorted() {
            try Task.checkCancellation()
            guard let data = rendered.files[path] else { continue }
            let target = root.appendingPathComponent(path)
            let pending = conflicts.appendingPathComponent(path)
            let newHash = SchemaMigration.sha256(data)
            let recorded = try ledger.exportHash(root: rootKey, path: path)

            func write() throws {
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                // 写临时文件再原子重命名：中途失败不会留下写了一半的文件。
                try data.write(to: target, options: .atomic)
                try ledger.setExportHash(root: rootKey, path: path, sha256: newHash, now: now)
                // 之前为这个文件留下的待处理内容已经没有意义。
                try? fm.removeItem(at: pending)
                report.written.append(path)
            }

            guard fm.fileExists(atPath: target.path) else {
                try write()
                continue
            }
            guard let current = try? Data(contentsOf: target) else {
                report.conflicts.append(ExportReport.Conflict(path: path, reason: .unreadable, pending: nil))
                continue
            }
            let currentHash = SchemaMigration.sha256(current)
            if currentHash == newHash {
                // 内容逐字节相同：没有什么可覆盖的，记下哈希即可。
                if recorded != newHash { try ledger.setExportHash(root: rootKey, path: path, sha256: newHash, now: now) }
                report.unchanged.append(path)
                continue
            }
            var replaceable = recorded == currentHash
            if !replaceable, replacingImportedSources, let source = try ledger.file(path), source.complete {
                replaceable = source.sourceSHA256 == currentHash
            }
            if replaceable {
                try write()
            } else if replacing.contains(path) {
                let copy = try saveUserCopy(of: current, path: path, in: conflicts, now: now)
                try write()
                report.replaced.append(ExportReport.Replacement(path: path, userCopy: copy))
            } else {
                try fm.createDirectory(at: pending.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: pending, options: .atomic)
                report.conflicts.append(ExportReport.Conflict(
                    path: path, reason: recorded == nil ? .notCreatedByExport : .modifiedExternally, pending: pending
                ))
            }
        }
        report.duration = Date().timeIntervalSince(started)
        log.info("""
            export finished: \(report.written.count) written, \(report.unchanged.count) unchanged, \
            \(report.conflicts.count) conflicts, \(report.replaced.count) replaced
            """)
        return report
    }

    /// 把用户的版本另存到 `.conflicts/`，核对副本的哈希。已有同名文件时另起名字，不覆盖。
    private func saveUserCopy(of data: Data, path: String, in conflicts: URL, now: Date) throws -> URL {
        let fm = FileManager.default
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stem = path.hasSuffix(".md") ? String(path.dropLast(3)) : path
        var name = "\(stem).user-\(formatter.string(from: now)).md"
        var attempt = 2
        while fm.fileExists(atPath: conflicts.appendingPathComponent(name).path) {
            name = "\(stem).user-\(formatter.string(from: now))-\(attempt).md"
            attempt += 1
        }
        let copy = conflicts.appendingPathComponent(name)
        do {
            try fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: copy, options: .withoutOverwriting)
        } catch {
            throw ExportError.userCopyFailed(path)
        }
        guard let saved = try? Data(contentsOf: copy), saved == data else { throw ExportError.userCopyFailed(path) }
        return copy
    }

    // MARK: - 渲染

    struct Rendered: Sendable {
        /// 相对路径 → 文件内容。
        var files: [String: Data] = [:]
        /// 见 `ExportReport.suppressedBlocks`。
        var suppressedBlocks: [String] = []
        var memories = 0
        var activities = 0
        var notes = 0
    }

    /// 把数据库的内容渲染成各个文件的字节，不写磁盘。往返校验直接用它，不需要把用户的内容再落一份到临时目录。
    func render() async throws -> Rendered {
        var rendered = Rendered()
        var layouts: [String: MemoryMigrationLedger.FileRow] = [:]
        for row in try ledger.files() { layouts[row.path] = row }
        let exported = Set(try ledger.exportedPaths(root: root.resolvingSymlinksInPath().path))
        let providers = try ledger.activityDetails()

        func keys(_ path: String) throws -> [String: String] {
            var keys: [String: String] = [:]
            for record in try ledger.records(path: path) { keys[record.key] = record.targetID }
            return keys
        }

        for category in AmaiDatabase.memoryCategories {
            let path = MigrationFileKind.category(category).relativePath
            let memories = try await MemoryMigrationFiles.memories(in: category, database: database)
            let notes = try await database.notes(scope: .category(category), as: .owner)
            let shown = memories.filter { $0.status == .active || Self.isImportedHistory($0) }
            guard layouts[path] != nil || !shown.isEmpty || !notes.isEmpty || exported.contains(path) else { continue }
            let file = try renderCategory(
                category, layout: layouts[path]?.layout, keys: try keys(path), memories: memories, notes: notes
            )
            rendered.files[path] = file.data
            if file.suppressed { rendered.suppressedBlocks.append(path) }
            rendered.memories += memories.filter { $0.status == .active }.count
            rendered.notes += notes.count
        }

        var byDay: [String: [ActivityRecord]] = [:]
        for activity in try await MemoryMigrationFiles.activities(on: nil, database: database) {
            byDay[activity.day, default: []].append(activity)
        }
        var days = Set(byDay.keys)
        for path in Set(layouts.keys).union(exported) {
            if case .daily(let day)? = MigrationFileKind(relativePath: path) { days.insert(day) }
        }
        for day in days.sorted() where MigrationSchema.isDay(day) {
            let path = MigrationFileKind.daily(day).relativePath
            let notes = try await database.notes(scope: .day(day), as: .owner)
            let segments = (byDay[day] ?? []).map { Self.segment($0, provider: providers[$0.id]) }
                .filter(TimelineBlock.includes)
                .sorted { ($0.timeRange.start, $0.id.uuidString) < ($1.timeRange.start, $1.id.uuidString) }
            // 只有 segments.json、没有 Markdown 的日子，导入时记下的版式是空的：按"没有导入过 Markdown"处理，
            // 否则会写出一个空文件（真实数据演练：只有一段 idle 片段的那一天）。
            let layout = layouts[path].flatMap { $0.layout.parts.isEmpty ? nil : $0.layout }
            // 没有可写的内容时不建文件（与现有行为相同）。
            guard layout != nil || !segments.isEmpty || !notes.isEmpty || exported.contains(path) else { continue }
            let file = try renderDaily(day, layout: layout, keys: try keys(path), segments: segments, notes: notes)
            rendered.files[path] = file.data
            if file.suppressed { rendered.suppressedBlocks.append(path) }
            rendered.activities += segments.count
            rendered.notes += notes.count
        }
        return rendered
    }

    /// 导入时从"变更记录"带进来的旧记录：撤下的、所在小节是变更记录的记忆。
    private static func isImportedHistory(_ memory: MemoryRecord) -> Bool {
        memory.status == .retired && MemorySchema.isHistory(memory.section)
    }

    /// 活动记录 → 现有时间线渲染代码要的片段。`provider` 在活动记录表里没有，取迁移台账里记下的；没有时用活动的来源。
    /// 没有置信度的活动（导入的旧片段都有）按 1 写出，不加低置信标记。
    static func segment(_ activity: ActivityRecord, provider: String?) -> ActivitySegment {
        ActivitySegment(
            id: UUID(uuidString: activity.id) ?? UUID(),
            timeRange: TimeRange(start: activity.start, end: max(activity.start, activity.end)),
            title: activity.title, summary: activity.summary,
            category: ActivityCategory(rawValue: activity.category) ?? .other, apps: activity.apps, observations: [],
            confidence: activity.confidence ?? 1, provider: provider ?? activity.origin, updatedAt: activity.updatedAt
        )
    }

    /// 取出版式里各条笔记的正文，并记下哪些笔记已经有了位置。
    private struct NoteShelf {
        private var bodies: [String: Data] = [:]
        private var order: [String] = []
        private var digests: [String] = []
        private let keys: [String: String]
        private(set) var placed: Set<String> = []

        init(notes: [NoteRecord], keys: [String: String]) {
            self.keys = keys
            for note in notes.sorted(by: { ($0.position, $0.id) < ($1.position, $1.id) }) {
                bodies[note.id] = Data(note.body.utf8)
                order.append(note.id)
                if note.isDayDigest { digests.append(note.id) }
            }
        }

        /// 还没有位置的日终摘要（`NoteRecord.isDayDigest`）：版式里没有记下它时，按来源认出它。
        mutating func takeDigest() -> Data? {
            guard let id = digests.first(where: { !placed.contains($0) }), let body = bodies[id] else { return nil }
            placed.insert(id)
            return body
        }

        mutating func take(_ key: String) -> Data? {
            guard let id = keys[key], let body = bodies[id], placed.insert(id).inserted else { return nil }
            return body
        }

        /// 版式里没有位置的笔记（导入之后新增的），按范围内的先后。
        var loose: [Data] { order.filter { !placed.contains($0) }.compactMap { bodies[$0] } }
    }

    private static let newline = Data([0x0A])

    private static func endsWithNewline(_ data: Data) -> Bool { data.last == 0x0A }

    /// 在已有内容之后另起一段：前面不是以换行结束时先补上，再空一行。
    private static func startParagraph(_ out: inout Data) {
        guard !out.isEmpty else { return }
        if !endsWithNewline(out) { out.append(newline) }
        out.append(newline)
    }

    private static func appendLoose(_ shelf: NoteShelf, to out: inout Data) {
        for body in shelf.loose {
            startParagraph(&out)
            out.append(body)
        }
    }

    private func blockData(name: String, body: Data, endsWithNewline: Bool) -> Data {
        let block = MigrationSchema.block(named: name, language: language)
        var out = Data((block.beginMarker + "\n").utf8)
        out.append(body)
        if !body.isEmpty, !Self.endsWithNewline(body) { out.append(Self.newline) }
        out.append(Data(block.endMarker.utf8))
        if endsWithNewline { out.append(Self.newline) }
        return out
    }

    // MARK: 分区文件

    private func renderCategory(
        _ category: String, layout: MigrationFileLayout?, keys: [String: String], memories: [MemoryRecord], notes: [NoteRecord]
    ) throws -> (data: Data, suppressed: Bool) {
        var shelf = NoteShelf(notes: notes, keys: keys)
        var out = Data()
        var suppressed = false
        guard let layout else {
            // 没有导入过的分区：与现有写入代码新建的文件相同（一级标题 + 区块小节 + 区块）。
            let body = memoryBody(category, layout: nil, keys: keys, memories: memories, shelf: &shelf)
            let text = try MigrationSchema.block(named: MigrationSchema.memoryBlockName, language: language).splice(
                body: String(decoding: body, as: UTF8.self).trimmingCharacters(in: .newlines), into: nil,
                newFileTitle: MigrationSchema.title(for: category, language: language),
                heading: MigrationSchema.heading(forBlock: MigrationSchema.memoryBlockName, language: language)
            )
            out = Data(text.utf8)
            Self.appendLoose(shelf, to: &out)
            return (out, false)
        }
        var hasBlock = false
        for part in layout.parts {
            switch part {
            case .scaffold(let data):
                out.append(data)
            case .note(let key):
                if let body = shelf.take(key) { out.append(body) }
            case .memory(let block):
                hasBlock = true
                let body = memoryBody(category, layout: block, keys: keys, memories: memories, shelf: &shelf)
                out.append(blockData(name: MigrationSchema.memoryBlockName, body: body, endsWithNewline: block.endsWithNewline))
            case .missing, .digest, .timeline:
                break
            }
        }
        if !hasBlock, memories.contains(where: { $0.status == .active || Self.isImportedHistory($0) }) {
            // 原文件没有系统区块，导入之后有了记忆：在文末加上区块小节（与现有写入代码的做法相同）。
            let body = memoryBody(category, layout: nil, keys: keys, memories: memories, shelf: &shelf)
            suppressed = !appendSection(MigrationSchema.memoryBlockName, body: body, to: &out, kind: .category(category))
        }
        Self.appendLoose(shelf, to: &out)
        return (out, suppressed)
    }

    /// 在文末加上一个带小节标题的系统区块（与现有写入代码的做法相同）。
    /// 加之前先确认：加上之后，原有的每一段仍然被读成原来的样子，新区块也确实被读成区块。
    /// 用户内容里有这个区块的标记（比如只剩一条开始标记）或没有合上的代码块时不成立——那样就不加，返回 false。
    private func appendSection(_ name: String, body: Data, to out: inout Data, kind: MigrationFileKind) -> Bool {
        var candidate = out
        Self.startParagraph(&candidate)
        candidate.append(Data((MigrationSchema.heading(forBlock: name, language: language) + "\n\n").utf8))
        candidate.append(blockData(name: name, body: body, endsWithNewline: true))
        func shape(_ data: Data) -> (kinds: [String], users: [Data]) {
            var kinds: [String] = []
            var users: [Data] = []
            for part in MigrationDocument.parse(data, kind: kind, timeZone: timeZone).parts {
                switch part {
                case .scaffold: break
                case .user(let fragment): kinds.append("user"); users.append(fragment.bytes)
                case .memory: kinds.append(MigrationSchema.memoryBlockName)
                case .digest: kinds.append(MigrationSchema.digestBlockName)
                case .timeline: kinds.append(MigrationSchema.timelineBlockName)
                }
            }
            return (kinds, users)
        }
        let before = shape(out)
        let after = shape(candidate)
        var expected = before.users
        // 原来的最后一段没有以换行结束时，另起一段给它补了一个。
        if let last = expected.last, !Self.endsWithNewline(last), after.users.last == last + Self.newline { expected[expected.count - 1] = last + Self.newline }
        guard after.kinds == before.kinds + [name], after.users == expected else { return false }
        out = candidate
        return true
    }

    /// 记忆区块的正文：没有小节的条目在前，然后按小节，最后是导入带来的变更记录。每行以换行结束。
    /// 区块里原有的用户内容按版式放回它原来跟着的那一行之后；那一行已经不在时放到区块末尾。
    private func memoryBody(
        _ category: String, layout: MigrationFileLayout.MemoryBlock?, keys: [String: String], memories: [MemoryRecord],
        shelf: inout NoteShelf
    ) -> Data {
        let active = memories.filter { $0.status == .active }
        let history = memories.filter(Self.isImportedHistory)
        var groups: [MigrationSectionKey: [MemoryRecord]] = [:]
        var names: [MigrationSectionKey: String] = [:]
        var appearance: [MigrationSectionKey] = []
        for memory in active {
            let key = MigrationSectionKey(memory.section, category: category)
            if groups[key] == nil {
                appearance.append(key)
                names[key] = memory.section
            }
            groups[key, default: []].append(memory)
        }

        // 小节顺序：导入时文件里的先后 → 推荐小节 → 其余（按名字）。
        var order: [MigrationSectionKey] = []
        var meta: [MigrationSectionKey: [String: String]] = [:]
        func add(_ key: MigrationSectionKey) {
            if key != .none, key != .history, groups[key] != nil, !order.contains(key) { order.append(key) }
        }
        for section in layout?.sections ?? [] {
            let key = MigrationSectionKey(section.name, category: category)
            if meta[key] == nil { meta[key] = section.meta }
            add(key)
        }
        for section in MigrationSchema.sectionList(for: category) ?? [] { add(.recommended(section.key)) }
        appearance.forEach(add)

        // 要写出的各组：没有小节的条目在前，然后各个小节，最后是导入带来的变更记录。
        var sequence: [(key: MigrationSectionKey, records: [MemoryRecord])] = []
        if let loose = groups[.none] { sequence.append((.none, loose)) }
        for key in order { sequence.append((key, groups[key] ?? [])) }
        if !history.isEmpty { sequence.append((.history, history)) }

        // 区块里原有的用户内容各归其位：每一组有"标题之后、每一条之后"这些位置。
        // 同一组里的各段保持导入时的先后（后面的段不会排到前面的段之前）：同名小节在原文件里出现两次、
        // 或者某一段要放到组的末尾时，按各自的位置直接放会颠倒它们的次序。
        var slots: [[[Data]]] = sequence.map { Array(repeating: [], count: $0.records.count + 1) }
        var floor = [Int](repeating: 0, count: sequence.count)
        var atStart: [Data] = []
        var atEnd: [Data] = []
        func place(_ body: Data, group: Int?, slot: (Int) -> Int?) {
            guard let group, let wanted = slot(sequence[group].records.count) else {
                atEnd.append(body)
                return
            }
            let position = max(wanted, floor[group])
            floor[group] = position
            slots[group][position].append(body)
        }
        func index(of key: MigrationSectionKey) -> Int? { sequence.firstIndex { $0.key == key } }
        for foreign in layout?.foreign ?? [] {
            guard let body = shelf.take(foreign.noteKey) else { continue }
            switch foreign.anchor {
            case .start:
                if let group = index(of: .none) { place(body, group: group) { _ in 0 } } else { atStart.append(body) }
            case .section(let name):
                place(body, group: index(of: MigrationSectionKey(name, category: category))) { _ in 0 }
            case .sectionEnd(let name):
                place(body, group: index(of: MigrationSectionKey(name, category: category))) { $0 }
            case .item(let recordKey):
                let id = keys[recordKey]
                let group = sequence.firstIndex { $0.records.contains { $0.id == id } }
                place(body, group: group) { _ in group.flatMap { sequence[$0].records.firstIndex { $0.id == id } }.map { $0 + 1 } }
            case .activity:
                atEnd.append(body)
            }
        }

        var out = Data()
        var wroteSystemLine = false
        func append(_ fragments: [Data]) {
            for fragment in fragments {
                out.append(fragment)
                if !Self.endsWithNewline(fragment) { out.append(Self.newline) }
            }
        }
        func item(_ memory: MemoryRecord, section: String?) -> MemoryItem {
            var attributes = memory.attributes
            attributes[MigrationText.identifierKey] = memory.id
            // 条目占一行：换行会破坏区块结构（导入的条目里不会有，之后写入的可能有）。
            let text = memory.text.split(whereSeparator: \.isNewline).joined(separator: " ")
            return MemoryItem(text: text, sources: memory.sourceDays, section: section, attributes: attributes)
        }
        append(atStart)
        for (group, entry) in sequence.enumerated() {
            let title = entry.key.title(original: names[entry.key], category: category, language: language)
            let items = entry.records.map { item($0, section: title) }
            // 小节标题与条目行由现有的渲染代码写出。
            let text = title.map { MemoryItems.render(items, sections: [$0], sectionMeta: [$0: meta[entry.key] ?? [:]]) } ?? MemoryItems.render(items)
            var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if title != nil {
                // 小节之间空一行（与现有渲染相同）。
                if wroteSystemLine { out.append(Self.newline) }
                out.append(Data((lines.removeFirst() + "\n").utf8))
                wroteSystemLine = true
            }
            append(slots[group][0])
            for (offset, line) in lines.prefix(entry.records.count).enumerated() {
                out.append(Data((line + "\n").utf8))
                wroteSystemLine = true
                append(slots[group][offset + 1])
            }
        }
        append(atEnd)
        return out
    }

    // MARK: daily

    private func renderDaily(
        _ day: String, layout: MigrationFileLayout?, keys: [String: String], segments: [ActivitySegment], notes: [NoteRecord]
    ) throws -> (data: Data, suppressed: Bool) {
        var shelf = NoteShelf(notes: notes, keys: keys)
        var out = Data()
        var suppressed = false
        guard let layout else {
            // 没有导入过的日期：与现有写入代码新建的 daily 文件相同（有日终摘要时摘要在前）。
            var existing: String?
            if let digest = shelf.takeDigest() {
                existing = try Consolidator.digestBlock(language).splice(
                    body: String(decoding: digest, as: UTF8.self).trimmingCharacters(in: .newlines), into: nil,
                    newFileTitle: day, heading: Consolidator.digestHeading(language)
                )
            }
            let body = timelineBody(layout: nil, segments: segments, shelf: &shelf)
            let text = try TimelineBlock.splice(
                body: String(decoding: body, as: UTF8.self).trimmingCharacters(in: .newlines), into: existing, dayTitle: day, language: language
            )
            out = Data(text.utf8)
            Self.appendLoose(shelf, to: &out)
            return (out, false)
        }
        var hasTimeline = false
        for part in layout.parts {
            switch part {
            case .scaffold(let data):
                out.append(data)
            case .note(let key):
                if let body = shelf.take(key) { out.append(body) }
            case .digest(let noteKey, let endsWithNewline):
                let body = noteKey.flatMap { shelf.take($0) } ?? shelf.takeDigest() ?? Data()
                out.append(blockData(name: MigrationSchema.digestBlockName, body: body, endsWithNewline: endsWithNewline))
            case .timeline(let block):
                hasTimeline = true
                let body = timelineBody(layout: block, segments: segments, shelf: &shelf)
                out.append(blockData(name: MigrationSchema.timelineBlockName, body: body, endsWithNewline: block.endsWithNewline))
            case .missing, .memory:
                break
            }
        }
        if !hasTimeline, !segments.isEmpty {
            let body = timelineBody(layout: nil, segments: segments, shelf: &shelf)
            suppressed = !appendSection(MigrationSchema.timelineBlockName, body: body, to: &out, kind: .daily(day))
        }
        if let digest = shelf.takeDigest() {
            // 原文件里没有摘要区块、导入之后才有的日终摘要：在文末加上摘要小节；加不了时正文照样写出，只是不带区块标记。
            if !appendSection(MigrationSchema.digestBlockName, body: digest, to: &out, kind: .daily(day)) {
                suppressed = true
                Self.startParagraph(&out)
                out.append(digest)
            }
        }
        Self.appendLoose(shelf, to: &out)
        return (out, suppressed)
    }

    private static let segmentReference = try! NSRegularExpression(pattern: "seg:([0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12})")

    private static func mentionedActivities(in body: Data) -> [String] {
        let text = String(decoding: body, as: UTF8.self)
        return segmentReference.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).flatMap { UUID(uuidString: String(text[$0]))?.uuidString }
        }
    }

    /// 时间线区块的正文：每个活动由现有的渲染代码写出，按开始时间排序。
    /// 区块里原有的用户内容放回它原来跟着的那个活动之后，各段之间保持导入时的先后。
    private func timelineBody(layout: MigrationFileLayout.TimelineBlock?, segments: [ActivitySegment], shelf: inout NoteShelf) -> Data {
        var slots = [[Data]](repeating: [], count: segments.count + 1)
        var floor = 0
        var atEnd: [Data] = []
        for foreign in layout?.foreign ?? [] {
            guard let body = shelf.take(foreign.noteKey) else { continue }
            var wanted: Int?
            switch foreign.anchor {
            case .start: wanted = 0
            case .activity(let id): wanted = segments.firstIndex { $0.id.uuidString == id }.map { $0 + 1 }
            case .section, .sectionEnd, .item: wanted = nil
            }
            guard var wanted else {
                atEnd.append(body)
                continue
            }
            // 片段里提到某个活动的标识时（与它重复的条目、与片段不一致的旧写法），放在那个活动之后：
            // 读回来时同一个标识先出现的才算条目，次序反了就会认到用户内容上。
            for id in Self.mentionedActivities(in: body) {
                if let index = segments.firstIndex(where: { $0.id.uuidString == id }) { wanted = max(wanted, index + 1) }
            }
            floor = max(floor, wanted)
            slots[floor].append(body)
        }
        var out = Data()
        var afterEntry = false
        func append(_ fragments: [Data]) {
            for fragment in fragments {
                // 时间线里，条目行之后缩进的行会被读成它的摘要。紧跟在条目后面、以缩进开头的用户内容前面空一行，
                // 把两者隔开（区块里系统行与用户内容之间的空行只是版式，不属于任何一方）。
                if afterEntry, fragment.starts(with: [0x20, 0x20]) { out.append(Self.newline) }
                out.append(fragment)
                if !Self.endsWithNewline(fragment) { out.append(Self.newline) }
                afterEntry = false
            }
        }
        append(slots[0])
        for (offset, segment) in segments.enumerated() {
            out.append(Data((TimelineBlock.line(for: segment, timeZone: timeZone, language: language) + "\n").utf8))
            afterEntry = true
            append(slots[offset + 1])
        }
        append(atEnd)
        return out
    }
}
