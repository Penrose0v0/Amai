# 0022 · Hub / Node / Agent 的命名、仓库结构与 Swift 后端的清理

- 状态：**Accepted**（2026-12-20 用户确认 D2–D8；实施见 [project-structure-plan.md](../project-structure-plan.md) §8）
- 日期：2026-12-20
- 关联：取代 ADR-0019 第 1 条（名称）；修订 ADR-0017（v0.2.x 的升级路径）；与 ADR-0023（移除内置推理）同一轮重构。

## 背景

ADR-0019 的阶段 0–5 完成之后（2026-12-16），仓库里同时有两套后端：Go 的 Host 是数据库的唯一持有者，Swift 的进程内实现只在开关
`hostReadPath` 关闭时运行，约 25 个 target 与它们的测试、评测、开发用命令行都还在。名称上，"Host / Client" 与 HTTP、MCP、
模型客户端里的 host、client 混在一起；未来独立的 AI Agent 也还没有名字。目录是历史形成的：`host/`、根目录的 Swift 包、`spec/`、
`samples/`、`packaging/` 并列。

## 决策

1. **名称**：Host 改称 **Hub**，设备一侧的 Client 改称 **Node**，未来独立的 AI Agent 称 **Agent**。二进制 `amai-host` 改为
   `amai-hub`；`amai-mcp` 不改名。代码标识符、Swift target、Go 包、日志类别、界面文字与文档随之改名。
2. **持久化与线上的名称不改**：数据目录里的 `host.*` 文件、`host-run/`、数据库的表与列及其取值（`host_settings`、lineage `host`、
   `declared_by` 的 `host` / `client`）、钥匙串服务 `com.amai.host*` 与 `Amai Host Client`、UserDefaults 的 `host*` 键、管理接口
   `/v1/admin/host-settings`、proto 的字段名与类型全名（`HostSettings`，`buf breaking` 按全名比较）、`agent_run` 表与 `config.json`
   的 `agent` 键。对照表在 [architecture.md](../architecture.md)。
3. **仓库结构**：`src/hub`（Go 模块，测试用的冻结向量在 `testdata/spec`）、`src/node/macos`（Swift 包）、`src/node/ios-poc`、
   `src/agent`（目前只有 README）、`src/proto`（契约与 Node、Hub 共用的一致性向量）；`eval/`、`scripts/`、`docs/`。
   `src/packages/` 只在确有跨模块复用时建立，目前没有。
4. **删除已被 Hub 取代的 Swift 后端**：App 只运行 Hub 模式，不再打开主数据库；`amai-mcp` 只转发给 Hub。界面与 Hub 客户端共用的
   值类型留在 `AmaiModels`。原来用 Swift 实现生成的跨语言参照改为冻结的数据，记下最后能重新生成的提交。
5. **v0.2.x 的用户先升级到 v0.3.x**（D2）：把 Markdown 记忆迁进主数据库的代码随 Swift 后端删除。新版本遇到只有 v0.2 数据的
   安装时拒绝接管，说明要先装 v0.3.x，不建库、不动旧数据。v0.3.x 的安装照常在第一次启动时由 Hub 接管。
6. **Benchmark 只保留 Hub 驱动**（D7）：进程内驱动与 Legacy 子命令删除，与 v0.2.1 的历史对照不再能复现，旧的结果文件保留可读。
7. **记忆生成的 Agent 运行时在代码里改名**（D5）：Go 的 `internal/agent` → `internal/toolloop`，`internal/agentmcp` →
   `internal/claudecode`，把 "Agent" 留给未来的独立系统。现有的助手功能不变。

## 备选方案

| 方案 | 结论 | 理由 |
|---|---|---|
| 保留 Host / Client | 不采用 | 与 HTTP、MCP、模型客户端的 host、client 同名，文档与代码里经常要加限定 |
| 连同持久化名称一起改 | 不采用 | 要迁移数据目录、钥匙串、偏好与线上字段，回滚到 v0.3 时旧版本找不到它们；收益只是名字一致 |
| 保留 Swift 后端作为回退 | 不采用 | 两套实现要同时维护和测试；Hub 已经过阶段 5 的验收与日常实例的接管 |
| 继续支持 v0.2.x 直接升级 | 不采用 | 需要把迁移代码移植到 Go 或保留 Swift 后端；v0.3.0 已发布，v0.2.x 的用户可以先升级到它 |

## 取舍与风险

| 风险 | 缓解 |
|---|---|
| 旧版本留下的 `amai-host` 进程在升级时没有被结束 | 监管进程按 `host.pid` 结束遗留进程时也认同目录下的 `amai-host`；有测试覆盖 |
| 外部 MCP 客户端的配置用了旧参数（`--host-binary`、`AMAI_HOST_*`） | `amai-mcp` 照样接受旧名，新名优先 |
| 自己运行 `amai-host serve` 的外部 Hub 找不到程序 | 发布说明里写明改用 `amai-hub` 与 `AMAI_HUB_*` |
| 删除后端使部分测试改为与冻结参照比较，参照不能再重新生成 | 冻结之前逐项核对进程内与 Hub 两侧的结果相同；README 记下生成时的提交 |

## 影响

- ADR-0019 第 1 条（名称保留为 Host 与 Client）被本 ADR 取代；其余条目不变。
- ADR-0017：v0.2.x 的应用内迁移只在 v0.3.x 里可用。
- `AGENTS.md`、`architecture.md` 与现行文档使用 Hub / Node；`host-client-architecture.md`、`refactor-plan.md` 与审计记录是当时的记录，
  保留原来的名称。
