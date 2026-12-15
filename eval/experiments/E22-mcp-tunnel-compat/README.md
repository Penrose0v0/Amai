# E22 · amai-mcp 与 OpenAI Secure MCP Tunnel（tunnel-client 0.0.23）的兼容性

日期：2026-12-15。

## 现象

ChatGPT 注册经 tunnel-client 0.0.23 接入的 `amai-mcp`（stdio）时返回 `mcp_discovery_error`。本地单独测试 `initialize`、`tools/list`、
2025-11-25 协议与 stdio 管道都正常。隧道的健康信息里，每次发现之后 `initialize_epoch` 加 2、`server_discover_epoch` 加 1；开启
`stdio-send-initialized-notification` 也不能解决。

## 根因（读 tunnel-client v0.0.23 源码并用它自己的传输栈复现）

1. **隧道在一个长期运行的 stdio 子进程上开始多个逻辑会话。** stdio 走 `newContextCancellationPreservingSharedConnectionTransport`
   （`pkg/mcpclient/transport_provider.go`）：所有逻辑连接共用同一个子进程的管道，每次发现都重新发 `initialize`。
   tunnel-client 自己在 `shared_connection_transport.go` 的注释里写明了这个问题（"go-sdk v1.7 rejects a second initialize on an already
   initialized server session"），但只为 Harpoon 的内存传输提供了"收到 initialize 就重启子进程"的变体，stdio 没有。
2. **MCP Swift SDK 0.12.1 拒绝第二次 `initialize`**：`Server.registerDefaultHandlers` 回 `-32600 Invalid Request: Server is already initialized`。
   隧道把任何错误响应记为 `mcp_discovery_error`（`protocol_observation.go` 的 `response`），并且之后在本地拦下 `tools/list`
   （`-32002 MCP server is not initialized`，`serialized_forwarding_transport.go` 的 `rejectBeforeInitialization`）。
3. **`server/discover`（MCP 2026-07-28）回 `-32601 Method not found`**，同样被记为 `mcp_discovery_error`。
4. 每次发现 = 一次 `server/discover` + 两次 `initialize`，与观察到的计数一致。`stdio-send-initialized-notification` 只补发
   `notifications/initialized`，不改变第二次 `initialize` 被拒绝。

修复之前的实际收发（经隧道的传输栈、真实的 `amai-mcp`、合成数据）：`traces/before.jsonl.txt`。

## 修复

`Sources/AmaiMCP/AmaiMCPServer+Sessions.swift`：

- `initialize` 每次都按一个新的逻辑会话回答（协商版本、能力、身份、说明）。SDK 在 `Server.start` 里注册默认处理，所以必须在
  `start` 之后覆盖：入口改为 `AmaiMCPServer.start(_:transport:)`。
- `server/discover` 回答合法的结果，`supportedVersions` 只列本进程真正支持的版本（2025-11-25 及更早）。按 MCP 规范，请求
  2026-07-28 的客户端看到没有共同的新版本后退回 `initialize`（MCP Go SDK `Client.Connect` 的行为，已实测）。
- **权限隔离不变**：访问主体在进程启动时由 `--client` 固定；Amai 没有按会话保存的状态，重复握手不能换成另一个客户端的身份，
  也不能打开被关闭的总开关（都有测试）。

修复之后同样的收发：`traces/after.jsonl.txt`（没有任何错误响应）。

## 验证

| 验证 | 结果 |
|---|---|
| tunnel-client v0.0.23 自己的 stdio 传输栈（共享子进程、序列化转发、协议观察），两轮"discover → initialize → initialized → tools/list → initialize" | 修复前：第一轮 `server/discover` 失败，此后每个 `initialize` 失败，第二轮 `tools/list` 被隧道本地拦下，状态 `failed / mcp_discovery_error`。修复后：两轮全部成功，状态依次 `server_discovered` → `initialized` → `discovered`；开与不开 initialized 通知补发结果相同 |
| MCP Go SDK v1.9.1 客户端（默认请求 2026-07-28）经 stdio 连接两次 | 退回 `initialize`，协商 2025-11-25，列出工具 |
| `swift test --filter AmaiMCPTests` | 32 个通过，含新增：重复握手、`server/discover`、关闭总开关之后重复握手仍拒绝、重复握手不改变客户端身份与授权 |

没有验证：经 OpenAI 服务端的真实注册（需要你的隧道凭据，在你那边做）。

## 复现

```sh
git clone https://github.com/openai/tunnel-client && cd tunnel-client && git checkout v0.0.23
cp <本目录>/amai_repro_test.go.txt pkg/mcpclient/amai_repro_test.go
AMAI_MCP_TRACE=/tmp/trace.log AMAI_REPRO_TEE=<本目录>/tee-mcp.py AMAI_REPRO_BIN=<amai-mcp> \
AMAI_REPRO_ARGS="--config <合成配置> --store <合成库> --client chatgpt --memory-source database" \
go test -run TestAmaiDiscoveryRepro -v ./pkg/mcpclient/
```
