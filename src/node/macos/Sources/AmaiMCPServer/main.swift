import AmaiMCP
import Foundation

// amai-mcp：只读 MCP 入口，经 stdio 与外部 Agent 通信（ADR-0008）。进程换成 `amai-host mcp`，按这个客户端的令牌
// 连 Hub 的对外 MCP（`HostForwarding`）；授权、检索与按需分类都在 Hub 上。
//
//   amai-mcp --client <名称>      这个连接代表哪个客户端（Hub 上的访问主体 external:mcp:<名称>）；缺省为 default
//   amai-mcp --token-file <路径>  这个客户端的令牌（缺省 <Hub 数据目录>/mcp-tokens/<客户端名>.token）
//   amai-mcp --host-binary <路径> amai-host 的位置（缺省：同目录；Hub 由别人启动时再找 PATH）
//
// Hub 的位置按 App 的设置（`HostConnectionSettings`）；开发变体的包里是 Amai-Dev，见 AmaiInstance。
// stdout 只用于 MCP 消息；诊断信息写 stderr。

let arguments = CommandLine.arguments

switch HostForwarding.plan(
    arguments: arguments, environment: ProcessInfo.processInfo.environment,
    defaults: UserDefaults(suiteName: HostForwarding.appDefaultsDomain) ?? .standard,
    executablePath: Bundle.main.executablePath ?? arguments[0]
) {
case .forward(let executable, let forwardArguments, let environment):
    let failure = HostForwarding.exec(executable: executable, arguments: forwardArguments, environment: environment)
    FileHandle.standardError.write(Data("amai-mcp: \(failure)\n".utf8))
    exit(1)
case .failure(let message):
    FileHandle.standardError.write(Data("amai-mcp: \(message)\n".utf8))
    exit(2)
}
