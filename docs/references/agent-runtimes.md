# Agent Runtime 候选

> 调研日期：2026-11-26。为底层重构方案（[../refactor-plan.md](../refactor-plan.md) §5.5、§11 E8）准备，尚未做任何对照实验。
> 场景：macOS 上的 Swift 应用，后台、非交互地运行记忆生成；工具由 Amai 定义并在本进程内执行；Runtime 只负责模型推理与工具调用循环；不得给 Agent 任何文件、命令、网络工具。
> 以下除标"推断"的条目外，均对照官方文档、仓库或包管理器核对过；版本号是调研当天的。

## 对比

| | 原生循环（建在 `ChatModel` 上） | Claude Code CLI / Agent SDK | Codex | Pi |
|---|---|---|---|---|
| 形态 | Amai 自己实现 | 子进程；SDK 只有 TypeScript / Python，没有 Swift | Rust 单文件；`exec --json` 或 `app-server`（JSON-RPC） | Node / Bun；有独立二进制与 `--mode rpc` |
| 宿主工具怎么接入 | 进程内直接调用 | 外部 MCP（stdio / HTTP）；进程内工具仅限 TS / Python | MCP；或实验性的 `dynamicTools` | CLI 走 MCP；`pi-agent-core` 作为库没有 MCP，需要自写转接 |
| 关闭内置工具 | 本来就没有 | `--tools ""` + `--strict-mcp-config` + `--permission-mode dontAsk`，可靠 | 只读沙箱 + 功能开关；没找到关闭 `apply_patch` 的文档化开关 | `--no-builtin-tools`；没有权限系统与沙箱 |
| 本地模型 | 支持，含进程内 MLX | Anthropic 不支持接非 Claude 模型（经 Ollama 可用但不受支持） | 只支持 Responses API 形态的端点 | 支持任意兼容端点 |
| 工具结果带图像 | Anthropic、OpenAI Responses 支持 | 支持 | `dynamicTools` 支持；MCP 未在文档中确认 | 支持 |
| 预算与取消 | 自己实现 | `--max-turns`、`--max-budget-usd`；SIGINT | `turn/interrupt`；没有最大步数 | 没有内置上限，靠钩子与 `abort` |
| 认证 | API Key；本地无需认证 | API Key，或用户自己登录的原版 CLI | API Key；ChatGPT 登录 | API Key；多种订阅登录 |
| 体积 | 0 | 约 384 MB（解包后） | 约 93–120 MB（压缩） | 约 48 MB |
| 许可 | — | 专有（Commercial Terms） | Apache-2.0 | MIT |

## 对 Amai 有约束力的几点

- **订阅认证**：Anthropic 的文档明确，未经批准，第三方开发者不得在自己的产品里提供 claude.ai 登录或代用订阅额度；允许的是终端用户用自己的订阅登录**未经修改的** Claude Code。OpenAI 的 app-server 文档写明其认证"从未被允许用于商业或托管服务"，本地或开源应用可继续使用，建议迁移到 Sign in with ChatGPT。Amai 现有的做法（驱动用户自己安装并登录的 `claude`；ChatGPT 走 SIWC，见 ADR-0005）在这个范围内，不应扩大。
- **本地模型**：只有原生循环能直接使用进程内的 MLX 模型。其余三者需要 Amai 额外提供一个本地推理服务，或依赖 Ollama。
- **本地模型的工具调用**：Ollama 的 OpenAI 与 Anthropic 兼容接口都不支持 `tool_choice`；Qwen 3.5 有未解决的工具调用问题报告（ollama/ollama #14493、#19187）。Gemma 4 在 Amai 内的工具调用问题见 ADR-0011。
- **Pi 的迭代速度**：仓库已从 `badlogic/pi-mono` 迁到 `earendil-works/pi`，包名随之更换，约每周一个版本。安全完全依赖传入的工具清单。
- **遥测**：Claude Code、Codex、Pi 默认都有某种遥测或更新检查，作为 Runtime 使用时需要逐项关闭（各自的环境变量或配置见官方文档）。

## 共同的接入方式（推断）

宿主维护一份工具目录（名称、JSON Schema、异步处理函数、返回文本或图像），做两种投影：进程内直接调用（原生循环），以及一个只在运行期间存在的内部 MCP 入口（子进程类 Runtime）。官方 MCP Swift SDK（Amai 已依赖，0.12.1）支持 stdio 与 HTTP 服务端传输，没有 unix socket。

预算由宿主强制：所有工具调用都经过宿主，宿主计步、计时并中断；Runtime 自带的上限只作为补充。

## 来源

- Pi：https://github.com/earendil-works/pi （`packages/agent/README.md`、`packages/coding-agent/docs/` 下的 `sdk.md`、`cli.md`、`rpc.md`、`mcp.md`、`security.md`、`providers.md`）
- Claude Code / Agent SDK：https://code.claude.com/docs/en/agent-sdk/overview 、`/cli-reference`、`/agent-sdk/custom-tools`、`/agent-sdk/mcp`、`/agent-sdk/permissions`、`/authentication`、`/legal-and-compliance`、`/llm-gateway`、`/data-usage`
- Codex：https://github.com/openai/codex 、https://developers.openai.com/codex/ 下的 `sdk`、`mcp`、`app-server`、`config-reference`、`noninteractive`、`auth`
- 模型 API：https://platform.claude.com/docs/en/agents-and-tools/tool-use/handle-tool-calls 、https://developers.openai.com/api/docs/guides/function-calling
- Ollama：https://docs.ollama.com/api/openai-compatibility 、`/api/anthropic-compatibility`
- MCP Swift SDK：https://github.com/modelcontextprotocol/swift-sdk
