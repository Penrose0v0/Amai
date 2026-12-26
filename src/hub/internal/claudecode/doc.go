// Package claudecode 把本机的 Claude Code CLI（`claude -p`）接进 Hub：
//
//   - Endpoint：内部 MCP 入口。把一次运行的工具目录经 Streamable HTTP 暴露在回环地址上，只在这次运行期间存在；
//     每次工具调用都经过同一个 agent.RunHost（预算、访问主体、校验、封装、审计都在那里）。
//   - ClaudeCodeExecutor：agent.Executor 的实现。启动 `claude` 子进程，让它经内部入口回调工具，解析 stream-json 输出。
//   - ClaudeCodeClient / OneShotModel：把 `claude -p` 当作单次对话模型（llm.Model），供隐私分类使用（测试构建里的旧助手也用它）；
//     以及 CLI 的定位、版本与登录状态查询。
//
// 对应 Swift 的 Sources/AmaiAgentMCP（ClaudeCodeExecutor、InternalMCPEndpoint、SerializedTransport）与
// Sources/AmaiCloud 里 Claude 订阅的部分（ClaudeCodeClient、ClaudeCodeSchemaChatModel、SubscriptionChat 的 Claude 一节）。
//
// 与 Swift 的结构差别（ADR-0019、E18 的 V6）：Swift 用"私有目录里的 Unix 套接字 + stdio 转接进程"，这里用
// "回环 TCP + 一次性 bearer 令牌"，CLI 直接以 HTTP 类型的 MCP 服务器连接，不再需要转接进程（amai-agent-relay）
// 与 SerializedTransport（HTTP 下每个调用是独立的请求，回复不会交错；工具仍由宿主串行执行）。
//
// Amai 只启动用户自己安装、未修改的程序，不读取、不保存、不转发任何账户凭据（ADR-0005）。
// 日志与诊断事件只有结构信息：事件名、工具名、数量、状态码。提示词、工具参数、工具结果、模型输出与 CLI 的错误输出不进日志。
package claudecode
