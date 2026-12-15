import AmaiCore
import AmaiStore
import Foundation
import MCP
import Testing
@testable import AmaiMCP

/// 对外 MCP 以主数据库为来源时的记忆与活动工具：权限由主数据库按客户端强制，逐条按隐私等级过滤。
/// 全部是合成数据。
@Suite("MCP memory from the main database", .serialized)
struct MCPDatabaseMemoryTests {
    static let day = "2026-10-19"
    static let principal = AccessPrincipal.external("mcp:claude-desktop")

    /// 缺省的来源跟随记忆的真相：正式切换之前读 Markdown，之后读主数据库；没有数据库时读 Markdown。
    @Test func theDefaultSourceFollowsTheMemoryTruth() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amai-mcp-truth-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(MCPMemorySource.following(store: directory) == .markdown)
        #expect(MCPMemorySource.following(store: nil) == .markdown)
        let database = try AmaiDatabase(directory: directory)
        #expect(MCPMemorySource.following(store: directory) == .markdown)
        try await database.markMemoryTruthDatabase(at: Date())
        #expect(MCPMemorySource.following(store: directory) == .database)
    }

    struct Seeded {
        let database: AmaiDatabase
        let planning: String
        let salaryActivity: String
        let projectMemory: String
        let secretMemory: String
    }

    struct Fixture {
        let dir: URL
        let config: URL
        let store: URL

        init(enabled: Bool = true) throws {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("amai-mcp-db-\(UUID().uuidString)", isDirectory: true)
            config = dir.appendingPathComponent("config.json")
            store = dir.appendingPathComponent("store", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            // 配置里故意开放全部分区：以主数据库为来源时它不起作用，权限只看授权表。
            try JSONSerialization.data(withJSONObject: [
                "memory": ["root": dir.appendingPathComponent("memory").path],
                "mcp": ["enabled": enabled, "categories": ["general", "work", "goals", "health", "finance", "daily"]],
            ]).write(to: config)
        }

        func cleanup() { try? FileManager.default.removeItem(at: dir) }

        /// - 感知数据 obs-1（L1）。
        /// - 活动：planning（L1，证据是 obs-1）、salary（L2）、unsorted（未分类），都在同一天。
        /// - 记忆：work 里的 project（L1，证据是 planning）与 negotiation（L2）；health 的 sleep（L2）；
        ///   general 的 mystery（未分类）与 vault（L4，用户设定）。
        /// - 笔记：work 的手写笔记（L1）、当天的手写笔记（L1）与一条未分类的当天笔记。
        func seed() async throws -> Seeded {
            let database = try AmaiDatabase(directory: store)
            func fixed(_ level: PrivacyLevel) -> DerivedPrivacy { .fixed(PrivacyVerdict(level: level, basis: .rule("migration"))) }
            let base = Date(timeIntervalSince1970: 1_792_378_800)
            _ = try await database.write(CaptureWrite(
                id: "c1", wallTime: base, monoTime: 1, triggerKind: "click", origin: "test",
                observations: [ObservationWrite(
                    id: "obs-1", scope: "display",
                    context: ContextWrite(
                        appName: "Xcode", bundleId: "com.apple.dt.Xcode", windowTitle: "plan.md",
                        appPrivacy: PrivacyVerdict(level: .personal, basis: .auto(version: "test")),
                        titlePrivacy: PrivacyVerdict(level: .personal, basis: .auto(version: "test")), cloudCheck: "test"
                    ),
                    blocks: [BlockWrite(text: "refactor plan draft", privacy: PrivacyVerdict(level: .personal, basis: .auto(version: "test")), cloudCheck: "test")],
                    ocrState: "fresh", redactionVersion: 1
                )]
            ))
            let system = WriteAuthor.system("legacy:extraction")
            func activity(_ offset: TimeInterval, _ title: String, _ summary: String, _ confidence: Double, _ privacy: DerivedPrivacy, links: [LinkWrite] = []) async throws -> String {
                let outcome = try await database.upsertActivity(
                    ActivityWrite(
                        day: MCPDatabaseMemoryTests.day, start: base.addingTimeInterval(offset), end: base.addingTimeInterval(offset + 1500),
                        title: title, summary: summary, category: "work", confidence: confidence, privacy: privacy
                    ),
                    links: links, by: system
                )
                guard case .created(let id) = outcome else { throw CancellationError() }
                return id
            }
            let planning = try await activity(0, "Refactor planning", "Drafted the storage project plan", 0.9, fixed(.personal), links: [LinkWrite(.observation("obs-1"))])
            let salary = try await activity(3600, "Payroll review", "Checked the salary statement", 0.3, fixed(.sensitive))
            _ = try await activity(7200, "Unsorted browsing", "Something unclassified project", 0.8, .inherited(floor: .none))

            func memory(_ category: String, _ section: String?, _ text: String, _ privacy: DerivedPrivacy, by author: WriteAuthor = .importer, links: [LinkWrite] = []) async throws -> String {
                try await database.createMemory(
                    MemoryWrite(category: category, section: section, text: text, sourceDays: [MCPDatabaseMemoryTests.day], privacy: privacy),
                    links: links, by: author
                ).id
            }
            let project = try await memory("work", "Projects", "The Amai project stores observations in SQLite", fixed(.personal), links: [LinkWrite(.activity(planning))])
            _ = try await memory("work", "Compensation", "Preparing a salary negotiation", fixed(.sensitive))
            _ = try await memory("health", "Sleep", "Sleeps about seven hours", fixed(.sensitive))
            _ = try await memory("general", nil, "A mystery project fact nobody classified", .inherited(floor: .none))
            let vault = try await memory(
                "general", nil, "The vault project passphrase hint", .fixed(PrivacyVerdict(level: .cloudProhibited, basis: .user)), by: .user
            )

            let personal = PrivacyVerdict(level: PrivacyLevel.personal, basis: .rule("migration"))
            _ = try await database.createNote(scope: .category("work"), body: "Handwritten: ask about the roadmap", privacy: personal, by: .importer)
            _ = try await database.createNote(scope: .day(MCPDatabaseMemoryTests.day), body: "Handwritten: long day", privacy: personal, by: .importer)
            _ = try await database.createNote(scope: .day(MCPDatabaseMemoryTests.day), body: "Unlabelled day scribble", by: .importer)
            return Seeded(database: database, planning: planning, salaryActivity: salary, projectMemory: project, secretMemory: vault)
        }
    }

    private func connect(_ f: Fixture, client name: String = "claude-desktop", source: MCPMemorySource = .database, withStore: Bool = true) async throws -> Client {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let amai = AmaiMCPServer(configURL: f.config, storeDirectory: withStore ? f.store : nil, client: name, memorySource: source)
        let server = await amai.makeServer()
        await amai.register(on: server)
        try await AmaiMCPServer.start(server, transport: serverTransport)
        let client = Client(name: "amai-tests", version: "1")
        _ = try await client.connect(transport: clientTransport)
        return client
    }

    private func text(_ content: [Tool.Content]) -> String {
        content.compactMap { if case .text(let t, _, _) = $0 { t } else { nil } }.joined()
    }

    private func call(_ client: Client, _ name: String, _ arguments: [String: Value]) async throws -> (error: Bool, text: String) {
        let result = try await client.callTool(name: name, arguments: arguments)
        return (result.isError == true, text(result.content))
    }

    /// 任何授权下都不该出现的内容：未分类的、L4 的。
    static let neverVisible = ["mystery", "vault", "passphrase", "Unsorted browsing", "unclassified", "scribble"]

    @Test("without a grant every memory tool refuses, whatever config.json says")
    func refusedWithoutGrant() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let seeded = try await f.seed()
        let client = try await connect(f)
        let calls: [(String, [String: Value])] = [
            ("search_memory", ["query": "project salary sleep"]),
            ("get_timeline", ["date": .string(Self.day)]),
            ("get_memory", ["category": "work"]),
            ("get_evidence", ["kind": "memory", "id": .string(seeded.projectMemory)]),
            ("get_evidence", ["kind": "activity", "id": .string(seeded.planning)]),
        ]
        for (name, arguments) in calls {
            let result = try await call(client, name, arguments)
            #expect(result.error, "\(name) answered without a grant")
            #expect(result.text.contains("has not been granted"), "\(name): \(result.text)")
            for word in ["SQLite", "salary", "Sleeps", "Refactor", "Handwritten"] + Self.neverVisible {
                #expect(!result.text.contains(word), "\(name) leaked \(word)")
            }
        }
    }

    @Test("a grant on one category opens that category up to its ceiling, and nothing else")
    func oneCategory() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let seeded = try await f.seed()
        try await seeded.database.setGrant(principal: Self.principal, scope: .memory("work"), maxLevel: .personal)
        let client = try await connect(f)

        let search = try await call(client, "search_memory", ["query": "project salary sleep mystery vault"])
        #expect(!search.error)
        #expect(search.text.contains("SQLite") && search.text.contains(seeded.projectMemory))
        #expect(search.text.contains("\"kind\" : \"memory\"") && !search.text.contains("\"kind\" : \"activity\""))
        for hidden in ["salary", "Sleeps", "Refactor planning", "Payroll"] + Self.neverVisible {
            #expect(!search.text.contains(hidden), "search leaked \(hidden)")
        }

        let work = try await call(client, "get_memory", ["category": "work"])
        #expect(!work.error)
        #expect(work.text.contains("Projects") && work.text.contains("SQLite") && work.text.contains("Handwritten: ask about the roadmap"))
        #expect(work.text.contains(Self.day))
        #expect(!work.text.contains("salary") && !work.text.contains("Compensation"))

        for (name, arguments) in [
            ("get_memory", ["category": "health"]), ("get_memory", ["category": "general"]), ("get_timeline", ["date": .string(Self.day)]),
        ] as [(String, [String: Value])] {
            let refused = try await call(client, name, arguments)
            #expect(refused.error && refused.text.contains("has not been granted"), "\(name) \(arguments): \(refused.text)")
        }
        // 授权按客户端记：另一个客户端仍然什么都读不到。
        let other = try await connect(f, client: "another-agent")
        #expect(try await call(other, "get_memory", ["category": "work"]).error)
    }

    @Test("a repeated initialize keeps the identity the process was started with")
    func repeatedInitializeKeepsTheClient() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let seeded = try await f.seed()
        // 只有 claude-desktop 有授权。another-agent 的进程里再握手多少次（客户端信息写成什么）都换不成 claude-desktop。
        try await seeded.database.setGrant(principal: Self.principal, scope: .memory("work"), maxLevel: .personal)
        let other = try await connect(f, client: "another-agent")
        for name in ["claude-desktop", "mcp:claude-desktop", "owner"] {
            _ = try await other.send(Initialize.request(.init(
                protocolVersion: "2025-11-25", capabilities: .init(), clientInfo: .init(name: name, version: "1")
            ))).value
            #expect(try await call(other, "get_memory", ["category": "work"]).error, "\(name)")
        }
        // 有授权的客户端重复握手之后仍然按自己的授权读取。
        let granted = try await connect(f)
        _ = try await granted.send(Initialize.request(.init(
            protocolVersion: "2025-11-25", capabilities: .init(), clientInfo: .init(name: "another-agent", version: "1")
        ))).value
        let work = try await call(granted, "get_memory", ["category": "work"])
        #expect(!work.error && work.text.contains("SQLite"))
    }

    @Test("the timeline lists granted activities in order, with notes, and hides what is above the ceiling")
    func timeline() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let seeded = try await f.seed()
        try await seeded.database.setGrant(principal: Self.principal, scope: .activity, maxLevel: .personal)
        let client = try await connect(f)

        let first = try await call(client, "get_timeline", ["date": .string(Self.day)])
        #expect(!first.error)
        #expect(first.text.contains("Refactor planning") && first.text.contains(seeded.planning))
        #expect(first.text.contains("\"exists\" : true") && first.text.contains("Handwritten: long day"))
        #expect(first.text.contains("\"lowConfidence\" : false"))
        #expect(first.text.range(of: #""start" : "\d\d:\d\d""#, options: .regularExpression) != nil)
        for hidden in ["Payroll", "salary"] + Self.neverVisible {
            #expect(!first.text.contains(hidden), "timeline leaked \(hidden)")
        }

        // 提高上限（需要额外确认）之后，L2 的活动出现，排在更早的活动之后，并标出低置信。
        try await seeded.database.setGrant(principal: Self.principal, scope: .activity, maxLevel: .sensitive, sensitiveConfirmed: true)
        let raised = try await call(client, "get_timeline", ["date": .string(Self.day)])
        let planning = try #require(raised.text.range(of: "Refactor planning"))
        let payroll = try #require(raised.text.range(of: "Payroll review"))
        #expect(planning.lowerBound < payroll.lowerBound)
        #expect(raised.text.contains("\"lowConfidence\" : true"))
        for hidden in Self.neverVisible { #expect(!raised.text.contains(hidden), "timeline leaked \(hidden)") }

        // 没有任何记录的一天：不是错误。
        let empty = try await call(client, "get_timeline", ["date": "2026-01-02"])
        #expect(!empty.error && empty.text.contains("\"exists\" : false"))
        // 检索：有活动授权、没有任何记忆分区的授权时，只返回活动。
        let search = try await call(client, "search_memory", ["query": "project plan salary"])
        #expect(!search.error && search.text.contains("\"kind\" : \"activity\"") && !search.text.contains("\"kind\" : \"memory\""))
        #expect(search.text.contains("\"category\" : \"daily\""))
    }

    @Test("evidence is followed only as far as each scope is granted")
    func evidence() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let seeded = try await f.seed()
        try await seeded.database.setGrant(principal: Self.principal, scope: .memory("work"), maxLevel: .personal)
        let client = try await connect(f)

        // 记忆可读、活动没有授权：证据列表里没有那条活动。
        let memoryOnly = try await call(client, "get_evidence", ["kind": "memory", "id": .string(seeded.projectMemory)])
        #expect(!memoryOnly.error && !memoryOnly.text.contains(seeded.planning))
        #expect(try await call(client, "get_evidence", ["kind": "activity", "id": .string(seeded.planning)]).error)

        try await seeded.database.setGrant(principal: Self.principal, scope: .activity, maxLevel: .personal)
        let withActivity = try await call(client, "get_evidence", ["kind": "memory", "id": .string(seeded.projectMemory)])
        #expect(withActivity.text.contains(seeded.planning) && withActivity.text.contains("\"role\" : \"key\""))
        // 活动可读、感知数据没有授权：看不到它引用了哪条感知数据。
        let activityOnly = try await call(client, "get_evidence", ["kind": "activity", "id": .string(seeded.planning)])
        #expect(!activityOnly.error && !activityOnly.text.contains("obs-1"))

        try await seeded.database.setGrant(principal: Self.principal, scope: .observation, maxLevel: .personal)
        let full = try await call(client, "get_evidence", ["kind": "activity", "id": .string(seeded.planning)])
        #expect(full.text.contains("obs-1") && full.text.contains("\"kind\" : \"observation\""))

        // 看不到的条目与不存在的条目，回答相同。
        try await seeded.database.setGrant(principal: Self.principal, scope: .memory("general"), maxLevel: .sensitive, sensitiveConfirmed: true)
        let hidden = try await call(client, "get_evidence", ["kind": "memory", "id": .string(seeded.secretMemory)])
        let missing = try await call(client, "get_evidence", ["kind": "memory", "id": "no-such-memory"])
        #expect(hidden.error && missing.error && hidden.text == missing.text)
        // 即使整个分区开放到 L2，未分类与 L4 的记忆仍不可见。
        let general = try await call(client, "get_memory", ["category": "general"])
        #expect(!general.error)
        for word in Self.neverVisible { #expect(!general.text.contains(word), "general leaked \(word)") }
    }

    @Test("get_memory narrows to a topic and lists the available ones")
    func topics() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let seeded = try await f.seed()
        try await seeded.database.setGrant(principal: Self.principal, scope: .memory("work"), maxLevel: .sensitive, sensitiveConfirmed: true)
        let client = try await connect(f)
        let all = try await call(client, "get_memory", ["category": "work"])
        #expect(all.text.contains("SQLite") && all.text.contains("salary negotiation"))
        let narrowed = try await call(client, "get_memory", ["category": "work", "topic": "compensation"])
        #expect(!narrowed.error && narrowed.text.contains("salary negotiation") && !narrowed.text.contains("SQLite"))
        // 专题列表仍是完整的，供调用方改选。
        #expect(narrowed.text.contains("\"Projects\""))
        let nothing = try await call(client, "get_memory", ["category": "work", "topic": "no such topic"])
        #expect(!nothing.error && !nothing.text.contains("SQLite"))
    }

    @Test("get_evidence is offered only when memory comes from the database")
    func toolList() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let database = try await connect(f).listTools().tools.map(\.name)
        #expect(database.contains("get_evidence") && database.count == 6)
        let markdown = try await connect(f, source: .markdown)
        #expect(try await markdown.listTools().tools.map(\.name).contains("get_evidence") == false)
        let unknown = try await call(markdown, "get_evidence", ["kind": "memory", "id": "x"])
        #expect(unknown.error && unknown.text.contains("Unknown tool"))
    }

    @Test("the master switch, a missing store and bad arguments all fail closed")
    func failClosed() async throws {
        let off = try Fixture(enabled: false)
        defer { off.cleanup() }
        let seeded = try await off.seed()
        try await seeded.database.setGrant(principal: Self.principal, scope: .memory("work"), maxLevel: .personal)
        let disabled = try await call(try await connect(off), "get_memory", ["category": "work"])
        #expect(disabled.error && disabled.text.contains("turned off") && !disabled.text.contains("SQLite"))

        let missing = try Fixture()
        defer { missing.cleanup() }
        #expect(try await call(try await connect(missing), "search_memory", ["query": "project"]).error)
        #expect(!FileManager.default.fileExists(atPath: missing.store.path))
        #expect(try await call(try await connect(missing, withStore: false), "get_timeline", ["date": "today"]).error)

        let on = try Fixture()
        defer { on.cleanup() }
        let ready = try await on.seed()
        try await ready.database.setGrant(principal: Self.principal, scope: .memory("work"), maxLevel: .personal)
        try await ready.database.setGrant(principal: Self.principal, scope: .activity, maxLevel: .personal)
        let client = try await connect(on)
        let bad: [(String, [String: Value])] = [
            ("search_memory", [:]), ("search_memory", ["query": "   "]),
            ("get_timeline", [:]), ("get_timeline", ["date": "2026-13-40"]), ("get_timeline", ["date": "last week"]),
            ("get_memory", [:]), ("get_memory", ["category": "daily"]), ("get_memory", ["category": "../work"]),
            ("get_evidence", ["id": "x"]), ("get_evidence", ["kind": "note", "id": "x"]), ("get_evidence", ["kind": "memory"]),
            ("get_evidence", ["kind": "activity", "id": "not-a-uuid"]),
        ]
        for (name, arguments) in bad {
            #expect(try await call(client, name, arguments).error, "\(name) \(arguments) was accepted")
        }
        // 数字参数的边界值不让进程崩溃，也不放大返回量。
        let huge = try await call(client, "search_memory", ["query": "project", "limit": 1e300])
        #expect(!huge.error)
        // 只有符号的查询：没有可检索的词，返回空结果而不是全部。
        let symbols = try await call(client, "search_memory", ["query": "!!! ???"])
        #expect(!symbols.error && !symbols.text.contains("SQLite"))
    }

    @Test("dates resolve in the user's time zone and reject impossible days")
    func resolveDay() throws {
        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        // 2026-10-19T16:30:00Z：东京已经是 20 日。
        let now = Date(timeIntervalSince1970: 1_792_427_400)
        #expect(AmaiMCPServer.resolveDay("today", now: now, timeZone: tokyo) == "2026-10-20")
        #expect(AmaiMCPServer.resolveDay(" Yesterday ", now: now, timeZone: tokyo) == "2026-10-19")
        #expect(AmaiMCPServer.resolveDay("2026-02-28", now: now, timeZone: tokyo) == "2026-02-28")
        for bad in ["2026-02-30", "2026-13-01", "2026-1-5", "20261019", "", "tomorrow", "2026-10-19T00:00:00Z"] {
            #expect(AmaiMCPServer.resolveDay(bad, now: now, timeZone: tokyo) == nil, "\(bad) was accepted")
        }
    }
}
