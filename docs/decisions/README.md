# 架构决策记录（ADR）

每个重要技术 / 架构决策一个文件，编号递增，文件名 `NNNN-<slug>.md`。

状态：`Proposed`（提案，待用户确认）→ `Accepted` / `Rejected` → `Superseded by NNNN`。

模板：

```markdown
# NNNN · 标题

- 状态：Proposed | Accepted | Rejected | Superseded by NNNN
- 日期：YYYY-MM-DD

## 背景
## 决策
## 备选方案
## 取舍与风险
## 影响
```

| 编号 | 标题 | 状态 |
|---|---|---|
| [0001](0001-markdown-memory.md) | 以 Markdown 文件作为长期记忆的主要存储 | Superseded by 0014（v0.3.0 起主数据库是真相，旧数据经应用内迁移进入，见 0017） |
| [0002](0002-tech-stack.md) | macOS MVP 技术栈 | Accepted（触发方式与 OCR 的归属由 0013 修订；核心语言、项目组织、本地推理的形态、Rust 核心方案的否决理由由 0019 取代，其余条目对 macOS Client 继续有效） |
| [0003](0003-memory-consolidation.md) | 记忆整理（M4）：日终摘要、work 专题与 summary | Accepted（文件布局由 0006 取代；数据流由 0013 取代，切换完成后生效） |
| [0004](0004-cloud-model-provider.md) | 记忆整理可切换到云端 API 大模型（Anthropic / OpenAI） | Accepted（云端的使用范围由 0010 扩大到助手） |
| [0005](0005-subscription-accounts.md) | 用 ChatGPT / Claude 订阅额度做记忆整理 | Accepted |
| [0006](0006-memory-schema-v1.md) | Memory Schema v1：单文件分区、依据类型与无损迁移 | Accepted（部分取代 0003 的文件布局；依据类型由 0009 取代；文件格式由 0014 取代） |
| [0007](0007-local-model-selection.md) | 本地模型可在设置中选择，按本机内存推荐 | Superseded by 0023 |
| [0008](0008-read-only-mcp-server.md) | 统一的只读 Memory API 与 MCP Server | Accepted（开放范围由 0015 扩展，仍然只读；改由 Host 提供、不再直接打开数据库，见 0019，尚未实施） |
| [0009](0009-remove-memory-kind.md) | 移除记忆条目的依据类型（kind） | Accepted |
| [0010](0010-assistant-integration.md) | 内置助手（Eira 集成）：统一感知、独立的模型运行时与 Agent | Accepted（扩大了 0004 的云端边界；Agent 循环与记忆工具由 0011 取代；助手的执行由 0030 取代，交互式读屏继续使用） |
| [0011](0011-assistant-qa-pipeline.md) | 问答管线：后端检索记忆、混合检索、面板唤出时预填充 | Accepted（检索条数与截断由 0012 取代；向量改由外部服务计算，见 0023；问答管线由 0030 取代，混合检索继续使用） |
| [0012](0012-budgeted-memory-recall.md) | 记忆检索：按 token 预算选取、修正融合与日期解析 | Accepted（性能结论待人工 GT；按预算选取属于问答管线，由 0030 取代，融合的修正继续使用） |
| [0013](0013-observation-first-architecture.md) | 感知数据独立于理解：新的模块划分与数据流 | Accepted（分阶段实现，见 refactor-plan.md；进程模型与未脱敏数据的终点由 0019、0020 修订，尚未实施） |
| [0014](0014-sqlite-primary-store.md) | SQLite 作为三层数据的主存储，Markdown 改为可读导出 | Accepted（v0.3.0 起对所有安装生效，见 0017） |
| [0015](0015-privacy-levels-and-egress.md) | 隐私分级、后端强制的访问控制与外发边界 | Accepted（自动分类算法未定；等级含义由 0018 修订；L4 语义不变，判定移到设备、Host 复检，见 0020，尚未实施） |
| [0016](0016-people-as-first-class-records.md) | 人物作为一级数据对象，社交记忆按人物组织 | Accepted（提示词与工具改动未经真实模型评测） |
| [0017](0017-single-architecture-and-in-app-upgrade.md) | v0.3.0 起只运行新架构，旧版数据经应用内迁移进入主数据库 | Accepted（之后的版本要求 v0.2.x 先升级到 v0.3.x，见 0022） |
| [0018](0018-privacy-standard-p6.md) | 隐私分类标准 p6：按可预见的伤害定级，公开与否不改变等级 | Accepted（修订 0015 的等级含义） |
| [0019](0019-host-client-architecture.md) | 1 Host + N Clients 架构，Host 使用 Go | Accepted（阶段 0–5 完成；第 1 条名称由 0022 取代，现称 Hub / Node；第 6 条本地推理服务由 0023 取代） |
| [0020](0020-client-side-sealing-and-l4-detection.md) | 凭据脱敏与 L4 规则判定在设备上完成；L4 内容可以上传到可信的自托管 Host | Accepted（2026-12-15 同日修订：维持现有 L4 语义） |
| [0021](0021-ingest-and-sync-semantics.md) | 上报与同步的语义：幂等、确认水位、缺口、墓碑与晚到的数据 | Accepted（补做算法未定；§6 由 0025 修订：墓碑可以限于一台设备） |
| [0022](0022-hub-node-naming-and-repository-layout.md) | Hub / Node / Agent 的命名、仓库结构与 Swift 后端的清理 | Accepted（2026-12-20） |
| [0023](0023-external-model-services.md) | 移除内置的本地模型推理，模型经订阅、API Key 与外部服务接入 | Accepted（2026-12-20） |
| [0024](0024-permission-semantics.md) | 权限语义：类别覆盖三层、同一信息取最高等级、统一的限制提示 | Accepted（2026-12-23；第 1 阶段已实现，类别与同一信息未实施） |
| [0025](0025-device-scoped-erase.md) | 设备可以删除自己上报的数据：墓碑带设备范围 | Accepted（2026-12-25；修订 0021 §6） |
| [0026](0026-hub-as-authorization-center.md) | Hub 是账户与授权中心：设备与 Agent 各自授权、各自吊销；App 默认两种角色；重新配对后保留发件箱 | Accepted（2026-12-26；重新配对后的恢复未实现） |
| [0027](0027-pairing-confirmed-on-a-paired-device.md) | 新设备的配对在已配对的设备上确认；远程设备上的 Agent 经 Hub 的 TLS 监听访问 MCP | Accepted（2026-12-26） |
| [0028](0028-parallel-activities.md) | 活动可以同时进行；感知概览按设备分别生成；时长合计按并集 | Accepted（2026-12-26） |
| [0029](0029-cross-platform-node.md) | 跨平台 Node：后端统一用 Rust，两个平台共享核心与网页界面 | Accepted（2026-12-27；开发中，完成之前 `main` 上仍是 Swift 版） |
| [0030](0030-assistant-runs-on-amai-agent.md) | 助手由 Amai Agent 执行：面板直接连接 Agent，Hub 不经手对话；移除 Hub 的对话循环 | Accepted（2026-12-27） |
| [0031](0031-device-control.md) | 外部 Agent 经 Hub 操控设备：设备建立的流、按 Agent × 设备 × 能力授权、逐次批准 | Accepted（2026-12-27；决策 3、4 由 0033 修订） |
| [0033](0033-device-permission-level.md) | 设备的权限等级；最高一级由 Agent 按它在自己电脑上的权限决定 | Accepted（2027-01-01） |
