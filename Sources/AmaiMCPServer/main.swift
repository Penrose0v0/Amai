import AmaiAgentMCP
import AmaiCore
import AmaiMCP
import Foundation
import MCP

// amai-mcp：只读 MCP Server，经 stdio 与外部 Agent 通信（ADR-0008）。
//
//   amai-mcp                    读取 ~/Library/Application Support/Amai/config.json（开发变体的包里是 Amai-Dev，见 AmaiInstance：
//                               按 amai-mcp 所在的包推导，外部客户端直接启动时也属于它所在的那个实例）
//   amai-mcp --config <路径>    使用指定的配置文件（测试或示例数据用）
//   amai-mcp --client <名称>    这个连接代表哪个客户端。感知数据的授权按它记（主体 external:mcp:<名称>）；缺省为 default
//   amai-mcp --store <目录>     主数据库所在目录（测试用；缺省为 Application Support/Amai/store）
//   amai-mcp --memory-source markdown|database
//                               记忆与活动从哪里读；缺省跟随记忆的真相（正式切换之后是 database）
//
// 开关 hostReadPath 打开时（App 的偏好或 AMAI_HOST_READ_PATH=1）amai-mcp 换成 Host 的薄转发（`HostForwarding`）：
// 进程换成 `amai-host mcp`，按这个客户端的令牌连 Host 的对外 MCP。只在转发时有意义的参数：
//   --token-file <路径>        这个客户端的令牌（缺省 <Host 数据目录>/mcp-tokens/<客户端名>.token）
//   --host-binary <路径>       amai-host 的位置（缺省：同目录、PATH）
//   --in-process               开关打开也用进程内的实现（诊断用）
//
// stdout 只用于 MCP 消息；诊断信息写 stderr。

let arguments = CommandLine.arguments

switch HostForwarding.plan(
    arguments: arguments, environment: ProcessInfo.processInfo.environment,
    defaults: UserDefaults(suiteName: HostForwarding.appDefaultsDomain) ?? .standard,
    executablePath: Bundle.main.executablePath ?? arguments[0]
) {
case .inProcess:
    break
case .forward(let executable, let forwardArguments, let environment):
    let failure = HostForwarding.exec(executable: executable, arguments: forwardArguments, environment: environment)
    FileHandle.standardError.write(Data("amai-mcp: \(failure)\n".utf8))
    exit(1)
case .failure(let message):
    FileHandle.standardError.write(Data("amai-mcp: \(message)\n".utf8))
    exit(2)
}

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
// 记忆与活动从哪里读：跟随记忆的真相（ADR-0014）。正式切换（数据库里的标记）之后读主数据库，权限按授权表逐条判断（ADR-0015）；
// 切换之前读 Markdown。`--memory-source markdown|database` 可以显式指定。
let memorySource = argument("--memory-source").flatMap(MCPMemorySource.init(rawValue:)) ?? .following(store: storeDirectory)
let amai = AmaiMCPServer(
    configURL: configURL, storeDirectory: storeDirectory, client: client.isEmpty ? "default" : client, memorySource: memorySource
)
let server = await amai.makeServer()
await amai.register(on: server)
do {
    // 不直接调用 server.start：Amai 在启动之后还要换上自己的 initialize 处理（同一进程里的多个逻辑会话，见 AmaiMCPServer+Sessions）。
    try await AmaiMCPServer.start(server, transport: SerializedTransport(StdioTransport()))
    await server.waitUntilCompleted()
} catch {
    FileHandle.standardError.write(Data("amai-mcp: \(error)\n".utf8))
    exit(1)
}
