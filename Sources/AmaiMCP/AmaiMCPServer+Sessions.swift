import Foundation
import MCP

// 一个 amai-mcp 进程里的多个逻辑会话。
//
// MCP 的 stdio 传输本来是"一个进程一次 initialize"。但有些客户端在同一个长期运行的子进程上开始多个逻辑会话：
// OpenAI 的 Secure MCP Tunnel（tunnel-client，`NewSharedConnectionTransport` / stdio 的共享连接）每次发现都在同一个
// 子进程上先发 `server/discover`，再发 `initialize`。MCP Swift SDK 0.12.1 的默认处理对第二次 `initialize` 回
// `-32600 Server is already initialized`，对 `server/discover` 回 `-32601 Method not found`；隧道把这两种错误都记为
// `mcp_discovery_error`，并在 `initialize` 失败之后在本地拦下随后的 `tools/list`，ChatGPT 的注册因此失败。
//
// 这里换掉这两个处理：
// - `initialize` 每次都按一个新的逻辑会话回答（协商版本、能力、身份、说明），不再拒绝重复的握手。Amai 没有按会话
//   保存的状态：访问主体在进程启动时由 `--client` 固定（`principal`），每次调用都重新读取配置与授权，所以重复握手不改变
//   任何权限，也不能借重复握手换成另一个客户端的身份。
// - `server/discover`（MCP 2026-07-28，SEP-2575）回答一个合法的结果：`supportedVersions` 只列本进程真正支持的
//   旧版协议版本。按规范，请求 2026-07-28 的客户端看到没有共同的新版本后退回 `initialize` 握手（MCP Go SDK
//   `Client.Connect` 的做法）；而不是收到一个被当作发现失败的错误。

/// MCP 2026-07-28 的 `server/discover`。
enum ServerDiscover: MCP.Method {
    static let name = "server/discover"

    /// 请求参数只有 `_meta`（客户端声明的协议版本、能力与身份）；回答不依赖它们。
    struct Parameters: Codable, Hashable, Sendable {
        var _meta: [String: Value]?
    }

    struct Result: Codable, Hashable, Sendable {
        let supportedVersions: [String]
        let capabilities: Server.Capabilities
        let instructions: String?
        let _meta: [String: Value]?
    }
}

extension AmaiMCPServer {
    /// 本进程支持的协议版本（与 SDK 的处理一致），从新到旧。
    static let supportedProtocolVersions = Version.supported.sorted(by: >)

    static var serverInfo: Server.Info { Server.Info(name: name, version: version, title: title) }

    /// 协商版本：客户端请求的版本受支持就用它，否则用本进程支持的最新版本（与 SDK 的 `Version.negotiate` 相同）。
    static func negotiatedVersion(for requested: String) -> String {
        Version.supported.contains(requested) ? requested : Version.latest
    }

    static func initializeResult(for params: Initialize.Parameters) -> Initialize.Result {
        Initialize.Result(
            protocolVersion: negotiatedVersion(for: params.protocolVersion),
            capabilities: capabilities, serverInfo: serverInfo, instructions: instructions
        )
    }

    static var discoverResult: ServerDiscover.Result {
        ServerDiscover.Result(
            supportedVersions: supportedProtocolVersions,
            capabilities: capabilities,
            instructions: instructions,
            _meta: ["io.modelcontextprotocol/serverInfo": .object([
                "name": .string(name), "version": .string(version), "title": .string(title),
            ])]
        )
    }

    /// 启动服务并装上会话处理。SDK 在 `Server.start` 里注册默认的 `initialize` 处理（会覆盖之前注册的同名处理），
    /// 所以必须在 `start` 返回之后再覆盖。`start` 与这次注册之间若恰好到达第一个 `initialize`，由 SDK 的默认处理回答，
    /// 结果相同；第二个 `initialize` 只能在第一个完成之后到达，那时已经是这里的处理。
    public static func start(_ server: Server, transport: any Transport) async throws {
        try await server.start(transport: transport)
        await registerSessionHandlers(on: server)
    }

    /// 覆盖 `initialize` 并加上 `server/discover`。必须在 `Server.start` 之后调用（见 `start(_:transport:)`）。
    static func registerSessionHandlers(on server: Server) async {
        await server.withMethodHandler(Initialize.self) { params in
            initializeResult(for: params)
        }
        await server.withMethodHandler(ServerDiscover.self) { _ in
            discoverResult
        }
    }
}
