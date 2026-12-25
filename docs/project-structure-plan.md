# 项目结构重构：Hub / Node / Agent、目录整理、移除内置推理、清理 Swift 后端

> 状态：实施中（分支 `refactor/project-structure`，从 `refactor/host-client` 创建，2026-12-20）。
> 未经用户确认不部署到日常实例、不合并 `main`。进度见 §8。

## 1. 目标

1. 现有的 Host / Client 统一改称 **Hub / Node**；未来的独立 AI Agent 称 **Agent**。
2. 仓库整理为 `src/{hub,node,agent,proto}`、`eval/`、`scripts/`、`docs/`（`src/packages/` 只在确有复用需求时建立，目前不建）。
3. 移除 Amai 内置的本地模型推理（MLX、`amai-inference`），保留订阅、API Key 与外部模型服务的接入。系统 AX、OCR 不受影响。
4. 删除已被 Go Hub 取代的 Swift 后端代码及不再需要的依赖。

约束：简约、低耦合，不为未来需求预先抽象；不改记忆生成算法、提示词和已确认的隐私规则；不破坏已有用户数据与升级路径。
不决定 Node 的跨平台感知与界面技术方案，不设计新的 Agent 系统。

## 2. 用户的决定（2026-12-20）

| # | 决定 |
|---|---|
| D1 | 保留 Embedding 接口、向量索引与混合检索，只移除内置的推理实现。向量由外部服务计算：云端 API、Ollama、llama.cpp 等。Onboarding 里可以跳过；未配置或服务不可用时退回关键词检索；更换模型后自动重建索引。内置助手与 MCP 共用 Hub 的检索逻辑 |
| D2 | v0.2.x 用户需先升级到 v0.3.x；新版本检测到旧版数据时拒绝并说明 |
| D3 | 持久化的名称与线上协议保持兼容（§4） |
| D4 | 二进制 `amai-host` 改为 `amai-hub`；`amai-mcp` 不改名 |
| D5 | 记忆生成的 Agent 运行时在代码里改名：Go 的 `internal/agent` → `internal/toolloop`，`internal/agentmcp` → `internal/claudecode`。`src/agent/` 暂时只放 README；保留现有助手功能 |
| D6 | `spec/` 拆分（§3）；`samples/` 移到 `eval/`，`packaging/` 移到 `scripts/`；iOS 原型连同被忽略的本地文件一起移动 |
| D7 | 删除 Benchmark 的进程内驱动与 Legacy（与 v0.2.1 的历史对照不再能复现，旧结果保留可读）；基线改为 Host 驱动的运行 |
| D8 | 截图走查与预览改用固定数据（界面本来就经闭包取数），不删除 |
| D9 | 外部模型服务不强制要求 API Key；区分本地调用与远程数据外发，遵守现有隐私原则（§5） |
| D10 | 现有的两个缺陷先在 `refactor/host-client` 上修复（§7 阶段 0） |

这些决定取代 ADR-0019 的第 1 条（名称）与第 6 条（本地推理作为独立服务）、ADR-0007（本地模型选择）、ADR-0011 里"向量模型在本机进程内"的部分。新的 ADR 在阶段 6 写入；旧 ADR 只追加"部分被取代"的说明，不改正文。

## 3. 目标结构

```
src/
  hub/            Go 模块（原 host/）；module github.com/Penrose0v0/Amai/src/hub；二进制 cmd/amai-hub
    testdata/spec/  只由 Hub 使用的冻结向量（原 spec/ 的 llm、schema、memorygen、privacy、agent、assistant、
                    overview、hashes、auth、mcp）。生成脚本依赖已删除的 Swift 源码，删除；README 记下生成时的提交
  node/
    macos/        Swift 包（Package.swift、Sources、Tests、Resources）
    ios-poc/      原 Apps/AmaiIOSPoC
  agent/          README：未来独立 Agent 的边界说明，没有代码
  proto/          buf.yaml、buf.gen*.yaml、amai/v1/*.proto
    conformance/  Node 与 Hub 都要满足的一致性向量（原 spec/textrules）
eval/             benchmark、experiments、memory、samples/（原 samples/）
scripts/          构建、打包、发布、切换；packaging/homebrew（原 packaging/）
docs/
```

仓库根目录只留 `AGENTS.md`、`README*`、`LICENSE`、`.gitignore`。根目录下不在 git 里的 `.build/`（其中 `.build/Amai.app` 是日常实例的回滚副本）原样保留。

## 4. 命名

| 类别 | 处理 |
|---|---|
| 代码标识符、Swift target、Go 包、日志类别、文档 | 改为 Hub / Node（`AmaiHostClient` → `AmaiHubClient` 等） |
| 二进制 | `amai-host` → `amai-hub`；`amai-mcp` 不变 |
| App 与 Hub 之间的环境变量 | `AMAI_HOST_*` → `AMAI_HUB_*`（两者随同一个包发布） |
| **持久化与线上名称（不改）** | 数据目录里的 `store/host.json`、`host.lock`、`host-adoption.json`、`host.sock`、`host-mcp.sock`、`host-run/`、`store-adoption-backups/`、日志文件名；数据库表 `host_settings`、`host_migration`，`gap.declared_by` 的 `host`/`client`，lineage `host`；钥匙串服务 `com.amai.host*` 与 `Amai Host Client`；UserDefaults 的 `host*` 键；proto 的字段名（JSON 名 `hostVersion`、`clientName` 等，`buf breaking` 用 WIRE_JSON）；`agent_run` 表与 `origin = "agent:"`；`config.json` 与设置里的 `agent` 键 |
| 不能被批量替换误伤 | `RunHost` / `AgentRunHost`（"宿主"的意思）、ChatGPT 的 `host-id`、`AXNode` |

持久化名称的对照表写进 `docs/architecture.md`。

## 5. 模型来源、外部服务与隐私（D1、D9）

**来源**：订阅（Claude Code、ChatGPT）、API Key（Anthropic、OpenAI）、外部模型服务（OpenAI 兼容接口：自定义 base URL，API Key 可空）。
"本机模型"这一来源删除；`config.json` / 设置里已有的 `local`、空值、缺省值一律读作**未配置**，不改写数据库。
未配置时记忆生成按现有逻辑退回备用时间线（感知数据照常保存），助手提示需要选择模型。proto 里本机来源的枚举值与 `local_model_tag` 标为 reserved，不复用编号。

**本地调用与远程外发**：以服务地址判定，与现有推理客户端的规则相同——Unix socket、`localhost`、`127.0.0.1`、`::1` 是本机；其他地址（包括局域网）都是远程。

| | 本机服务 | 远程服务 |
|---|---|---|
| 记忆生成的访问主体 | `onDevice:<模型>`（与原来的本机模型相同：L4 之外的全部） | `cloudEngine:<模型>`，需要用户确认发送范围 |
| 外发闸门（凭据替换、L4 规则） | 不经过 | 经过 |
| API Key | 可空 | 可空（服务自己决定是否要求） |

**向量（D1）**：Hub 的 `retrieval.Embedder` 接口、索引与混合检索不变，只把实现从推理服务换成 OpenAI 兼容的 `/v1/embeddings`
（覆盖 OpenAI、Ollama、llama.cpp、LM Studio 等）。配置是 base URL、模型名与可选的 API Key；没有配置时没有 embedder，检索只用关键词。

- 向量按模型标识（`embed:<模型名>`）存放：换模型时旧向量在下一次补算时清掉、全部重算（现有的 `PruneEmbeddings`）。
- 服务不可用：检索退回关键词（现有逻辑）；补算任务失败后按任务调度的退避重试。
- 远程服务：被检索的段落与问题经过外发闸门（现有 `InferenceEmbedder` 在服务不在本机时的做法），并且像云端引擎一样需要用户确认后才调用。
- 已知局限：相似度刻度（`SimilarityRange`）沿用 Qwen3-Embedding 的实测值；Qwen3-Embedding 系列沿用原来的问题前缀，其他模型不加前缀。别的模型的刻度没有实测。

**助手与 MCP 共用检索**：MCP 的 `search_memory` 改用助手同一套检索（`assistant.DatabaseSource` + `retrieval.Index` 的混合检索），
按调用方的访问主体同步与读取。每个访问主体一个索引文件（索引里的记录由主体的授权决定，共用一个文件会互相覆盖）；删除后的清理覆盖所有索引文件。
MCP `search_memory` 的结果顺序因此从"记忆与活动交替"变为按得分排序，`docs/mcp.md` 同步更新。

## 6. 升级路径

| 起点 | 新版本的行为 |
|---|---|
| v0.3.x（单进程，Swift 持有数据库） | 第一次启动时 App 经监管进程运行 `amai-hub adoption run` 接管（现有流程）。App 不再用 Swift 打开数据库 |
| `refactor/host-client` 的构建（Hub 已接管） | 直接使用；`inference.*` 运行文件由监管进程清理；Hugging Face 缓存不碰 |
| 全新安装 | Hub 建库并写入"数据库是记忆的真相"标记 |
| v0.2.x（只有 Markdown 记忆或旧抽取结果，没有主数据库） | 拒绝接管，界面说明需要先安装 v0.3.x 完成迁移；不创建数据库、不动旧数据 |
| 回滚到 v0.3.x | `amai-hub adoption rollback`（reverse）不变 |

## 7. 阶段

先删除、再搬目录、最后改名：改名只涉及留下的代码，搬目录也不带死代码。每个阶段独立提交、各自验收。

| 阶段 | 内容 | 验收 |
|---|---|---|
| 0 | 在 `refactor/host-client` 上修复：Hub 全新安装不写真相标记；Go 接管把 v0.2.x 的旧数据当成全新安装。修正 `switch-to-host.md` 的状态行。再并入本分支 | 新增测试：全新安装后连续启动；v0.2 数据被拒绝 |
| 1 | Hub：删除推理客户端与本机来源，新增"未配置"；外部服务的本机/远程判定与可空 API Key；OpenAI 兼容的 embedder 与设置；MCP 检索改用共用的检索；e2e 测试的假模型改为假的 HTTP 服务 | `go test -race ./...`（两种构建标签）；Benchmark（Host 驱动，离线） |
| 2 | Node：只保留 Hub 模式（删开关 `hostReadPath` 与进程内分支）；删除本地模型的界面、下载与 MLX；设置与 Onboarding 加外部服务与向量配置（可跳过）；启动判定不再打开数据库，v0.2 数据的拒绝界面；监管进程不再启动 `amai-inference`；走查改用固定数据 | Swift 测试；起真实 Hub 的测试；监管进程在合成的 v0.3.0 库上接管；隔离实例上走查界面 |
| 3 | 删除 Swift 后端：抽出值类型模块；删除约 25 个 target；`amai-mcp` 缩成转发程序；Benchmark 只留 Host 驱动、基线改用 Host 运行；删除开发用命令行，冻结 Go 的测试库；删除依赖（MLX 系列、swift-huggingface、swift-transformers、MCP swift-sdk） | 全部 Swift / Go 测试；Benchmark 对比；`verify-bundle.sh` |
| 4 | 搬目录（§3）：先一次纯 `git mv` 的提交，再提交路径修正 | 干净的 worktree 里完整构建与测试；重新生成协议代码与之前一致 |
| 5 | 改名（§4） | `buf breaking` 通过；旧包遗留的 `amai-host` 进程在升级时能被识别；全部测试 |
| 6 | 文档与 ADR；发布说明草稿 | 文档与实现一致 |

部署到日常实例与合并都要用户确认，并且排在 `refactor/host-client` 的观察期与合并之后。

## 8. 进度

（每个阶段完成时记录：提交、测试结果、实测数据、遗留问题。）

### 阶段 0（2026-12-20，`c250afc`，在 `refactor/host-client` 上提交后快进并入本分支）

- Hub 全新安装时写下"记忆以数据库为准"的标记（否则 Swift 把 Hub 导出的 Markdown 当成 v0.2 数据）。
- Go 接管遇到 v0.2.x 的旧数据（Markdown 记忆、旧的抽取结果）而没有数据库时拒绝（`adopt.ErrLegacyData`，退出码 4），不建库、不动旧数据。
- 测试：`go test ./internal/adopt ./internal/app ./cmd/amai-host` 通过。

### 阶段 1（2026-12-20，Hub）

**改了什么**

- 删除 `internal/llm/inference`（推理服务的客户端与线上格式）及其向量（`spec/llm/inference-wire.jsonl`）。`host.toml` 的 `inference` /
  `inference_token_file` 与对应的环境变量仍然认得（旧配置不报错），启动时记一条"已忽略"的警告。
- 模型来源：本机来源删除，新增"未配置"（`mode` 为空串）。旧设置里的 `local`、空值与未知取值读作未配置，不改写数据库；
  `localModelTag` 解码时忽略、下次写入时不再写出。proto：`MODEL_SOURCE_LOCAL`、`local_model_tag`、`ASSISTANT_READINESS` 4、
  `MEMORY_ENGINE_READINESS` 2 标为 reserved；新增 `MEMORY_ENGINE_READINESS_NOT_CONFIGURED`。`buf breaking`（WIRE_JSON）通过。
- 本机 / 远程（D9）：`domain.IsOnDeviceURL`。OpenAI 兼容接口指向回环地址时：不外发（访问主体 onDevice、不经外发闸门、不需要确认）；
  自定义端点不强制要求 API Key（缺省端点仍要求）。按需分类在这种情况下同样可用，访问主体是本机、不需要授权。
- 向量（D1）：`openaicompat.EmbeddingClient`（`POST {base}/embeddings`）+ `retrieval.ServiceEmbedder`（标识 `embed:<模型>`、
  Qwen3-Embedding 的问题前缀、远程时过外发闸门）。设置 `embedding{base_url, model, confirmed_remote}`、凭据 `embedding`、
  `EmbeddingStatus`（NOT_CONFIGURED / READY / REMOTE_NOT_CONFIRMED）。远程服务按地址确认，换地址要重新确认。
- 后台任务的推迟只看 Hub 自己的助手与 Client 的提示（原来还问推理服务"最近有没有交互式请求"）。
- MCP `search_memory` 改用与助手相同的检索（`assistant.DatabaseSource` + 混合检索），每个客户端一个索引文件
  `index/recall/<主体标识的散列>.sqlite`；启动时打开已有的全部索引，删除后的清理覆盖每一个，恢复备份与回滚接管时整个目录丢弃。
  字段不变，顺序改为按得分；没有索引时退回原来的关键词检索（Swift 的差分黄金文件仍然校验这条路径）。`docs/mcp.md` 已更新。
- e2e：假推理服务换成回环地址上的假 OpenAI 兼容服务（对话 + 向量），并验证没有发送 Authorization、向量服务被调用。
- `spec/llm/model-config.jsonl` 按 Hub 的新语义改写（`local` 等的期望改为未配置）；生成器的这一节不再与 Swift 的输出相同，已注明。

**测试**：`go vet ./...`（两种构建标签）、`go test ./...`、`go test -tags amai_testcontrol ./...` 通过；`go test -race ./...`
（31 个包）与 `go test -race -tags amai_testcontrol ./...`（32 个包）全部通过，没有数据竞争。偶尔出现的失败是 `internal/agent` 的 `TestRunHost_ConcurrentUseIsSafe`：它在 `HEAD`（本阶段之前）上同样不稳定（20 次失败 5 次，
1 毫秒的取消时机），与本阶段无关，没有改。

**Benchmark（Host 驱动，离线，`20261220-194353-ps-phase1-host-offline`）**：隐私硬性条件全部通过（禁止采集 0、敏感泄漏 0、
越权访问 0/224）；与 `20261216-042437-hc-host-r3` 相比持平 66、变差 3。变差的三项都是 K=1 的屏幕记录检索（Hit@1 72.2% → 58.3%，
Precision@1 同，Recall@1 32.0% → 29.9%），K≥3 全部持平。这条检索（`SearchObservations`）本阶段没有改动；它按 `last_seen DESC, id`
排序（按时间、不按相关度），第一条是哪一条取决于合成采集的时刻，运行之间本来就会变：r3 的三次重复是 9/12、9/12、8/12。
用阶段 0 的提交 `c250afc` 构建的 Host 在同样条件下只跑 accessibility 一项是 8/12，本阶段的 Host 是 6/12，K≥3 两边相同。
结论：没有归因于本阶段的退化；Hit@1 的波动记为 Benchmark 的已知噪声。

**遗留**

- Swift 侧（Node）的 proto 还没有重新生成，Node 仍可能发 `MODEL_SOURCE_LOCAL`（Hub 当作不认识的来源拒绝）：阶段 2 处理。
- 相似度刻度沿用 Qwen3-Embedding 的实测值（§5 的已知局限）。
- 远程向量服务下，每个 MCP 客户端的索引各自计算向量（同一段文字按客户端各发一次）；客户端很少，暂不共享向量缓存。
- MCP 检索与助手一样只返回得分足够高的条目：一长串关键词里只命中一两个的条目不再返回（关键词检索时会返回）。

### 阶段 2（2026-12-20，Node，`43476e3`、`743b56f`、`7353f00`）

**改了什么**

- App 只有 Hub 模式：删除开关 `hostReadPath` 与全部进程内分支（`AppModel` 2219 → 约 1450 行），App 不再打开主数据库。
  删除时间段的顺序是：这台设备的原始缓冲 → 发件箱（与上传互斥，换成缺口）→ Hub；不再经过 `EraseCoordinator`。
- v0.2 的数据：Hub 接管以退出码 4 拒绝时，监管进程记为 `Failure.legacyData`，菜单与主窗口说明要先装 v0.3.x 完成迁移，并给出
  下载页面的入口；不重试、不记录。升级窗口、`UpgradeController`、`--verify-migrate` 删除（`UpgradeRemnants` 的清理入口保留）。
- 本地模型：设置页、下载、推理检查与 MLX 的使用全部删除；`Amai` target 不再依赖 `AmaiInference`、`AmaiAgent*`、
  `AmaiMemoryAgent`、`AmaiMemoryMigration`，包里没有程序再链接 MLX，`bundle.sh` 不再附带 `mlx.metallib`（`verify-bundle.sh`
  检查它不存在）。监管进程不再启动 `amai-inference`；升级上来时结束上一版本留下的推理进程（只认包里原来的路径），删除它的
  socket、令牌与日志。
- 模型来源（D9）：API Key / 外部模型服务（自定义端点的 Key 可空，界面区分本机与远程）、ChatGPT、Claude Code。旧配置里的
  `local` 读作"未选择"。向量服务（D1）：设置页「助手」与引导的助手页（可跳过），远程地址保存前确认。
- `config.json`：App 只改写自己的几段，其余的段原样保留（回滚到 v0.3 时仍能读到原来的设置）。
- `amai-mcp` 总是转发给 Hub，只有 `--in-process` 时才在进程内运行。
- 隔离预览改用内存里的合成数据（`Sources/Amai/Preview/`），不打开任何数据库、不读开关；助手检查、助手访问检查与推理检查删除。
  预览里不能导出 Markdown / JSON，修改不跨启动保留（`docs/architecture.md` 已说明）。

**测试**

- Swift 全量：1812 个测试，1811 通过。失败的一项是 `HostReadySyncTests` 的时序测试（60 毫秒内至少重试两次），满负载时只重试了
  一次；单独运行 5 次全部通过，代码与测试本阶段都没有改，记为已有的不稳定测试。
- 起真实 Hub 的 Swift 测试（`AmaiBenchmarkTests` 中 Host 相关的 9 个套件）全部通过，其中包括监管进程在合成的 v0.3 库上接管、
  `kill -9` 后重启。两处期望随阶段 1 更新：Hub 不再认 `mlx:` 引擎；MCP 子进程测试显式加 `--in-process`。
- 新增：监管进程把接管的退出码 4 记为 `legacyData` 且不启动 serve；清理旧推理服务的进程与文件。
- 本阶段没有改 Go 代码，没有重跑 Go 测试。
- `verify-bundle.sh`：正式变体与开发变体的包都通过（没有 `amai-inference`、没有 `mlx.metallib`）。
- 走查（开发变体的包，内存合成数据）：主窗口完整走查中、英、日三种语言的流程检查各 41 项全部通过；引导与设置的截图逐页检查，
  记忆模型页三种来源、助手页的向量服务正常显示。正式安装（`com.amai.app`）的偏好设置没有变化；开发变体被走查改动的主窗口位置已恢复。

**遗留**

- 预览里没有 Hub，向量服务一栏显示"连不上 Amai Host"。
- `docs/release.md` 等文档里关于 `amai-inference`、`mlx.metallib` 与本地模型集成测试的段落：阶段 6。
- 界面文字仍是"Amai Host"：阶段 5 统一改名。

### 阶段 3（2026-12-20，删除 Swift 后端，`68b596c` … `56ebce5`）

**改了什么**

- 删除 Swift 后端：主数据库、Bridge、记忆生成、助手、隐私分类、云端客户端、内置推理与它们的评测和开发用命令行
  （`AmaiStore`、`AmaiBridge`、`AmaiMemory*`、`AmaiAgent*`、`AmaiAssistant`、`AmaiCloud`、`AmaiPrivacy*`、`AmaiQAEval`、
  `AmaiExtraction*`、`AmaiInference*` 等）。`Package.swift` 从 41 个 target、23 个测试 target 减到 18 个与 10 个；
  外部依赖只剩 GRDB（只给 `AmaiHostIngest` 的发件箱）与 swift-protobuf，`Package.resolved` 从 19 个包减到 2 个
  （MLX 系列、swift-huggingface、swift-transformers、MCP swift-sdk 等全部移除）。
- 界面与 Hub 客户端仍要用的值类型抽到 `AmaiModels`（只依赖 `AmaiCore`）；只有后端用到的类型与辅助函数一并删除。
  隔离预览的内存数据搬到 `AmaiPreviewStore`，界面测试改在它上面跑。
- `amai-mcp` 只转发给 Hub（没有进程内模式）；`amai-agent-relay` 删除，打包与检查脚本随之更新。
  `verify-bundle.sh` 新增冒烟测试：在临时 Hub 上签发令牌，`amai-mcp` 经它握手并列出只读工具。
- Benchmark 只有 Host 驱动（`amai-bench` 不再有 `legacy`、`--driver`、`mcp-relay`、`memory17`）；QA 的 Judge 改用本机 Claude Code
  （`ClaudeCodeJudge`，与原来的 Claude Code 客户端同样的参数）。
- 生成跨语言参照的 Swift 程序删除，Go 侧的向量与差分数据（`spec/`、`host/internal/*/testdata`）改为冻结的参照：README 与测试
  注释写明最后能重新生成的提交是 `171ff95`。界面的隐私等级例子（`PrivacyTopicExamples`）新增与 `spec/privacy/strings.json` 的逐字比较，
  它与 Hub 的提示词核对的是同一份文件。
- 原来与进程内实现比较的测试，先在 `171ff95` 上录下进程内一侧的结果（冻结的 v0.3 库、7 份 JSON 参照、入库投影），核对与 Host
  一侧相同之后才删除后端；`verify-host-adoption.sh` 改用冻结库。
- String Catalog 删去 484 条源码已不存在的条目（本阶段 46 条，之前阶段留下的 438 条）；保留的 964 条没有改动。

**测试**

- Swift 全量：598 个测试（阶段 2 是 1812 个，差额是随后端删除的测试），597 通过。失败的一项仍是 `HostReadySyncTests` 的时序测试，
  单独运行 3 次全部通过（已知的不稳定测试，见阶段 2）。
- Go：`go vet`（两种构建标签）通过；`go test -race ./...`、`-tags amai_testcontrol` 全部通过；`-tags amai_faultinject` 有一项失败：
  `TestRunHost_ConcurrentUseIsSafe`。它在 `171ff95` 上同样约有一半的次数失败（10 次里 3–9 次），本阶段没有改 Go 的代码：
  取消只在之后有调用经过检查点时才生效，8 个工作协程常在 1 毫秒的取消之前就做完了。记为已有的不稳定测试，没有在本阶段改。
- Benchmark（Host 驱动，离线）：`20261220-222603-ps-phase3-host-offline` 对 `20261220-194353-ps-phase1-host-offline`：
  变好 8、变差 1、持平 108。变差的是屏幕记录检索 Recall@1（29.9% → 25.7%），Hit@1/5/10 与 Recall@5/10 完全相同；同样代码的历次
  运行这一项在 21.5%–33.4% 之间（25.7% 出现过多次），判为同分结果排序的波动。变好的是感知阶段的 CPU 与能耗（−14%）和检索阶段
  的平均内存（−10%）。隐私硬性条件全部通过（越权访问 0/224）。
- `verify-bundle.sh`：正式变体与开发变体的包都通过（29 项，含新的 `amai-mcp` 冒烟测试；包里只有 `Amai`、`amai-host`、`amai-mcp`）。
- 走查（开发变体的包，内存合成数据）：主窗口完整走查中、英、日与大数据量、`flow-zh` 的流程检查各 41 项全部通过；空数据 9/19，失败的 10 项都需要已有的证据、人物或列表项，与之前基线的结果逐项相同。引导（中、英）与设置（中、日）正常。部分截图失败（`screencapture` 报 could not create image from window，同一个包重跑时 27 → 18、9 → 0），与流程检查无关，判为截图环境的偶发问题。正式安装（`com.amai.app`）的偏好设置没有变化；开发变体的已从走查前的快照恢复。

**失去或变弱的覆盖**

- 进程内的 `memory17`、Benchmark 的事后识别统计、MLX 的 QA Judge。
- 读路径、Host SUT、模型条目、入库等价性改与冻结参照比较：参照不能重新生成，图像像素摘要是在 macOS 27.2.1 上录的。
- 助手测试从空的 Hub 启动，不再覆盖"在接管的库上跑助手"。
- `HarnessReferenceTests` 的 `direct` 场景不再比较记忆、事实性、一致性、问答与模型用量（录制时的脚本只在进程内存在），这些由
  `HostModelItemsTests` 的冻结参照与 `ScoringTests` 覆盖；`scriptedGeneration` 不再检查"写对事实、证据落在正确的窗口"的正向情形。
- E11 开发集不再与 Swift 的定义逐窗口比较（JSON 是唯一的定义）；经接口与直接调用的隐私分类对照删除。
- 界面测试：读取时的授权执行改由 Hub 负责，`PreviewData` 不重现；导出的 Markdown / JSON 内容检查删除（导出由 Hub 渲染，Go 的差分测试覆盖）。
- `HostSUTTests` 不再覆盖"Host 用不了的引擎会写下失败记录"。

**遗留**

- Benchmark 的基线指针仍是 `20261216-035007-baseline-hc-inprocess-r3`（进程内驱动，已不能重跑）。改成 Host 驱动的基线需要一次
  带模型的完整运行（`--repeat 3`，约 35 分钟，经本机 Claude Code 发送合成数据），等用户决定。
- `eval/benchmark/datasets/synthetic/legacy/` 里除 `ocr-samples.json` 外的三份数据已没有代码使用；历史运行按摘要引用它们，暂时保留。
- 两项不稳定的测试（`HostReadySyncTests` 的固定等待、`TestRunHost_ConcurrentUseIsSafe` 的取消时机）随测试执行策略（AGENTS.md §8.1，`scripts/test.sh`）一起修复：前者改为等到重试过两次，后者在结束前补上执行器总会经过的检查点。修复后全量 Swift 598 个全部通过，该 Go 测试连续 40 次通过。
- 文档（阶段 6）：`docs/architecture.md` 的模块表（`AmaiModels`、`AmaiPreviewStore`）、`docs/benchmark.md` §7.5、`docs/release.md`。

### 阶段 4（2026-12-20，搬目录，`ee204dd`、`b94c843`、`c7da4d8`）

**改了什么**

- `ee204dd` 只有 `git mv`（1198 个文件，内容零改动），按 §3：`host/` → `src/hub/`；`spec/` 的十组向量 → `src/hub/testdata/spec/`，
  `spec/textrules` → `src/proto/conformance/textrules`；`proto/` 与 `buf*.yaml` → `src/proto/`；`Package.swift`、`Package.resolved`、
  `Sources`、`Tests`、`Resources` → `src/node/macos/`；`Apps/AmaiIOSPoC` → `src/node/ios-poc`；`samples` → `eval/samples`；
  `packaging` → `scripts/packaging`；`screenshots` → `docs/assets/screenshots`。不在 git 里的 `.swiftpm` 与 iOS PoC 的本机配置随目录一起搬。
- `b94c843` 路径修正：Go 模块改为 `github.com/Penrose0v0/Amai/src/hub`（`go.mod`、全部 import、proto 的 `go_package`、测试控制模板的改写、
  `build-host.sh` 的 ldflags）；buf 配置放在 `src/proto`，从仓库根目录用 `--template src/proto/buf.gen*.yaml` 生成；脚本改为
  `--package-path src/node/macos --scratch-path .build`，构建产物仍在根目录的 `.build/`（回滚副本 `.build/Amai.app` 的位置不变）；
  `switch/build-official.sh` 同时认新旧两种布局（切换时检出的可能是旧提交）；测试里的相对路径与注释里的路径随之更新；新增 `src/agent/README.md`
  （只写边界：独立于 Hub / Node，只经 Hub 的 MCP 以 `external:…` 主体读记忆，不直接打开数据库、不接触原始数据）。
- `c7da4d8` 现行文档（architecture、release、benchmark、mcp、switch-to-host、roadmap 与各 README）里的路径；`verify-host-adoption.sh`
  构建故障注入版 Hub 时仍 `cd host`，改为 `src/hub`。`docs/host-client-architecture.md` 的路径留到阶段 6；审计、ADR、
  `refactor-plan.md` 与实验记录是历史记录，不改。
- 根目录现在是 `AGENTS.md`、`README*`、`LICENSE`、`src/`、`eval/`、`scripts/`、`docs/`；`design/`、`dist/` 在 `.gitignore` 里，原样保留。

**测试**

- 重新生成协议代码：Swift 与之前逐字节相同；Go 只差 `go_package` 的模块路径与两处 proto 注释（改了注释源再生成，没有手改生成代码）。
  `buf lint` 通过，`buf breaking`（对 `171ff95` 的 `proto/`，WIRE_JSON）通过。
- 干净的 worktree（`b94c843` 的新检出）里 `scripts/test.sh` 全量：Swift 598 个全部通过；Go `vet` 与 `test -race`（含两种构建标签的包）全部通过；
  用时 6 分 46 秒。
- 正式变体的 release 包（`bundle.sh release`，输出到临时目录）：`verify-bundle.sh` 29 项通过；`verify-host-adoption.sh` 三种安装情形全部通过。

**遗留**

- 二进制仍叫 `amai-host`、Swift target 仍叫 `AmaiHost*`（阶段 5 改名）。

### 阶段 5（2026-12-21，改名 Host → Hub、Client → Node）

**改了什么**

- 二进制 `amai-host` → `amai-hub`（`src/hub/cmd/amai-hub`）；脚本 `build-host.sh` → `build-hub.sh`、`verify-host-adoption.sh` →
  `verify-hub-adoption.sh`；Swift target `AmaiHostClient` / `AmaiHostIngest` / `AmaiHostReadPath` / `AmaiHostSupervisor`（及测试 target）
  → `AmaiHub…`，文件名随之改；App 与 Hub 之间的环境变量 `AMAI_HOST_*` → `AMAI_HUB_*`；`amai-hub mcp` 的 `--start-host` 等参数、
  `amai-bench --host-binary` → `--hub-…`；日志类别 `host-ingest.*`、`host-client.auth` → `hub-…`；代码标识符、注释与界面文字里的 Host → Hub。
  注释里表示设备角色的 Client → Node（HTTP、MCP、模型等通用意义的 client 不动）。
- 用一个区分代码、注释与字符串的脚本批量替换，字符串只在核对过的范围里改。**不改**：§4 表里的持久化与线上名称（数据目录里的
  `host.*` 文件、`host-run/`、数据库表与列、lineage 与 `declared_by` 的取值、钥匙串服务与标签、UserDefaults 的 `host*` 键、
  管理接口 `/v1/admin/host-settings`、错误原因码）；proto 一个字也没改（消息名 `HostSettings` 也保留：改名在线上不可见，
  但 `buf breaking` 按类型全名比较，判为不兼容）；"host" 是别的意思的地方（`agent` 的运行宿主 RunHost、HTTP 的 `Host` 头与 URL 的主机名、
  ChatGPT 的 `ext_agent_host_id`、`Host.current()`）；进入模型上下文的文字（privacy、memorygen、assistant、overview、llm 的字符串一律不动，
  隐私标准里就有 "internal host names"）；Benchmark 结果里的名字（指标变体"进程=Host"、驱动名 `host`、指标定义，
  `StageResources` 用 CodingKeys 把 JSON 键固定为 `host`），改了就与已有的运行结果和基线对不上。
- 升级：App 的监管进程按 `host.pid` 结束上一次留下的进程时，也认旧包里的 `amai-host`（同目录、改名之前的名字）；
  结束按需启动的 Hub 时也认进程名 `amai-host`。新增测试 `aHubLeftRunningUnderItsFormerNameIsReaped`。
- 外部客户端的配置不用改：`amai-mcp` 照样接受改名之前的 `--host-binary`、`AMAI_HOST_BIN`、`AMAI_MCP_HOST_IDLE`，
  Hub 位置的变量（`AMAI_HOST_DATA_DIR` 等）也照样读（新名字优先）。新增测试在 `HubForwardingTests`。
  自己运行 `amai-host serve` 的外部 Hub 要换成 `amai-hub`，环境变量随之改名（发布说明里写明）。
- `scripts/switch/`（观察期的切换与采样，操作已部署的实例）两种名字都认，采样里的角色名保持 `amai-host`，前后的样本可以接着比。
- 界面：9 条文字里的 "Amai Host" / "Host" 改为 Hub，String Catalog 的键与英、日译文一起迁移（译文里同样只换这个词）。
- 现行文档（AGENTS.md、architecture、release、benchmark、roadmap、各 README）里改了名的脚本、二进制、target、环境变量与参数；
  概念上的措辞与 `host-client-architecture.md` 留到阶段 6。
- 顺带修复：`HubIngestEquivalenceTests` 的冻结参照是 2026-12-20 录的，合成流的时间却相对于运行那天（三天前的上午十点），
  第二天起时间全部差一天。比较前把参照里的时间按两次基准的差平移（图像文件各自读自己的路径，不受影响）。
- 顺带修复 `scripts/switch/selftest.sh` 的三处：阶段 4 搬目录漏改的 `Resources/Info.plist` 路径；钥匙串清单的检查只看那个不存在的前缀
  （设备密钥的固定服务名在装过 Hub 模式 App 的机器上本来就存在，2026-12-19 日常实例切换之后这一项在本机必然失败）；
  macOS 的 `TMPDIR` 以 / 结尾，沙盒路径里的 // 与子进程看到的 `$PWD` 对不上。

**测试**

- 协议：proto 没有改动；重新生成的 Go 与 Swift 代码只有注释不同（来自 proto 注释里的 Host → Hub）。`buf lint`、`buf breaking`（对 `171ff95`）通过。
- `scripts/test.sh` 全量：Swift 599 个测试里 2 个失败，都已修复，单独重跑通过——测试里期望的 Benchmark 结果标签被改成了"进程=Hub"
  （产品代码保留"进程=Host"，改回测试）；入库等价性测试的日期问题（见上）。Go `-race` 一个失败：测试里期望的缺省数据目录名
  被改成了 amai-hub（目录名 `Amai-Host` / `amai-host` 是持久化的名字，没有改），改回后重跑通过；两种构建标签的包全部通过。
- 正式变体的 release 包：`verify-bundle.sh` 29 项通过；`verify-hub-adoption.sh` 三种安装情形通过（脚本里期望的 lineage 取值
  `host` 先被替换成了 hub，改回）；`scripts/switch/selftest.sh` 7 项通过（修复见上）。
- 开发变体的包：`verify-bundle.sh` 通过；走查设置页（中、日）与引导（中、英）正常。改过的 9 条文字只在选了需要 API Key 的来源或
  Hub 出错时出现，走查的合成状态走不到，由 String Catalog 的同步与 `LocalizationTests`（三种语言齐全、占位符一致）覆盖。
  开发变体的偏好设置已从走查前的快照恢复；正式安装（`com.amai.app`）的没有变化。
- 没有运行 Benchmark：本阶段不改感知、入库、检索、记忆生成、提示词与隐私分类的行为；评测框架的改动（结果的 JSON 键与标签保持不变）
  由 `SUTInterfaceTests`、`HarnessReferenceTests` 覆盖。

**遗留**

- `scripts/switch/switch-daily.sh` 检查安装包时仍要求有 `amai-inference`（阶段 2 已删除），部署本分支之前要改；它与观察期的
  `observe.sh` 是 `refactor/host-client` 部署用的工具，阶段 6 一并整理。
- 观察任务 `com.amai.observe` 自 2026-12-19 起每小时都失败（运行 18 次，只记下一条样本，退出码 126），与本分支无关：
  launchd 下的 bash 很可能读不到 ~/Desktop 里的脚本（文件夹权限）。涉及日常实例的部署，等用户决定。
- 文档的概念措辞（Host / Client → Hub / Node）与 `docs/host-client-architecture.md` 的路径留到阶段 6。

### 阶段 6（2026-12-21，文档、ADR、发布说明与部署脚本，`b5cc15c` … `a95c55b`）

**改了什么**

- 观察任务（用户 2026-12-21 要求修复）：launchd 下的进程没有读 `~/Desktop` 的权限（TCC），直接运行仓库里的脚本时 bash 以 126 退出
  （`Operation not permitted`，用一个临时的 launchd 任务把错误输出写到文件后确认）。plist 改为运行复制到 `Amai-observation/` 的副本，
  错误输出写到 `observe.err`；已重新安装，`launchctl kickstart` 后退出码 0、样本完整（进程、磁盘、Hub 状态、doctor）。同时修正
  `observe.sh` 找 Hub 进程的方式：原来按路径取第一个，会取到外部客户端拉起的 `amai-host mcp` 转发进程，现在只认 `serve`。
- `switch-daily.sh`：新增 `upgrade-preflight` / `upgrade` / `upgrade-rollback`，把已是 Hub 模式的 `/Applications/Amai.app` 原地换成新包
  （退出 → `pre-upgrade` 备份 → 原包移进备份目录 → 安装），回滚换回原包，数据库、偏好与外部 MCP 配置都不动。安装包检查不再要求
  `amai-inference`；`verify` 检查运行的 `serve` 来自新包。`selftest.sh` 覆盖升级的往返与 serve / mcp 的区分。
- D5 补做：Go 的 `internal/agent` → `internal/toolloop`，`internal/agentmcp` → `internal/claudecode`（阶段 5 漏了这一项）。用一个按语法树
  改写的小工具只改指向这个包的选择子；错误字符串的 `agent:` / `agentmcp:` 前缀不改（有的会进入模型看到的工具结果）。
- 升级路径的缺陷：v0.3.x 的授权随主数据库接管过来，但对外 MCP 的令牌只在设置页保存授权时签发，升级之后外部客户端连不上。
  App 在每次 Hub 就绪之后新增一步 `mcp-tokens`，给每个有授权、还没有可用令牌的 MCP 客户端签发（`HubMCPTokens.ensureTokens`）。
- ADR-0022（命名、目录、Swift 后端的清理、v0.2.x 先升级到 v0.3.x）与 ADR-0023（移除内置推理、外部模型服务、本机与远程的判定、向量）；
  ADR-0007 标为被取代，0011、0017、0019 追加带日期的说明，正文不改。`AGENTS.md` 改用 Hub / Node 并更新 §11 的状态。
- 现行文档按实现更新：README（三种语言；当前发布版本仍是 v0.3.0，与下一个版本不同之处单独标出）、product、memory、mcp、qa-eval、
  architecture（模块表、接管、模型接入、§11.6 持久化名称对照表）、benchmark、release、roadmap、`src/hub`、`src/proto`、`eval/benchmark`
  的 README。`host-client-architecture.md` 开头加一段说明它是旧名称下的记录。cask 模板不再说"zap 之后重装会再导入""会迁移 0.2.x"。
- 发布说明草稿 `docs/releases/unreleased.md`（2026-12-25 随 v0.4.0 改名为 [`v0.4.0.md`](releases/v0.4.0.md)）。
- 与计划不同的一处：§5 写的"Unix socket 是本机"没有实现，OpenAI 兼容的客户端只接受 HTTP 地址，本机判定是 `localhost` 与回环地址。
  ADR-0023 按实现写。

**测试**

- `go vet` 与 `go test -race`（全部包，两种构建标签）在 D5 之后全部通过。
- Swift 全量（`scripts/test.sh swift`）在最终代码上：600 个测试全部通过（5 个是标记为已知问题的测试）。
  令牌补发的新测试在 `HubMCPForwardingTests`（起真实 Hub）。
- `scripts/switch/selftest.sh`：7 项全部通过（新增升级的往返一项）。
- 日常实例的升级路径在合成数据上演练（`c486d87` 的 `amai-host` 接管冻结的 v0.3 库、助手设为本机模型、`host.toml` 里有推理服务的配置
  → 新的 `amai-hub` 打开：推理配置记"已忽略"、记忆模型保持 Claude Code、助手读作未配置、向量未配置、完整性检查通过 →
  再用旧的 `amai-host` 打开：照常服务、数量一致）。`c486d87` 到本分支没有新的数据库迁移。
- 没有运行 Benchmark：用户 2026-12-21 决定暂不重录带模型的基线；阶段 1、3 的离线运行没有退化，本阶段的代码改动（包改名、令牌补发）不影响评测的阶段。

**部署（2026-12-21，用户确认后）**

- 日常实例 `/Applications/Amai.app` 从 `c486d87` 升级为 `a95c55b` 的正式包（`switch-daily.sh upgrade` → `launch` → `verify`）。备份
  `Amai-backups/pre-upgrade-20261221-132358`（原包在其中的 `replaced-Amai.app`，回滚用 `upgrade-rollback`）。Hub 直接打开已接管的库，
  `verify` 全部通过：感知次数 156071 → 156075、完整性问题 0、钥匙串条目不变、经 `amai-mcp --client claude-code` 的 `tools/list` 返回 6 个工具。
- `verify` 的 MCP 检查原来总是失败：非交互的 bash 把后台命令的标准输入换成 `/dev/null`，`amai-mcp` 收不到请求（手动运行正常）。
  改为显式 `0<&0`，`selftest.sh` 7 项通过。
- 观察期 13:28 重新开始：`c486d87` 的 13 条样本另存为 `samples-c486d87.jsonl`，新的第一条样本完整，Hub 一行是 `amai-hub serve`。
- 用户在 App 里要做的：助手的模型来源（原来是内置的本机模型，升级后显示未配置）；可选配置外部向量服务（未配置时只用关键词检索）。

**遗留（需要用户决定）**

（带"→"的几条 2026-12-24 已处理。）

- `brew uninstall --zap` 之后重装：Markdown 导出留在 `~/.amai/memory`，新版本把"有 Markdown、没有数据库"当成 v0.2.x 的数据而拒绝，
  并提示先安装 v0.3.x（v0.3.0 会重新导入）。导出与 v0.2 的记忆文件格式相同，没有可靠的区分标记。cask 的说明已如实写明要先移走目录。
  → 导出目录现在带标记文件 `.amai-export.json`，对得上的导出不再当作 v0.2 的数据（[release.md](release.md)「卸载时删除与保留的数据」）。
- 只有 v0.2 数据、接管被拒时，引导完成过的用户的采集可能照常写进发件箱（`AppModel` 没有因 `legacyData` 停止采集）；未验证。
  → 确实如此，已修复：接管因此被拒时采集停下，这次运行里不再开始。
- 代码里的残留说法：`settings.proto` 中 `AssistantSettings.model` 的注释仍提到 `local_model_tag`；`amai-hub adoption rollback` 的输出仍提示
  "关掉 hostReadPath"（只对 `refactor/host-client` 的构建有意义）；`AmaiCore` 的 `Observation` / `ActivitySegment` 已无人使用。→ 都已清理。
- `eval/benchmark/run-gpu-batch.sh` 已不能运行（→ 已删除）；`eval/memory/` 的场景文件已无代码读取；README 的模型页截图是 v0.3.0 的界面。
- `--build-system native` 当初是为绕开 MLX 的 `.metal` 文件，这个原因已经不存在；缺省构建系统能否使用没有验证。
