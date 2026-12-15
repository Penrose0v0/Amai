import Foundation
import MCP
import Testing
@testable import AmaiMCP

/// 同一个 amai-mcp 进程上的多个逻辑会话（OpenAI Secure MCP Tunnel 的共享 stdio 子进程）：
/// 每次发现都会在同一个进程上发 `server/discover` 与 `initialize`（见 AmaiMCPServer+Sessions.swift）。
@Suite("MCP sessions on a shared process", .serialized)
struct MCPSharedSessionTests {
    private func connect(_ f: AmaiMCPServerTests.Fixture) async throws -> Client {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let amai = AmaiMCPServer(configURL: f.config)
        let server = await amai.makeServer()
        await amai.register(on: server)
        try await AmaiMCPServer.start(server, transport: serverTransport)
        let client = Client(name: "amai-tests", version: "1")
        _ = try await client.connect(transport: clientTransport)
        return client
    }

    private func initialize(_ client: Client, version: String, name: String) async throws -> Initialize.Result {
        try await client.send(Initialize.request(.init(
            protocolVersion: version, capabilities: .init(), clientInfo: .init(name: name, version: "1")
        ))).value
    }

    @Test("a repeated initialize on the same process starts a new logical session instead of failing")
    func repeatedInitialize() async throws {
        let f = try AmaiMCPServerTests.Fixture(enabled: true)
        defer { f.cleanup() }
        let client = try await connect(f) // 第一次握手（SDK 客户端的 connect）
        for (version, expected) in [("2025-11-25", "2025-11-25"), ("2025-06-18", "2025-06-18"), ("2026-07-28", "2025-11-25"), ("1999-01-01", "2025-11-25")] {
            let result = try await initialize(client, version: version, name: "tunnel-session")
            #expect(result.protocolVersion == expected)
            #expect(result.serverInfo.name == "amai" && result.serverInfo.title == "Amai Memory")
            #expect(result.capabilities.tools?.listChanged == false)
            #expect(result.instructions?.contains("Read-only access") == true)
            // 每次握手之后照常工作。
            #expect(try await client.listTools().tools.count == 5)
        }
    }

    @Test("server/discover answers with the versions this process supports, so 2026 clients fall back to initialize")
    func serverDiscover() async throws {
        let f = try AmaiMCPServerTests.Fixture(enabled: true)
        defer { f.cleanup() }
        let client = try await connect(f)
        let result = try await client.send(ServerDiscover.request(.init(_meta: [
            "io.modelcontextprotocol/protocolVersion": .string("2026-07-28"),
            "io.modelcontextprotocol/clientCapabilities": .object([:]),
        ]))).value
        #expect(result.supportedVersions == ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"])
        #expect(!result.supportedVersions.contains("2026-07-28"))
        #expect(result.capabilities.tools?.listChanged == false)
        #expect(result.instructions?.contains("Read-only access") == true)
        #expect(result._meta?["io.modelcontextprotocol/serverInfo"]?.objectValue?["name"] == .string("amai"))
        // 发现之后的握手与调用照常。
        _ = try await initialize(client, version: "2025-11-25", name: "after-discover")
        #expect(try await client.listTools().tools.count == 5)
    }

    @Test("a repeated initialize does not reopen a server the user turned off")
    func handshakeDoesNotBypassTheSwitch() async throws {
        let f = try AmaiMCPServerTests.Fixture(enabled: false)
        defer { f.cleanup() }
        let client = try await connect(f)
        _ = try await initialize(client, version: "2025-11-25", name: "tunnel-session")
        let result = try await client.callTool(name: "get_memory", arguments: ["category": "work"])
        #expect(result.isError == true)
    }

    @Test("the wire form of server/discover is what the tunnel's observer accepts")
    func discoverWireForm() throws {
        let data = try JSONEncoder().encode(AmaiMCPServer.discoverResult)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        // tunnel-client v0.0.23 parseObservedServerDiscover：supportedVersions 非空、每个都是日期、capabilities 是对象、
        // resultType 要么没有要么是 "complete"。
        let versions = try #require(object["supportedVersions"] as? [String])
        #expect(!versions.isEmpty && versions.allSatisfy { $0.count == 10 && $0.split(separator: "-").count == 3 })
        #expect(object["capabilities"] is [String: Any])
        #expect(object["resultType"] == nil)
    }
}
