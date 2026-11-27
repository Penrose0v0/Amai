import AmaiAgentMCP
import Foundation

// amai-agent-relay：记忆生成用 Claude Code 作为引擎时，内部 MCP 入口的 stdio 转接进程（方案 §5.6）。
// 由 `claude -p` 按这次运行的 MCP 配置启动，只做"stdin/stdout ⇄ 这次运行的 Unix 套接字"的字节转发，
// 第一行发送一次性令牌。不读任何文件、不解析内容、不写日志。随 App 打包在 Contents/MacOS（与 amai-mcp 分开：
// 那个是给外部 Agent 的只读接口，这个只在 Amai 自己的一次运行期间存在）。
//
//   amai-agent-relay <套接字> <令牌>

let arguments = CommandLine.arguments
guard arguments.count >= 3 else {
    FileHandle.standardError.write(Data("usage: amai-agent-relay <socket> <token>\n".utf8))
    exit(2)
}
exit(InternalMCPRelay.run(socketPath: arguments[1], token: arguments[2]))
