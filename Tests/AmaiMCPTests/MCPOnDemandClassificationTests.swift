import AmaiCore
import AmaiPrivacy
import AmaiStore
import Foundation
import MCP
import Testing
@testable import AmaiMCP

/// 下游 Agent 读到未分类的感知数据时：先用 Memory 层的模型分类、写回，再按权限交付；分类不了的不交付（ADR-0015 第三次调整）。
@Suite("MCP on-demand classification", .serialized)
struct MCPOnDemandClassificationTests {
    final class Fake: PrivacyClassifying, @unchecked Sendable {
        let identifier = "fake-cloud"
        let level: PrivacyLevel?
        init(level: PrivacyLevel?) { self.level = level }
        func classify(_ batch: PrivacyClassificationBatch) async throws -> PrivacyClassificationResult {
            guard let level else { throw PrivacyClassificationError.timedOut }
            return PrivacyClassificationResult(levels: Dictionary(uniqueKeysWithValues: batch.targets.map { ($0, level) }))
        }
    }

    private func connect(_ f: MCPObservationTests.Fixture, classifier: PrivacyClassifying, principal: String? = "fake-cloud") async throws -> Client {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let amai = AmaiMCPServer(configURL: f.config, storeDirectory: f.store, client: "claude-desktop") {
            .available(.init(classifier: classifier, principalName: principal))
        }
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

    @Test("an unclassified line is classified on demand and then delivered within the grant")
    func classifiedThenDelivered() async throws {
        let f = try await MCPObservationTests.Fixture()
        defer { f.cleanup() }
        let database = try await f.seed()
        try await database.setGrant(principal: .external("mcp:claude-desktop"), scope: .observation, maxLevel: .personal)
        try await database.authorizeCloudEngine("fake-cloud")
        let client = try await connect(f, classifier: Fake(level: .personal))
        let detail = text(try await client.callTool(name: "get_observation", arguments: ["id": "obs-1"]).content)
        #expect(detail.contains("unknown"))
        #expect(!detail.contains("salary"))
        let stats = try await database.privacyClassificationStats(since: .distantPast)
        #expect(stats.groups.first?.trigger == "downstream")
    }

    @Test("a failed classification is never delivered")
    func failedIsWithheld() async throws {
        let f = try await MCPObservationTests.Fixture()
        defer { f.cleanup() }
        let database = try await f.seed()
        try await database.setGrant(principal: .external("mcp:claude-desktop"), scope: .observation, maxLevel: .personal)
        try await database.authorizeCloudEngine("fake-cloud")
        let client = try await connect(f, classifier: Fake(level: nil))
        let detail = text(try await client.callTool(name: "get_observation", arguments: ["id": "obs-1"]).content)
        #expect(!detail.contains("unknown"))
        let search = text(try await client.callTool(name: "search_observations", arguments: ["query": "unknown"]).content)
        #expect(!search.contains("unknown"))
    }

    @Test("without the user's authorization of the cloud model nothing is sent and nothing extra is delivered")
    func unauthorizedIsWithheld() async throws {
        let f = try await MCPObservationTests.Fixture()
        defer { f.cleanup() }
        let database = try await f.seed()
        try await database.setGrant(principal: .external("mcp:claude-desktop"), scope: .observation, maxLevel: .personal)
        let client = try await connect(f, classifier: Fake(level: .shareable))
        let detail = text(try await client.callTool(name: "get_observation", arguments: ["id": "obs-1"]).content)
        #expect(!detail.contains("unknown"))
    }

    @Test("a classified line above the client's ceiling stays hidden")
    func classifiedAboveCeiling() async throws {
        let f = try await MCPObservationTests.Fixture()
        defer { f.cleanup() }
        let database = try await f.seed()
        try await database.setGrant(principal: .external("mcp:claude-desktop"), scope: .observation, maxLevel: .personal)
        try await database.authorizeCloudEngine("fake-cloud")
        let client = try await connect(f, classifier: Fake(level: .sensitive))
        let search = text(try await client.callTool(name: "search_observations", arguments: ["query": "unknown"]).content)
        #expect(!search.contains("unknown"))
    }
}
