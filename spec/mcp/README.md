# 对外 MCP 的工具清单

`tools.json` 是 Swift 的 `amai-mcp`（主数据库来源，`--memory-source database`）在 `initialize` 与 `tools/list` 里实际给出的内容：
serverInfo 的名称与标题、capabilities、instructions，以及六个工具的名称、标题、说明、参数 schema 与注解（按列出的顺序）。
外部 Agent 的配置与提示词依赖这些文字，Host 的实现（`host/internal/mcpserver`）逐值比较。

重新生成：`swift build --product amai-mcp && spec/mcp/gen/gen.sh .build/arm64-apple-macosx/debug/amai-mcp`。
生成器直接运行构建好的 `amai-mcp`（临时配置、指向不存在的数据库目录），原因见 `gen/gen.sh` 的注释。

工具的返回（JSON 文本、错误说明）与 Swift 的逐字节对照在 `host/internal/mcpserver/testdata/`（`swift-diff.sh`）。
