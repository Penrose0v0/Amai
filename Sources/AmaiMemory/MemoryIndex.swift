import AmaiCore
import Foundation
import GRDB

public struct MemoryHit: Sendable, Equatable {
    public let file: String
    /// 文件所属分区；用户自建的其他文件为 nil。
    public let category: MemoryCategory?
    public let heading: String
    public let excerpt: String
    /// 越小越相关（bm25）；子串匹配时为 0。
    public let score: Double
    public let day: Date?
}

/// 记忆检索（docs/memory.md §6 的 MVP 阶段）：section 粒度的全文索引 + 时间过滤。
///
/// - 增量：按文件修改时间与大小判断变化，只重建变化的文件，删除已不存在文件的索引；
/// - 用户在编辑器中修改 Markdown 后，下一次 `refresh()` 自动纳入（App 定期调用，MVP 用轮询而非文件事件）；
/// - `rebuild()` 清空后从 Markdown 全量重建，结果与增量一致。
public actor MemoryIndex {
    private let root: URL
    let db: MemoryIndexDatabase
    let timeZone: TimeZone
    private let log = AmaiLog.logger("memory.index")

    public init(root: URL, database: MemoryIndexDatabase, timeZone: TimeZone = .current) {
        self.root = root
        self.db = database
        self.timeZone = timeZone
    }

    public struct RefreshResult: Sendable, Equatable {
        public var indexed = 0
        public var removed = 0
        public var unchanged = 0

        public init(indexed: Int = 0, removed: Int = 0, unchanged: Int = 0) {
            self.indexed = indexed
            self.removed = removed
            self.unchanged = unchanged
        }
    }

    @discardableResult
    public func refresh() throws -> RefreshResult {
        var result = RefreshResult()
        let files = MemoryStore.markdownFiles(in: root)
        let known: [String: (Double, Int64)] = try db.writer.read { db in
            var map: [String: (Double, Int64)] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT file, mtime, size FROM file_meta") {
                map[row["file"]] = (row["mtime"], row["size"])
            }
            return map
        }

        for file in files {
            let url = root.appendingPathComponent(file)
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let size = Int64(values?.fileSize ?? 0)
            if let old = known[file], old.0 == mtime, old.1 == size {
                result.unchanged += 1
                continue
            }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            try index(file: file, text: text, mtime: mtime, size: size)
            result.indexed += 1
        }

        let gone = Set(known.keys).subtracting(files)
        if !gone.isEmpty {
            try db.writer.write { db in
                for file in gone {
                    try db.execute(sql: "DELETE FROM section WHERE file = ?", arguments: [file])
                    try db.execute(sql: "DELETE FROM chunk WHERE file = ?", arguments: [file])
                    try db.execute(sql: "DELETE FROM file_meta WHERE file = ?", arguments: [file])
                }
            }
            result.removed = gone.count
        }
        if result.indexed > 0 || result.removed > 0 {
            // 内容变了或被删除的块，其向量不再被引用。向量是正文的派生物，不留到下一次补算向量时才清理。
            try db.writer.write { db in
                try db.execute(sql: "DELETE FROM embedding WHERE hash NOT IN (SELECT hash FROM chunk)")
            }
            log.info("index refresh: \(result.indexed) indexed, \(result.removed) removed")
        }
        return result
    }

    /// 一条来自主数据库的记录（长期记忆、活动），作为一个块进入索引。
    public struct IndexedRecord: Sendable, Equatable {
        /// 记录的标识，检索结果原样带回（`MemoryChunkHit.ref`），调用方据此回主数据库读取。
        public var ref: String
        /// 分区对应的路径（`work.md`、`daily/2026-11-28.md`）：分区与日期范围的过滤沿用 Markdown 的规则。
        public var file: String
        public var heading: String
        public var content: String
        /// 活动所在的日期（当天 00:00）；长期记忆为 nil。
        public var day: Date?

        public init(ref: String, file: String, heading: String, content: String, day: Date? = nil) {
            self.ref = ref
            self.file = file
            self.heading = heading
            self.content = content
            self.day = day
        }
    }

    /// 让索引里来自主数据库的块与 `records` 一致：内容没变的保留（向量按内容哈希复用），变了的重建，不在其中的删除。
    ///
    /// 索引只是检索用的缓存：调用方拿到结果后要回主数据库按访问主体重新读取，不能把这里的文字当作真相。
    /// 同一个索引不要同时用 `refresh()` 索引 Markdown（两者各管各的块，但没有必要混在一起）。
    @discardableResult
    public func syncRecords(_ records: [IndexedRecord]) throws -> RefreshResult {
        var result = RefreshResult()
        let known: [String: String] = try db.writer.read { db in
            var map: [String: String] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT ref, hash FROM chunk WHERE ref IS NOT NULL") { map[row["ref"]] = row["hash"] }
            return map
        }
        var wanted: [String: (IndexedRecord, String)] = [:]
        for record in records {
            let text = MemoryChunker.embeddingText(heading: record.heading, content: record.content)
            wanted[record.ref] = (record, MemoryChunker.hash(text) + "|" + record.file)
        }
        try db.writer.write { db in
            for (ref, hash) in known where wanted[ref].map({ $0.1 != hash }) ?? true {
                try db.execute(sql: "DELETE FROM chunk WHERE ref = ?", arguments: [ref])
                if wanted[ref] == nil { result.removed += 1 }
            }
            for (ref, (record, hash)) in wanted {
                if known[ref] == hash {
                    result.unchanged += 1
                    continue
                }
                let text = MemoryChunker.embeddingText(heading: record.heading, content: record.content)
                try db.execute(
                    sql: "INSERT INTO chunk (file, heading, position, content, day, terms, hash, ref) VALUES (?, ?, 0, ?, ?, ?, ?, ?)",
                    arguments: [
                        record.file, record.heading, record.content, record.day,
                        MemoryTerms.indexTerms(text).joined(separator: " "), hash, ref,
                    ]
                )
                result.indexed += 1
            }
            if result.indexed > 0 || result.removed > 0 {
                try db.execute(sql: "DELETE FROM embedding WHERE hash NOT IN (SELECT hash FROM chunk)")
            }
        }
        return result
    }

    @discardableResult
    public func rebuild() throws -> RefreshResult {
        try db.writer.write { db in
            try db.execute(sql: "DELETE FROM section")
            try db.execute(sql: "DELETE FROM chunk")
            try db.execute(sql: "DELETE FROM file_meta")
        }
        return try refresh()
    }

    /// 按问题检索。查询不足 3 个字符时 trigram 无法匹配，改用子串匹配。
    /// `categories` 为 nil 时检索全部文件（含用户自建的其他 Markdown）。
    public func retrieve(
        _ query: String,
        categories: Set<MemoryCategory>? = nil,
        dayRange: ClosedRange<Date>? = nil,
        limit: Int = 10
    ) throws -> [MemoryHit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, limit > 0 else { return [] }

        var filters: [String] = []
        var args: [any DatabaseValueConvertible] = []
        // 分区由文件路径决定，不需要额外的索引列。
        if let categories {
            var parts: [String] = []
            for c in MemoryCategory.allCases where categories.contains(c) {
                if let file = c.file {
                    parts.append("s.file = ?")
                    args.append(file)
                } else {
                    parts.append("s.file LIKE '\(MemoryDirectory.dailyDirectory)/%'")
                }
            }
            filters.append("(" + (parts.isEmpty ? "0" : parts.joined(separator: " OR ")) + ")")
        }
        if let dayRange {
            filters.append("s.day IS NOT NULL AND s.day >= ? AND s.day <= ?")
            args.append(dayRange.lowerBound)
            args.append(dayRange.upperBound)
        }
        let whereExtra = filters.isEmpty ? "" : " AND " + filters.joined(separator: " AND ")

        let useFTS = q.count >= 3
        return try db.writer.read { db in
            let rows: [Row]
            if useFTS {
                let pattern = FTS5Pattern(matchingPhrase: q)
                rows = try Row.fetchAll(db, sql: """
                    SELECT s.file, s.heading, s.content, s.day, bm25(section_fts) AS score
                    FROM section_fts JOIN section s ON s.id = section_fts.rowid
                    WHERE section_fts MATCH ?\(whereExtra)
                    ORDER BY score, s.day DESC LIMIT ?
                    """, arguments: StatementArguments([pattern] + args + [limit]))
            } else {
                rows = try Row.fetchAll(db, sql: """
                    SELECT s.file, s.heading, s.content, s.day, 0.0 AS score
                    FROM section s
                    WHERE (s.content LIKE ? ESCAPE '\\' OR s.heading LIKE ? ESCAPE '\\')\(whereExtra)
                    ORDER BY s.day DESC, s.file DESC LIMIT ?
                    """, arguments: StatementArguments([Self.likePattern(q), Self.likePattern(q)] + args + [limit]))
            }
            return rows.map { row in
                let content: String = row["content"]
                let file: String = row["file"]
                return MemoryHit(
                    file: file,
                    category: MemoryCategory(file: file),
                    heading: row["heading"],
                    excerpt: Self.excerpt(content, around: q),
                    score: row["score"],
                    day: row["day"]
                )
            }
        }
    }

    // MARK: - Private

    private func index(file: String, text: String, mtime: Double, size: Int64) throws {
        let sections = MarkdownSections.parse(text)
        let day = MemoryDirectory.day(ofDailyFile: file, timeZone: timeZone)
        try db.writer.write { db in
            try db.execute(sql: "DELETE FROM section WHERE file = ?", arguments: [file])
            for s in sections {
                try db.execute(
                    sql: "INSERT INTO section (file, heading, position, content, day) VALUES (?, ?, ?, ?, ?)",
                    arguments: [file, s.heading, s.position, s.content, day]
                )
            }
            // 混合检索用的小块。向量不在这里算：它按内容哈希另存，由 embedPending 在后台补齐。
            try db.execute(sql: "DELETE FROM chunk WHERE file = ?", arguments: [file])
            var position = 0
            for s in sections {
                for chunk in MemoryChunker.chunks(heading: s.heading, content: s.content, startingAt: position) {
                    let text = MemoryChunker.embeddingText(heading: chunk.heading, content: chunk.content)
                    try db.execute(
                        sql: "INSERT INTO chunk (file, heading, position, content, day, terms, hash) VALUES (?, ?, ?, ?, ?, ?, ?)",
                        arguments: [
                            file, chunk.heading, chunk.position, chunk.content, day,
                            MemoryTerms.indexTerms(text).joined(separator: " "), MemoryChunker.hash(text),
                        ]
                    )
                    position = chunk.position + 1
                }
            }
            try db.execute(
                sql: "INSERT OR REPLACE INTO file_meta (file, mtime, size) VALUES (?, ?, ?)",
                arguments: [file, mtime, size]
            )
        }
    }

    private static func likePattern(_ q: String) -> String {
        let escaped = q
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        return "%\(escaped)%"
    }

    /// 命中处前后各取若干字符；未定位到时取开头。
    static func excerpt(_ content: String, around query: String, radius: Int = 60) -> String {
        let flat = content.replacingOccurrences(of: "\n", with: " ")
        guard let r = flat.range(of: query, options: .caseInsensitive) else {
            return String(flat.prefix(radius * 2))
        }
        let start = flat.index(r.lowerBound, offsetBy: -radius, limitedBy: flat.startIndex) ?? flat.startIndex
        let end = flat.index(r.upperBound, offsetBy: radius, limitedBy: flat.endIndex) ?? flat.endIndex
        return (start > flat.startIndex ? "…" : "") + flat[start..<end] + (end < flat.endIndex ? "…" : "")
    }
}
