import AmaiCore
import AmaiMemory
import AmaiStore
import Foundation
import GRDB
import Testing
@testable import AmaiAssistant

/// 用户删除数据之后，助手的检索索引（`assistant-recall.sqlite`）里不再留有被删内容（缺陷 Q4）。
///
/// 字节级：直接读索引目录下全部文件（主文件、-wal、-shm）的原始字节，找被删内容的原文、分词与向量。
/// 全部是合成数据；canary 用生僻字，与保留的内容没有共同的字，所以它的 bigram 只可能来自被删的记录。
@Suite("Recall index scrubbed after deletion", .serialized)
struct RecallIndexScrubTests {
    static let utc = TimeZone(identifier: "UTC")!
    static let day = "2026-10-19"
    static func at(_ minutes: Double) -> Date { Date(timeIntervalSince1970: 1_792_368_000 + minutes * 60) }  // 2026-10-19 00:00 UTC
    static let personal = DerivedPrivacy.fixed(PrivacyVerdict(level: .personal, basis: .rule("test")))
    static let everything = AssistantAccess(Dictionary(uniqueKeysWithValues: AssistantAccess.scopes.map { ($0, PrivacyLevel.sensitive) }))

    static let memoryCanary = "鼹鼯鼷鼩鼱獬豸饕餮"
    static let activityCanary = "狻猊貔貅魑魅魍魉"
    static let keptText = "Lumen 放弃 CloudKit，因为要支持安卓"

    /// 向量的原始字节里带一段可辨认的标记：含 canary 的文字得到 canary 的标记，其余得到另一段。
    /// 这样被删内容的向量有没有留在文件里，也能按字节查出来。
    final class MarkedVectors: TextEmbedder, @unchecked Sendable {
        static let memoryMark = "VEC#MEMORY-CANARY-0001##"
        static let activityMark = "VEC#ACTIVITY-CANARY-0002"
        static let keptMark = "VEC#KEPT-CONTENT-0003###"
        let identifier = "fake:marked"
        let similarityRange: ClosedRange<Float> = 0.1...0.9
        let isAvailable = true

        static func mark(for text: String) -> String {
            if text.contains(RecallIndexScrubTests.memoryCanary) { return memoryMark }
            if text.contains(RecallIndexScrubTests.activityCanary) { return activityMark }
            return keptMark
        }

        func embed(_ texts: [String], kind: TextEmbeddingKind) async throws -> [[Float]] {
            texts.map { text in
                let bytes = Array(Self.mark(for: text).utf8)
                return stride(from: 0, to: bytes.count, by: 4).map { offset in
                    Float(bitPattern: bytes[offset..<offset + 4].enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) })
                }
            }
        }
    }

    /// 磁盘上的检索索引 + 主数据库：一条带 canary 的记忆、一条带 canary 的活动（记忆以它为唯一依据），以及保留的内容。
    struct Fixture {
        let directory: URL
        let database: AmaiDatabase
        let indexDatabase: MemoryIndexDatabase
        let index: MemoryIndex
        let source: DatabaseMemorySource
        let cleaner: RecallIndexCleaner
        let memory: String
        let activity: String
        let dependent: String
        let kept: String

        var indexPath: String { Self.indexPath(in: directory) }
        static func indexPath(in directory: URL) -> String { directory.appendingPathComponent("index/assistant-recall.sqlite").path }

        init(embedder: any TextEmbedder = MarkedVectors(), fillers: Int = 0) async throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("amai-recall-scrub-\(UUID().uuidString)")
            database = try AmaiDatabase.inMemory()
            kept = try await database.createMemory(
                MemoryWrite(category: "work", section: "Lumen", text: RecallIndexScrubTests.keptText, privacy: RecallIndexScrubTests.personal),
                by: .importer
            ).id
            memory = try await database.createMemory(
                MemoryWrite(category: "work", section: "Lumen", text: "体检结论 \(RecallIndexScrubTests.memoryCanary)", privacy: RecallIndexScrubTests.personal),
                by: .importer
            ).id
            activity = try #require(try await database.upsertActivity(
                ActivityWrite(day: RecallIndexScrubTests.day, start: RecallIndexScrubTests.at(540), end: RecallIndexScrubTests.at(600),
                              title: "整理 \(RecallIndexScrubTests.activityCanary)", summary: "", category: "work", privacy: RecallIndexScrubTests.personal),
                by: .importer
            ).id)
            // 只以这条活动为依据的记忆：活动随时间段删除时它一并删除。文字里也带活动的 canary。
            dependent = try await database.createMemory(
                MemoryWrite(category: "goals", text: "计划 \(RecallIndexScrubTests.activityCanary)", sourceDays: [RecallIndexScrubTests.day], privacy: RecallIndexScrubTests.personal),
                links: [LinkWrite(.activity(activity))], by: .importer
            ).id
            // 另一天的活动：不在被删的时间段里。
            _ = try await database.upsertActivity(
                ActivityWrite(day: "2026-10-20", start: RecallIndexScrubTests.at(1440 + 540), end: RecallIndexScrubTests.at(1440 + 600),
                              title: "评审 Lumen 的同步方案", summary: "", category: "work", privacy: RecallIndexScrubTests.personal),
                by: .importer
            )
            // 被删时间段里的一批活动：删掉之后索引文件里会有整页空出来。
            for n in 0..<fillers {
                _ = try await database.upsertActivity(
                    ActivityWrite(day: RecallIndexScrubTests.day, start: RecallIndexScrubTests.at(700 + Double(n)), end: RecallIndexScrubTests.at(700.5 + Double(n)),
                                  title: "第 \(n) 段 \(RecallIndexScrubTests.activityCanary) 的校对与誊写，编号 \(n * 7919)", summary: "", category: "work",
                                  privacy: RecallIndexScrubTests.personal),
                    by: .importer
                )
            }
            try await database.syncAssistantGrants(RecallIndexScrubTests.everything)
            indexDatabase = try MemoryIndexDatabase(path: Self.indexPath(in: directory))
            index = MemoryIndex(root: directory, database: indexDatabase, timeZone: RecallIndexScrubTests.utc)
            source = DatabaseMemorySource(
                database: database, categories: Set(MemoryCategory.allCases), index: index, embedder: embedder, timeZone: RecallIndexScrubTests.utc
            )
            cleaner = RecallIndexCleaner(database: database, index: index)
            // 同步并补算向量：正文、分词（FTS）与向量都落盘。
            try await source.sync(force: true)
            #expect(try await source.embedPending() > 0)
        }

        func cleanup() { try? FileManager.default.removeItem(at: directory) }

        /// 索引目录下全部文件的原始字节。
        func rawBytes() throws -> [String: Data] { try RecallIndexScrubTests.rawBytes(in: directory) }

        func refs() async throws -> Set<String> {
            try await indexDatabase.writer.read { Set(try String.fetchAll($0, sql: "SELECT ref FROM chunk WHERE ref IS NOT NULL")) }
        }

        func vectorCount() async throws -> Int {
            try await indexDatabase.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM embedding") ?? 0 }
        }
    }

    static func rawBytes(in directory: URL) throws -> [String: Data] {
        let folder = directory.appendingPathComponent("index")
        var files: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            files[name] = try Data(contentsOf: folder.appendingPathComponent(name))
        }
        return files
    }

    /// 一段被删内容在文件里可能出现的各种形式：原文、`terms` 列里空格分隔的分词、单个 bigram（全文索引的词）、向量的字节。
    static func traces(of canary: String, vectorMark: String) -> [(String, Data)] {
        let terms = SearchTerms.indexTerms(canary)
        var traces: [(String, Data)] = [("text", Data(canary.utf8)), ("terms", Data(terms.joined(separator: " ").utf8)), ("vector", Data(vectorMark.utf8))]
        for term in Set(terms) { traces.append(("bigram \(term)", Data(term.utf8))) }
        return traces
    }

    /// 在哪些文件里找到了哪些形式。
    static func found(_ traces: [(String, Data)], in files: [String: Data]) -> [String] {
        var result: [String] = []
        for (name, data) in files.sorted(by: { $0.key < $1.key }) {
            for (label, needle) in traces where data.range(of: needle) != nil { result.append("\(name): \(label)") }
        }
        return result
    }

    static let memoryTraces = traces(of: memoryCanary, vectorMark: MarkedVectors.memoryMark)
    static let activityTraces = traces(of: activityCanary, vectorMark: MarkedVectors.activityMark)

    /// 删除之前这些形式确实都在文件里（否则后面的"找不到"什么也说明不了）。
    private func expectPresent(_ fixture: Fixture) throws {
        let files = try fixture.rawBytes()
        #expect(files.keys.contains("assistant-recall.sqlite") && files.keys.contains("assistant-recall.sqlite-wal"))
        for traces in [Self.memoryTraces, Self.activityTraces] {
            let hits = Self.found(traces, in: files)
            for label in ["text", "terms", "vector"] { #expect(hits.contains { $0.hasSuffix(": " + label) }, "\(label) not on disk before deletion") }
            #expect(hits.contains { $0.contains(": bigram ") })
        }
    }

    /// 保留的内容还在，检索得到。
    private func expectKeptIntact(_ fixture: Fixture) async throws {
        let files = try fixture.rawBytes()
        #expect(files.values.contains { $0.range(of: Data(Self.keptText.utf8)) != nil })
        #expect(files.values.contains { $0.range(of: Data(MarkedVectors.keptMark.utf8)) != nil })
        #expect(try await fixture.refs().contains("m:" + fixture.kept))
    }

    // MARK: - 字节级残留

    @Test func deletingAMemoryLeavesNoBytesInTheIndex() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        try expectPresent(fixture)
        #expect(try await fixture.database.deleteMemory(id: fixture.memory, by: .user))
        #expect(try await fixture.cleaner.scrubDeleted() == 1)
        let files = try fixture.rawBytes()
        #expect(Self.found(Self.memoryTraces, in: files) == [])
        #expect(files["assistant-recall.sqlite-wal"]?.isEmpty == true)
        #expect(try await !fixture.refs().contains("m:" + fixture.memory))
        // 没删的活动原样保留。
        #expect(Self.found(Self.activityTraces, in: files).contains("assistant-recall.sqlite: text"))
        try await expectKeptIntact(fixture)
    }

    @Test func deletingAnActivityLeavesNoBytesInTheIndex() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        try expectPresent(fixture)
        // 以它为依据的那条记忆不随单条活动的删除而删除；这里先把它删掉，剩下的 canary 只属于活动。
        #expect(try await fixture.database.deleteMemory(id: fixture.dependent, by: .user))
        #expect(try await fixture.database.deleteActivity(id: fixture.activity, by: .user))
        #expect(try await fixture.cleaner.scrubDeleted() == 2)
        let files = try fixture.rawBytes()
        #expect(Self.found(Self.activityTraces, in: files) == [])
        #expect(try await !fixture.refs().contains("a:" + fixture.activity))
        #expect(Self.found(Self.memoryTraces, in: files).contains("assistant-recall.sqlite: text"))
        try await expectKeptIntact(fixture)
    }

    @Test func erasingATimeRangeLeavesNoBytesInTheIndex() async throws {
        let fixture = try await Fixture(fillers: 40)
        defer { fixture.cleanup() }
        try expectPresent(fixture)
        // 删掉 10 月 19 日全天：这一天的活动，以及只以它们为依据的记忆。
        let outcome = try await fixture.database.erase(from: Self.at(0), to: Self.at(1439), now: Self.at(5000))
        #expect(outcome.derived.deletedActivities == 41 && outcome.derived.deletedMemories == 1)
        #expect(try await fixture.cleaner.scrubDeleted() == 42)
        let files = try fixture.rawBytes()
        #expect(Self.found(Self.activityTraces, in: files) == [])
        let refs = try await fixture.refs()
        #expect(!refs.contains("a:" + fixture.activity) && !refs.contains("m:" + fixture.dependent))
        // 不在时间段里、与它无关的内容保留。
        #expect(refs.contains("m:" + fixture.memory) && refs.filter { $0.hasPrefix("a:") }.count == 1)
        try await expectKeptIntact(fixture)
    }

    /// 对照：不做清理、只靠助手下一次同步把行删掉（修复之前的行为）时，同样的扫描确实能查出残留。
    @Test func withoutScrubbingTheScanFindsResidue() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        #expect(try await fixture.database.deleteMemory(id: fixture.memory, by: .user))
        // 删除之后没有用过助手：整条记录原样留在索引里。
        #expect(Self.found(Self.memoryTraces, in: try fixture.rawBytes()).contains { $0.hasSuffix(": text") })
        // 用了助手：同步删掉了行，但文件里还有原文、分词与向量。
        #expect(try await fixture.source.sync(force: true).removed == 1)
        #expect(try await !fixture.refs().contains("m:" + fixture.memory))
        let residue = Self.found(Self.memoryTraces, in: try fixture.rawBytes())
        for label in ["text", "terms", "vector"] { #expect(residue.contains { $0.hasSuffix(": " + label) }, "\(residue)") }
        // 清理之后消失。
        #expect(try await fixture.cleaner.scrubDeleted() == 0)
        #expect(Self.found(Self.memoryTraces, in: try fixture.rawBytes()) == [])
    }

    // MARK: - 启动时的清理

    /// 删除之后没有清理索引（上一次运行里发生的删除、到期清理）：下次启动时清掉，文件里没有残留。
    @Test func cleanupAtLaunchRemovesWhatTheDatabaseNoLongerHas() async throws {
        let directory: URL
        let database: AmaiDatabase
        let ids: (memory: String, activity: String, dependent: String, kept: String)
        do {
            // 上一次运行：建好索引，主数据库里删了数据，然后退出（索引的连接随之关闭）。
            let fixture = try await Fixture(fillers: 120)
            directory = fixture.directory
            database = fixture.database
            ids = (fixture.memory, fixture.activity, fixture.dependent, fixture.kept)
            #expect(try await database.deleteMemory(id: fixture.memory, by: .user))
            _ = try await database.erase(from: Self.at(0), to: Self.at(1439), now: Self.at(5000))
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(Self.found(Self.memoryTraces + Self.activityTraces, in: try Self.rawBytes(in: directory)).isEmpty == false)

        // 这一次启动：没有助手的任何对象，只有清理。
        let indexDatabase = try MemoryIndexDatabase(path: Fixture.indexPath(in: directory))
        let index = MemoryIndex(root: directory, database: indexDatabase, timeZone: Self.utc)
        #expect(try await RecallIndexCleaner(database: database, index: index).scrubDeleted(compactingFile: true) == 123)

        let refs = try await indexDatabase.writer.read { Set(try String.fetchAll($0, sql: "SELECT ref FROM chunk WHERE ref IS NOT NULL")) }
        #expect(!refs.contains("m:" + ids.memory) && !refs.contains("a:" + ids.activity) && !refs.contains("m:" + ids.dependent))
        #expect(refs.contains("m:" + ids.kept) && refs.count == 2)
        let files = try Self.rawBytes(in: directory)
        #expect(Self.found(Self.memoryTraces + Self.activityTraces, in: files) == [])
        // 重写过文件：没有空闲页，-wal 是空的。
        #expect(try await indexDatabase.writer.read { try Int.fetchOne($0, sql: "PRAGMA freelist_count") } == 0)
        #expect(files["assistant-recall.sqlite-wal"]?.isEmpty == true)
        #expect(try await indexDatabase.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM embedding") } == 2)
    }

    @Test func everyIndexConnectionUsesSecureDelete() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        #expect(try await fixture.indexDatabase.writer.read { try Int.fetchOne($0, sql: "PRAGMA secure_delete") } == 1)
        #expect(try await fixture.indexDatabase.writer.write { try Int.fetchOne($0, sql: "PRAGMA secure_delete") } == 1)
        #expect(try await MemoryIndexDatabase.inMemory().writer.read { try Int.fetchOne($0, sql: "PRAGMA secure_delete") } == 1)
    }

    // MARK: - 助手没有启用

    /// 清理不依赖助手：授权全部收回、没有任何记忆来源对象时，删除之后索引照样清掉。
    @Test func cleanupDoesNotNeedTheAssistant() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        try await fixture.database.syncAssistantGrants(AssistantAccess([:]))
        #expect(try await fixture.database.deleteMemory(id: fixture.memory, by: .user))
        #expect(try await fixture.database.deleteMemory(id: fixture.dependent, by: .user))
        #expect(try await fixture.database.deleteActivity(id: fixture.activity, by: .user))
        // 只用主数据库与索引构造，与 `Fixture.source` 无关。
        let cleaner = RecallIndexCleaner(database: fixture.database, index: fixture.index)
        #expect(try await cleaner.scrubDeleted() == 3)
        #expect(Self.found(Self.memoryTraces + Self.activityTraces, in: try fixture.rawBytes()) == [])
        // 只删不加：授权收回本身不是删除，没被删的记录留给下一次同步按授权处理。
        #expect(try await fixture.refs().contains("m:" + fixture.kept))
    }

    // MARK: - 检索结果

    static let queries = ["CloudKit 安卓", "Lumen 同步", "锻炼习惯", "评审", "体检"]

    private func results(_ source: DatabaseMemorySource) async throws -> [[RecallHit]] {
        var all: [[RecallHit]] = []
        for query in Self.queries { all.append(try await source.searchForRecall(query, limit: 10, now: Self.at(4000), days: nil)) }
        return all
    }

    /// 没有删除发生时，清理（含启动时重写文件的那种）前后，同一查询的结果（条目、顺序、得分）完全相同。
    @Test func scrubbingWithoutDeletionsLeavesSearchResultsUnchanged() async throws {
        let fixture = try await Fixture(embedder: DatabaseMemorySourceTests.Concepts(), fillers: 12)
        defer { fixture.cleanup() }
        let before = try await results(fixture.source)
        #expect(before.contains { !$0.isEmpty })
        let vectors = try await fixture.vectorCount()
        #expect(try await fixture.cleaner.scrubDeleted() == 0)
        #expect(try await results(fixture.source) == before)
        #expect(try await fixture.cleaner.scrubDeleted(compactingFile: true) == 0)
        #expect(try await results(fixture.source) == before)
        #expect(try await fixture.vectorCount() == vectors)
    }

    /// 删除之后：被删的内容检索不到；其余结果与"只靠现有的同步删掉这一行"的另一份索引完全相同——清理没有改变检索。
    @Test func afterDeletionSearchMatchesThePlainSync() async throws {
        // 两份索引里块的写入顺序不同，得分完全相同的条目之间先后不定（与清理无关）：记录少于返回上限，
        // 比较时按标识排序——每个查询命中哪些记录、各自的得分与内容必须完全相同。
        func canonical(_ lists: [[RecallHit]]) -> [[RecallHit]] { lists.map { $0.sorted { ($0.id ?? "") < ($1.id ?? "") } } }
        let fixture = try await Fixture(embedder: DatabaseMemorySourceTests.Concepts())
        defer { fixture.cleanup() }
        // 同一个主数据库上的第二份索引，只走现有的同步。
        let plainDirectory = fixture.directory.appendingPathComponent("plain")
        let plain = DatabaseMemorySource(
            database: fixture.database, categories: Set(MemoryCategory.allCases),
            index: MemoryIndex(root: plainDirectory, database: try MemoryIndexDatabase(path: Fixture.indexPath(in: plainDirectory)), timeZone: Self.utc),
            embedder: DatabaseMemorySourceTests.Concepts(), timeZone: Self.utc
        )
        try await plain.sync(force: true)
        #expect(try await plain.embedPending() > 0)
        let before = try await results(fixture.source)
        #expect(before.joined().contains { $0.id == fixture.memory })
        #expect(canonical(try await results(plain)) == canonical(before))

        #expect(try await fixture.database.deleteMemory(id: fixture.memory, by: .user))
        #expect(try await fixture.cleaner.scrubDeleted() == 1)
        try await plain.sync(force: true)

        let after = try await results(fixture.source)
        #expect(!after.joined().contains { $0.id == fixture.memory || $0.content.contains(Self.memoryCanary) })
        #expect(after.contains { !$0.isEmpty })
        #expect(canonical(after) == canonical(try await results(plain)))
    }

    /// 逐条删除、每次都清理：全文索引里不留被删的词。只压实（`optimize`）全文索引时，这种情况下删除标记连同词会留在段里。
    @Test func repeatedSingleDeletionsLeaveNoIndexTerms() async throws {
        let fixture = try await Fixture(fillers: 60)
        defer { fixture.cleanup() }
        var query = ActivityQuery()
        query.day = Self.day
        query.limit = 500
        let victims = try await fixture.database.searchActivities(query, as: .owner).map(\.id)
        #expect(victims.count == 61)
        #expect(try await fixture.database.deleteMemory(id: fixture.dependent, by: .user))
        for id in victims {
            #expect(try await fixture.database.deleteActivity(id: id, by: .user))
            try await fixture.cleaner.scrubDeleted()
        }
        #expect(Self.found(Self.activityTraces, in: try fixture.rawBytes()) == [])
        try await expectKeptIntact(fixture)
    }

    // MARK: - 并发

    /// 读记录期间发生了删除清理的同步，不能把旧的读取结果写回索引。
    @Test func aSyncReadBeforeTheCleanupDoesNotWriteDeletedRecordsBack() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let stale = MemoryIndex.IndexedRecord(ref: "m:" + fixture.memory, file: "work.md", heading: "Lumen", content: "- 体检结论 \(Self.memoryCanary)")
        let generation = await fixture.index.removalGeneration
        #expect(try await fixture.database.deleteMemory(id: fixture.memory, by: .user))
        try await fixture.cleaner.scrubDeleted()
        #expect(try await fixture.index.syncRecords([stale], readAt: generation) == nil)
        #expect(try await !fixture.refs().contains("m:" + fixture.memory))
        // 清理之后重新读取的同步照常进行，也不会把已删除的带回来。
        try await fixture.source.sync(force: true)
        #expect(try await !fixture.refs().contains("m:" + fixture.memory))
        #expect(try await fixture.refs().contains("m:" + fixture.kept))
    }

    /// 助手正在检索、补算向量时发生删除与清理：不崩溃、不死锁，结束时索引与主数据库一致。
    @Test(.timeLimit(.minutes(2))) func deletionWhileSearchingNeitherCrashesNorDeadlocks() async throws {
        let fixture = try await Fixture(embedder: DatabaseMemorySourceTests.Concepts(), fillers: 60)
        defer { fixture.cleanup() }
        var query = ActivityQuery()
        query.day = Self.day
        query.limit = 500
        let victims = try await fixture.database.searchActivities(query, as: .owner).map(\.id)
        #expect(victims.count == 61)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for worker in 0..<4 {
                group.addTask {
                    for round in 0..<25 {
                        _ = try await fixture.source.searchForRecall(
                            worker % 2 == 0 ? "CloudKit 安卓" : "校对 誊写", limit: 10, now: Self.at(4000 + Double(round)), days: nil
                        )
                        if round % 5 == 0 { try await fixture.source.sync(force: true) }
                    }
                }
            }
            group.addTask {
                for _ in 0..<10 { _ = try await fixture.source.embedPending() }
            }
            group.addTask {
                for id in victims {
                    _ = try await fixture.database.deleteActivity(id: id, by: .user)
                    try await fixture.cleaner.scrubDeleted()
                }
            }
            try await group.waitForAll()
        }
        try await fixture.cleaner.scrubDeleted()
        let refs = try await fixture.refs()
        #expect(refs.isDisjoint(with: Set(victims.map { "a:" + $0 })))
        // 剩下的活动只有另一天的那一条，文件里没有被删活动的原文与分词。
        #expect(refs.filter { $0.hasPrefix("a:") }.count == 1)
        #expect(try await fixture.database.deleteMemory(id: fixture.dependent, by: .user))
        try await fixture.cleaner.scrubDeleted()
        let residue = Self.found(Self.activityTraces, in: try fixture.rawBytes())
        let sizes = try fixture.rawBytes().mapValues(\.count)
        #expect(residue == [], "\(residue) \(sizes)")
    }
}
