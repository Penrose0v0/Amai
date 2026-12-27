# Agent

这里没有代码。独立的 AI Agent 是另一个项目：[Amai Agent](https://github.com/Penrose0v0/amai-agent)（ADR-0030）；这个目录是项目结构重构时留下的位置（决定 D5，[docs/project-structure-plan.md](../../docs/project-structure-plan.md)）。

| 想找 | 在哪里 |
|---|---|
| App 与 Agent 的连接、面板、批准 | `src/node/macos/Sources/AmaiAgentClient`、`src/node/macos/Sources/Amai/{Agent,Assistant}` |
| Agent 能读到什么、能操作什么 | `src/hub/internal/mcpserver`，授权见 [ADR-0030](../../docs/decisions/0030-assistant-runs-on-amai-agent.md)、[ADR-0031](../../docs/decisions/0031-device-control.md) |
| 随 App 附带的 `amai-agent` | `scripts/build-agent.sh`（从 amai-agent 的检出构建） |

边界（AGENTS.md §2.0）：

- Agent 是独立的系统，不属于 Hub 或 Node；没有 Agent 时 Amai 照常感知与记忆，没有 Amai 时 Agent 照常工作。
- Agent 读取用户的记忆、当前屏幕与操控设备只经 Hub 的对外接口（MCP），以访问主体 `external:mcp:amai-agent` 的身份，权限由 Hub 的授权表执行；对话与批准在 App 与 Agent 之间直接进行，不经 Hub。
- Agent 不直接打开主数据库，不接触未脱敏的感知数据。

Hub 里原来的助手只剩旧对话的读取与删除（`src/hub/internal/assistant`）；问答管线只在测试构建里，给 Benchmark 用。
