import AmaiCore
import AmaiMemory
import AmaiStore
import Foundation
import os

/// 往返校验发现的一处差异。带内容的字段只供界面展示给用户本人，不得写进日志。
public struct MigrationDifference: Sendable, Equatable {
    public enum Kind: String, Sendable, CaseIterable {
        // —— 丢失或改变：有任何一条就不允许切换 ——
        /// 原目录里的文件读不出来，无法核对。
        case fileUnreadable
        /// 原目录里有、导出里没有的文件。
        case fileMissing
        /// 导出里多出来的文件，里面有时间线条目之外的内容。
        case fileOnlyInExport
        /// 用户内容与系统区块的先后关系变了。
        case structureChanged
        /// 系统骨架（标题、区块小节标题、空行）的字节变了，而且不是换了一种语言的写法。
        case scaffoldChanged
        /// 区块之外的一段用户内容的字节变了。
        case userContentChanged
        case userContentMissing
        case userContentExtra
        /// 原文件有的系统区块，导出里没有。
        case blockMissing
        /// 导出里多了一个原文件没有的系统区块（只有时间线条目的时间线区块除外，见 `timelineBlockAdded`）。
        case blockAdded
        case itemMissing
        case itemExtra
        case itemTextChanged
        /// 结构化字段不一致。
        case itemFieldsChanged
        /// 来源日期不一致。
        case itemSourcesChanged
        /// 同一个小节里条目的先后变了。
        case itemOrderChanged
        /// 小节标题后的元数据（Work 项目的稳定 ID、别名）不一致。
        case sectionMetadataChanged
        /// 区块里的用户内容变了、少了或多了。
        case blockContentChanged
        case blockContentMissing
        case blockContentExtra
        /// 日终摘要的字节变了。
        case digestChanged
        case timelineEntryMissing
        case timelineEntryTimeChanged
        case timelineEntryTitleChanged
        case timelineEntrySummaryChanged

        // —— 允许的差异：不是丢失，逐项列出 ——
        /// 条目注释里的记忆标识 `id:m-…`：导出写入的，不属于结构化字段。
        case identifierWritten
        /// 旧条目上的 `kind:` 不再写出（ADR-0009）。
        case legacyKindDropped
        /// 条目注释的写法被规范化（字段顺序、空白、百分号编码）；字段的键与值一致。
        case metadataFormatNormalized
        /// 推荐小节与"变更记录"的标题换成了导出语言的写法；是同一个小节。
        case sectionTitleLocalized
        /// 小节之间的先后变了；每个小节的内容一致。
        case sectionOrderChanged
        /// 区块开始标记里的说明文字换了写法。
        case blockNoteRewritten
        /// 区块内的版式被规范化：空行、行结束符、行尾空白、标记行之后有无换行。
        case blockLayoutNormalized
        /// 系统生成的标题换了一种语言的写法，其余字节一致。
        case generatedHeadingRewritten
        /// 数据库里有、原 daily 文件没有渲染出来的活动（来自 `segments.json`）。
        case timelineEntryOnlyInDatabase
        /// 原 daily 文件没有时间线区块，导出里因为上面那样的活动多了一个。
        case timelineBlockAdded
        /// 时间线条目的置信度或来源（`conf:` / `src:`）写法不同；标识、时间、标题、摘要一致。
        case timelineEntryMetadataRewritten
        /// 时间线条目的低置信标记换了一种语言的写法。
        case timelineEntryFormatNormalized
        /// 时间线条目按开始时间重新排了序。
        case timelineOrderChanged
        /// 文件原来不以换行结束，导出在它后面加了时间线小节，所以给最后一段用户内容补了一个换行。
        case finalNewlineAdded
        /// 原文件是空的（零字节或只有空白），导出没有再写它。没有任何内容可丢；原文件留在原处不动。
        case emptyFileNotExported

        /// 不算丢失的差异。
        public var isAllowed: Bool { Self.allowedKinds.contains(self) }

        static let allowedKinds: Set<Kind> = [
            .identifierWritten, .legacyKindDropped, .metadataFormatNormalized, .sectionTitleLocalized, .sectionOrderChanged,
            .blockNoteRewritten, .blockLayoutNormalized, .generatedHeadingRewritten, .timelineEntryOnlyInDatabase,
            .timelineBlockAdded, .timelineEntryMetadataRewritten, .timelineEntryFormatNormalized, .timelineOrderChanged,
            .finalNewlineAdded, .emptyFileNotExported,
        ]
    }

    public var kind: Kind
    /// 相对记忆目录。
    public var file: String
    /// 小节名（原文件里的写法）；不在小节里时为 nil。
    public var section: String?
    /// 小节（或时间线、用户内容片段的序列）里的第几个，从 1 起。
    public var index: Int?
    /// 原文件里的行号，从 1 起。
    public var line: Int?
    /// 同一种允许的差异在这个位置出现了多少次。
    public var count = 1
    /// 原文件里的内容。只给用户本人看。
    public var original: String?
    /// 导出里的内容。只给用户本人看。
    public var exported: String?

    public init(
        kind: Kind, file: String, section: String? = nil, index: Int? = nil, line: Int? = nil, count: Int = 1,
        original: String? = nil, exported: String? = nil
    ) {
        self.kind = kind
        self.file = file
        self.section = section
        self.index = index
        self.line = line
        self.count = count
        self.original = original
        self.exported = exported
    }
}

public struct VerificationReport: Sendable, Equatable {
    /// 丢失或改变。不为空时不允许切换。
    public var differences: [MigrationDifference] = []
    /// 允许的差异（`MigrationDifference.Kind.isAllowed`）。
    public var allowed: [MigrationDifference] = []
    /// 记忆目录里不归迁移管的文件（不属于任何分区，也不是 daily）：没有导入，也不在导出里。
    /// 它们不影响 `canSwitch`——导出从不删除或改写它不管理的文件，所以向原记忆目录导出时它们原样留着；
    /// 调用方如果打算换一个目录，需要自己带上这些文件。
    public var unmanagedFiles: [String] = []
    /// 导出时没能加上系统区块的文件（`ExportReport.suppressedBlocks`）：原文件的内容原样在，但数据库里对应的活动没有写进这个文件。
    public var suppressedBlocks: [String] = []
    public var filesCompared = 0
    public var itemsCompared = 0
    public var timelineEntriesCompared = 0
    public var userFragmentsCompared = 0

    public init() {}

    /// 没有任何丢失或改变。
    public var canSwitch: Bool { differences.isEmpty }
}

/// 往返校验（refactor-plan §9"记忆迁移"第 3 步）：把主数据库导出，与原记忆目录逐条核对。没有任何差异才允许切换。
///
/// 核对的内容：
/// - 分区文件：每个小节里系统条目的数量、先后、文字、结构化字段、来源日期；小节的元数据；"变更记录"；
///   区块里与区块外的用户内容逐字节一致；用户内容与区块的先后关系。
/// - daily 文件：时间线条目的标识、时间、标题、摘要；日终摘要与用户内容逐字节一致。
///
/// 两边用同一份切分（`MigrationDocument`）解析后比较。**文字一律按字节比较**（不用字符串相等：
/// 它会把只差 Unicode 规范化形式的两段文字当成相同）。允许的差异只有 `MigrationDifference.Kind` 里列为允许的那几种，
/// 每一种都只在对应的内容核对一致之后才记为"允许"。
///
/// 导出在内存里完成，不把用户的内容再写一份到临时目录。
public struct MemoryMigrationVerifier: Sendable {
    public let root: URL
    private let database: AmaiDatabase
    private let ledger: MemoryMigrationLedger
    private let language: MemoryLanguage
    private let timeZone: TimeZone
    private let log = AmaiLog.logger("memory.verify")

    public init(
        root: URL, database: AmaiDatabase, ledger: MemoryMigrationLedger, language: MemoryLanguage = .default,
        timeZone: TimeZone = .current
    ) {
        self.root = root
        self.database = database
        self.ledger = ledger
        self.language = language
        self.timeZone = timeZone
    }

    public func run() async throws -> VerificationReport {
        // 导出目录只是一个名字：这里只渲染，不写文件，也不读取任何"上一次导出"的状态。
        let nowhere = URL(fileURLWithPath: "/nonexistent/amai-verification", isDirectory: true)
        let exporter = MemoryExporter(database: database, root: nowhere, language: language, ledger: ledger, timeZone: timeZone)
        let rendered = try await exporter.render()
        let original = Self.load(root)
        var report = Self.compare(
            original: original.files, unreadable: original.unreadable, unmanaged: original.unmanaged, exported: rendered.files, timeZone: timeZone
        )
        report.suppressedBlocks = rendered.suppressedBlocks.sorted()
        log.info("""
            verification finished: \(report.filesCompared) files, \(report.differences.count) differences, \
            \(report.allowed.count) allowed, \(report.unmanagedFiles.count) unmanaged files
            """)
        return report
    }

    /// 核对两个目录：`original` 是原记忆目录，`exported` 是导出目录。
    public static func compare(original: URL, exported: URL, timeZone: TimeZone = .current) -> VerificationReport {
        let source = load(original)
        let target = load(exported)
        return compare(
            original: source.files, unreadable: source.unreadable, unmanaged: source.unmanaged, exported: target.files, timeZone: timeZone
        )
    }

    private static func load(_ root: URL) -> (files: [String: Data], unreadable: [String], unmanaged: [String]) {
        var files: [String: Data] = [:]
        var unreadable: [String] = []
        var unmanaged: [String] = []
        for path in MemoryMigrationFiles.regularFiles(in: root, includingHidden: false) {
            guard MigrationFileKind(relativePath: path) != nil else {
                unmanaged.append(path)
                continue
            }
            if let data = try? Data(contentsOf: root.appendingPathComponent(path)) { files[path] = data } else { unreadable.append(path) }
        }
        return (files, unreadable, unmanaged)
    }

    static func compare(
        original: [String: Data], unreadable: [String] = [], unmanaged: [String] = [], exported: [String: Data], timeZone: TimeZone
    ) -> VerificationReport {
        var comparison = Comparison(timeZone: timeZone)
        comparison.report.unmanagedFiles = unmanaged.sorted()
        for path in unreadable.sorted() { comparison.add(.fileUnreadable, file: path) }
        for path in Set(original.keys).union(exported.keys).sorted() {
            guard let kind = MigrationFileKind(relativePath: path) else { continue }
            comparison.compareFile(kind, original: original[path], exported: exported[path])
        }
        return comparison.report
    }
}

// MARK: - 比较

private struct Comparison {
    let timeZone: TimeZone
    var report = VerificationReport()

    mutating func add(
        _ kind: MigrationDifference.Kind, file: String, section: String? = nil, index: Int? = nil, line: Int? = nil, count: Int = 1,
        original: String? = nil, exported: String? = nil
    ) {
        guard count > 0 else { return }
        let difference = MigrationDifference(
            kind: kind, file: file, section: section, index: index, line: line, count: count, original: original, exported: exported
        )
        if kind.isAllowed { report.allowed.append(difference) } else { report.differences.append(difference) }
    }

    /// 给人看的文字；不是合法 UTF-8 时只说明长度。
    private static func show(_ data: Data?) -> String? {
        guard let data else { return nil }
        return MigrationText.strictUTF8(data) ?? "<\(data.count) bytes, not UTF-8>"
    }

    private enum Shape: Int, Equatable {
        case user, memory, digest, timeline
    }

    private struct Parts {
        var scaffolds: [Data] = []
        var users: [MigrationFragment] = []
        var memory: MemoryBlockContent?
        var digest: DigestBlockContent?
        var timeline: TimelineBlockContent?
        var shape: [Shape] = []

        init(_ document: MigrationDocument) {
            for part in document.parts {
                switch part {
                case .scaffold(let data): scaffolds.append(data)
                case .user(let fragment): users.append(fragment); shape.append(.user)
                case .memory(let block): memory = block; shape.append(.memory)
                case .digest(let block): digest = block; shape.append(.digest)
                case .timeline(let block): timeline = block; shape.append(.timeline)
                }
            }
        }
    }

    mutating func compareFile(_ kind: MigrationFileKind, original: Data?, exported: Data?) {
        let file = kind.relativePath
        guard let exported else {
            // 空文件（例如被别的程序清空、或建了没写的 daily）没有内容可导入，导出也就不会写它：不算丢失。
            let whitespace: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
            if let original, original.allSatisfy(whitespace.contains) {
                add(.emptyFileNotExported, file: file)
            } else {
                add(.fileMissing, file: file)
            }
            return
        }
        let target = Parts(MigrationDocument.parse(exported, kind: kind, timeZone: timeZone))
        guard let original else {
            // 导出里多出来的文件：只有时间线条目（来自 segments.json 的活动）时不算差异。
            let onlyEntries = target.users.isEmpty && target.memory == nil && target.digest == nil
                && (target.timeline?.elements.allSatisfy { if case .entry = $0 { true } else { false } } ?? false)
            if onlyEntries, let timeline = target.timeline {
                add(.timelineBlockAdded, file: file)
                add(.timelineEntryOnlyInDatabase, file: file, count: timeline.elements.count)
            } else {
                add(.fileOnlyInExport, file: file)
            }
            return
        }
        report.filesCompared += 1
        let source = Parts(MigrationDocument.parse(original, kind: kind, timeZone: timeZone))

        // 导出里多了一个只有条目的时间线区块：原 daily 没有渲染、数据库里有的活动。
        let timelineAdded = source.timeline == nil
            && (target.timeline?.elements.allSatisfy { if case .entry = $0 { true } else { false } } ?? false)
        var targetShape = target.shape
        if timelineAdded { targetShape.removeAll { $0 == .timeline } }
        // 片段或区块的数量不同时，下面会逐个报告少了什么、多了什么；数量相同而次序不同，才是"先后关系变了"。
        if source.shape != targetShape, source.shape.sorted(by: { $0.rawValue < $1.rawValue }) == targetShape.sorted(by: { $0.rawValue < $1.rawValue }) {
            add(.structureChanged, file: file)
        }

        compareUsers(source.users, target.users, file: file, blockAppended: timelineAdded)
        if timelineAdded {
            add(.timelineBlockAdded, file: file)
        } else {
            compareScaffolds(source.scaffolds, target.scaffolds, kind: kind)
        }

        switch (source.memory, target.memory) {
        case (let a?, let b?):
            if case .category(let category) = kind { compareMemory(a, b, category: category, file: file) }
        case (let a?, nil): add(.blockMissing, file: file, line: a.line)
        case (nil, _?): add(.blockAdded, file: file)
        case (nil, nil): break
        }
        switch (source.digest, target.digest) {
        case (let a?, let b?):
            if a.body?.bytes != b.body?.bytes {
                add(.digestChanged, file: file, line: a.line, original: Self.show(a.body?.bytes), exported: Self.show(b.body?.bytes))
            }
            compareLayout(a.layout, b.layout, file: file, line: a.line)
        case (let a?, nil): add(.blockMissing, file: file, line: a.line)
        case (nil, _?): add(.blockAdded, file: file)
        case (nil, nil): break
        }
        switch (source.timeline, target.timeline) {
        case (let a?, let b?): compareTimeline(a, b, file: file)
        case (let a?, nil): add(.blockMissing, file: file, line: a.line)
        case (nil, let b?):
            if timelineAdded { add(.timelineEntryOnlyInDatabase, file: file, count: b.elements.count) } else { add(.blockAdded, file: file) }
        case (nil, nil): break
        }
    }

    private mutating func compareUsers(_ source: [MigrationFragment], _ target: [MigrationFragment], file: String, blockAppended: Bool) {
        for index in 0..<max(source.count, target.count) {
            let a = index < source.count ? source[index] : nil
            let b = index < target.count ? target[index] : nil
            switch (a, b) {
            case (let a?, let b?):
                report.userFragmentsCompared += 1
                if blockAppended, index == source.count - 1, a.bytes.last != 0x0A, b.bytes == a.bytes + Data([0x0A]) {
                    add(.finalNewlineAdded, file: file, index: index + 1, line: a.line)
                } else if a.bytes != b.bytes {
                    add(.userContentChanged, file: file, index: index + 1, line: a.line, original: Self.show(a.bytes), exported: Self.show(b.bytes))
                }
            case (let a?, nil):
                add(.userContentMissing, file: file, index: index + 1, line: a.line, original: Self.show(a.bytes))
            case (nil, let b?):
                add(.userContentExtra, file: file, index: index + 1, exported: Self.show(b.bytes))
            case (nil, nil):
                break
            }
        }
    }

    /// 把骨架里系统生成的标题行换成它的角色（"分区标题""某个区块的小节标题"），其余字节不动。
    /// 两边换完之后逐字节相同，才算"只是换了一种语言的写法"。
    private static func roles(_ scaffold: Data, kind: MigrationFileKind) -> [Data] {
        scaffold.split(separator: 0x0A, omittingEmptySubsequences: false).map { raw -> Data in
            var end = raw.endIndex
            while end > raw.startIndex, [0x20, 0x09, 0x0D].contains(raw[raw.index(before: end)]) { end = raw.index(before: end) }
            guard let text = MigrationText.strictUTF8(raw[raw.startIndex..<end]) else { return Data(raw) }
            let suffix = Data(raw[end...])
            if text.hasPrefix("# ") {
                let title = String(text.dropFirst(2))
                let generated: Bool = switch kind {
                case .category(let name): MigrationSchema.isGeneratedTitle(title, category: name)
                case .daily(let day): title == day
                }
                if generated { return Data([0]) + Data("title".utf8) + suffix }
            }
            if let block = kind.blockNames.first(where: { MigrationSchema.headings(forBlock: $0).contains(text) }) {
                return Data([0]) + Data("heading:\(block)".utf8) + suffix
            }
            return Data(raw)
        }
    }

    private mutating func compareScaffolds(_ source: [Data], _ target: [Data], kind: MigrationFileKind) {
        let file = kind.relativePath
        guard source.count == target.count else {
            add(.scaffoldChanged, file: file)
            return
        }
        for (index, pair) in zip(source, target).enumerated() where pair.0 != pair.1 {
            let same = Self.roles(pair.0, kind: kind) == Self.roles(pair.1, kind: kind)
            add(same ? .generatedHeadingRewritten : .scaffoldChanged, file: file, index: index + 1,
                original: Self.show(pair.0), exported: Self.show(pair.1))
        }
    }

    private mutating func compareLayout(_ source: BlockLayoutSignature, _ target: BlockLayoutSignature, file: String, line: Int) {
        if !MigrationText.identical(source.beginLine, target.beginLine) { add(.blockNoteRewritten, file: file, line: line) }
        if source.lines != target.lines || source.endsWithNewline != target.endsWithNewline {
            add(.blockLayoutNormalized, file: file, line: line)
        }
    }

    // MARK: 记忆区块

    private struct SectionGroup {
        var title: String?
        var meta: [String: String] = [:]
        var items: [ParsedMemoryItem] = []
        var foreign: [MigrationFragment] = []
    }

    private static func groups(_ block: MemoryBlockContent, category: String) -> (order: [MigrationSectionKey], groups: [MigrationSectionKey: SectionGroup]) {
        var order: [MigrationSectionKey] = []
        var groups: [MigrationSectionKey: SectionGroup] = [:]
        var current = MigrationSectionKey.none
        func touch(_ key: MigrationSectionKey, title: String?) {
            if groups[key] == nil {
                groups[key] = SectionGroup(title: title)
                order.append(key)
            }
        }
        for element in block.elements {
            switch element {
            case .section(let name, let meta, _):
                current = MigrationSectionKey(name, category: category)
                touch(current, title: name)
                if groups[current]?.meta.isEmpty == true { groups[current]?.meta = meta }
            case .item(let parsed):
                let key = MigrationSectionKey(parsed.item.section, category: category)
                touch(key, title: parsed.item.section)
                groups[key]?.items.append(parsed)
            case .foreign(let fragment, _):
                touch(current, title: nil)
                groups[current]?.foreign.append(fragment)
            }
        }
        return (order, groups)
    }

    private mutating func compareMemory(_ source: MemoryBlockContent, _ target: MemoryBlockContent, category: String, file: String) {
        let a = Self.groups(source, category: category)
        let b = Self.groups(target, category: category)
        var identifiers = 0
        var legacyKinds = 0
        var formats = 0

        for key in a.order + b.order.filter({ a.groups[$0] == nil }) {
            let left = a.groups[key] ?? SectionGroup()
            let right = b.groups[key] ?? SectionGroup()
            let section = left.title ?? right.title
            if a.groups[key] != nil, b.groups[key] != nil {
                if !MigrationText.identical(left.meta, right.meta) {
                    add(.sectionMetadataChanged, file: file, section: section,
                        original: MemoryItems.tags(left.meta), exported: MemoryItems.tags(right.meta))
                }
                if let l = left.title, let r = right.title, !MigrationText.identical(l, r) {
                    add(.sectionTitleLocalized, file: file, section: section, original: l, exported: r)
                }
            }

            // 条目：先按文字（逐字节）配对，剩下的按先后配成"文字变了"，再剩下的是少了或多了。
            var unusedRight = Array(right.items.indices)
            var pairs: [(left: Int, right: Int)] = []
            var unmatchedLeft: [Int] = []
            for (index, item) in left.items.enumerated() {
                if let position = unusedRight.firstIndex(where: { MigrationText.identical(right.items[$0].item.text, item.item.text) }) {
                    pairs.append((index, unusedRight.remove(at: position)))
                } else {
                    unmatchedLeft.append(index)
                }
            }
            for index in unmatchedLeft {
                let item = left.items[index]
                if let other = unusedRight.first {
                    unusedRight.removeFirst()
                    add(.itemTextChanged, file: file, section: section, index: index + 1, line: item.line,
                        original: item.item.text, exported: right.items[other].item.text)
                } else {
                    add(.itemMissing, file: file, section: section, index: index + 1, line: item.line, original: item.item.text)
                }
            }
            for index in unusedRight {
                add(.itemExtra, file: file, section: section, index: index + 1, exported: right.items[index].item.text)
            }
            for pair in pairs {
                let l = left.items[pair.left]
                let r = right.items[pair.right]
                report.itemsCompared += 1
                if !MigrationText.identical(l.item.attributes, r.item.attributes) {
                    add(.itemFieldsChanged, file: file, section: section, index: pair.left + 1, line: l.line,
                        original: MemoryItems.tags(l.item.attributes), exported: MemoryItems.tags(r.item.attributes))
                }
                if !MigrationText.identical(l.item.sources, r.item.sources) {
                    add(.itemSourcesChanged, file: file, section: section, index: pair.left + 1, line: l.line,
                        original: l.item.sources.joined(separator: ","), exported: r.item.sources.joined(separator: ","))
                }
                if !MigrationText.identical(l.exportedID, r.exportedID) { identifiers += 1 }
                if l.hadLegacyKind, !r.hadLegacyKind { legacyKinds += 1 } else if l.formatDiffers, !r.formatDiffers { formats += 1 }
            }
            if pairs.map(\.right) != pairs.map(\.right).sorted() {
                add(.itemOrderChanged, file: file, section: section)
            }

            compareForeign(left.foreign, right.foreign, file: file, section: section)
        }

        add(.identifierWritten, file: file, line: source.line, count: identifiers)
        add(.legacyKindDropped, file: file, line: source.line, count: legacyKinds)
        add(.metadataFormatNormalized, file: file, line: source.line, count: formats)
        let common = a.order.filter { b.groups[$0] != nil }
        if common != b.order.filter({ a.groups[$0] != nil }) { add(.sectionOrderChanged, file: file, line: source.line) }
        compareLayout(source.layout, target.layout, file: file, line: source.line)
    }

    /// 区块里的用户内容。先把同一处的各段接起来比较字节：导出时两段之间的系统行没有了，它们会连成一段，内容并没有变。
    /// 接起来不相同时，再逐段比较，指出是哪一段。
    private mutating func compareForeign(_ left: [MigrationFragment], _ right: [MigrationFragment], file: String, section: String?) {
        report.userFragmentsCompared += min(left.count, right.count)
        guard left.reduce(Data(), { $0 + $1.bytes }) != right.reduce(Data(), { $0 + $1.bytes }) else { return }
        for index in 0..<max(left.count, right.count) {
            let l = index < left.count ? left[index] : nil
            let r = index < right.count ? right[index] : nil
            switch (l, r) {
            case (let l?, let r?):
                if l.bytes != r.bytes {
                    add(.blockContentChanged, file: file, section: section, index: index + 1, line: l.line,
                        original: Self.show(l.bytes), exported: Self.show(r.bytes))
                }
            case (let l?, nil):
                add(.blockContentMissing, file: file, section: section, index: index + 1, line: l.line, original: Self.show(l.bytes))
            case (nil, let r?):
                add(.blockContentExtra, file: file, section: section, index: index + 1, exported: Self.show(r.bytes))
            case (nil, nil):
                break
            }
        }
    }

    // MARK: 时间线

    private mutating func compareTimeline(_ source: TimelineBlockContent, _ target: TimelineBlockContent, file: String) {
        func split(_ block: TimelineBlockContent) -> (entries: [TimelineEntryLine], foreign: [MigrationFragment]) {
            var entries: [TimelineEntryLine] = []
            var foreign: [MigrationFragment] = []
            for element in block.elements {
                switch element {
                case .entry(let entry): entries.append(entry)
                case .foreign(let fragment, _): foreign.append(fragment)
                }
            }
            return (entries, foreign)
        }
        let a = split(source)
        let b = split(target)
        let exported = Dictionary(b.entries.map { ($0.segment.id, $0) }, uniquingKeysWith: { first, _ in first })
        let known = Set(a.entries.map(\.segment.id))
        var metadata = 0
        var formats = 0
        for (index, entry) in a.entries.enumerated() {
            let id = entry.segment.id.uuidString
            guard let other = exported[entry.segment.id] else {
                add(.timelineEntryMissing, file: file, section: id, index: index + 1, line: entry.line, original: entry.raw)
                continue
            }
            report.timelineEntriesCompared += 1
            var same = true
            if entry.startText != other.startText || entry.endText != other.endText {
                same = false
                add(.timelineEntryTimeChanged, file: file, section: id, index: index + 1, line: entry.line,
                    original: "\(entry.startText)–\(entry.endText)", exported: "\(other.startText)–\(other.endText)")
            }
            if !MigrationText.identical(entry.segment.title, other.segment.title) {
                same = false
                add(.timelineEntryTitleChanged, file: file, section: id, index: index + 1, line: entry.line,
                    original: entry.segment.title, exported: other.segment.title)
            }
            if !MigrationText.identical(entry.segment.summary, other.segment.summary) {
                same = false
                add(.timelineEntrySummaryChanged, file: file, section: id, index: index + 1, line: entry.line,
                    original: entry.segment.summary, exported: other.segment.summary)
            }
            guard same, !MigrationText.identical(entry.raw, other.raw) else { continue }
            let sameMetadata = String(format: "%.2f", entry.segment.confidence) == String(format: "%.2f", other.segment.confidence)
                && MigrationText.identical(entry.segment.provider, other.segment.provider)
            if sameMetadata { formats += 1 } else { metadata += 1 }
        }
        add(.timelineEntryMetadataRewritten, file: file, line: source.line, count: metadata)
        add(.timelineEntryFormatNormalized, file: file, line: source.line, count: formats)
        add(.timelineEntryOnlyInDatabase, file: file, line: source.line, count: b.entries.filter { !known.contains($0.segment.id) }.count)
        let common = a.entries.map(\.segment.id).filter { exported[$0] != nil }
        if common != b.entries.map(\.segment.id).filter({ known.contains($0) }) { add(.timelineOrderChanged, file: file, line: source.line) }

        compareForeign(a.foreign, b.foreign, file: file, section: nil)
        compareLayout(source.layout, target.layout, file: file, line: source.line)
    }
}
