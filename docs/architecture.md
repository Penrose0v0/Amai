# Amai 系统架构

> 状态：草案（2026-10-19 初版；2026-12-06 按 ADR-0017 更新；2026-12-21 按 ADR-0022 / 0023 更新为 Hub–Node 的现状）。描述整体架构、模块职责、数据契约与进程模型。技术栈选型见 [decisions/0002-tech-stack.md](decisions/0002-tech-stack.md)。
>
> **v0.3.0 起只有一套数据架构（ADR-0017）**：窗口级感知 → 封装与入库 → SQLite 主数据库 → 记忆生成，Markdown 是导出。这套架构来自 2026-11 的底层重构（ADR-0013 / 0014 / 0015；过程、实验与实测数字见 [refactor-plan.md](refactor-plan.md)）。v0.2.1 及更早的管线（整屏截图 → 本地视觉模型抽取 → 同步与整理写 Markdown）已随 Swift 后端删除；v0.2.x 的数据要先由 v0.3.x 在应用内迁移，新版本拒绝直接接管（§2.8，ADR-0022）。

> **Hub–Node 架构（ADR-0019 / 0020 / 0021，名称与仓库结构见 ADR-0022，模型接入见 ADR-0023）**：1 Hub + N Nodes。Hub 是 Go 程序 `amai-hub`（`src/hub`），是唯一打开主数据库的进程；macOS Node 是 Swift 的菜单栏应用（`src/node/macos`），负责感知、封装、发件箱与界面，**不打开主数据库、不调用任何模型**；助手由另一个项目 Amai Agent 执行，App 是它的界面（ADR-0030）。一体形态下 App 以子进程启动并监管同机的 Hub（§11.1）。原来 Swift 的进程内后端（主数据库、Bridge、记忆生成、助手、隐私分类、云端客户端）与内置的本地推理（MLX、`amai-inference`）已经删除，开关 `hostReadPath` 随之删除（实施记录见 [project-structure-plan.md](project-structure-plan.md)，Host–Client 阶段 0–5 见 [host-client-architecture.md](host-client-architecture.md)）。Host / Client 是 2026-12-20 之前的名字，持久化与线上协议里的旧名保留不改（§11.6）。

## 1. 总览

```text
Node（Amai.app，Swift，每台设备）                                   Hub（amai-hub，Go，唯一）
Perception 感知层                    封装（AmaiSealing）             IngestService              主数据库（SQLite）
事件触发（定时兜底）                  凭据脱敏                        复检 L4 与脱敏版本          感知数据 · 活动记录 · 长期记忆 · 笔记 · 人物
截图 · 窗口清单 · 窗口级排除   ──▶  逐块 L4 判定      ──▶ 发件箱 ──▶ 墓碑 · 幂等 · 去重   ──▶  来源关联 · 脱敏后的图像 · 隐私等级与授权
逐窗口文字识别 · 辅助功能读取        图像永久脱敏         （上传）                                    ▲ 工具读写            │ 每 10 分钟
原始缓冲（短期，未脱敏）                                                                     记忆生成（记忆模型）       ▼
                                                                                                                  Markdown 导出（记忆目录）

读取方（每次读取都带访问主体）：主窗口（经 RPC，用户本人）· 外部 Agent（对外 MCP，按客户端授权；驱动助手的 Amai Agent 是其中之一）
横切：Config · PrivacyPolicy · PowerProfile · 外发闸门（Node 的 EgressGate、Hub 的 llm 闸门）· Logging · Clock
```

- **主干不含任何模型**：触发 → 采集 → 文字识别与辅助功能读取 → 封装 → 发件箱 → Hub 摄入 → 主数据库。记忆模型没选或出错时，屏幕记录照常保存并可检索（ADR-0013）。
- **记忆生成挂在主干之后**：Hub 的记忆生成用用户选定的记忆模型读感知数据，写活动记录与长期记忆；写入全部经代码校验。
- **主数据库是唯一的真相**（ADR-0014），只有 Hub 打开它；Markdown 是每 10 分钟更新一次的可读导出，不被读回——直接改导出的文件不会改变记忆，被外部改过的文件不覆盖、记为冲突。
- **读取都带访问主体**（ADR-0015）：用户本人读全部；Amai 自己的引擎读 L4 之外的全部；外部 Agent 必须有授权记录。主体由连接的认证得出，由 Hub 的存储层执行。
- AGENTS.md 的三层职责在这里的对应：感知层 = Node 的 `AmaiPerception`（含不依赖模型的确定性提取）+ `AmaiSealing`（脱敏与 L4 判定）+ `AmaiHubIngest`（发件箱与上传）；入库是 Hub 的 `internal/ingest` 与 `internal/store`；"把感知数据变成活动记录"（抽取）与长期记忆的生成、维护由 Hub 的同一个记忆生成流程完成（`internal/memorygen`，ADR-0013 第 6 条）。

助手（ADR-0030）由独立的 Amai Agent 执行，Amai 提供入口、屏幕、个人记忆与设备：

```text
用户（快捷键） → 助手面板（App，Node）◀── WebSocket：对话、工具调用、审批 ──▶ Amai Agent（本机，或另一台机器）
                    │ 读屏幕：AmaiPerception（交互式读取，与后台采集共用截图 / OCR / AX / 隐私策略）      │ 它的对话、记忆、模型与工具
                    │ 屏幕上下文与截图先在设备上过外发闸门（EgressGate、EgressImageScreening）             │
                    │                                                                                      ▼
                    │ 批准对设备的操作                                     Hub 的对外 MCP：个人记忆（按授权）· 设备（ADR-0031）
                    └────────────────────────────▶ Hub ◀───────────────────────────────────────────────────┘
```

没有启用 Agent 时，面板说明怎样启用，其余功能照常。打开面板之前唯一可能的操作，是辅助功能读不到选区时执行一次目标应用的菜单"拷贝"（随后恢复剪贴板）。详见 §2.6。

## 2. 模块职责

### 2.1 Perception（感知层）

| 模块 | 输入 | 输出 | 职责 |
|---|---|---|---|
| 事件触发（`Trigger/`） | 系统事件计数、应用切换 | 截图请求 | 零权限地轮询系统的事件计数（不读键值），识别点击、输入停顿、滚动停止、应用切换，经调度后请求一次截图；没有任何事件时按固定间隔兜底（默认 10 秒，可配置，按电源档位拉长）。`screen.trigger` 可改回只按固定间隔（`timer`） |
| ScreenCapture | 系统屏幕 | `PerceptionEvent(kind: .screenFrame)`、窗口批次 | ScreenCaptureKit 单帧截图，**每次截取所有已连接的显示器**（省电档同样全部截取，只拉长间隔）；每帧附显示器编号、焦点屏（前台应用面积最大的窗口所在显示器，取不到时用鼠标所在显示器；只用窗口几何）、前台应用元数据、"距上次输入秒数"；去重按显示器独立进行，用 `AmaiCore.ScreenFingerprint`（dHash 判版式 + 128×128 灰度网格判文字变化；写成可与 iOS 共用的形式，但 iOS 原型目前不链接它，另有自己的 dHash）比较；显示器断开时收尾其分段并清除去重状态 |
| 窗口级采集（`Windows/`） | 截图、窗口清单、AX | 窗口批次（`CaptureBatch`） | 窗口清单与窗口级排除（被排除的窗口在截图上涂黑，原始缓冲里的画面也是）、逐窗口的变化检测（没变的窗口沿用上一次的识别结果）、逐窗口文字识别（Apple Vision）、辅助功能整树读取（按应用分档的预算；没有辅助功能权限时只靠文字识别）。批次直接推给下游（封装与发件箱，§2.7）。省电档、用户正在用助手或识别积压时不当场识别，记为待事后识别 |
| FrameStore | 截图帧 | HEVC/MP4 分段 + 帧号 | 原始缓冲里的整屏画面：每块显示器一个写入中的分段（`<时间戳>_d<显示器>.mp4`），每段 600 帧或 600 秒或尺寸变化时轮换；写入中为 `.part`，完成后改名 `.mp4` |
| AudioCapture（未实现） | 系统音频、麦克风 | `PerceptionEvent(kind: .audioChunk)` | 按语音活动切块；静音跳过；来源标记（system / mic）；两者独立开关 |
| InteractionCapture | 焦点变化、空闲时长 | `PerceptionEvent(kind: .interaction)` | 空闲时长（无需权限）、应用 / 窗口切换；**不记录按键内容** |
| 权限（`ScreenRecordingPermission`、`AccessibilityReader`） | 系统权限状态 | 授权状态 | 屏幕录制（必需）与辅助功能（可选）的状态与申请；不信任 preflight 结果，以实际采集成功与否为准 |
| RawSpool | PerceptionEvent | 落盘的原始缓冲 | 按日目录，`events.jsonl` 索引一行一个事件，payload 为视频分段；72 小时 / 2 GB 双上限（可配置），到期自动删除。**未脱敏，只短期保留，不离开这台设备**：供事后识别（`DeferredRecognizer`）取画面。它不是屏幕记录的存储——屏幕记录在 Hub 的主数据库 |

设计约束：
- 可以做**不依赖模型推断的确定性提取**（文字识别、读取 AX 树，ADR-0013）；不做语义理解，不调用任何生成模型。空闲判定也不在感知层做，只记录"距上次输入秒数"。
- 每个采集器可独立启停，缺少某个权限时其余继续工作。
- 采集器必须响应 `PrivacyPolicy` 的"跳过"信号（安全输入、排除应用与窗口、用户暂停），并且 **fail-closed**：排除规则无法确认已生效时宁可丢帧。
- 采集参数（截图间隔、是否当场识别）由 `PowerProfile` 与"能否做重活"的判断统一下发。
- 时间戳使用单调时钟 + 墙钟双记录。

参考依据：Dayflow 验证了 ScreenCaptureKit 单帧截图模式低侵入且不触发系统录屏指示器（[references/dayflow.md](references/dayflow.md)）；事件驱动采集 + AX 文本参考 Screenpipe（[references/screenpipe.md](references/screenpipe.md)），触发方式、AX 预算与识别分辨率的实验依据见 refactor-plan.md §11（E1–E3）。

### 2.2 Extraction（抽取）

v0.3.0 起应用里没有独立的、基于模型的抽取层（ADR-0013、ADR-0017）：

- **确定性提取**（文字识别、辅助功能读取）在感知层完成（§2.1），经封装与发件箱交给 Hub 入库（§2.7）。
- **语义抽取**（这段时间在做什么）由 Hub 的记忆生成在增量运行里完成，产出主数据库里的活动记录（§2.3）。没有可用的模型时，只按屏幕记录写不经模型的占位时间线（`memorygen.FallbackTimeline`）。

v0.2.1 及更早的旧抽取层（`AmaiExtraction`：整屏画面 → 本地 VLM → 活动片段，结果在 `extracted/<日期>/`）已在项目结构重构的阶段 3 删除（ADR-0022）。旧版留下的 `extracted/` 不再被读取，由用户在「设置 → 高级」里决定是否删除（§2.8）。

### 2.3 Memory（记忆）

详见 [memory.md](memory.md)。记忆在 Hub（Go）里，由这几个包组成：

| 包（`src/hub/internal/`） | 职责 |
|---|---|
| `store` | 主数据库 `store/amai.sqlite`：活动记录、长期记忆（含历史版本）、笔记、人物、来源关联、隐私等级与授权、Agent 运行与写入审计；检索、保留与删除（§2.7）。唯一可以导入 SQLite 驱动的包 |
| `memorygen` | 记忆生成：工具目录、写入校验（`writer*.go`）、一次运行（`task.go`）、计划与调度（`planner.go`、`scheduler*.go`，增量与日终，游标在主数据库）、无模型的兜底时间线（`fallback.go`）、引擎的选择（`engine.go`） |
| `toolloop`、`claudecode` | Agent 运行时（预算、参数校验、工具串行、访问主体、写入审计、原生循环、脚本化执行器）；Claude Code 作为执行器时的内部 MCP 入口 |
| `export` | 主数据库到 Markdown 与 JSON 的导出（格式与 v0.3 的 Swift 实现逐字节相同，由差分测试保证） |

运行时的行为：

- **增量运行**：约每 20 分钟一次，把新的屏幕记录整理成活动记录；长期记忆只在有明确依据时写。这段时间没有采到内容（暂停、全被隐私策略跳过）时不调用模型，只由规则写下空白时段。内容多的时候分小批：一批最多 200 份不同的内容（识别出的文字与辅助功能各算一份），超出步数、预算或时间之后下一批减半（`memorygen/scheduler_batch.go`）。
- **日终运行**：覆盖完整的一天，生成、更新与合并长期记忆。
- **引擎**是用户选的记忆模型（三种来源，`memorygen.EngineFactory`，ADR-0023）：Claude 订阅走 `claudecode.ClaudeCodeExecutor`（内部 MCP 入口在回环地址上，一次性令牌），API Key（含外部模型服务）与 ChatGPT 订阅走 `toolloop` 的原生循环，模型先包上外发闸门（`llm.NewGatedModel`）。会把内容发出本机的引擎只有在用户确认过发送范围之后才有读取主数据库的授权；未确认或未配置时不调用模型，只写占位时间线。指向本机地址的外部模型服务的访问主体是 `onDevice`，不需要确认（§2.6）。
- **调度的约束**：Node 上报省电档或"正在用助手"时整批推迟（`SessionService.ReportRuntimeHints`；现在的 App 没有上报）；运行失败后退避 30 分钟（因为一批太大而没做完的，缩小之后两分钟就重试）；上一次查看之后系统睡过（合盖期间的短暂后台唤醒）时不启动运行，运行被系统睡眠打断时不计失败、不退避；云端失败不改用其他模型。
- **导出**：Hub 的后台任务 `export.markdown` 每 10 分钟把主数据库导出到记忆目录（Hub 设置里的 `memoryExportDirectory`，建库或接管时取自 `config.json` 的 `memory.root`；没有变化的文件不重写；被外部修改过的文件不覆盖，数据库里的版本另存到 `.conflicts/`）。用户在主窗口里手动导出 Markdown / JSON 时由 Hub 渲染、Node 落盘（冲突判定相同）。
- **用户的操作**（新建、编辑、确认、撤下、删除、调整隐私等级、人物的合并与关联）在主窗口里进行，经 `MemoryManagementEnvironment`（App 里由 `AmaiHubReadPath` 实现，调用 Hub 的 RPC）以用户本人的身份写入主数据库；用户改过的内容 Agent 不能改写。

v0.2.1 的 Markdown 整理（`MemoryStore`、`MemorySync`、`Consolidator`，ADR-0003 / ADR-0006）与它的评测已随 Swift 后端删除；规则的记录见 memory.md 附录 A。

设计约束：
- 所有不可重建的数据（含来源关联与隐私等级）在主数据库里；全文索引、向量、检索索引都可删除重建，不是任何信息的唯一来源。
- 检索索引里有记忆与活动的正文、分词与向量：用户删除记忆、活动或时间段之后，把已删除的记录从**每一个** MCP 客户端的索引文件里删掉并清除文件里的残留（`retrieval.Cleaner`，标准与主数据库相同），Hub 启动时也清一次（后台任务 `recall.cleanup`）。以前的助手的对话记录不随删除清理（现有行为，见 `docs/memory.md` §7）。
- 导出的 Markdown 被外部修改时不覆盖。

### 2.4 App Shell

- **菜单栏**（面向普通用户）：一行运行状态与"记忆整理到 …"（记忆生成没有开启时显示"记忆生成未开启"）；暂停 / 继续记录；打开 Amai（主窗口）；问 Amai；设置；退出。正常运行时只显示状态，出现异常（缺权限、截图连续失败、还没选记忆模型、记忆模型没确认发送范围或不可用、生成记忆连续失败、配置无效、设置没能写到 Hub、连不上 Hub 或接管没有完成）时才列出问题与建议操作，图标同时变为警示。有新版本时图标变蓝，菜单最上方出现「更新到 vX」（见 [release.md](release.md)「应用内更新」）。引导没有完成时，菜单只有"继续设置…"与退出；有未迁移的 v0.2 数据时问题只列这一条说明与"打开下载页面…"（§2.8）。
- **设置窗口**（原生 ⌘,）：顶部八个标签，均为 grouped Form。「设备」页：允许其他设备连接、连接到另一台 Mac 上的 Hub、已配对的设备、换下来的发件箱（[remote-app-plan.md](remote-app-plan.md)）。
  - 通用：记录状态与暂停 / 继续、界面语言与记忆语言（见 memory.md §3.7）、Markdown 导出的位置与上次导出时间。
  - 感知：采集间隔、显示器、原始缓冲的上限，屏幕录制与辅助功能权限，不记录的内容（密码输入、排除的应用）。采集参数与排除名单在配置文件中修改，这里只读展示。
  - 模型：记忆生成的开关与状态；记忆模型（三种来源并列：API Key 或模型服务（Anthropic、OpenAI 兼容接口，包括本机的 Ollama、llama.cpp 等）、ChatGPT 订阅、Claude 订阅，只显示当前来源的配置，不标注倾向性标签）。设置与账户都在 Hub 上。保存会把内容发出这台 Mac 的来源时，如果还没有对这个模型确认过发送范围，确认与保存是同一步；接口地址在本机时不需要确认（ADR-0023）。
  - 助手（ADR-0030、0031）：Agent 的连接（安装在这台 Mac 上，或配对另一台机器上的；状态、停用、移除）；执行层的选择与登录、模型、权限方式；它能读取的个人记忆（六个记忆主题、活动记录、屏幕历史各一个等级上限：禁止访问 / L0 / L1 / L2，附各主题的等级示例，保存前确认）；允许 Agent 操作哪些设备（按设备、按能力，默认关闭）；检索用的向量服务（可选：OpenAI 兼容的 `/embeddings` 接口地址、模型与可空的 API Key；远程地址保存前确认）；快捷键；是否检查用户输入的内容；辅助功能权限；对话记录删除。
  - 隐私：记忆生成引擎与"是否允许把图像发给云端引擎"；外部 Agent（含助手）的访问授权（按客户端、按范围、带等级上限，授权记忆主题时显示该主题的等级示例；感知数据、活动与记忆的授权都由主数据库强制执行）；感知文本的保留期限与图像的实际保留期限；Hub 的定时备份（默认关闭）；存储概况。
  - 运行状态：屏幕采集、感知数据、记忆生成、Markdown 导出的详细指标；菜单中出现异常时的"查看运行状态…"直接打开该页。
  - 高级：文件（Markdown 导出、数据文件夹、配置文件）；升级前的数据（只在确实留有旧数据时出现：显示占用、在访达中显示、确认后删除，见 §2.8）；诊断（重新启动、重新显示首次使用引导）。
- **首次使用引导**（2026-12-06 按 ADR-0017 重写）：全新安装首次启动时打开，六步——语言（界面语言、记忆语言）→ 会记录什么、数据去向 → 权限（屏幕录制必需、辅助功能可选）→ 记忆模型 → 助手（可选：不启用、装在这台 Mac 上、连接另一台机器上的 Agent）→ 开始记录。
  - 记忆模型一步与设置里是同一个组件：三种来源并列、不预选；选定并"保存并应用"（会发出本机的来源同时确认发送范围）后记忆生成开启，或选"稍后设置"——只保存屏幕记录、不生成记忆，之后在设置的「模型」里选。
  - 完成前不采集：菜单只有"继续设置…"与"退出"；点"开始记录"才写入采集意图并开始。新授予的屏幕录制权限需要重启才生效时，完成时自动重启一次。
  - 判断新用户：`amai.onboardingCompleted` 未设置且从未记录过采集状态（`amai.captureIntent`）。
  - 隔离预览可截图检查每一步：`--memory-preview <目录> --onboarding-tour <输出目录>`（预览中授权、改界面语言与完成都不生效）。
  - 引导完成之前不生成记忆，菜单里也不提示模型相关的问题。
- **v0.2 数据的说明**：从 v0.2.1 及更早升级、旧数据还没迁移的安装，Hub 拒绝接管、不启动（§2.8）。菜单与主窗口说明要先安装 v0.3.x 完成迁移，并给出下载页面的入口。原来的升级窗口（`UpgradeView` / `UpgradeController`）与应用内迁移已删除（ADR-0022）。
- **主窗口**（菜单"打开 Amai"，2026-12-05 重新设计）：没有侧栏，窗口顶部中央一个三段的导航，对应三层信息——
  **活动**（你做了什么）、**记忆**（Amai 从你的活动里了解到了什么）、**屏幕记录**（Amai 实际看到了什么）。默认打开「记忆」。
  数据都来自 Hub 的主数据库（经 RPC），不读导出的 Markdown；界面上不出现"主数据库""记忆条目"之类的内部概念。
  - 工具栏只有一层：中间是导航（⌘1 / ⌘2 / ⌘3），右侧是当前页的一两个操作、"更多"菜单（导出 Markdown / JSON、删除时间段）与搜索框。搜索框搜的是当前页的内容。
  - **三个页面同一种排版**（约定写在 `MainWindowStyle.swift` 开头，2026-12-06 统一）：浅灰的底（`Surface.canvas`）一直铺到工具栏下面，窗口从上到下是同一种底色；内容是同宽的一栏（`PageLayout.boardWidth`，窄窗口换成窄边距），由白色的卡片（`Card`）组成；页面顶部的一条（记忆的分类、活动的日期、屏幕记录的时间范围）都用 `PageBar`。分类与时间范围是 `TabStrip`：放不下时先换成紧凑的间距，还放不下（最小窗口开着详情、文字较长的语言）换成一个以当前项为标题的菜单，任何宽度下每一项都点得到（[英文 · 深色 · 最小窗口](assets/main-window/min-window-en-dark.png)）。
  - **方向键**在三个页面上都能移动选择（`arrowKeyNavigation`）：内容区可以获得键盘焦点，点了一行或页面刚出现时焦点落在内容区；焦点在搜索框里时方向键仍归搜索框。记忆页的先后由各行自己报上来（`RowOrderKey`），所以跟着分组、折叠与分栏走；屏幕记录的缩略图左右是前后一张、上下是上一排下一排。移到屏幕外的一条会滚进来。
  - 详情在右侧的 Inspector 里，点一条才出现，关掉后内容区恢复完整宽度。三个页面的详情同样的层次：这一条本身与常用操作在上，下面各节（相关的内容、详细信息）靠留白与小标题分开。开合由 `SelectionInspector` 管：系统在每次开合动画结束时把状态写回绑定，收起动画进行中设成"打开"会被丢掉，所以它记住"自己发起了一次收起、还没等到完成信号"，据此区分迟到的完成信号与用户自己收起，不靠时间窗口。
  - **活动**（`ActivityDayView`，[截图](assets/main-window/activity-day.png)、[详情](assets/main-window/activity-inspector.png)、[还没整理完](assets/main-window/activity-not-processed.png)）：一天一页。顶部固定的日期（前一天、后一天、回到今天、点日期选一天），下面是三张卡片：这一天的总结（有才显示，不会为了填这一块调用模型）、按时间排列的活动（时间、标题、摘要、应用、一张这段时间的截图；离开与暂停的时段是很轻的一行）、你写的笔记。不显示活动分类与颜色。Inspector 里有这段时间的截图、证据、隐私等级、编辑与删除。这一天没有活动时说明原因：没有屏幕记录、已暂停记录、还没整理完、记忆生成没有开启是四种不同的画面（`DayStatus`）。
  - **记忆**（`MemoryPageView`，2026-12-06 重新排版）：顶部一排分类：综合 / 工作 / 社交 / 目标 / 健康 / 财务，默认是综合，没有"全部"。页面是浅灰的底（`Surface.canvas`）上放白色的卡片（`Card`），一张卡片是一组内容；卡片里的条目正文在左，日期、受保护的标记与不对外开放的等级（L3、L4）很轻地写在右侧，L2 及以下只在详情里显示。各分类按内容的性质排版（`MemoryCategoryLayouts.swift` 与 `MemoryOrganizer`，只用已有的分区、小节、状态、时间与结构化字段，不调用模型、不推断实体）：
    - **综合**是个人信息页：用户手写的笔记与"当前状态"（字大一号）在最上面，其余小节各一张卡片，宽度够时排成两栏，不写日期；"工作概况"等概括别的分类的小节，标题右侧有去那个分类的入口（[截图](assets/main-window/memory-general.png)、[深色](assets/main-window/memory-general-dark.png)）。
    - **工作**一个项目一张卡片（小节名即项目名），最近有变化的在前；超过四条的项目只先显示最近三条，"显示全部 N 条"展开（[截图](assets/main-window/memory-work.png)）。条目开头的〔决策〕〔待解决〕排成小标记。
    - **目标**：长期目标在最上面（字大一号），计划、决策与自定义的小节并排，已完成的单独一张、用次要颜色；不显示完成百分比（[截图](assets/main-window/memory-goals.png)）。
    - **健康**按小节的卡片，两栏，每条带日期（[截图](assets/main-window/memory-health.png)）。
    - **财务**：有截至日金额的条目（余额、资产、持仓）在最上面各一张卡片，其余按小节是一笔一笔的记录；不做合计（[截图](assets/main-window/memory-finance.png)）。**同一个日期、同一个金额只出现一次，句子不改写**（`MemoryOrganizer.financeDisplay`）：写入时由 Amai 补在末尾的标注（"（截至 日期）""〔金额 币种〕"）不重复显示；句子里自己写着金额的，把那一处加重（余额卡片里放大），旁边不再列一遍；句子里没有的，才由结构化字段补在右侧。详情里始终是完整的原文。
    - 各分类里已撤下的记忆收在页面最下面的"历史 · 已撤下 N 条"里，点开才列出。条目很多的小节只先显示前 8 条，人物超过二十来位时只先显示 18 张名片，都有"显示全部"（[数据很多时的工作页](assets/main-window/large-work.png)）。折叠内容的展开状态在 `MemoryPageModel.expanded`，换分类时清空。没有内容的分类是居中的空状态（[社交](assets/main-window/empty-social.png)）。
    - **搜索**总是在所有分类里找（人物也一样），结果按分类各一张卡片、当前分类在前，每条标出小节（[截图](assets/main-window/memory-search.png)）。
    - **记忆详情**（`MemoryInspectorView.swift`，[截图](assets/main-window/memory-work-inspector.png)）分三层：这条记忆本身（位置、正文、编辑 / 确认与"更多"里的撤下 / 删除、一行"受不受你的保护"）；它和什么有关（相关人物、证据）；关于这条记录（隐私等级、来源日期、结构化字段、由来、更新时间，以及点开才读的历史版本）。较长的解释放在悬停提示里。
  - **记忆 · 社交按人物组织（ADR-0016，2026-12-06）**：社交分类最上面是人物名片，最近有关联记忆变化的在前；一张名片是名称首字的圆形标记（中性颜色，不按人着色）、名称与别名、关系 · 机构、"N 条记忆 · 最近 <日期>"，没有头像与统计（[截图](assets/main-window/memory-social-people.png)）。
    - 名片下面是**待整理**：先是 Amai 提出、等用户确认的合并建议（"「A」和「B」可能是同一个人"与理由），可以合并或选"不是同一个人"；合并前说明会发生什么、可以撤销，并由用户决定保留哪个名称。
    - 然后是**尚未关联人物**：所有没有关联到任何人的有效社交记忆，按小节列在一张卡片里（[截图](assets/main-window/memory-social-unlinked.png)）；有人物档案时超过六条只先显示五条，没有人物档案时全部列出。这里有一行"有 N 条社交记忆还没有关联到人物 · 识别人物…"：确认后由记忆生成的模型运行一次"识别人物"（`PeopleEnvironment.identify` → `HubReadPath.identifyPeople` → Hub 的 `PeopleService.IdentifyPeople` → `memorygen.Scheduler.IdentifyPeople`），界面自己不调用模型；记忆生成没有开启、模型不可用或另一轮整理正在进行时给出说明。
    - **人物页**（[截图](assets/main-window/memory-person.png)、[带详情](assets/main-window/memory-person-inspector.png)、[英文 · 深色 · 最小窗口](assets/main-window/memory-person-en-dark-min.png)）：点一个人，在社交分类里换成这个人的档案，顶部"‹ 人物"返回。最上面是名片（圆形标记、名称、关系 · 机构、别名、受保护的标记，右侧是编辑、隐私等级 L0–L4 与"更多"里的合并其他人物…、删除…）；宽度够时基本信息（推荐的六项用界面语言，其余键原样）在左侧一栏，右边依次是与你的关系 / 重要交流 / 约定（按 `MemoryOrganizer.knownSections("social")` 三种语言的小节名认）、相关项目（工作记忆按项目）、其他关联记忆（标出分类）各一张卡片，然后是历史（已撤下，收起）与"档案记录"（来源证据与档案的修改记录默认收起，合并记录"已并入：X"可撤销）；每部分只在有内容时出现。页面上的记忆照常打开记忆详情，可以解除关联。编辑见[截图](assets/main-window/memory-person-editor.png)；删除只删档案，关联的记忆保留。
    - **任何分类的记忆详情**里都有"相关人物"：一人一行，点开跳到人物页，右侧可以解除关联；标题旁的"+"添加已有的人或新建并关联。工具栏的搜索在任何分类里都同时找人物，人物在前、记忆在后；社交分类的"+"可以新建记忆或新建人物。
    - 界面只呈现存储层给出的关联，不从文字里比对人名。读写经 `MemoryManagementEnvironment.people`（`PeopleEnvironment`）注入，一律以用户本人身份；为 nil 时社交分类退回按小节显示。状态与操作在 `MemoryPageModel+People.swift`，视图在 `PeopleViews.swift`，路由是 `MainWindowModel.showPerson(id:)`。删除时间段的确认面板会列出将一并删除的人物档案。
    - 隔离预览的合成数据里有七份人物档案与四条未关联的社交记忆；`--tour-only people` 截取人物相关的画面，`--tour-only flow` 走查打开、编辑、关联与解除、合并与撤销、新建、删除，`--preview-identify fail` 看识别失败的样子。
  - **屏幕记录**（`ScreenHistoryView`，[截图](assets/main-window/screen-history.png)、[详情](assets/main-window/screen-history-inspector.png)、[检索](assets/main-window/screen-history-search.png)）：时间范围与应用筛选；没有关键词时是按时间分组的缩略图（同一天按小时，跨天按日期），一张缩略图是一张小卡片；有关键词时是一张卡片里带摘录的列表。没有截图的记录在缩略图的位置显示文字摘录并标明原因（没保存、没能脱敏、已过期、损坏）。Inspector 里是大图、屏幕文字与逐块的等级调整；识别状态、辅助功能读到的文字、各种标识收在最下面的"技术细节"里。页面按"时间 → 一组记录 → 一条记录"组织，以后加入其他设备或感知方式时多一个筛选项即可；这一版只有屏幕。
  - 路由集中在 `MainWindowModel`：证据跳转（记忆 → 活动 / 屏幕记录）、助手回答里的来源（某个分类，或某一天的活动）、活动页发起的时间段删除（走屏幕记录的删除流程：先预览、再单独确认，删完各页重新读取）、工具栏的搜索框。
  - 视图都在 `AmaiMemoryUI`，状态与操作在三个视图模型里（`ActivityPageModel`、`MemoryPageModel`、`ObservationBrowserModel`），存储操作以闭包注入（`MemoryManagementEnvironment`、`ObservationBrowserEnvironment` 等，App 里由 `AmaiHubReadPath` 经 RPC 实现，预览与界面测试里由 `AmaiPreviewStore` 实现）；视图不直接接触数据库。
  - 截图都来自隔离预览里的合成数据（`docs/assets/main-window/`）；另有[活动详情 · 英文 · 深色](assets/main-window/activity-inspector-en-dark.png)。
  - 隔离预览（`--memory-preview <目录>`）：不打开任何数据库，主窗口与设置页的闭包接到内存里的合成数据（`src/node/macos/Sources/Amai/Preview/` 的 `PreviewSeed` 生成全部是编出来的内容，包含各种边界情况；target `AmaiPreviewStore` 里的 `PreviewData` 按原来主数据库的规则读写——去重、等级、证据、合并、人物、删除时间段，访问控制不重现，一律是用户本人；`PreviewFixture` 提供 `MemoryManagementEnvironment`、`ObservationBrowserEnvironment`、`PeopleEnvironment` 与 `PrivacySettingsEnvironment`）。预览里的修改只在这次启动里有效，退出后不保留；导出 Markdown / JSON 在预览里不可用；预览不启动、也不连接任何 Hub。`--memory-preview-tour <输出目录>` 依次截取三个页面、各记忆分类、Inspector、空状态与不同窗口大小（`MainWindowTour`；`--tour-appearance light|dark`、`--tour-only <前缀>`），`--tour-only flow` 在真实窗口里走查证据跳转、助手引用跳转、编辑、删除与隐私调整并把结果记进 `tour.log`。`--preview-recording paused|generation-off` 用来看活动页的另外两种状态。`--preview-scale empty|large` 换成空库或数据很多的合成数据（几百条记忆、十几个项目、几十份人物档案），用来检查空状态与大量数据下的排版；`--tour-only flow` 还会检查 Inspector 的连续开合与三个页面的方向键（往窗口发真实的按键）。预览里的设置窗口只有模型页：`-preview-model-source apiKey|chatgptPlan|claudeCode` 直接选中一个来源，`-preview-claude ok|loggedOut|missing` 给出 Claude Code 的检测结果（预览不启动外部程序、不读钥匙串）。
- 不包含业务逻辑；通过各层公开接口工作（`AppModel` 是装配根）。能否做重活由 `HeavyWorkPolicy`（AmaiPerception）判断；保留期限的清理、时间段删除、启动时的维护与 Markdown 定期导出都在 Hub（§2.7、§11）。留在 `AppModel` 的有：Hub 的监管与每次就绪后的同步（钥匙串凭据的一次性导入、Hub 设置在本机的镜像、设备操控的重新连接与 Agent 授权的读取）、菜单问题列表与运行状态的推导、采集意图的持久化。

### 2.6 模型接入与助手（ADR-0023、ADR-0030）

**模型接入（Hub 的 `internal/llm`，ADR-0023）**

Amai 不内置模型推理（MLX 与 `amai-inference` 已删除）。所有模型调用都在 Hub 里，经 `internal/llm` 这一个出口：

| 来源（`modelconfig.Mode`） | 实现 | 访问主体与外发 |
|---|---|---|
| API Key（`apiKey`）：Anthropic | `llm/anthropic` | 云端引擎（模型标识），经外发闸门，需要确认发送范围 |
| API Key（`apiKey`）：OpenAI 兼容接口，包括**外部模型服务**（自定义地址：Ollama、llama.cpp、LM Studio 等；自定义地址时 API Key 可空） | `llm/openaicompat` | 按地址判定（`domain.IsOnDeviceURL`）：`localhost` 与回环地址（127.0.0.0/8、`::1`）是本机，主体 `onDevice`，请求不经闸门改写、不需要确认；其他地址（包括局域网）与云端相同 |
| ChatGPT 订阅（`chatgptPlan`，Sign in with ChatGPT，会话只在 Hub） | `llm/chatgptplan` | 云端引擎，经外发闸门，需要确认 |
| Claude 订阅（`claudeCode`，Hub 所在机器上已登录的 Claude Code CLI） | `claudecode` | 云端引擎 `claude-code:<模型>`；记忆生成经内部 MCP 入口读取，由存储层按访问主体过滤 L4 |
| 未配置（空值；旧配置里的 `local`、未知取值也读作未配置，不改写） | — | 记忆生成只写占位时间线 |

- 这里接入的模型只用于记忆生成、隐私分类与检索向量；助手用哪个模型由 Amai Agent 决定，它的登录与这里无关。凭据只在 Hub 的凭据存储里（钥匙串或文件），界面只看到掩码。
- 请求无状态、消息只追加，云端因此命中前缀缓存。`llm.Model` 是 Hub 里对话的统一接口；Node 的 `AmaiCore.ChatModel` 只剩 Benchmark 的 Judge 在用。
- **向量（可选）**：`retrieval.ServiceEmbedder` + `openaicompat.EmbeddingClient`（OpenAI 兼容的 `POST {base}/embeddings`），配置是地址、模型名与可空的 API Key（Hub 设置的 `embedding` 段，凭据名 `embedding`）。向量按模型标识（`embed:<模型名>`）存放，换模型后自动重算；没有配置、服务不可用或远程服务没有确认时检索只用关键词。远程服务与远程模型一样经过外发闸门，按地址确认，换地址要重新确认。相似度刻度沿用 Qwen3-Embedding 的实测值（已知局限）。

**感知层的交互式读取（`AmaiPerception`）**

| 模块 | 职责 |
|---|---|
| `LiveContextReader` | `LiveContextReading` 的实现：焦点（应用、窗口标题、选区）、即时截图（完整显示器 / 前台窗口）、屏幕文字（OCR）、最近状态。经过与后台采集相同的隐私策略 |
| 最新帧缓存 | 采集器每次截图后把画面留在内存；交互式读取在 2 秒内且前台应用没变时复用，否则现截。不依赖正在写入的视频分段 |
| `RecentContextBuffer` | 最近约 5 分钟、最多 5 个状态；应用切换或画面明显变化时新增。只存压缩画面，OCR 在被读取时才做并缓存 |
| `AccessibilityReader` | 窗口标题、选中文字（只读）。只在交互时查询，不监听键盘与选区。读取顺序：`AXSelectedText` → Web Text Marker → `AXSelectedTextRange` + `AXStringForRange` → `AXValue` 截取；焦点控件读不到时搜索子控件（前 20 个）与父控件（10 层）；Chromium / Electron 在 Amai 面板拿着键盘时不报告焦点控件，只剩焦点窗口，此时在窗口内有限搜索网页区域（24 层、400 个节点，包括嵌在网页里的 webview，如 VS Code 的扩展面板）读文档选区。单条消息 250 ms 超时、整次读取 800 ms 时限，应用无响应即放弃。密码框与安全输入时拒绝 |
| `SystemSelectionCopier` | 只在聊天快捷键打开面板之前、且辅助功能读不到选区时调用：只在菜单栏"拷贝"可用时执行它（菜单可用是"有选区"的证据；不发送任何按键）；剪贴板先完整快照、读完立即恢复，只认复制后变化了的剪贴板内容 |
| `TargetAppTracker` | 记住最近一个不是 Amai 自己的前台应用 |
| `VisionTextRecognizer` | Apple Vision OCR。契约 `TextRecognizer` 在 AmaiCore，后台采集（逐窗口识别、事后识别）与交互式读取用同一个实现 |
| OCR 结果复用 | 画面哈希与上一次识别时基本相同、且在 90 秒内，直接返回上次的文字。交互式读取的 OCR 只在助手面板唤出，或得到授权的 Agent 读取这台设备时进行（后台采集的逐窗口识别是另一条路径，见 §2.1） |

Amai 自己的窗口从所有截图里抠掉（含后台采集）。用户暂停后台采集时交互式读取仍可用，但最近状态清空并停止积累。

**助手（App 的 `Assistant/` 与 `Agent/`，`AmaiAgentClient`；ADR-0030）**

对话、模型、工具与审批的规则都在 [Amai Agent](https://github.com/Penrose0v0/amai-agent)（它的 `docs/architecture.md`、`docs/api.md`）。App 里的部分：

| 模块 | 职责 |
|---|---|
| `AssistantController` | 全局快捷键（默认 ⌘⇧Space）与面板。唤出前先读焦点与选区（经复制读到的也在这时读），所以读不到面板自己 |
| `TurnContext` | 随一条提问送出的内容：设备名、应用、窗口、选区、屏幕文字、最近状态，打开"带上屏幕"时还有截图。先经过外发闸门；只用于这一轮，Agent 不保存 |
| `ChatViewModel`、`AgentConversation` | 一段对话的状态：流式文字、工具步骤、批准、中断、重新生成。断线后补上错过的事件，中途断开不影响 Agent 继续执行 |
| `ApprovalCards` | 等用户决定的操作：Agent 在它那台机器上的，与经 Hub 对某台设备的（ADR-0031）。有操作在等时面板自己出现 |
| `AgentModel`、`LocalAgent` | 用哪个 Agent（本机或远程）、连接状态、安装与更新本机的 Agent、它的执行层与登录 |
| `AgentAccessModel`、`DeviceControlModel` | 它在 Hub 上的两种授权：能读到哪些个人记忆、能对哪台设备做什么。两者分开管理，默认都没有 |
| `HubAssistantArchive`（`AmaiHubReadPath`） | 0.5.0 及之前的对话：查看与删除 |

- **外发闸门**：屏幕上下文在离开 Node 之前逐段做凭据替换与本地 L4 检测（`AmaiCore.EgressGate`）；用户亲手输入的问题按设置"检查我输入的内容"（缺省开）同样检查；个人记忆由 Hub 按授权过滤。
- **记忆**：Agent 经对外 MCP 读，主体是 `external:mcp:amai-agent`。`search_memory` 用混合检索（memory.md §6）。回答附带的来源取自工具实际返回的条目。
- **连接**：本机用 `~/.amai-agent` 里的本地令牌；远程经 TLS，证书按指纹固定，第一次用验证码配对，令牌存在钥匙串。

聊天界面移植自 Eira。

原来的问答评测 `AmaiQAEval`（`amai-memory qa-eval`，`docs/qa-eval.md`）已随 Swift 后端删除；问答的评测由统一 Benchmark 覆盖。

统一 Benchmark `AmaiBenchmark`（开发用，`amai-bench`，见 `docs/benchmark.md`；2026-12-13 重新设计）：四个评价维度（完整性、正确性、资源效率、下游有效性）、十五个评价项。用带事实 ID 的合成场景与控制变量的压力实验驱动正式运行的代码——Node 的事件触发、窗口级采集与封装，经协议驱动 Hub 的测试构建（`go build -tags amai_testcontrol`，`TestControlService`）完成摄入、主数据库（概览、检索、访问控制）、记忆生成与问答（QA：0.5.0 的问答流水线，只留在测试构建里；产品的路径由 Agent QA 测量）——模拟的只有操作系统一侧；按事实追踪信息漏斗（从屏幕到问答的十级），每个指标标明 Ground Truth 来源，隐私违规是硬性条件，不计算总分。只有 Hub 驱动：进程内驱动与 `legacy` 子命令已删除（ADR-0022），旧的结果文件保留可读。QA 的 Judge 用本机的 Claude Code（`ClaudeCodeJudge`）。App 不链接它。

### 2.7 封装、摄入、主数据库与记忆生成（ADR-0013 / 0014 / 0015 / 0016 / 0020 / 0021）

这是唯一一条管线（ADR-0017）。分阶段落地的过程与实测数字见 [refactor-plan.md](refactor-plan.md) §13–§14 与 [host-client-architecture.md](host-client-architecture.md) §8.3。

```text
Node（Swift）
事件触发 ──▶ ScreenCapturer ──┬─▶ 窗口清单 · 逐窗口识别 · AX ──（CaptureBatch，未脱敏）──▶ Sealer（AmaiSealing）
（定时兜底）  截图 + 窗口排除   │                                                     脱敏 → L4 判定 → 存储上限
                              │                                                     图像：ImageSealing 永久脱敏 → HEIC
                              └─▶ RawSpool（短期原始缓冲，不离开设备）                         │（SealedBatch / 已封装的图像）
                                    └─▶ DeferredRecognizer（事后识别）─（RecognitionCompletion）─┤
                                                                                              ▼
                                                         发件箱 Outbox（AmaiHubIngest）→ OutboxUploader
                                                                                              │ Connect RPC（Submit）、PUT /v1/blobs
Hub（Go）                                                                                     ▼
                                    IngestService：复检 L4 与脱敏版本 → 墓碑 → 幂等 → 去重 → 一个事务；未声明 L4 判定的按 L4 保存
                                    主数据库（internal/store）：感知数据 · 活动 · 记忆 · 笔记 · 人物 · 来源关联 · 图像
                                                                                              ▲ 每次读取都带访问主体
                记忆生成（internal/memorygen）· 对外 MCP · 主窗口（经 RPC）· 导出 ─────────────────────┘
```

- **封装（Node）**：采集器把窗口批次（`CaptureBatch`，未脱敏，只在内存里）推给 `AmaiHubIngest.OutboxBatchIngest`，先交给 `AmaiSealing.Sealer` 封装（标题、识别文字、AX 文字逐段凭据脱敏，AX 逐节点与整段两遍；逐块与标题做 L4 规则判定；存储上限与截断），得到不含任何未脱敏内容的 `SealedBatch`（AmaiCore；字段与 `src/proto/amai/v1/ingest.proto` 一一对应，编解码在 `AmaiSealing`）。画面在有界队列里由 `ImageSealing` 封装（放上与窗口对齐的画布 → 按未脱敏的识别原文与密码框永久脱敏 → HEIC 编码，做不成就是 withheld）。未脱敏的内容到此为止。
- **发件箱与上传（Node）**：已封装的批次与图像写进设备上的发件箱（`outbox/`：`outbox.sqlite` + `blobs/`，只存已封装的内容；有容量上限，超出时裁剪并声明缺口），`OutboxUploader` 先补做待执行的删除，再上传图像（`HEAD` / `PUT /v1/blobs/{sha256}`）与批次（`IngestService.Submit`），按逐条结论与连续确认水位清理。当场没识别的窗口由 `DeferredRecognizer`（`AmaiSealing`，设备侧）在允许做重活时从原始缓冲补做识别，同样先封装（`Sealer.sealRecognition`、`ImageSealing`），再经 `RecognitionCompletionSink`（发件箱的实现是 `OutboxRecognitionSink`）作为记录上传；等待事后识别的任务也在发件箱里。只在采集设备上有意义的两项（原始缓冲的位置、事后识别的裁剪范围）留在设备上，不进入契约。
- **摄入（Hub，`internal/ingest`）**：复检（L4 规则版本、脱敏版本）、墓碑、幂等、按内容去重、一个事务；批次没有声明 L4 规则版本时全部按 L4 保存；离线期间的数据补传后照常参与记忆生成，已删除的数据不因重传而重新出现（ADR-0021）。删除有两个入口：用户删除一个时间段是 `ObservationService.EraseRange`（全部设备，只给 owner）；设备删除自己上报的是 `IngestService.EraseDeviceRange`（sensor 即可，墓碑只对它生效，ADR-0025）。
  - **L4 规则**（现为 `rules-3`）是各平台共用的一张应用名单（macOS 与 Windows 的密码管理器，应用标识不分大小写比较）加凭据字样。先升级 Hub、再升级 Node：Hub 不接受比自己新的规则，较早版本的 Node 上报的照常复检。Hub 启动时回扫由较早的规则检测过的数据：只增加了应用的升级只重新检测那些应用里的内容，凭据字样变了才全部重来（`store/privacy.go`）。
  - **控件的角色**：Node 上报平台自己的角色（`platform_role`，如 `AXTextArea`），另外可以给出平台无关的可编辑角色（`role`、`focus_editable_role`：`text_field`、`text_area`、`combo_box`、`search_field`），概览据此区分输入框里的文字。保存的是平台的角色；只有平台无关的角色说明控件可以编辑时保存后者。不给出时按 macOS 的 `AX*` 角色判断。
- **主数据库（Hub，`internal/store`）**：`store/amai.sqlite`，不可重建，版本化迁移：基线是 v0.3 的 Swift schema（`v7-p6-recheck-l0`，分类标准 p6 的数据迁移，见 ADR-0018；`0001_baseline_v7_grdb.sql`），Hub 追加 `0002`–`0008`（设备与同步、设备密钥与内容引用、MCP 令牌、变更与设置、同一信息的等级、墓碑的设备范围、MCP 令牌签发给哪台设备），记在 `host_migration` 表。
  - 感知数据：`capture`、`observation`（显示器、窗口或应用级的面）、`context`、内容块 `block`（文字识别的行与 AX 节点，按"上下文 + 文字 + 位置"去重）。文本默认永久保留，可在「隐私」里改成只保留一段时间。
  - 派生数据：活动 `activity`、长期记忆 `memory`（含历史版本）、笔记 `note`、人物（`person` 等）、来源关联 `link`、Agent 运行与写入审计；记忆迁移的台账（文件版式、对应关系、导出哈希）。
  - 图像：单张 HEIC（`blob` + `store/blobs/`，`internal/blob`），只接受 Node 封装好的、经过永久脱敏的图像；读取时按访问主体动态遮挡（`GET /v1/observations/{id}/image`），显示不了 HEIC 的读取方用 `Accept: image/jpeg` 要求转成 JPEG（各平台的 Hub 都能解码 HEIC，格式与开销见 [契约说明](../src/proto/README.md)）；默认保留 30 天（Hub 设置 `imageRetentionDays`），到期清理、用户删除、孤儿清扫都是 Hub 的后台任务。
  - **隐私等级标在内容块、元数据字段与每条派生数据上**。L4 由本地规则在入库前检测（Node 判定，Hub 复检）；L0–L3 由记忆模型给出（只能首次分类与升级，存储层强制）或用户调整；含义按分类标准 p6，即合理可预见的伤害及其发生概率（ADR-0018）。每个读取接口都要求访问主体：用户本人读全部；Amai 自己的引擎读 L4 之外的全部，含未分类；下游 Agent 必须有授权记录，只读已分类且不超过上限的内容。
  - **类别授权覆盖长期记忆、活动记录与屏幕历史**（ADR-0024，`store/topics.go`）：内容块、应用名、标题、活动与每天的笔记各有一个类别集合，涉及的每个类别都开放才可读；没有判定的按涉及全部六个类别处理。判定由记忆模型在下游读到之前按需完成（`privacy/topics.go`：两种问法取并集）。活动能按句拆开时只交付已开放的句子。设计与准确率见 [permission-categories-design.md](permission-categories-design.md)。
  - **同一信息取最高的等级**（ADR-0024）：同一条感知数据的识别文字与 AX 文字按文字、数字与位置对应起来，同一窗口里换了位置的同一句话也算；`block.privacy_level` 是对外生效的等级，由 `own_level`（这个块自己得到的）与对应的块算出（`block_levels.go`）。派生数据整条引用感知数据时，只有所写内容能逐词定位才按相关的行继承（`evidence_scope.go`）。`privacy_floor_unclassified = 1` 的活动与记忆等级已作废，等待重新分类。
  - "数据库是记忆的真相"的标记（`cursor` 表的 `memory.truth.database`）存在数据库自己里：全新安装时由 Hub 建库时写下；v0.3.x 的库里已经有（v0.3.x 建库时写下，或由它的应用内迁移在校验通过后写下）。Swift 的库没有这个标记、磁盘上又有 v0.2 的旧数据时，Hub 拒绝接管（§2.8）。
- **`AmaiSealing`**（Node，只依赖 `AmaiCore`）：`Sealer`（文字的封装）、`DeferredRecognizer`（事后识别）、`ImageSealing` 与 `PermanentRedaction`（图像的永久脱敏与编码）、`EgressImageScreening`（截图交给 Agent 之前的遮挡）、`SealedBatch` / `RecognitionCompletion` 与 protobuf 二进制的相互转换（手写的最小线格式实现，与 Go 的生成代码交叉核对过）。L4 的规则检测 `RuleCloudProhibitionDetector` 与凭据规则 `SecretRedactor` 在 `AmaiCore`；Hub 的同一套规则在 `internal/textrules`，两边由 `src/proto/conformance/` 的一致性向量保证相同。
- **按需隐私分类（Hub，`internal/privacy`）**：摄入不做 LLM 分类。记忆生成每次运行对实际读到的感知数据分类；对外 MCP 命中未分类内容时先分类再交付（[mcp.md](mcp.md)）。超过 300 个字符的条目分段定级、取最高，缺一段就保持未分类（`segments.go`，ADR-0024）。分类用记忆模型，会发出本机的模型只在它有引擎授权时调用；记忆模型是本机地址上的外部模型服务时同样可用（主体 `onDevice`，不需要授权）；未配置时没有分类器，读到的内容保持未分类。
- **外发闸门**：凭据替换 + 数据段逐行 L4 检测，失败即不发。Hub 的 `llm.NewGatedModel` 接在记忆生成的原生循环（API Key、外部模型服务、ChatGPT 订阅）上，模型不发出本机时请求原样通过；Node 的 `AmaiCore.EgressGate` 与 `EgressImageScreening` 在屏幕上下文与截图离开设备之前执行（§2.6）。Claude 订阅经内部 MCP 入口读取，由存储层按访问主体过滤 L4。
- **`internal/toolloop`**：Agent 运行时（预算、参数校验、工具串行、访问主体、写入审计、原生循环、脚本化执行器）。**`internal/claudecode`**：Claude Code 作为执行器时的内部 MCP 入口（回环 HTTP + 一次性令牌，没有转接进程），以及把 `claude -p` 当作单次对话模型（隐私分类）。
- **`internal/memorygen`**：见 §2.3。工具目录包括感知数据的概览与检索（`internal/overview`；有几台设备的数据时每台各有自己的时间线与统计，合计按时间的并集，ADR-0028）、活动与记忆的读写、`classify_content` 与人物工具。
- **人物（ADR-0016，2026-12-06）**：`internal/store` 里人物是一级对象（`person` 等七张表，Swift 时代的迁移 `v6-people` 只新增表）：稳定标识、别名、属性，与任何分区的记忆多对多关联；不按名字去重，合并只有用户能做并且可以撤销，档案归在社交分区的授权下并有自己的等级。记忆生成有人物工具（`search_person`、`get_person`、`create_person`、`update_person`、`link_person_memory`、`unlink_person_memory`、`merge_person`）与由用户发起的"识别人物"运行（`memorygen.ModePeople`，工具只有读记忆、读证据与读写人物）。对外 MCP 与内置助手不暴露人物。
- **对外 MCP**（Hub，`internal/mcpserver`）：六个只读的记忆工具，以及只给得到设备授权的客户端的设备工具（ADR-0031）；权限按客户端的授权记录判断（每个客户端一个令牌，主体 `external:mcp:<名称>`）；返回只说明客户端自己的授权，不说明有没有内容被略去，内容块的标识不透明（ADR-0024）；`search_memory` 用混合检索，每个访问主体一个索引文件 `index/recall/<主体标识的散列>.sqlite`。外部 Agent 启动的 `amai-mcp`（Node 的包里）只把 stdio 转发给 Hub（§11.1，[mcp.md](mcp.md)）。
- **界面**：主窗口的活动、记忆、屏幕记录三个页面（§2.4「主窗口」）与隐私设置页，经 `AmaiHubReadPath` 读写 Hub。
- **Health / Finance**（refactor-plan §7 D25）：不设"只引用用户本人原话"的类别级限制，按证据、归属与时效判断。

### 2.8 安装状态与升级（ADR-0017、ADR-0022）

App 不打开主数据库，安装状态由 Hub 判定。一体形态下监管进程每次启动 Hub 之前都先运行 `amai-hub adoption run`（`internal/adopt`），按数据目录（`store/`）里的情况：

| 情况 | `adoption run` 做什么 | App |
|---|---|---|
| 没有数据库，也没有旧数据（全新安装） | 建库（导入 `config.json` 里已有的设置，没有就用缺省值）并写下"数据库是记忆的真相"的标记 | 首次使用引导（§2.4） |
| v0.3.x 的 Swift 数据库，还没有被接管 | 接管：预检、备份（`store-adoption-backups/`）、演练、原地追加迁移、核对、提交点；设置从 `config.json` 导入，钥匙串里的 API Key 与 ChatGPT 登录由 App 经管理端点交给 Hub（只填空） | 接管期间菜单说明"正在把现有的记录交给 Amai Hub" |
| 已由 Hub 建立或接管 | 立即返回 | 正常启动 |
| 上一次接管中途被中断 | 先恢复再接管 | 同上 |
| 只有 v0.2.x 的旧数据（记忆目录里的 Markdown、`extracted/` 里的片段）而没有数据库，或者有旧数据而 Swift 的库没有真相标记（v0.3.x 的迁移没做完） | 拒绝（`adopt.ErrLegacyData`，退出码 4），不建库、不动旧数据 | 菜单与主窗口说明要先安装 v0.3.x 完成迁移，给出下载页面（`HubSupervisor.Failure.legacyData`）；不重试，Hub 不启动 |
| 数据库正被其他进程使用 | 退出码 3，什么都不打开 | 菜单说明退出其他 Amai 或外部 MCP 客户端后重启 |
| 认不出的数据库文件 | 拒绝，原文件原样保留 | 菜单报告接管失败 |

`serve` 打开数据库时补做还没有做的迁移，可能超过平时 60 秒的就绪时限：

- 期间 Hub 把进度写进 `<数据目录>/host-startup.json`（进程号、状态、百分比、时间，不含内容），打开完成后删除。App 据此显示"正在升级数据库（…%）"并继续等，3 分钟没有更新才结束它。
- 迁移在一个事务里，中途退出时数据库不变。退出码 5 是迁移失败（自动重试至多 3 次），6 是磁盘空间不够（不重试）；菜单分别说明。

- 接管的流程、回滚（`amai-hub adoption rollback`，缺省原地撤回追加的迁移、回到 v7 schema，之后可以用 v0.3.x 打开）与验证见 [host-client-architecture.md](host-client-architecture.md) §8.5、§8.8 与 `scripts/verify-hub-adoption.sh`。
- 从 `refactor/host-client` 的构建（Hub 已接管）升级：直接使用；上一版本留下的推理服务进程（只认包里原来的路径）由监管进程结束，它的 socket、令牌与日志被删除；改名之前的 `amai-host` 进程同样按 `host-run/host.pid` 识别并结束。
- **v0.2.x 的应用内迁移**（`UpgradeMigration`、升级窗口）只在 v0.3.x 里可用，已从这个版本删除（ADR-0022）。
- **不删除旧数据**：`extracted/`、`snapshots/`、记忆归档、升级备份与旧的 Markdown 索引留在磁盘上。`AmaiUpgrade` 的 `UpgradeRemnants` 列出它们的占用，用户在「设置 → 高级」确认后删除；在主窗口里删除一段时间的记录不会改动这些副本。

### 2.5 横切模块

| 模块 | 职责 |
|---|---|
| Config | Node：`config.json`（App 的 `ConfigStore`）只读写 App 自己的几段——顶层的采集参数与排除列表、`memory`（记忆目录与记忆语言）、`assistant`（快捷键）、`observations`（文字识别的占用比例、回填范围等）；`mcp`、记忆模型（`consolidationModel`）、`memoryGeneration`、`extraction` 等段归 Hub（建库或接管时导入一次），App 原样保留不改写，回滚到 v0.3.x 时它们仍然有效。缺字段补默认值、未知键忽略；JSON 损坏或值非法时回退默认值并提示。Hub：设置在主数据库的 `host_settings` 表（一份 JSON 文档加版本号，经 `SettingsService` 读写）；启动配置是 `host.toml`、环境变量 `AMAI_HUB_*` 与命令行（[src/hub/README.md](../src/hub/README.md)） |
| PrivacyPolicy | 统一判定"当前是否应采集 / 当前数据是否可外发"：安全输入状态、排除应用 / 窗口、无痕窗口、用户暂停、外发开关 |
| PowerProfile | 根据电源（电池 / 插电）、电量、热状态、低电量模式决定采集档位（例如 Performance / Balanced / Saver / Paused），以广播方式下发给采集；文字识别、记忆生成等重活在省电档推迟 |
| Storage | 目录布局与生命周期（见第 4 节） |
| Logging | 结构化日志；**禁止**记录 OCR 文本、转录文本、窗口标题等内容字段；只记录计数、耗时、错误 |
| Clock | 可注入的时间源，便于测试与回放 |

## 3. 数据契约

主数据库里三层数据的表与字段见 §2.7 与 refactor-plan.md §4；Hub 与 Node 之间的契约是 `src/proto/amai/v1` 的 protobuf（§11.4）；窗口批次在 Node 内部是 `AmaiCore.CaptureBatch`（未脱敏），封装之后是 `SealedBatch`。下面是概念定义：`PerceptionEvent`（`AmaiCore`）仍是原始缓冲的索引格式；`Observation` 与 `ActivitySegment` 是旧抽取层（§2.2）的输出格式，类型已从 `AmaiCore` 删除，只留作记录；`MemoryItem` 是记忆条目的概念结构。

```text
PerceptionEvent
  id            唯一标识
  wallTime      墙钟时间（ISO 8601，含时区）
  monoTime      单调时钟（纳秒），用于排序与对齐
  source        screen | audio | interaction | system
  kind          screenFrame | audioChunk | interaction | focusChange | permissionChange ...
  payloadRef    原始数据引用（RawSpool 中的路径或 blob id），可为空
  metadata      { app, bundleId, displayId, focusDisplayId, idleSeconds, duplicateOf, changeDistance, ... }
  sensitivity   normal | skipped（被 PrivacyPolicy 跳过时仅保留占位，不含内容）

Observation
  id
  timeRange     [start, end]
  modality      screen | audio | interaction
  kind          fact | inference
  content       文本或结构化内容
  confidence    0–1
  sourceEvents  [PerceptionEvent.id]
  provider      产生该观察的组件 / 模型标识（如 vision-ocr, whisperkit-small, ollama:qwen3）

ActivitySegment
  id
  timeRange
  title         简短活动标题
  summary       自然语言摘要
  category      work | research | communication | reading | entertainment | idle | other（待定稿）
  apps          [bundleId]
  observations  [Observation.id]
  kind          inference（活动识别本质上是推断）
  confidence
  provider

MemoryItem（系统区块中的一条记忆，见 memory.md §3.2）
  text, sources（来源日期）, section, attributes（结构化字段）
```

## 4. 存储布局

一体形态（macOS，App 监管同机的 Hub）：

```text
~/Library/Application Support/Amai/          Node（App）的数据根目录；开发变体是 Amai-Dev
├── config.json                 App 的配置（Hub 的设置在主数据库里）
├── store/                      Hub 的数据目录（缺省就是这里，独立形态见下）：
│   ├── amai.sqlite             主数据库：屏幕记录、活动、记忆、笔记、人物、授权、设置（host_settings）
│   ├── blobs/                  脱敏后的图像
│   ├── index/                  assistant.sqlite：0.5.0 及之前的助手的对话（不可重建，只能查看与删除）；检索索引
│   │                           recall/<主体标识的散列>.sqlite（每个 MCP 客户端一个，可重建）
│   ├── tombstones.journal      删除的墓碑日志（恢复备份时重放）
│   ├── identity/、mcp-tokens/  Hub 的 TLS 身份；对外 MCP 客户端的令牌
│   ├── claude-cli/             调用 Claude Code 时的工作目录
│   └── host.json、host.lock、host-adoption.json、host.sock、host-mcp.sock
│                               运行信息、数据目录锁、接管日志、socket（路径太长时 socket 改放 /tmp/amai-<uid>-<哈希>/）
├── store-adoption-backups/     接管 v0.3.x 时的备份
├── store-backups/              Hub 的定时备份（默认关闭）
├── outbox/                     发件箱：outbox.sqlite + blobs/，只存已封装的内容；有容量上限
├── raw/                        原始缓冲：按日目录，events.jsonl + HEVC 分段；未脱敏，72 小时 + 2 GB 上限，到期自动删除
├── host-run/                   Hub 的启动配置 host.toml、host.pid、监管进程的 supervisor.lock
├── logs/                       日志（不含内容字段）；Hub 的输出在 host.log
│
│  以下只在从更早版本升级的安装上存在，不再读写，由用户在「设置 → 高级」里删除：
├── extracted/                  旧抽取层的结果
├── snapshots/                  旧整理的改写前快照
├── upgrade-backup-<时间>/ 等   v0.3.x 升级迁移与命令行切换时的备份
└── index/memory.sqlite 等      旧 Markdown 记忆的索引与同步、整理状态

<记忆目录，默认 ~/.amai/memory/，可配置>    Markdown 导出，由 Hub 每 10 分钟更新；.conflicts/ 是被外部改过而没有覆盖的文件对应的数据库版本，
                                            .archive/ 是 v0.3.x 迁移前的归档（升级的安装）；
                                            .amai-export.json 列出导出写下的文件与哈希，重装时用来与 v0.2 的记忆文件区分
```

- 主数据库在 Application Support 里，记忆目录里的 Markdown 是导出：卸载时 `brew uninstall --zap` 会删除前者、保留后者（见 [release.md](release.md)）。
- 记忆目录的路径可配置（`config.json` 的 `memory.root`，Hub 的导出目录在建库或接管时取自它）。
- 单独运行的 Hub（独立形态）缺省数据目录是 `~/Library/Application Support/Amai-Host`（Linux `$XDG_DATA_HOME/amai-host`，Windows `%LocalAppData%\Amai-Host`），可用 `--data-dir` 指定。`host.*`、`Amai-Host` 等旧名是持久化的名字，不改（§11.6）。

## 5. 进程与并发模型

- **两个独立的程序**（§11.1）：Node 是菜单栏应用（采集、封装、发件箱与上传、界面、助手面板）；Hub 是 `amai-hub serve`（摄入、主数据库、记忆生成、检索、对外 MCP、导出与后台任务）；驱动助手的 Amai Agent 是第三个、独立的程序（ADR-0030）。一体形态下 App 以子进程启动并监管 Hub，退出 App 即停止 Hub。外部 Agent 以 stdio 启动的 `amai-mcp` 是短命的转发进程；App 不在时它可以按需起一个只读的 Hub。Claude Code 作为记忆生成的执行器时由 Hub 启动，经回环地址上的内部 MCP 入口回调，没有转接进程。
- 文字识别、图像脱敏与上传在 Node 的后台任务里执行，不阻塞采集与 UI；记忆生成、导出、保留清理、检索索引的补算在 Hub 的后台任务里（`internal/jobs`）。
- 各队列有容量上限（未脱敏的画面只在有界队列里；发件箱有条数、字节与天数上限，超出时声明缺口）；识别跟不上时记为待事后识别，不丢窗口记录。Hub 不可达时 Node 照常采集，数据留在发件箱里，恢复后补传。
- 模型调用带预算、超时与取消；记忆生成失败时游标不动，退避后重试同一段时间。
- 流式模型调用的瞬时失败（网络错误、HTTP 429/5xx、流在结束之前中断，判定是 `llm.ClassifyRetry`）由原生循环在一轮之内重试：默认最多重试 2 次，退避 1 秒起翻倍，遵守 `Retry-After`（最多等 60 秒）。一轮模型调用在成功返回之前不执行任何工具，所以整轮重放不会重复执行工具或重复写入。鉴权、参数错误、内容被拒等不重试。重试用尽与不可重试的失败进入同样的退避，运行记录里分开（`modelFailureTransient`）。助手只在输出第一段文字之前重发一次（`Retry-After` 超过 10 秒时不重发，把错误交给用户）。

## 6. 错误与恢复

| 场景 | 行为 |
|---|---|
| 屏幕录制权限缺失或被撤销 | 不记录，菜单提示并给出授权入口；已有的记录仍可查看 |
| 没有辅助功能权限 | 只靠文字识别记录；助手读不到选区 |
| 显示器变化 | 采集器重新枚举显示器，断开的显示器收尾其分段 |
| 记忆模型不可用（没有选、云端或远程服务没确认发送范围、调用失败） | 屏幕记录照常保存；只写不经模型的占位时间线，菜单与运行状态页说明原因；云端失败不改用其他模型，稍后重试 |
| Hub 意外退出 | 监管进程按 1、2、5、10、30、60 秒退避重启；期间采集照常写进发件箱，界面说明连不上 Hub |
| 进程崩溃 / 重启 | Node 先恢复写入中的视频分段，再恢复采集；Hub 的记忆生成从游标继续，上次停在 running 的运行记录先收尾为失败（`interrupted`）；被中断的接管先恢复现场（§2.8） |
| 主数据库打不开或认不出 | Hub 不接管、不启动，原文件原样保留，菜单报告（§2.8） |
| 用户在外部修改了导出的 Markdown | 不覆盖该文件，数据库里的版本另存到 `.conflicts/`；修改不会进入记忆 |

## 7. 模块边界检查清单

实现或评审代码时逐条确认：

- [ ] 感知层只做确定性提取（文字识别、AX），没有引入生成模型、主数据库或 Markdown 相关依赖。
- [ ] `AmaiSealing` 只依赖 `AmaiCore`。未脱敏的数据（`CaptureBatch`）不越过封装：发件箱与 Hub 只接收已封装的批次、图像与 `RecognitionCompletion`；原始缓冲不离开设备。
- [ ] Node 不打开主数据库、不调用任何模型；只有 Hub 的 `internal/store` 导入 SQLite 驱动并直接读写主数据库；每个读取接口都带访问主体。
- [ ] Hub 的模型调用只经 `internal/llm`（与 `claudecode`），并且仅用于记忆生成、按需隐私分类与检索向量；会把内容发出本机的调用只在用户确认过该来源的发送范围之后发生（ADR-0004 / 0005 / 0010 / 0015 / 0023），经过外发闸门或存储层的 L4 过滤。
- [ ] 交互式屏幕读取经过与后台采集相同的隐私策略，屏幕上下文在离开设备之前经过外发闸门；助手（Amai Agent）与其他外部 Agent 一样，读记忆与操作设备各自要有 Hub 上的授权，由 Hub 执行。
- [ ] Amai 里没有 Agent Loop，不保存与 Agent 的对话；没有启用 Agent 时感知、记忆与其他功能不受影响（ADR-0030）。
- [ ] 不读取、不保存其他程序的凭据（Claude Code、Codex 等）；ChatGPT 令牌只经官方 SIWC 获得，存在 Hub 的凭据存储里。
- [ ] 契约只追加：`buf lint` 与 `buf breaking`（WIRE_JSON）通过；持久化与线上的旧名不改（§11.6）。
- [ ] 日志中不存在内容字段。
- [ ] 所有队列 / 缓冲有上限。

## 8. 实现层约定

仓库结构（ADR-0022）：`src/hub`（Go 模块 `github.com/Penrose0v0/Amai/src/hub`，§11.2；只由 Hub 使用的冻结测试向量在 `src/hub/testdata/spec`）、`src/node/macos`（Swift 包）、`src/node/ios-poc`（iOS 屏幕感知原型）、`src/agent`（只有 README：Agent 是另一个项目，ADR-0030）、`src/proto`（契约，以及 Node 与 Hub 都要满足的一致性向量 `src/proto/conformance`）；`eval/`（Benchmark、实验、合成样本）、`scripts/`（构建、打包、发布、切换）、`docs/`。

macOS Node 是一个 Swift Package，依赖方向在包层面强制（`src/node/macos/Package.swift`）。外部依赖只有 GRDB（发件箱）与 swift-protobuf。

| Target | 职责 | 依赖（包内） | App 是否链接 |
|---|---|---|---|
| `AmaiCore` | 数据契约（含已封装批次）、时钟、日志、路径与实例（正式 / 开发变体）、外发闸门、凭据与 L4 规则、分词、图像编解码与涂黑 | — | 是 |
| `AmaiPerception` | 采集、触发、窗口级采集、确定性提取、原始缓冲、隐私策略、电源档位、交互式读取 | Core | 是 |
| `AmaiSealing` | 封装：凭据脱敏、L4 判定、图像永久脱敏与编码、契约的二进制编解码；事后识别；截图交给 Agent 之前的遮挡 | Core | 是 |
| `AmaiProtocol` | `src/proto/amai/v1` 的 swift-protobuf 生成代码（不手改） | — （swift-protobuf） | 是 |
| `AmaiHubClient` | Hub 的协议客户端：Unix socket 上的 Connect 一元调用与服务端流、设备身份（本地令牌或设备密钥）、错误、超时与取消；Hub 的位置（`HubConnectionSettings`、`ManagedHubLayout`）（host-client-architecture §8.7） | Core、Protocol | 是 |
| `AmaiHubIngest` | 摄入的 Node 一侧：持久化的有界发件箱（只存已封装的内容）、上传器（`HEAD` / `PUT` 图像、`Submit`、逐条结论、缺口、墓碑）、采集批次与事后识别的接收方 | Core、Sealing、HubClient、Protocol、GRDB | 是 |
| `AmaiAgentClient` | Amai Agent 的客户端（ADR-0030）：常驻的 WebSocket 与重连、配对、设置、本机 Agent 的安装与服务、执行层的安装与登录。接口由 Agent 定义（它的 `docs/api.md`） | Core、HubClient | 是 |
| `AmaiDeviceControl` | 设备操控的设备一侧（ADR-0031）：等待 Hub 交来的操作，读取画面、打开应用与文件、运行命令、点击与输入，交回结果 | Core、Perception、Sealing、HubClient、Protocol | 是 |
| `AmaiHubSupervisor` | 一体形态下启动与监管 `amai-hub`：接管、握手、退避重启、按需 Hub 的交接、清理上一版本遗留的进程（host-client-architecture §8.8） | HubClient | 是 |
| `AmaiModels` | 界面与 Hub 客户端共用的值类型：感知数据、活动、记忆、人物、授权、导出报告、模型设置与错误 | Core | 是 |
| `AmaiHubReadPath` | 界面接口（`AmaiMemoryUI` 的闭包）与设置的协议实现，以及以前的助手对话的读取与删除；导出在设备上落盘 | Core、HubClient、Protocol、MemoryUI、Models | 是 |
| `AmaiMemoryUI` | 主窗口三个页面与隐私设置页 | Core、Models | 是 |
| `AmaiPreviewStore` | 界面接口的内存实现（隔离预览与界面测试），不打开任何数据库 | Core、Models、MemoryUI | 是（只在预览模式下使用） |
| `AmaiUpgrade` | 列出与删除升级留下的旧数据与备份（`UpgradeRemnants`） | Core、Models | 是 |
| `Amai` | 菜单栏应用（装配根 `AppModel`、设置、引导、助手面板） | 以上全部 | — |
| `AmaiMCP` / `AmaiMCPServer` | `amai-mcp`：把 stdio 转发给 Hub 的对外 MCP（§11.1） | Core、HubClient | 否（独立可执行文件，随 App 打包） |
| `AmaiNodeProbe` | `amai-node-probe`：没有界面、只产生合成数据的 Node 测试实例，验证远程 Hub（E23） | Core、Sealing、HubClient、HubIngest、Protocol | 否，仅开发工具 |
| `AmaiBenchmark` / `AmaiBenchmarkCLI` | 统一 Benchmark 与 `amai-bench`（§2.6） | Core、Perception、Sealing、Models、Protocol、HubClient | 否，仅开发工具 |
| `AmaiImageTesting` | 测试之间共用的图像比较 | Core | 否，只给测试 target |

- 包只面向 macOS 15。iOS 原型（`src/node/ios-poc`，屏幕感知 PoC，见 `references/ios-screen-capture.md`）是独立的 Xcode 工程，不链接这个包。跨平台的新 Node（Rust 核心与共享的网页界面，macOS 与 Windows，ADR-0029）在独立的分支上开发，架构见 [node-architecture.md](node-architecture.md)；能完整替代之前，`main` 上仍是这个 Swift 包。
- 构建：`swift build --package-path src/node/macos --scratch-path .build`（构建产物在仓库根目录的 `.build/`）；Hub 用 `scripts/build-hub.sh`。`scripts/bundle.sh` 组装 `.app`（缺省是开发变体 "Amai Dev"，`AMAI_VARIANT=official` 是正式身份，见 `docs/switch-to-host.md`；`Contents/MacOS` 里是 `Amai`、`amai-hub`、`amai-mcp`，给出 `AMAI_AGENT_SOURCE` 时还有 `amai-agent`；加 Swift 运行库与签名）。测试统一用 `scripts/test.sh`（AGENTS.md §8.1）。
- 分发：`scripts/release.sh` 以 Release 配置组装到 `.build/dist/Amai.app`、用 `scripts/verify-bundle.sh` 检查后打包，经 GitHub Releases 与 Homebrew Cask（`Penrose0v0/tap/amai`，`scripts/packaging/homebrew`）分发；版本号唯一来源是 `src/node/macos/Resources/Info.plist`。安装与升级用 `scripts/verify-instance.sh` 在隔离环境里验证，接管用 `scripts/verify-hub-adoption.sh`。见 `docs/release.md`。
- 日志：Node 统一用 `os.Logger`，subsystem `com.amai.app`（开发变体 `com.amai.app.dev`），category 为模块名；Hub 用 `log/slog`，输出到 `logs/host.log`。内容字段一律不记录。
- 外部接口（ADR-0008、ADR-0015）：可执行文件 `amai-mcp`（`AmaiMCPServer`）由外部 Agent 以 stdio 启动，是独立的短命进程，不与 App 通信，把进程换成 `amai-hub mcp` 转发给 Hub 的对外 MCP；权限按客户端的授权记录判断，总开关在 Hub 的设置里（`mcp.enabled`，接管时取自 `config.json`）。接入说明见 `docs/mcp.md`。

## 9. 待确认事项

- 音频采集的时机与范围（roadmap 的 M5，未开始）。
- 原始缓冲的去留：事后识别改用别的画面来源之后，可以不再写整屏录屏（refactor-plan.md §14.4）。

## 10. 后续方向（不承诺）

- 音频观察并入活动时间线。
- 实时识别的触发与沿用策略（减少重复识别，降低采集时的 CPU 占用）。
- ~~独立采集 daemon（崩溃隔离、登录即启动）~~：由 Hub–Node 架构取代（§11）。

## 11. Hub 与 Node 的实现

2026-12-15 确认方向（ADR-0019、0020、0021），2026-12-15–16 在分支 `refactor/host-client` 上实现阶段 0–5（[host-client-architecture.md](host-client-architecture.md) §8.3、§8.7、§8.8 与验收报告）；2026-12-20–21 的项目结构重构删除了 Swift 的进程内后端、开关 `hostReadPath` 与内置推理，并把 Host / Client 改称 Hub / Node（ADR-0022、0023，[project-structure-plan.md](project-structure-plan.md)）。

不变的：记忆算法、提示词、工具定义、隐私等级体系、主数据库的数据模型（ADR-0014、0015、0016、0018），以及数据目录、图像路径规则、Markdown 导出的格式、对外 MCP 的工具名与返回字段（`search_memory` 的结果顺序改为按得分，见 [mcp.md](mcp.md)）。

### 11.1 进程（一体形态）

```text
Amai.app（Swift Node）── 子进程监管（AmaiHubSupervisor）──▶ amai-hub serve（Go Hub，唯一打开主数据库的进程）
  感知 · 封装 · 发件箱 · 界面 · 助手面板 · 交互式读屏                  │ 模型调用：云端 API、本机或远程的 OpenAI 兼容服务、
        │ Unix socket，Connect RPC（protobuf）                          ▲ Claude Code 子进程
        ├───────────────────────────────────────────────────────────────┘
        └── WebSocket（本机的令牌，或 TLS 与配对）──▶ Amai Agent（另一个项目；本机的 launchd 服务，或另一台机器）
外部 Agent（含 Amai Agent）──stdio──▶ amai-mcp ──exec──▶ amai-hub mcp（薄转发）──▶ Hub 的对外 MCP（每客户端一个令牌）
                       App 不在时：转发进程按需起 amai-hub serve --memory-generation=off --exit-when-idle 10m
```

| 进程 | 实现 | 职责 |
|---|---|---|
| `amai-hub` | Go，`src/hub/cmd/amai-hub`，随 App 打包在 `Contents/MacOS`（`scripts/build-hub.sh`，纯 Go、正式构建不含测试控制与故障注入） | 摄入与复检、去重、主数据库、访问控制、记忆生成、按需隐私分类、人物、检索、Amai 自己的全部模型调用、对外 MCP、设备操控的授权与转交、导出、保留与清扫、备份、接管与回滚（`adoption`） |
| Amai.app | Swift，`src/node/macos` | 采集、封装、发件箱与上传、界面、助手面板（经 `AmaiAgentClient` 连接 Amai Agent）、交互式读屏与外发闸门、执行得到授权的设备操作、子进程监管 |
| `amai-mcp` | Swift 可执行文件 | 把进程换成 `amai-hub mcp --token-file <令牌>`，外部客户端的配置不用改；找不到令牌时以退出码 2 结束 |
| `amai-agent` | Go，另一个仓库 | 可选。启用本机的 Agent 时由 App 复制到 `~/.amai-agent/bin` 并注册为 launchd 服务，之后与 App 的进程无关：退出 Amai 它照常运行，App 只更新与停止自己安装的那一份（ADR-0030） |

- **监管**：App 启动时清理上次遗留的子进程（包括上一版本的推理服务与改名之前的 `amai-host`）→ `amai-hub adoption run`（已接管时立即返回）→ `serve` → 轮询 `SessionService.Hello` 直到协议版本兼容；
  意外退出按 1、2、5、10、30、60 秒退避重启；App 退出时 SIGTERM（宽限 25 秒），Hub 随之停止。不用 LaunchAgent（理由见 host-client-architecture §8.8）。
- **互斥**：同一个数据目录同一时刻只有一个 Hub（锁住 `<数据目录>/host.lock`，进程死亡时由系统放开；拿不到时退出码 3）。按需起的 Hub 不运行记忆生成，App 启动时先让它退出再起自己的。
- **位置**（`ManagedHubLayout`）：Hub 的数据目录就是 `~/Library/Application Support/Amai/store`；socket 在数据目录里，路径超过 `sun_path` 时改放 `/tmp/amai-<uid>-<哈希>/`；
  Hub 的日志 `logs/host.log`；启动配置与运行信息在 `host-run/`。数据目录的其余内容见 §4。发件箱在 `~/Library/Application Support/Amai/outbox/`。
- **环境变量**：App 经 `AMAI_HUB_*` 告诉 Hub 凭据的存放方式与钥匙串前缀；App 与 `amai-mcp` 读 Hub 位置的变量是 `AMAI_HUB_DATA_DIR`、`AMAI_HUB_SOCKET`、`AMAI_HUB_AUTH`、`AMAI_HUB_LAUNCH`（改名之前的 `AMAI_HOST_*` 照样接受，新名优先）。
- 独立形态（家用主机上单独运行 Hub、其他设备经 TLS 连接）的代码路径存在（`listen`、配对、设备密钥；Node 一侧是 `HubEndpoint.remote`，TLS 1.3 并固定 Hub 的证书指纹），
  用合成数据在一台与两台机器上验证过两个 Node 进程的上传、断线、补传、各自的删除与吊销（[E23](../eval/experiments/E23-remote-node/README.md)）。正式的 App 可以连接另一台 Mac 上由 App 监管的 Hub（设置的「设备」页；做法与限制见 [remote-app-plan.md](remote-app-plan.md)，双机验收见 [E24](../eval/experiments/E24-remote-app/README.md)）；
  没有界面、单独常驻的 Hub 还不是产品形态。记忆生成不区分设备。
- **授权**（ADR-0026）：Hub 是账户与授权中心，Node 只代表用户发起管理请求；设备与 Agent 各自授权、各自吊销，没有连带与继承。App 默认同时有 `sensor` 与 `owner`，不区分本机与远程。
- **设备操控**（ADR-0031）：外部 Agent 经对外 MCP 调用设备工具 → Hub 核对「Agent × 设备 × 能力」的授权，需要时经 `WatchApprovals` 的流请用户批准，授权方式是「与 Agent 所在电脑相同」时改由 Agent 决定（ADR-0033）→ 经设备自己建立的 `Attach` 流交给它执行 → 设备用 `Complete` 交回结果。Hub 不去连设备；设备上的开关关着时没有这条流。操作至多执行一次，等待批准的操作与「10 分钟内允许」只在内存里。

#### 本机通道：连接、发现与停止

同一台机器上、同一个用户的进程经本机通道连接 Hub（`internal/localipc`）。通道上是明文的 HTTP/1.1 或 h2c，服务与 TLS 端口上的相同；双方是同一个用户由系统保证：

| | macOS、Linux | Windows |
|---|---|---|
| 端点（没有另外指定时） | Unix socket `<数据目录>/host.sock` | 命名管道 `\\.\pipe\amai-hub-<数据目录路径的散列>` |
| Hub 只接受同一个用户 | socket 的权限是 0600，对端的用户由内核给出 | 管道的访问控制表只有当前用户，也拒绝经网络来的连接 |
| 客户端确认对方 | socket 在用户自己的目录里，别人放不进去 | 连上之后先核对管道的属主，不是当前用户时什么都不发送：管道名全机可见，别的用户可以抢先建一个同名的 |
| 数据目录的锁 | `flock` | `LockFileEx`，锁住整个文件 |

Windows 上没有用回环 TCP：任何用户的进程都能连接它，也能在 Hub 没有运行时占用那个端口，骗走客户端发来的令牌。

- **监听**：`serve --socket <端点>`（启动配置的 `socket`、`AMAI_HUB_SOCKET`），`off` 表示不开。对外 MCP 的端点缺省由它加后缀得到（`host-mcp.sock`、`…-mcp`），也可以用 `mcp_listen` 指定。
- **发现**：Hub 可以服务之后把实际的端点写进 `<数据目录>/host.json`（`pid`、`version`、`socket`、`tcp`、`fingerprint`、`mcp`、`started_at`、`on_demand`），退出时删掉。不是由自己启动 Hub 的客户端从那里取端点。`mcp` 的写法是 `unix:<路径>`、`pipe:<管道名>` 或 `http://127.0.0.1:<端口>/mcp`。升级数据库期间还没有端点，进度在 `host-startup.json`。
- **认证**：`<数据目录>/local-token` 是一行文字的引导令牌，只有当前用户可读，每次启动重新生成，退出时删掉。客户端把它放在 `Authorization: Bearer` 里；它在本机通道之外无效。Node 用它完成本机配对，之后用自己的设备密钥登录。
- **停止**：下面几种办法都在 `shutdown_timeout_seconds` 之内有序地关闭；`host.lock` 放开了才说明数据库已经关好。
  - SIGTERM、SIGINT（macOS、Linux）。App 停止自己监管的 Hub 用它。
  - `serve --exit-with-parent`：父进程关掉给 Hub 的标准输入（管道），或者父进程不在了。Windows 上没有 SIGTERM，监管 Hub 的进程用它，父进程崩溃时 Hub 也不会留下。标准输入不是管道时只看父进程还在不在。
  - `amai-hub stop`（`POST /v1/admin/shutdown`，只接受本机通道上的 owner），等到锁放开才返回。用于不是自己启动的 Hub，例如按需起的。

#### Windows 上的 Hub

同一套代码交叉编译（`GOOS=windows`，纯 Go）。除本机通道以外的差别：

- **只有当前用户能访问数据**：文件的访问控制继承自目录，所以 Hub 建立数据目录时只给当前用户、系统与管理员；已有的目录对别人开放时收紧它，做不到（目录属于别人，或者所在的卷没有访问控制，如 exFAT）就拒绝启动。
- **替换与删除文件**时别的进程可能正打开着它（界面在读、杀毒软件在扫描）：等一小会儿再试，至多 2 秒（`internal/files`）。
- **凭据**在 Credential Manager，超过单条上限 2560 字节的分成几条。它只在用户登录的桌面会话里可用；不可用时退回 `<数据目录>/secrets` 里的文件，与其他平台相同。
- **Claude Code** 与它启动的进程放在同一个 Job Object 里，停止一次运行、Hub 退出或崩溃时一起结束。
- **时区数据**编译在程序里（系统没有 IANA 时区库），随 Go 的版本更新。
- 图形程序启动 `amai-hub.exe` 时要带 `CREATE_NO_WINDOW`，否则会出现控制台窗口。

### 11.2 Hub 的包划分（`src/hub`，Go 模块）

| 包 | 职责 |
|---|---|
| `cmd/amai-hub` | 命令：`serve`、`stop`、`pair`、`devices`（列出与吊销设备）、`doctor`、`settings`、`mcp-token`、`mcp`、`backup`、`restore`、`adoption`、`version`；启动配置 |
| `internal/app` | 装配、启动顺序、后台任务清单、管理端点、记忆生成的接线、检索索引与向量服务的接线、按需模式 |
| `internal/transport`、`internal/auth` | 本机通道与 TLS 1.3 监听、拦截器、图像上传端点；Hub 身份、设备配对、P-256 挑战登录、短期令牌、吊销（令牌、登录、未用的配对码与正在处理的请求一起失效）、同机对端校验 |
| `internal/ingest` | `IngestService`：复检（L4 规则版本、脱敏版本）、幂等、墓碑、连续确认水位、缺口（ADR-0021）、设备删除自己的一段时间（ADR-0025） |
| `internal/store`、`internal/blob` | 唯一可以导入 SQLite 驱动的包；全部表、访问过滤、等级继承、生命周期、人物、全文检索、墓碑日志、设备与流、设置；图像目录、解码与按主体遮挡 |
| `internal/domain`、`internal/textrules` | 隐私等级、访问主体与范围、错误类别、服务地址的本机判定（`IsOnDeviceURL`）；与 Node 必须一致的确定性规则（凭据、L4、分词），由 `src/proto/conformance` 的向量保证 |
| `internal/overview`、`internal/memorygen`、`internal/toolloop`、`internal/claudecode` | 感知概览；记忆生成的工具、提示词、写入校验、计划与调度；Agent 运行时；Claude Code 的执行器、单次对话模型与内部 MCP 入口（回环 HTTP + 一次性令牌） |
| `internal/privacy` | p6 标准、分类器、唯一的按需分类服务 |
| `internal/llm`、`internal/secrets` | 模型调用的唯一出口（`anthropic`、`openaicompat`（对话与向量）、`chatgptplan`、`modelconfig`）与外发闸门；凭据存储（钥匙串或文件） |
| `internal/query`、`internal/assistantrpc`、`internal/assistant`、`internal/retrieval` | 面向界面的查询与管理服务；`AssistantService`（只剩以前的对话的查看与删除）；`search_memory` 的检索来源（以前的对话循环只编译进测试构建，给 Benchmark 的 QA 用）；混合检索、外部向量服务（`ServiceEmbedder`）与删除后的索引清理 |
| `internal/control` | 设备操控：连着的设备、等待批准的操作、限时允许、转交与等待结果（ADR-0031） |
| `internal/mcpserver`、`internal/export` | 对外 MCP（无状态 Streamable HTTP，每客户端一个令牌；六个只读的记忆工具，以及只给得到设备授权的客户端的设备工具）与 stdio 转发；Markdown 与 JSON 导出（与 v0.3 的 Swift 实现逐字节相同） |
| `internal/jobs`、`internal/backup`、`internal/adopt`、`internal/dirlock` | 后台任务调度；备份与恢复（恢复时重放当前的墓碑日志）；接管 v0.3.x 的主数据库与两种回滚；数据目录锁 |
| `internal/localipc`、`internal/files`、`internal/diskspace` | 平台差别集中的地方：本机通道（Unix socket、命名管道）；文件的替换、删除、落盘与访问控制；卷的剩余空间 |
| `internal/testcontrol` | 只在 `amai_testcontrol` 构建标签下编译的测试控制服务（Benchmark 用），正式二进制里没有它的符号 |

### 11.3 Node（Swift）

target 与依赖见 §8。与 Hub 有关的是 `AmaiSealing`（封装，设备侧）、`AmaiProtocol`（生成代码）、`AmaiHubClient`（协议客户端）、`AmaiHubReadPath`（界面接口与设置的协议实现）、`AmaiDeviceControl`（执行 Hub 交来的操作）、`AmaiHubIngest`（发件箱与上传）、`AmaiHubSupervisor`（子进程监管）。Node 没有进程内的后端可以退回：连不上 Hub 时界面说明原因，采集照常写进发件箱。

### 11.4 契约

`src/proto/amai/v1`（[src/proto/README.md](../src/proto/README.md)）：会话与配对、摄入、感知数据、活动、记忆、笔记、证据、人物、隐私、设置、模型账户、状态与变更、导出、助手、设备操控，共 16 个服务；
图像走 `PUT /v1/blobs/{sha256}` 与 `GET /v1/observations/{id}/image`。Connect RPC（一元调用 `application/proto`，服务端流 `application/connect+proto`）。
只追加、不改编号与含义，`buf lint` 与 `buf breaking`（WIRE_JSON）检查；访问主体由连接的认证得出，请求里没有主体字段。`testcontrol.proto` 只在测试构建里。
已移除的本机模型来源在契约里标为 reserved（`MODEL_SOURCE_LOCAL`、`local_model_tag` 等），编号不复用。

### 11.5 数据流

```text
采集（窗口批次，未脱敏，只在内存）
  → 封装 Sealer / ImageSealing（凭据脱敏、L4 判定、图像永久脱敏与 HEIC 编码）——未脱敏的内容到此为止
  → 发件箱 Outbox（outbox.sqlite + blobs/，只存已封装的内容；5 万条 / 2 GiB / 30 天，超出时裁到 90% 并声明缺口）
  → 上传 OutboxUploader（先补做待执行的删除 → 图像 HEAD / PUT → Submit → 逐条结论、确认水位、墓碑）
  → Hub IngestService（复检 L4 与脱敏版本、幂等、墓碑、去重、一个事务）→ 主数据库
  → 记忆生成（Hub 的调度器；引擎按设置现取：API Key / 外部模型服务、ChatGPT 订阅、Claude Code）→ 活动与记忆
  → 读取方：界面（经 RPC）、外部 Agent（对外 MCP，令牌；含助手 Amai Agent）、Markdown 导出（Hub 的后台任务）
```

- App 不打开主数据库：Hub 是唯一打开它的进程。删除时间段依次删这台设备的原始缓冲、发件箱（与上传互斥，换成缺口）与 Hub 上的数据；Hub 删除之后执行 `VACUUM`。
- 事后识别的等待队列在发件箱里；补写作为记录上传。原始缓冲的位置与事后识别的裁剪范围留在设备上，不进入契约。
- 设置的归属：记忆模型、向量服务、"检查我输入的内容"、外部 Agent 与设备的授权、记忆语言、云端确认、API Key、是否保存画面、保留期限、定时备份以 Hub 为准（API Key 只在 Hub 的凭据存储里，设置页只看到掩码）；
  采集参数、排除名单、快捷键留在本机配置；用哪个 Agent 在 App 的偏好里，它的令牌在钥匙串里；Agent 自己的设置与对话在 Agent 那里。
- v0.3.x 的安装第一次启动时由 `amai-hub adoption run` 接管现有的主数据库：预检、备份、演练、原地追加迁移、核对、提交点；可以回滚（`amai-hub adoption rollback`，缺省原地撤回、保留接管后的数据，之后可以用 v0.3.x 打开；host-client-architecture §8.5、§8.8）。

### 11.6 持久化与线上的名称（不改）

Host / Client 改称 Hub / Node 时（ADR-0022），代码标识符、Swift target、Go 包、二进制、环境变量、日志类别、界面文字与文档都改了；下面这些**没有改**：它们写在用户的磁盘、钥匙串、偏好、数据库或线上协议里，改名需要迁移，而回滚到 v0.3.x 或 `refactor/host-client` 的构建时旧版本会找不到它们。新代码继续使用这些名字，不要"顺手"改掉。

| 名称 | 位置 | 说明 |
|---|---|---|
| `host.json`、`host.lock`、`host-adoption.json`、`host.sock`、`host-mcp.sock` | Hub 的数据目录（一体形态是 `Amai/store/`） | 运行信息、数据目录锁、接管日志、socket（Windows 上是命名管道 `amai-hub-<散列>`，不在数据目录里）；`/tmp` 退路目录 `/tmp/amai-<uid>-<哈希>/` 同样 |
| `host-run/`（`host.toml`、`host.pid`、`supervisor.lock`）、`logs/host.log` | App 的数据根目录 | 一体形态下 Hub 的启动配置、进程号与日志 |
| `store-adoption-backups/`、`store-backups/` | App 的数据根目录 | 接管的备份、定时备份（`<数据目录>-adoption-backups`、`<数据目录>-backups`） |
| `Amai-Host`、`Amai-Dev-Host`（Linux `amai-host`） | Application Support | 独立运行的 Hub 与外部 Hub 的缺省数据目录 |
| 表 `host_settings`、`host_migration` | 主数据库 | Hub 的设置文档、Hub 追加迁移的登记 |
| `gap.declared_by` 的取值 `host` / `client` | 主数据库 | 缺口由谁声明 |
| lineage 取值 `host`（还有 `swift`、`absent`、`unknown`） | `amai-hub adoption status --json` | 数据库的来历；`verify-hub-adoption.sh` 依赖它 |
| `agent_run` 表、`origin = "agent:<运行>"` | 主数据库 | 记忆生成的运行记录与写入来源（Go 包已改名 `toolloop`，数据不改） |
| 钥匙串服务前缀 `com.amai.host`（开发变体 `com.amai.host.dev`）；设备密钥 `Amai Host Client`（`Amai Dev Host Client`） | 钥匙串 | Hub 的凭据；App 连同机 Hub 用的设备密钥 |
| UserDefaults `hostDataDirectory`、`hostSocket`、`hostAuth`、`hostLaunch` | App 的偏好域（`com.amai.app` / `com.amai.app.dev`） | Hub 的位置，App 与 `amai-mcp` 读；`hostReadPath` 不再读取，残留在偏好里不清除（回滚到 `refactor/host-client` 的构建时它仍然有效） |
| `/v1/admin/host-settings` | Hub 的管理接口 | 契约里还没有的 Hub 设置 |
| proto 的字段名与类型全名：`HostSettings`、`host_version`、`client_name`、`min_host_protocol_version`、`min_client_protocol_version` 等 | `src/proto/amai/v1` | JSON 名（`hostVersion`、`clientName`）在线上可见；`buf breaking` 按类型全名比较 |
| `config.json` 与 Hub 设置里的 `assistant.agent`、`consolidationModel` | 配置与 `host_settings` | 以前的助手的模型（不再使用，保留原值）、记忆模型的键（来自旧架构，为兼容保留） |
| `AMAI_HOST_*`、`--host-binary`、`AMAI_MCP_HOST_IDLE` | 外部 MCP 客户端的配置 | 不是持久化的名字，但写在用户的客户端配置里：`amai-mcp` 照样接受，新名优先 |
| Benchmark 结果里的 `host`（驱动名、指标变体"进程=Host"、`StageResources` 的 JSON 键） | `eval/benchmark/results` | 改了就与已有的运行结果和基线对不上 |

## 界面本地化（2026-11-05）

- 界面语言：简体中文（源语言）、English、日本語，或跟随系统。设置写入本应用偏好的 `AppleLanguages`，与 macOS 系统设置中"按 App 设置语言"是同一个设置，选择后立即生效、不需要重启：启动时主 bundle 被换成 `InterfaceLanguageBundle`，所有文字查找（`String(localized:)` 实测走非公开的 `_localizedStringForKey:value:table:localizations:`，公开入口也一并转发）转到所选语言的 `.lproj`；各界面入口套 `followsInterfaceLanguage()`，语言变化时以新 locale 重建。系统将来不再经过这些入口时，退化为按启动语言显示（需重启），不会出错。与记忆语言相互独立。
- 文字集中在 `src/node/macos/Resources/Localizable.xcstrings`（String Catalog）。SwiftUI 文本字面量会自动查找翻译；代码中拼出来的字符串使用 `String(localized:)`。记忆内容、提示词与语言自称（"简体中文"等）不走界面本地化。
- `./scripts/localize.sh` 让编译器提取全部可本地化字符串（含插值占位符）并同步到 String Catalog，已有翻译保留，最后统一回仓库的 JSON 格式。新增界面文字后运行它，再补英文与日文翻译。
- 品牌名与 OpenAI 规定的英文按钮文字（"Continue with ChatGPT"、"Manage usage" 等）标为 `shouldTranslate: false`，各语言相同。同一中文在不同位置含义不同、日文需要不同译法时，用带 `defaultValue` 的独立键（旧时间线视图用过这种键；该视图随 ADR-0017 删除后，目前代码里没有这样的键）。
- `src/node/macos/Tests/AmaiCoreTests/LocalizationTests.swift` 检查每个需翻译的键都有英文与日文译文、占位符一致、日文中没有简体字，以及三种语言的权限说明齐全。界面排版用隔离预览检查：`--memory-preview <目录> --memory-preview-tour <输出目录> -AppleLanguages '(ja)'`（`--onboarding-tour` 同理；合成数据的语言跟随界面语言）。
- 日期与时间一律用系统格式化（`formatted(...)`），随界面语言显示；界面语言设置识别带地区的标签（`ja-JP`、`en-GB` 等）。
- `scripts/bundle.sh` 把 String Catalog 编译成各语言的 `.lproj` 放进 App 主 bundle，权限说明的翻译在 `src/node/macos/Resources/InfoPlist/*.lproj`；`Info.plist` 声明 `CFBundleLocalizations`。

