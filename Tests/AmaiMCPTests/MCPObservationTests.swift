import AmaiCore
import AmaiStore
import Foundation
import MCP
import Testing
@testable import AmaiMCP

/// 对外 MCP 的感知数据工具：访问由主数据库按客户端（外部主体）强制，逐内容块过滤。
@Suite("MCP observations", .serialized)
struct MCPObservationTests {
    struct Fixture {
        let dir: URL
        let config: URL
        let store: URL

        init(enabled: Bool = true) async throws {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("amai-mcp-obs-\(UUID().uuidString)", isDirectory: true)
            config = dir.appendingPathComponent("config.json")
            store = dir.appendingPathComponent("store", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["memory": ["root": dir.appendingPathComponent("memory").path], "mcp": ["enabled": enabled]]).write(to: config)
        }

        /// 一条感知数据：四行，等级分别是 L0、L1、L2、未分类；窗口标题是 L2。
        func seed() async throws -> AmaiDatabase {
            let database = try AmaiDatabase(directory: store)
            func verdict(_ level: PrivacyLevel?) -> PrivacyVerdict { PrivacyVerdict(level: level, basis: .auto(version: "test")) }
            let lines: [(String, PrivacyLevel?)] = [
                ("公开的发布说明 release", .shareable), ("我的项目笔记 project", .personal), ("工资条明细 salary", .sensitive), ("来历不明的一行 unknown", nil),
            ]
            _ = try await database.write(CaptureWrite(
                id: "c1", wallTime: Date(timeIntervalSince1970: 1_792_378_800), monoTime: 1, triggerKind: "click", origin: "test",
                observations: [ObservationWrite(
                    id: "obs-1", scope: "display",
                    context: ContextWrite(appName: "Safari", bundleId: "com.apple.Safari", windowTitle: "私人页面", appPrivacy: verdict(.personal), titlePrivacy: verdict(.sensitive), cloudCheck: "test"),
                    blocks: lines.map { BlockWrite(text: $0.0, privacy: verdict($0.1), cloudCheck: "test") }, ocrState: "fresh", redactionVersion: 1
                )]
            ))
            return database
        }

        func cleanup() { try? FileManager.default.removeItem(at: dir) }
    }

    private func connect(_ f: Fixture, client name: String = "claude-desktop", withStore: Bool = true) async throws -> Client {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let amai = AmaiMCPServer(configURL: f.config, storeDirectory: withStore ? f.store : nil, client: name)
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

    @Test("a client without a grant is refused, and told why")
    func refusedWithoutGrant() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        _ = try await f.seed()
        let client = try await connect(f)
        let result = try await client.callTool(name: "search_observations", arguments: [:])
        #expect(result.isError == true)
        #expect(text(result.content).contains("has not been granted"))
        #expect(!text(result.content).contains("release"))
        let detail = try await client.callTool(name: "get_observation", arguments: ["id": "obs-1"])
        #expect(detail.isError == true)
    }

    @Test("a granted client sees only the blocks within its ceiling")
    func filteredByGrant() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let database = try await f.seed()
        try await database.setGrant(principal: .external("mcp:claude-desktop"), scope: .observation, maxLevel: .personal)
        let client = try await connect(f)

        let search = try await client.callTool(name: "search_observations", arguments: ["query": "project"])
        #expect(search.isError != true)
        let found = text(search.content)
        #expect(found.contains("obs-1") && found.contains("\"partial\" : true"))
        let detail = text(try await client.callTool(name: "get_observation", arguments: ["id": "obs-1"]).content)
        #expect(detail.contains("release") && detail.contains("project"))
        for hidden in ["salary", "工资条", "unknown", "来历不明", "私人页面"] {
            #expect(!found.contains(hidden), "\(hidden) leaked through search")
            #expect(!detail.contains(hidden), "\(hidden) leaked through get_observation")
        }
        // 只命中看不到的块：搜不到。
        let none = text(try await client.callTool(name: "search_observations", arguments: ["query": "salary"]).content)
        #expect(!none.contains("obs-1"))
        // 授权是按客户端的：另一个客户端仍被拒绝。
        let other = try await connect(f, client: "another-agent")
        #expect(try await other.callTool(name: "search_observations", arguments: [:]).isError == true)
    }

    @Test("the master switch and a missing store both fail closed")
    func failClosed() async throws {
        let off = try await Fixture(enabled: false)
        defer { off.cleanup() }
        let database = try await off.seed()
        try await database.setGrant(principal: .external("mcp:claude-desktop"), scope: .observation, maxLevel: .personal)
        let disabled = try await connect(off).callTool(name: "search_observations", arguments: [:])
        #expect(disabled.isError == true)
        #expect(text(disabled.content).contains("turned off"))

        let on = try await Fixture()
        defer { on.cleanup() }
        // 数据库还不存在：不替应用创建。
        let missing = try await connect(on).callTool(name: "search_observations", arguments: [:])
        #expect(missing.isError == true)
        #expect(!FileManager.default.fileExists(atPath: on.store.path))
        let noStore = try await connect(on, withStore: false).callTool(name: "get_observation", arguments: ["id": "x"])
        #expect(noStore.isError == true)
    }

    @Test("bad arguments are tool errors")
    func badArguments() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let database = try await f.seed()
        try await database.setGrant(principal: .external("mcp:claude-desktop"), scope: .observation, maxLevel: .personal)
        let client = try await connect(f)
        #expect(try await client.callTool(name: "search_observations", arguments: ["from": "上周"]).isError == true)
        #expect(try await client.callTool(name: "get_observation", arguments: [:]).isError == true)
        #expect(try await client.callTool(name: "get_observation", arguments: ["id": "nope"]).isError == true)
        let ranged = try await client.callTool(name: "search_observations", arguments: ["from": "2026-10-19T00:00:00Z", "to": "2026-10-20T00:00:00Z", "limit": 1e300])
        #expect(ranged.isError != true)
    }
}
