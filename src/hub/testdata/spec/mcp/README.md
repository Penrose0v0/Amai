# 对外 MCP 的工具清单

`tools.json` 是 Swift 的 `amai-mcp`（主数据库来源，`--memory-source database`）在 `initialize` 与 `tools/list` 里实际给出的内容：
serverInfo 的名称与标题、capabilities、instructions，以及六个工具的名称、标题、说明、参数 schema 与注解（按列出的顺序）。
外部 Agent 的配置与提示词依赖这些文字，Host 的实现（`src/hub/internal/mcpserver`）逐值比较。

生成它的 Swift `amai-mcp` 进程内实现已在项目结构重构的阶段 3 移除（现在的 `amai-mcp` 只把请求转发给 Hub），最后一个还能重新生成的提交是 `171ff95`（生成器在该提交的 `src/hub/testdata/spec/mcp/gen/`）。`tools.json` 现在是冻结的参照：工具的文字有意改变时，在同一次提交里手工更新它，并写明原因。`source` 字段记录的是当时的来源，保持原样。

有意的改动：

- 2026-12-23（ADR-0024，统一权限限制的提示）：`search_observations`、`get_observation`、`get_evidence` 的说明去掉 `partial` 与"被扣下"的说法；内容块的标识写作 opaque；`get_memory` 的类别列出 `social`。

工具的返回与 Swift 的逐字节对照（`src/hub/internal/mcpserver/testdata/`）同样是冻结的。
