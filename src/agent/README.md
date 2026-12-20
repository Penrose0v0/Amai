# Agent

这里是未来独立 AI Agent 的位置（项目结构重构的决定 D5，[docs/project-structure-plan.md](../../docs/project-structure-plan.md)）。现在没有代码。

边界（AGENTS.md §2.0）：

- Agent 是独立的系统，不属于 Hub 或 Node。它的调度与执行系统尚未设计，不在这次重构的范围里。
- Agent 读取用户的记忆只经 Hub 的对外接口（现在是 MCP，`src/hub/internal/mcpserver`），以访问主体 `external:…` 的身份，权限由 Hub 的授权表执行。
- Agent 不直接打开主数据库，不接触未脱敏的感知数据。

现有的助手（App 里的聊天面板）由 Hub 实现（`src/hub/internal/assistant`），不在这里。
