import AmaiAgentMCP
import AmaiCore
import AmaiMCP
import Foundation
import MCP

// amai-mcp：只读 MCP Server，经 stdio 与外部 Agent 通信（ADR-0008）。
//
//   amai-mcp                    读取 ~/Library/Application Support/Amai/config.json
//   amai-mcp --config <路径>    使用指定的配置文件（测试或示例数据用）
//   amai-mcp --client <名称>    这个连接代表哪个客户端。感知数据的授权按它记（主体 external:mcp:<名称>）；缺省为 default
//   amai-mcp --store <目录>     主数据库所在目录（测试用；缺省为 Application Support/Amai/store）
//   amai-mcp --memory-source database   记忆与活动改从主数据库读（验证用；切换之前缺省为 markdown）
//
// stdout 只用于 MCP 消息；诊断信息写 stderr。

let arguments = CommandLine.arguments
let configURL: URL
if let i = arguments.firstIndex(of: "--config"), i + 1 < arguments.count {
    configURL = URL(fileURLWithPath: (arguments[i + 1] as NSString).expandingTildeInPath)
} else {
    do {
        configURL = try AmaiPaths.standard().config
    } catch {
        FileHandle.standardError.write(Data("amai-mcp: cannot locate Amai's config: \(error)\n".utf8))
        exit(1)
    }
}

func argument(_ name: String) -> String? {
    guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}

let storeDirectory = argument("--store").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
    ?? (try? AmaiPaths.standard().store)
// 客户端名只允许字母、数字与少量标点：它会成为授权表里的主键，也会出现在给用户看的提示里。
let client = argument("--client").map { String($0.filter { $0.isLetter || $0.isNumber || "-_.".contains($0) }.prefix(64)) } ?? "default"
// 切换到主数据库之前，记忆与活动仍从 Markdown 读；`--memory-source database` 只用于验证切换后的行为。
let memorySource = argument("--memory-source").flatMap(MCPMemorySource.init(rawValue:)) ?? .markdown
let amai = AmaiMCPServer(
    configURL: configURL, storeDirectory: storeDirectory, client: client.isEmpty ? "default" : client, memorySource: memorySource
)
let server = await amai.makeServer()
await amai.register(on: server)
do {
    try await server.start(transport: SerializedTransport(StdioTransport()))
    await server.waitUntilCompleted()
} catch {
    FileHandle.standardError.write(Data("amai-mcp: \(error)\n".utf8))
    exit(1)
}
