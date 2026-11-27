import AmaiCore
import AmaiMemory
import AmaiStore
import Foundation

// 记忆迁移（refactor-plan §9）用的 Markdown 文件解析：把一个分区文件或 daily 文件**逐字节**切成几段，
// 每个字节恰好属于其中一段。导入、导出与往返校验共用这一份切分，所以三者对"哪些是系统条目、哪些是用户内容"的判断一致。
//
// 与现有读取代码（`SystemBlock.content`、`MemoryItems.parse`、`MemoryAPI.parseTimeline`）的关系：
// 条目、小节标题与时间线条目的解析直接调用现有代码；这里多做的只有两件事——
// 1. 在字节上工作：现有代码以 `String` 读文件，遇到非 UTF-8、CRLF（Swift 把 "\r\n" 当成一个字符）时读不出区块，
//    迁移不能因此丢内容；
// 2. 判断一行是不是"系统写得出来的形式"：解析后按现有渲染代码重新写出，与原文不一致的（行首缩进、注释里夹了别的文字、
//    重复的字段……）不当作系统条目，按原文保留为用户内容。这样现有解析会悄悄忽略或改写的东西都不会丢。

// MARK: - 文件种类与分区约定

/// 迁移处理的文件：六个分区文件与 `daily/yyyy-MM-dd.md`。
enum MigrationFileKind: Sendable, Hashable {
    /// 分区名（`AmaiDatabase.memoryCategories` 之一）。
    case category(String)
    /// yyyy-MM-dd
    case daily(String)

    var relativePath: String {
        switch self {
        case .category(let name): "\(name).md"
        case .daily(let day): "\(MemoryDirectory.dailyDirectory)/\(day).md"
        }
    }

    init?(relativePath: String) {
        guard relativePath.hasSuffix(".md") else { return nil }
        let stem = String(relativePath.dropLast(3))
        let dailyPrefix = MemoryDirectory.dailyDirectory + "/"
        if stem.hasPrefix(dailyPrefix) {
            let day = String(stem.dropFirst(dailyPrefix.count))
            guard MigrationSchema.isDay(day) else { return nil }
            self = .daily(day)
        } else if AmaiDatabase.memoryCategories.contains(stem) {
            self = .category(stem)
        } else {
            return nil
        }
    }

    var noteScope: NoteScope {
        switch self {
        case .category(let name): .category(name)
        case .daily(let day): .day(day)
        }
    }

    /// 这种文件里可能出现的系统区块，按名称。
    var blockNames: [String] {
        switch self {
        case .category: [MigrationSchema.memoryBlockName]
        case .daily: [MigrationSchema.digestBlockName, MigrationSchema.timelineBlockName]
        }
    }
}

/// 迁移用到的格式约定。能从现有代码取的都从现有代码取；`social` 分区在 `MemoryCategory` 里还没有，这里补上它的标题。
enum MigrationSchema {
    static let memoryBlockName = Consolidator.memoryBlock.name
    static let digestBlockName = Consolidator.digestBlock.name
    static let timelineBlockName = TimelineBlock.block.name

    static func block(named name: String, language: MemoryLanguage) -> SystemBlock {
        switch name {
        case digestBlockName: Consolidator.digestBlock(language)
        case timelineBlockName: TimelineBlock.block(language)
        default: Consolidator.memoryBlock(language)
        }
    }

    /// 区块所在小节的标题（任一语言）。
    static func headings(forBlock name: String) -> Set<String> {
        switch name {
        case digestBlockName: Consolidator.allDigestHeadings
        case timelineBlockName: TimelineBlock.allHeadings
        default: MemorySchema.allBlockHeadings
        }
    }

    static func heading(forBlock name: String, language: MemoryLanguage) -> String {
        switch name {
        case digestBlockName: Consolidator.digestHeading(language)
        case timelineBlockName: TimelineBlock.heading(language)
        default: MemorySchema.blockHeading(language)
        }
    }

    private static func knownCategory(_ name: String) -> MemoryCategory? {
        MemoryCategory.documents.first { $0.rawValue == name }
    }

    /// 分区文件的一级标题。`social` 的写法是暂定的：等 `MemoryCategory` 加入这个分区后应以那里为准。
    static func title(for category: String, language: MemoryLanguage) -> String {
        if let known = knownCategory(category) { return MemorySchema.title(for: known, language: language) }
        return language.pick("社交", "Social", "ソーシャル")
    }

    static func isGeneratedTitle(_ title: String, category: String) -> Bool {
        if let known = knownCategory(category) { return MemorySchema.isGeneratedTitle(title, for: known) }
        return MemoryLanguage.allCases.contains { self.title(for: category, language: $0) == title }
    }

    /// 分区的推荐小节；按项目分组的分区（Work）与没有推荐小节的分区为 nil。
    static func sectionList(for category: String) -> [MemorySchema.Section]? {
        switch category {
        case "general": MemorySchema.generalSectionList
        case "goals": MemorySchema.goalsSectionList
        case "health": MemorySchema.healthSectionList
        case "finance": MemorySchema.financeSectionList
        default: nil
        }
    }

    /// yyyy-MM-dd（只看形状，与存储层的判断一致）。
    static func isDay(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count == 10 else { return false }
        return scalars.enumerated().allSatisfy { index, scalar in
            index == 4 || index == 7 ? scalar == "-" : ("0"..."9").contains(scalar)
        }
    }

    /// 某天某个"HH:mm"对应的时刻。
    static func date(day: String, time: String, timeZone: TimeZone) -> Date? {
        let d = day.split(separator: "-").compactMap { Int($0) }
        let t = time.split(separator: ":").compactMap { Int($0) }
        guard d.count == 3, t.count == 2 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: DateComponents(year: d[0], month: d[1], day: d[2], hour: t[0], minute: t[1]))
    }
}

/// 小节的身份。推荐小节与"变更记录"在三种语言里写法不同但是同一个小节；其余小节按名字的字节区分
///（Swift 的字符串相等按 Unicode 规范等价判断，会把只差规范化形式的两个名字当成同一个，这里不能用）。
enum MigrationSectionKey: Hashable, Sendable {
    /// 不属于任何小节。
    case none
    case history
    /// 推荐小节的稳定键（如 `plans`）。
    case recommended(String)
    case named([UInt8])

    init(_ name: String?, category: String) {
        guard let name else { self = .none; return }
        if MemorySchema.isHistory(name) { self = .history; return }
        if let list = MigrationSchema.sectionList(for: category), let key = MemorySchema.sectionKey(name, in: list) {
            self = .recommended(key)
            return
        }
        self = .named(Array(name.utf8))
    }

    /// 写出时用的小节名：推荐小节与变更记录用给定语言的写法，其余用原名。
    func title(original: String?, category: String, language: MemoryLanguage) -> String? {
        switch self {
        case .none: nil
        case .history: MemorySchema.historySection(language)
        case .recommended(let key):
            MigrationSchema.sectionList(for: category)?.first { $0.key == key }?.name(language) ?? original
        case .named: original
        }
    }
}

// MARK: - 问题

/// 导入时遇到的、需要让调用方知道的情况。只有位置（文件与行号）与种类，不含内容，可以进日志。
public struct MigrationIssue: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        /// 系统区块的标记不完整（只有开始没有结束、或相反），或区块里有无法处理的结构。整段按原文存为笔记。
        case malformedBlock
        /// 代码块里出现了系统区块的标记：不当作区块，按原文存为笔记。
        case markerInCodeFence
        /// 多余的或写法不规范的标记行：不当作区块，按原文存为笔记。
        case strayMarker
        /// 区块里不是条目也不是小节标题的内容：按原文存为笔记，导出时放回区块里原来的位置。
        case unrecognizedBlockContent
        /// 区块里的条目不是系统写得出来的形式（缩进、注释里夹了别的文字等）：按原文存为笔记。
        case nonCanonicalEntry
        /// 同一个分区里文字完全相同的第二条记忆（存储层按"分区 + 文字"去重），或同一天里重复的片段标识：按原文存为笔记。
        case duplicateEntry
        /// 没有任何条目的小节标题：按原文存为笔记。
        case emptySection
        /// 不是合法的 UTF-8：存储层的笔记接口只接受字符串，无法逐字节保存。**没有导入**，往返校验会报告差异。
        case invalidUTF8
        /// 记忆目录里不属于任何分区、也不是 daily 的文件：**没有导入**，原文件原样留在记忆目录里。
        case unsupportedFile
        case unreadableFile
        /// `segments.json` 读不出来：当天时间线里的条目按 Markdown 重建。
        case segmentsUnreadable
        /// `segments.json` 里重复的片段标识，或另一天已经导入过的标识：只保留一个。
        case duplicateSegmentID
        /// 片段无法写成活动（结束早于开始等）。
        case invalidSegment
        /// daily 里的时间线条目与 `segments.json` 里同一个片段渲染出来的不一致：活动以片段为准，Markdown 里的写法按原文存为笔记。
        case timelineEntryDiffers
        /// daily 里有而 `segments.json` 里没有的时间线条目：按 Markdown 重建为活动（只有时间、标题、摘要与置信度）。
        case timelineEntryReconstructed
        /// 时间范围与用户删除过的时间段重叠，没有写入。
        case tombstoned
        /// 数据库里对应的行在导入之后被改过（用户或 Agent），或本来就不是导入写的：导入没有删除或覆盖它。
        case databaseRowModified
        /// "变更记录"里的一条与数据库里另一条有效记忆文字相同，无法另存为历史。
        case historyConflict
    }

    public let kind: Kind
    /// 相对记忆目录（片段文件相对旧片段目录，以 `extracted/` 开头）。
    public let file: String
    /// 从 1 起；与位置无关的问题为 nil。
    public let line: Int?

    public init(kind: Kind, file: String, line: Int? = nil) {
        self.kind = kind
        self.file = file
        self.line = line
    }
}

// MARK: - 切分结果

/// 一段原文与它在文件里的起始行号。
struct MigrationFragment: Sendable, Equatable {
    let bytes: Data
    let line: Int
}

struct ParsedMemoryItem: Sendable {
    /// `section` 是所在小节的原名；变更记录里的条目也在这里（`MemorySchema.isHistory(item.section)`）。
    var item: MemoryItem
    /// 导出时写进注释的记忆标识（`id:m-…`）。不属于结构化字段。
    var exportedID: String?
    var hadLegacyKind: Bool
    /// 原文与现有渲染代码写出的不是同一串字符（字段顺序、空白等；字段本身一致）。
    var formatDiffers: Bool
    var line: Int
}

struct MemoryBlockContent: Sendable {
    enum Element: Sendable {
        case section(name: String, meta: [String: String], line: Int)
        case item(ParsedMemoryItem)
        case foreign(MigrationFragment, MigrationIssue.Kind)
    }

    var elements: [Element]
    var layout: BlockLayoutSignature
    var line: Int
}

struct DigestBlockContent: Sendable {
    /// 两条标记之间的全部字节；为空时是 nil。
    var body: MigrationFragment?
    var layout: BlockLayoutSignature
    var line: Int
}

struct TimelineEntryLine: Sendable {
    /// 由 Markdown 重建的片段：标识、时间、标题、摘要、置信度与来源；分类、应用等 Markdown 里没有。
    var segment: ActivitySegment
    var startText: String
    var endText: String
    var line: Int
    /// 原文（去掉行尾空白，多行以 "\n" 连接）。
    var raw: String
}

struct TimelineBlockContent: Sendable {
    enum Element: Sendable {
        case entry(TimelineEntryLine)
        case foreign(MigrationFragment, MigrationIssue.Kind)
    }

    var elements: [Element]
    var layout: BlockLayoutSignature
    var line: Int
}

/// 区块的行版式：标记行的写法、每行是系统行 / 空行 / 用户内容、行结束符与行尾空白。
/// 只用来判断"导出后版式是否被规范化过"（允许的差异），不参与内容比较。
struct BlockLayoutSignature: Sendable, Equatable {
    var beginLine: String
    var lines: String
    var endsWithNewline: Bool
}

struct MigrationDocument: Sendable {
    enum Part: Sendable {
        /// 系统生成的骨架：一级标题、区块所在小节的标题、它们周围的空行，以及只有空白的片段。
        case scaffold(Data)
        /// 系统区块之外的用户内容。
        case user(MigrationFragment)
        case memory(MemoryBlockContent)
        case digest(DigestBlockContent)
        case timeline(TimelineBlockContent)
    }

    var parts: [Part] = []
    var issues: [MigrationIssue] = []
}

// MARK: - 解析

extension MigrationDocument {
    /// 把文件内容切成段。各段的字节首尾相接正好是原文件：骨架与用户内容原样保留；系统区块是从开始标记所在行的行首
    /// 到结束标记所在行的行尾（含换行）。
    static func parse(_ data: Data, kind: MigrationFileKind, timeZone: TimeZone) -> MigrationDocument {
        var parser = Parser(bytes: [UInt8](data), kind: kind, timeZone: timeZone)
        parser.run()
        return parser.document
    }
}

private struct RawLine {
    /// 行首在文件里的偏移。
    let start: Int
    /// 行内容的结束（"\n" 的位置，或文件结尾）。
    let contentEnd: Int
    /// 下一行的行首。
    let end: Int
    /// 从 1 起。
    let number: Int
    /// 去掉行尾的空格、制表符与回车之后的文字；不是合法 UTF-8 时为 nil。
    let text: String?
    let hasCarriageReturn: Bool
    let hasTrailingWhitespace: Bool

    var isBlank: Bool { text?.isEmpty == true }
    var hasTerminator: Bool { end > contentEnd }
}

private struct Parser {
    let bytes: [UInt8]
    let kind: MigrationFileKind
    let timeZone: TimeZone
    var lines: [RawLine] = []
    var document = MigrationDocument()

    init(bytes: [UInt8], kind: MigrationFileKind, timeZone: TimeZone) {
        self.bytes = bytes
        self.kind = kind
        self.timeZone = timeZone
    }

    private var file: String { kind.relativePath }

    mutating func run() {
        splitLines()
        var textStart = 0
        var index = 0
        var fence: String?
        var used: Set<String> = []
        var isFirstText = true

        func mentionsMarker(_ text: String) -> Bool {
            kind.blockNames.contains { text.contains("<!-- amai:\($0):begin") || text.contains("<!-- amai:\($0):end -->") }
        }

        while index < lines.count {
            let line = lines[index]
            guard let text = line.text else { index += 1; continue }
            let indent = text.prefix { $0 == " " }
            let unindented = text.dropFirst(indent.count)
            if let open = fence {
                if indent.count <= 3, unindented.hasPrefix(open) { fence = nil }
                else if mentionsMarker(text) { document.issues.append(MigrationIssue(kind: .markerInCodeFence, file: file, line: line.number)) }
                index += 1
                continue
            }
            if indent.count <= 3, let marker = ["```", "~~~"].first(where: { unindented.hasPrefix($0) }) {
                fence = marker
                index += 1
                continue
            }
            if let name = kind.blockNames.first(where: { !used.contains($0) && Self.isBeginMarker(text, name: $0) }) {
                if let endIndex = lines[(index + 1)...].firstIndex(where: { $0.text.map { Self.isEndMarker($0, name: name) } == true }),
                   let block = parseBlock(name: name, begin: index, end: endIndex) {
                    appendText(from: textStart, toLine: index, isFirst: isFirstText, nextBlock: name)
                    isFirstText = false
                    document.parts.append(block)
                    used.insert(name)
                    index = endIndex + 1
                    textStart = endIndex + 1
                    continue
                }
                document.issues.append(MigrationIssue(kind: .malformedBlock, file: file, line: line.number))
            } else if mentionsMarker(text) {
                document.issues.append(MigrationIssue(kind: .strayMarker, file: file, line: line.number))
            }
            index += 1
        }
        appendText(from: textStart, toLine: lines.count, isFirst: isFirstText, nextBlock: nil)
    }

    private mutating func splitLines() {
        var start = 0
        var number = 1
        while start < bytes.count {
            let contentEnd = bytes[start...].firstIndex(of: 0x0A) ?? bytes.count
            let end = min(contentEnd + 1, bytes.count)
            var trimmed = contentEnd
            var carriageReturn = false
            var trailing = false
            if trimmed > start, bytes[trimmed - 1] == 0x0D {
                carriageReturn = true
                trimmed -= 1
            }
            while trimmed > start, [0x20, 0x09, 0x0D].contains(bytes[trimmed - 1]) {
                trailing = true
                trimmed -= 1
            }
            lines.append(RawLine(
                start: start, contentEnd: contentEnd, end: end, number: number,
                text: MigrationText.strictUTF8(bytes[start..<trimmed]),
                hasCarriageReturn: carriageReturn, hasTrailingWhitespace: trailing
            ))
            start = end
            number += 1
        }
    }

    static func isBeginMarker(_ text: String, name: String) -> Bool {
        guard text.hasPrefix("<!-- amai:\(name):begin"), text.hasSuffix("-->") else { return false }
        // 注释只在行尾结束：开始标记独占一行。
        return text.range(of: "-->")?.upperBound == text.endIndex
    }

    static func isEndMarker(_ text: String, name: String) -> Bool {
        text == "<!-- amai:\(name):end -->"
    }

    private func data(fromLine first: Int, toLine last: Int) -> Data {
        guard first < last else { return Data() }
        return Data(bytes[lines[first].start..<lines[last - 1].end])
    }

    // MARK: 区块之外

    /// 区块之外的一段。开头的系统标题、结尾的区块小节标题、以及这一段首尾的空行是骨架（字节原样保留在版式里）；
    /// 从第一个非空行到最后一个非空行是用户内容，中间的空行、行尾空白与换行符都在里面。
    private mutating func appendText(from first: Int, toLine last: Int, isFirst: Bool, nextBlock: String?) {
        guard first < last else { return }
        var head = first
        if isFirst, let text = lines[first].text, text.hasPrefix("# "), isGeneratedTitle(String(text.dropFirst(2))) {
            head = first + 1
        }
        var tail = last
        if let nextBlock, let heading = (head..<last).last(where: { !lines[$0].isBlank }),
           let text = lines[heading].text, MigrationSchema.headings(forBlock: nextBlock).contains(text) {
            tail = heading
        }
        guard let firstContent = (head..<tail).first(where: { !lines[$0].isBlank }),
              let lastContent = (head..<tail).last(where: { !lines[$0].isBlank })
        else {
            document.parts.append(.scaffold(data(fromLine: first, toLine: last)))
            return
        }
        if firstContent > first { document.parts.append(.scaffold(data(fromLine: first, toLine: firstContent))) }
        document.parts.append(.user(MigrationFragment(bytes: data(fromLine: firstContent, toLine: lastContent + 1), line: lines[firstContent].number)))
        if lastContent + 1 < last { document.parts.append(.scaffold(data(fromLine: lastContent + 1, toLine: last))) }
    }

    private func isGeneratedTitle(_ title: String) -> Bool {
        switch kind {
        case .category(let name): MigrationSchema.isGeneratedTitle(title, category: name)
        case .daily(let day): title == day
        }
    }

    // MARK: 区块

    private enum Classified<System> {
        case blank
        case system(System)
        case foreign(MigrationIssue.Kind)
    }

    private func signature<System>(begin: Int, end: Int, classes: [Classified<System>]) -> BlockLayoutSignature {
        var out = ""
        for (offset, entry) in classes.enumerated() {
            let line = lines[begin + 1 + offset]
            switch entry {
            case .blank: out += "b"
            case .system: out += "s"
            case .foreign: out += "f"
            }
            if line.hasCarriageReturn { out += "r" }
            if line.hasTrailingWhitespace, !line.isBlank { out += "w" }
            if case .system = entry, case .category = kind, line.text?.first?.isWhitespace == true { out += "i" }
        }
        for line in [lines[begin], lines[end]] where line.hasCarriageReturn || line.hasTrailingWhitespace { out += "m" }
        return BlockLayoutSignature(beginLine: lines[begin].text ?? "", lines: out, endsWithNewline: lines[end].hasTerminator)
    }

    /// 把逐行的分类结果合成元素：相邻的用户内容行（中间可以隔着空行）合成一段，段首尾的空行不算在内。
    private func assemble<System, Element>(
        begin: Int, classes: [Classified<System>], system: (System, Int) -> Element,
        foreign: (MigrationFragment, MigrationIssue.Kind) -> Element
    ) -> [Element] {
        var elements: [Element] = []
        var run: (first: Int, last: Int, kind: MigrationIssue.Kind)?
        func flush() {
            guard let current = run else { return }
            elements.append(foreign(
                MigrationFragment(bytes: data(fromLine: current.first, toLine: current.last + 1), line: lines[current.first].number),
                current.kind
            ))
            run = nil
        }
        for (offset, entry) in classes.enumerated() {
            let index = begin + 1 + offset
            switch entry {
            case .blank:
                continue
            case .foreign(let kind):
                if run == nil { run = (index, index, kind) } else { run?.last = index }
            case .system(let payload):
                flush()
                elements.append(system(payload, lines[index].number))
            }
        }
        flush()
        return elements
    }

    private mutating func parseBlock(name: String, begin: Int, end: Int) -> MigrationDocument.Part? {
        switch name {
        case MigrationSchema.digestBlockName:
            let body = data(fromLine: begin + 1, toLine: end)
            let classes = [Classified<Void>](repeating: .system(()), count: end - begin - 1)
            var layout = signature(begin: begin, end: end, classes: classes)
            // 摘要正文逐字节保存，行版式不会变；只比较标记行。
            layout.lines = ""
            return .digest(DigestBlockContent(
                body: body.isEmpty ? nil : MigrationFragment(bytes: body, line: lines[begin + 1].number),
                layout: layout, line: lines[begin].number
            ))
        case MigrationSchema.timelineBlockName:
            return parseTimeline(begin: begin, end: end)
        default:
            return parseMemory(begin: begin, end: end)
        }
    }

    private enum MemoryLine {
        case section(name: String, meta: [String: String])
        case item(ParsedMemoryItem)
    }

    private mutating func parseMemory(begin: Int, end: Int) -> MigrationDocument.Part? {
        guard case .category = kind else { return nil }
        var classes: [Classified<MemoryLine>] = []
        var section: String?
        var sectionMeta: [[UInt8]: [String: String]] = [:]
        for index in (begin + 1)..<end {
            let line = lines[index]
            guard let text = line.text else { classes.append(.foreign(.invalidUTF8)); continue }
            // 现有解析先去掉行首尾的空白再判断行的种类，这里保持一致：缩进的小节标题仍然是小节标题。
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                classes.append(.blank)
            } else if trimmed.hasPrefix("### ") {
                // 小节标题读不出来时，后面的条目就不知道归到哪个小节：整个区块不按区块处理。
                guard let header = MigrationText.sectionHeader(trimmed) else { return nil }
                // 同名小节出现两次而元数据不同：合成一个小节会丢掉其中一份。
                let nameKey = Array(header.name.utf8)
                if let known = sectionMeta[nameKey], !MigrationText.identical(known, header.meta) { return nil }
                sectionMeta[nameKey] = header.meta
                section = header.name
                classes.append(.system(.section(name: header.name, meta: header.meta)))
            } else if text.hasPrefix("- "), var parsed = MigrationText.memoryItem(text) {
                parsed.item.section = section
                parsed.line = line.number
                classes.append(.system(.item(parsed)))
            } else {
                classes.append(.foreign(trimmed.hasPrefix("- ") ? .nonCanonicalEntry : .unrecognizedBlockContent))
            }
        }

        // 同一个分区里文字完全相同的条目：存储层按"分区 + 文字"去重，只有一条能存成记忆。
        // 留哪一条：带着导出标识（`id:`）的那一条，没有时取最先出现的。这样导出的文件再读回来，认出的还是同一条——
        // 导出时各小节的先后可能与原文件不同，只按"最先出现"会认到另一条上。
        var chosen: [[UInt8]: Int] = [:]
        for (offset, entry) in classes.enumerated() {
            guard case .system(.item(let parsed)) = entry, !MemorySchema.isHistory(parsed.item.section) else { continue }
            let key = Array(parsed.item.text.utf8)
            if let current = chosen[key] {
                if case .system(.item(let other)) = classes[current], other.exportedID == nil, parsed.exportedID != nil { chosen[key] = offset }
            } else {
                chosen[key] = offset
            }
        }
        let active = Set(chosen.keys)
        for (offset, entry) in classes.enumerated() {
            guard case .system(.item(let parsed)) = entry, !MemorySchema.isHistory(parsed.item.section) else { continue }
            if chosen[Array(parsed.item.text.utf8)] != offset { classes[offset] = .foreign(.duplicateEntry) }
        }
        for (offset, entry) in classes.enumerated() {
            guard case .system(.item(let parsed)) = entry, MemorySchema.isHistory(parsed.item.section) else { continue }
            if active.contains(Array(parsed.item.text.utf8)) { classes[offset] = .foreign(.duplicateEntry) }
        }
        // 没有条目的小节标题。
        var lastHeader: Int?
        func closeHeader(_ classes: inout [Classified<MemoryLine>]) {
            if let lastHeader { classes[lastHeader] = .foreign(.emptySection) }
        }
        for offset in classes.indices {
            switch classes[offset] {
            case .system(.section):
                closeHeader(&classes)
                lastHeader = offset
            case .system(.item):
                lastHeader = nil
            default:
                break
            }
        }
        closeHeader(&classes)

        for (offset, entry) in classes.enumerated() {
            if case .foreign(let kind) = entry {
                document.issues.append(MigrationIssue(kind: kind, file: file, line: lines[begin + 1 + offset].number))
            }
        }
        let elements: [MemoryBlockContent.Element] = assemble(
            begin: begin, classes: classes,
            system: { payload, number in
                switch payload {
                case .section(let name, let meta): .section(name: name, meta: meta, line: number)
                case .item(let parsed): .item(parsed)
                }
            },
            foreign: { .foreign($0, $1) }
        )
        return .memory(MemoryBlockContent(
            elements: elements, layout: signature(begin: begin, end: end, classes: classes), line: lines[begin].number
        ))
    }

    private mutating func parseTimeline(begin: Int, end: Int) -> MigrationDocument.Part? {
        guard case .daily(let day) = kind else { return nil }
        var classes: [Classified<TimelineEntryLine>] = []
        var seen: Set<UUID> = []
        var index = begin + 1
        while index < end {
            let line = lines[index]
            guard let text = line.text else { classes.append(.foreign(.invalidUTF8)); index += 1; continue }
            if text.isEmpty { classes.append(.blank); index += 1; continue }
            guard text.hasPrefix("- ") else {
                classes.append(.foreign(text.drop(while: { $0 == " " }).hasPrefix("- ") ? .nonCanonicalEntry : .unrecognizedBlockContent))
                index += 1
                continue
            }
            // 条目行之后缩进的行是它的摘要（与现有解析一致）。
            var continuation: [String] = []
            var next = index + 1
            while next < end, let follow = lines[next].text, follow.hasPrefix("  "), !follow.isEmpty {
                continuation.append(follow)
                next += 1
            }
            if var entry = MigrationText.timelineEntry(head: text, continuation: continuation, day: day, timeZone: timeZone) {
                entry.line = line.number
                if seen.insert(entry.segment.id).inserted {
                    // 摘要行并在条目里；在版式里也记成系统行。
                    classes += [Classified<TimelineEntryLine>](repeating: .system(entry), count: 1 + continuation.count)
                } else {
                    classes += [Classified<TimelineEntryLine>](repeating: .foreign(.duplicateEntry), count: 1 + continuation.count)
                }
            } else {
                classes += [Classified<TimelineEntryLine>](repeating: .foreign(.nonCanonicalEntry), count: 1 + continuation.count)
            }
            index = next
        }
        for (offset, entry) in classes.enumerated() {
            if case .foreign(let kind) = entry {
                document.issues.append(MigrationIssue(kind: kind, file: file, line: lines[begin + 1 + offset].number))
            }
        }
        var emitted: Set<UUID> = []
        let elements: [TimelineBlockContent.Element?] = assemble(
            begin: begin, classes: classes,
            // 一个条目占两行时第二行不再产生元素。
            system: { entry, _ in emitted.insert(entry.segment.id).inserted ? .entry(entry) : nil },
            foreign: { .foreign($0, $1) }
        )
        return .timeline(TimelineBlockContent(
            elements: elements.compactMap { $0 }, layout: signature(begin: begin, end: end, classes: classes), line: lines[begin].number
        ))
    }
}

// MARK: - 单行的解析

/// 单行的解析：调用现有的解析代码，再用现有的渲染代码核对"能不能原样写回"。
enum MigrationText {
    /// 严格解码：不是合法 UTF-8 时返回 nil（`String(decoding:)` 会悄悄把非法字节换成 U+FFFD）。
    static func strictUTF8<Bytes: Collection>(_ bytes: Bytes) -> String? where Bytes.Element == UInt8 {
        let text = String(decoding: bytes, as: UTF8.self)
        return text.utf8.elementsEqual(bytes) ? text : nil
    }

    /// 逐字节相同。
    static func identical(_ a: String?, _ b: String?) -> Bool {
        switch (a, b) {
        case (nil, nil): true
        case (let a?, let b?): a.utf8.elementsEqual(b.utf8)
        default: false
        }
    }

    static func identical(_ a: [String: String], _ b: [String: String]) -> Bool {
        a.count == b.count && a.allSatisfy { key, value in b[key].map { identical($0, value) } ?? false }
    }

    static func identical(_ a: [String], _ b: [String]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { identical($0, $1) }
    }

    /// 与 `MemoryItems` 识别行尾字段注释的写法相同。
    private static let tagRegex = try! NSRegularExpression(pattern: #"<!--\s*([a-z_]+:[^>]*?)\s*-->\s*$"#)

    /// 导出时写进条目注释的记忆标识。
    static let identifierKey = "id"

    /// 注释里的 `键:值`。有不是 `键:值` 的内容、键重复、或值为空时返回 nil：这样的注释重新写出时会丢东西。
    private static func tagPairs(_ inner: Substring) -> [String: String]? {
        var fields: [String: String] = [:]
        for token in inner.split(whereSeparator: \.isWhitespace) {
            guard let colon = token.firstIndex(of: ":") else { return nil }
            let key = String(token[..<colon])
            let raw = String(token[token.index(after: colon)...])
            guard MemoryItems.isKey(key), fields[key] == nil else { return nil }
            guard !raw.isEmpty || key == "src" else { return nil }
            fields[key] = raw.removingPercentEncoding ?? raw
        }
        return fields
    }

    /// 行尾的字段注释与它之前的部分。没有字段注释时 `fields` 为空。
    private static func splitTags(_ text: String) -> (head: String, fields: [String: String])? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = tagRegex.firstMatch(in: text, range: range),
              let inner = Range(match.range(at: 1), in: text), let whole = Range(match.range, in: text)
        else { return (text, [:]) }
        guard let fields = tagPairs(text[inner]) else { return nil }
        var head = text
        head.removeSubrange(whole)
        return (head, fields)
    }

    private static func trimmedRight(_ text: String) -> String {
        var view = Substring(text)
        while let last = view.last, last == " " || last == "\t" { view.removeLast() }
        return String(view)
    }

    /// 条目文字与小节名里不能有注释符号与 NUL：系统写入前会去掉注释符号（`MemoryItems.sanitize`），
    /// 留着它们的行在导出加上标识注释之后会被读成另一个样子；NUL 存不进文本列。
    private static func isPlain(_ text: String) -> Bool {
        !text.contains("<!--") && !text.contains("-->") && !text.unicodeScalars.contains("\0")
    }

    /// 一行条目（已去掉行尾空白，以 "- " 开头）。不是系统写得出来的形式时返回 nil。
    static func memoryItem(_ line: String) -> ParsedMemoryItem? {
        let parsed = MemoryItems.parse(line)
        guard parsed.count == 1, var item = parsed.first, let split = splitTags(String(line.dropFirst(2))) else { return nil }
        // 注释之前必须正好是条目文字（后面可以有空白）：行首的缩进与多余的空白不是系统写出的。
        guard identical(trimmedRight(split.head), item.text), isPlain(item.text) else { return nil }
        let exportedID = item.attributes.removeValue(forKey: identifierKey)
        var expected = split.fields
        let sources = (expected.removeValue(forKey: "src") ?? "")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let hadKind = expected.removeValue(forKey: MemoryItems.legacyKindKey) != nil
        expected.removeValue(forKey: identifierKey)
        // 与现有解析的结果逐项一致，才算读懂了这一行。
        guard identical(sources, item.sources), identical(expected, item.attributes) else { return nil }
        var rendered = item
        if let exportedID { rendered.attributes[identifierKey] = exportedID }
        return ParsedMemoryItem(
            item: item, exportedID: exportedID, hadLegacyKind: hadKind,
            formatDiffers: !identical(MemoryItems.line(rendered), line), line: 0
        )
    }

    /// 小节标题行（已去掉行尾空白，以 "### " 开头）。
    static func sectionHeader(_ line: String) -> (name: String, meta: [String: String])? {
        let parsed = MemoryItems.sections(line)
        guard parsed.count == 1, let header = parsed.first, let split = splitTags(String(line.dropFirst(4))) else { return nil }
        guard !header.name.isEmpty, isPlain(header.name), identical(split.fields, header.meta) else { return nil }
        return header
    }

    /// 时间线里的一个条目：`- HH:mm–HH:mm 标题 <!-- seg:<UUID> conf:0.88 src:… -->`，下一行缩进的是摘要。
    /// 按读到的字段重建片段后用现有代码渲染，与原文不一致（标识不是 UUID、多行摘要、手改过的格式……）时返回 nil。
    static func timelineEntry(head: String, continuation: [String], day: String, timeZone: TimeZone) -> TimelineEntryLine? {
        let raw = ([head] + continuation).joined(separator: "\n")
        let entries = MemoryAPI.parseTimeline(raw)
        guard entries.count == 1, let entry = entries.first,
              let open = head.range(of: "<!--", options: .backwards), head.hasSuffix("-->")
        else { return nil }
        let tokens = head[open.upperBound..<head.index(head.endIndex, offsetBy: -3)].split(whereSeparator: \.isWhitespace)
        guard tokens.count == 3, tokens[0].hasPrefix("seg:"), tokens[1].hasPrefix("conf:"), tokens[2].hasPrefix("src:"),
              let id = UUID(uuidString: String(tokens[0].dropFirst(4))), let confidence = Double(tokens[1].dropFirst(5)),
              (0...1).contains(confidence),
              let start = MigrationSchema.date(day: day, time: entry.start, timeZone: timeZone),
              var end = MigrationSchema.date(day: day, time: entry.end, timeZone: timeZone)
        else { return nil }
        if end < start {
            // 跨过午夜的片段记在开始的那一天。
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            guard let nextDay = calendar.date(byAdding: .day, value: 1, to: end) else { return nil }
            end = nextDay
        }
        guard end >= start else { return nil }
        let segment = ActivitySegment(
            id: id, timeRange: TimeRange(start: start, end: end), title: entry.title, summary: entry.summary,
            category: .other, apps: [], observations: [], confidence: confidence,
            provider: String(tokens[2].dropFirst(4)), updatedAt: start
        )
        guard TimelineBlock.includes(segment), matches(segment, raw: raw, timeZone: timeZone) else { return nil }
        return TimelineEntryLine(segment: segment, startText: entry.start, endText: entry.end, line: 0, raw: raw)
    }

    /// 片段用现有代码渲染出来是否正好是这段原文。低置信标记随语言不同，三种写法都算。
    static func matches(_ segment: ActivitySegment, raw: String, timeZone: TimeZone) -> Bool {
        MemoryLanguage.allCases.contains { identical(TimelineBlock.line(for: segment, timeZone: timeZone, language: $0), raw) }
    }
}
