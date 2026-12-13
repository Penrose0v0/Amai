# 底层架构重构方案：感知数据独立于理解

> 状态：**整体方案已确认**（2026-11-26 用户确认，并作了若干修正）。已定的决策见 [ADR-0013](decisions/0013-observation-first-architecture.md)、[ADR-0014](decisions/0014-sqlite-primary-store.md)、[ADR-0015](decisions/0015-privacy-levels-and-egress.md)；本文是实施方案与进度记录。
> §1、§2、§6 是确认前的评审与异议，保留原文作为决策背景，其中与后来决定不一致的地方以 §7 的决策状态为准。
> 标注约定：§1 的问题均对照代码、测试或评测报告核实过；**待验证** 需要实验给出数据后再定（§11）；**待确认** 需要用户决定（§7、§12）。

核心原则：**感知信息的收集、处理与持久化，不依赖系统对这些信息的理解和记忆生成能力。**

---

## 1. 现状评审

评审范围：全部 `Sources/`、`Tests/`、`docs/`、最近一次 benchmark 报告与 2026-11-03 人工审计。行号以 2026-11-26 的工作区为准。

### 1.1 数据流：持久化被理解能力卡住（本次重构要解决的根本问题）

| # | 问题 | 证据 |
|---|---|---|
| A1 | 原始帧只活 72 小时 / 2 GB，能否留下文字取决于抽取是否成功。本地模型没装时抽取停在水位线等待，帧到期后永久丢失 | `RawSpoolLimits.default`；`ExtractionPipeline.runOnce` 遇到 `modelNotInstalled` 直接 `break`；`lookback = 72h` 与 TTL 相同 |
| A2 | 每 15 分钟窗口最多选 15 帧做 OCR，其余帧从来没有文字；选中帧的 OCR 存盘截到 4000 字符，给模型的只有 600 字符 | `ExtractionConfiguration.maxFramesPerBatch = 15`；`Options.ocrStoreChars = 4000`、`ocrPromptChars = 600` |
| A3 | 细节在"片段"这一层丢失，之后无法找回。benchmark 端到端里酒店名、"3 晚"、截止日期都在 OCR 里，但片段摘要没写，记忆层只看得到标题与摘要 | `eval/benchmark/runs/20261122-154453-full-v0.2.1/details/e2e-qa-records.jsonl`；整理输入只有片段与应用名（`EvidenceLedger.forDay`） |
| A4 | 层间只有"按天拉取 + 固定轮询"（抽取 60 秒、同步 60 秒、整理 600 秒），间隔硬编码，没有事件通道 | `SegmentSource`；各 `Options` 默认值 |
| A5 | 抽取的批处理假设"每 10 秒一帧"：`frameSpan = 10` 写死，间隔超过 2 分钟即切窗。事件触发后这些假设都不成立 | `BatchingOptions` |

### 1.2 感知：采不到窗口级信息

| # | 问题 | 证据 |
|---|---|---|
| B1 | 固定 10 秒截图：6 秒的短状态覆盖 0/1；画面不变时仍在截，约 58% 的 tick 是重复画面 | benchmark `shortStateCoverage`；`roadmap.md` M1 实测 |
| B2 | `windowTitle` 字段存在但后台采集从不填写；没有窗口 ID、位置、尺寸；焦点只到应用级 | `ScreenCapturer.performTick` 构造 `PerceptionMetadata` 时只填 `app` / `bundleId` |
| B3 | 后台采集完全不读 AX。现有 `AccessibilityReader` 只读窗口标题与选区，没有读整棵树的能力 | `AccessibilityReader.swift`（仅交互时使用） |
| B4 | OCR 契约没有坐标：`OCRLine` 只有文字与置信度，Vision 的 `boundingBox` 在排序后被丢弃 | `AmaiCore/TextRecognition.swift`；`VisionTextRecognizer.recognize` |
| B5 | 交互事件只有"应用激活"。没有点击、输入、滚动事件，也没有触发采集的通道 | `InteractionMonitor`（只监听 `didActivateApplicationNotification`） |
| B6 | 去重只是给抽取层的提示，重复帧照样编码；"指纹 + OCR 文字"的判定反而比只用指纹差（75.9% 对 93.1%），没有测试守着 | `metadata.duplicateOf`；benchmark 成对去重 |
| B7 | 视频分段无法按帧删除或改写：删除时间段只能整段（最长 10 分钟）删掉；图像脱敏也无从下手 | `RawSpool.erase` 注释"分段无法局部裁剪，宁可多删" |

### 1.3 存储与检索

| # | 问题 | 证据 |
|---|---|---|
| C1 | `extracted/` 是按天的 JSONL / JSON。检索是最近 7 天的线性扫描加小写子串匹配，不能按窗口、时间范围、应用组合查询 | `ExtractionStore.search` |
| C2 | `extracted/` 没有保留策略，只增不减（现有数据 38 天 48 MB，量小只是因为每窗 15 帧且截断） | `ExtractionRecoveryTests` 的增长上界测试注释 |
| C3 | 溯源只到日期。长期记忆条目没有 ID，靠规范化文本识别；"来源已删除"标记未实现 | `MemoryItem.sources`；`EraseCompletenessTests` 的 known issue |
| C4 | daily 时间线的真相其实在 `segments.json`，Markdown 区块每次整体重渲染（区块内的修改会被覆盖）。"Markdown 是唯一真相"对时间线已经不成立 | `MemorySync.rewrite`、`TimelineBlock` |

### 1.4 隐私

| # | 问题 | 证据 |
|---|---|---|
| D1 | 脱敏分散在四处（交互式 OCR、抽取、整理发云端前、助手上下文块），没有统一出口。`sendsDataOffDevice` 只用于界面标签，没有代码据此拦截 | `LiveContextReader`、`ExtractionPipeline`、`ConsolidationModel.swift`、`ContextBuilder` |
| D2 | 未脱敏的原始帧在磁盘上停留 72 小时；完全没有图像脱敏；截图可经助手的"带上屏幕"发往云端 | `RawSpool`；`ScreenLook` |
| D3 | 脱敏只覆盖形态固定的凭据。排除规则只到"前台应用"加 SCK 的应用过滤，没有窗口标题、无痕窗口规则；bundle id 匹配区分大小写（known issue） | `SecretRedactor`、`ExclusionListPolicy`、`PrivacyDefaultsTests` |
| D4 | 助手发往云端的 `<memory>` 块（含用户手写笔记）、历史消息不经过脱敏 | `MemoryRecall`、`AssistantSession` |
| D5 | "日志不含内容"只是约定，没有测试；多处把 `String(describing: error)` 以 `.public` 写入，可能带路径 | `AppModel.swift`、`ExtractionPipeline.swift` |

### 1.5 模型与 Agent 基础设施

| # | 问题 | 证据 |
|---|---|---|
| E1 | **仓库里目前没有工具调用循环**。ADR-0011 删除了助手的 Agent 循环；留下的只有 `ChatModel` 的工具契约和四个 Provider 的解析实现 | `AssistantSession.turn` 只消费 `.text` |
| E2 | 四套并行的模型协议（`ModelProvider`、`MemoryLanguageModel`、`CloudTextClient`、`ChatModel`），没有一套同时支持工具与结构化输出；每家云端各有两份传输实现 | `AmaiInference`、`AmaiMemory`、`AmaiCloud`、`AmaiCore` |
| E3 | 本地 KV cache 每个模型标签只有一个槽位，带工具的请求走不了前缀缓存。后台 Agent 与助手共用同一个本地模型时会互相顶掉缓存 | `LocalModelRuntime.usesPrefixCache` |
| E4 | `heavyWorkAllowed` 对云端整理同样生效（云端不占 GPU 却会因电量被推迟），推迟没有上限，只在批次开头检查 | `AppModel.heavyWorkAllowed` |
| E5 | Gemma 4 E4B 的工具调用不可靠（ADR-0011 的结论之一）；本地整理质量差：人工审计 Precision 47% / Recall 39%，Opus 为 73% / 94% | `eval/memory/audits/2026-11-03.md` |

### 1.6 App 与工程

| # | 问题 | 证据 |
|---|---|---|
| F1 | `AppModel` 1071 行，集装配、配置、引导、升级、擦除、开发参数于一身；初始化中途失败时已建好的采集与抽取仍会启动，菜单却显示"无法启动" | `AppModel.init` |
| F2 | 配置损坏时回退默认值，之后的任何一次保存会用"默认值 + 改动"覆盖用户原文件 | `ConfigStore.load` |
| F3 | 静默吞错：删除片段两处 `try?`（用户以为删了）；助手检索失败等同于"没有记录" | `AppModel.deleteSegment`、`MemoryRecall` |
| F4 | 没有性能 / 资源 / 长跑测试，没有 CI；App 级编排（擦除、暂停）没有整体测试 | `Tests/`；仓库无 `.github/` |
| F5 | 多处文档与注释已过时（`Package.swift` 仍称 AmaiAssistant 含"Agent 循环"；ADR-0010 被 0011 / 0012 部分取代） | — |

---

## 2. 复用 / 修改 / 重写 / 废弃

| 模块 | 结论 | 说明 |
|---|---|---|
| `ScreenCaptureKitSource`、`WindowFrameSource` | 复用，扩展 | 增加窗口枚举（ID、标题、位置、层级、所属应用）；截图调用本身不变 |
| `PrivacyPolicy`、`ExclusionListPolicy`、SCK 应用过滤、安全输入检测 | 复用，扩展 | 判定单位从"前台应用"扩到"每个窗口"；fail-closed 语义不变 |
| `PowerMonitor`、`SystemStateMonitor`、`SystemIdleTimeSource`、`TargetAppTracker` | 直接复用 | — |
| `ScreenFingerprint`、`ScreenTextSimilarity` | 直接复用 | 用于全屏与每个窗口的变化检测 |
| `VisionTextRecognizer` | 修改 | 保留坐标（行级必需，词级用于图像遮挡） |
| `AccessibilityReader` | 复用基础设施，新增能力 | 复用 `BlockingCall`、超时 / 总时限、`WebEngine` 分类、`prepare` 的 Chromium / Electron 处理；整树读取是新代码 |
| `ScreenCapturer` | 重构 | 保留 `Dependencies` 注入、`controlGeneration` 防竞态、失败退避、跳过占位；`performTick` 改为"由触发器驱动的一次批次采集" |
| `InteractionMonitor` | 重写为触发源 | 保留"被排除应用只留占位、暂停期间不记"的行为 |
| `LiveContextReader`、`RecentContextBuffer`、`SelectionCopier` | 复用 | 助手的交互式读取不在本次范围；最新帧缓存改为读取新的批次 |
| `RawSpool`、`FrameStore`、`SpoolReader` | 保留，去留待实验 | 不提前废弃。P1 作为新存储的数据来源；HEVC 分段是图像存储的候选之一（§7 D2） |
| `SecretRedactor` | 直接复用 | 成为 Bridge 脱敏的规则核心，补版本号 |
| `ExtractionPipeline`、`Batcher`、`FrameSelector`、`SegmentParser`、抽取提示词 | 废弃（切换完成后） | `IdleClassifier` 的判定规则迁入感知概览与无模型兜底 |
| `ExtractionStore` | 废弃（切换完成后） | 墓碑、损坏文件另存的做法移植到新存储；旧数据只读导入 |
| `MemoryStore`、`SystemBlock`、`MarkdownSections`、`SnapshotStore` | 复用，改用途 | 切换前照常工作；切换后用于导入现有记忆与生成 Markdown 导出。快照由 `memory_revision` 接替 |
| `MemoryItems` | 修改 | 条目模型迁入主数据库，带稳定 ID、用户修改标记与隐私等级（§4.5）；Markdown 解析保留给导入 |
| `CategoryUpdater`、`CategoryPolicy`、`EvidenceLedger` 的校验规则 | 复用，改形态 | 从"校验模型一次返回的操作列表"改为"每个写入工具的服务端校验"。这是现有实现里最有价值的部分（本地模型 56% 的操作被它拒掉） |
| `Consolidator` | 废弃（切换完成后） | 调度、进度、防删除竞态的做法移植到记忆生成任务 |
| `MemoryIndex`、混合检索、`MemoryLibrary`、`MemoryAPI` | 复用，换数据源 | 检索算法与接口不变，数据从主数据库读取；分词规则提到 `AmaiCore` 供三层共用；增加 `social`、条目 ID、来源证据查询、访问主体 |
| `MemorySync`、`TimelineBlock` | 修改 | 成为 Markdown 导出的一部分：数据来自活动记录，渲染逻辑不变 |
| `SchemaMigration` | 复用模式 | Markdown → 主数据库的导入沿用"校验 → 归档 → 可回滚"的流程（§9） |
| `AmaiInference`（MLX、`InferenceGate`、向量模型） | 直接复用 | VLM 描述器与本地 Agent 模型都经过它 |
| `ChatModel` 及四个带工具的实现 | 复用 | 原生 Agent Loop 建在它上面 |
| `MemoryLanguageModel`、`CloudTextClient`、`ModelProvider` | 逐步收敛 | 记忆生成不再使用；`ModelProvider` 仅留给 VLM 描述。不在本次强行合并 |
| `ClaudeCodeClient` | 复用进程管理 | 作为 CLI 类 Runtime 适配器的基础；需修复不响应取消、输出无上限的问题 |
| `AmaiMCP`（只读，对外） | 保持只读，扩展 | 改读主数据库，之后扩展到三个层级（独立检索、来源回溯），按客户端的授权过滤；内部 Agent 用的写工具不走这个入口（§5.6） |
| `AmaiAssistant`、聊天界面 | 不动 | ADR-0011 的固定管线保持；是否让助手检索感知数据另行决定 |
| Memory Browser、时间线界面 | 修改数据来源 | 时间线改读活动记录；新增感知数据检索与证据查看 |
| `AmaiBenchmark`、`AmaiMemoryEval`、`AmaiQAEval` | 复用评分与报告，扩展数据 | 脚本格式升级到含事件、窗口、AX 的 v2（§10） |
| `AppModel` | 拆分装配部分 | 只拆与新数据流有关的装配与启动门控，不做无关重构 |

---

## 3. 目标架构

### 3.1 模块与依赖

```text
                        ┌────────────── App Shell（装配、设置、界面） ──────────────┐
                        │                                                          │
  用户操作 / 定时兜底     ▼                                                          ▼
 ┌───────────────┐ CaptureBatch ┌──────────┐ 写入 ┌───────────────────┐ 读写 ┌─────────────────┐
 │ AmaiPerception│─────────────▶│AmaiBridge│─────▶│     AmaiStore     │◀────│   AmaiMemory     │
 │ 触发·采集·变化  │  （内存队列）  │脱敏·去重   │      │ 主数据库：三层数据   │     │ 活动与记忆的写入   │
 │ 检测·OCR·AX   │              │VLM 调度   │      │ 关联·隐私等级·授权   │     │ 规则·检索·导出    │
 └───────────────┘              └──────────┘      │ 检索·概览·保留·删除  │     └────────▲────────┘
                                     │            └─────────▲─────────┘              │
                                     │ VisualDescriber（协议）│ 读（带访问主体）         │ 写（经校验）
                                     ▼                      │                        │
                                AmaiInference          ┌────┴────────────────────────┴────┐
                                                       │            AmaiAgent              │
                                                       │ 工具目录·记忆生成任务·AgentExecutor │──▶ Runtime 适配器
                                                       └───────────────────────────────────┘   原生循环 / Claude Code / Codex / Pi
```

依赖方向（包层面强制，沿用现有做法）：

- `AmaiCore`：数据契约与协议（含 `PrivacyLevel`、访问主体、检索分词），无第三方依赖。
- `AmaiPerception` → Core。
- `AmaiStore` → Core、GRDB。**唯一**直接读写主数据库的模块；所有读取接口都要求访问主体（§5.3）。
- `AmaiBridge` → Core、Store。VLM 与图像脱敏模型通过 Core 中的协议注入，不依赖 `AmaiInference`。
- `AmaiMemory` → Core、Store。活动记录与长期记忆的业务规则；不直接写 SQL 之外的任何持久化（Markdown 只是导出）。
- `AmaiAgent` → Core、Store、Memory。定义 `AgentExecutor` 协议、工具目录、记忆生成任务；包含建在 `ChatModel` 之上的原生循环。
- Runtime 适配器（CLI 类）→ `AmaiAgent` 的协议 + 进程管理；工具经内部 MCP 入口回到宿主。
- 感知、Bridge、存储三者都不依赖任何模型或 Agent。**去掉 `AmaiAgent` 和 `AmaiInference`，采集 → 脱敏 → 存储 → 检索 → 概览仍然完整可用**，这是核心原则在依赖图上的体现。

### 3.2 数据流

```text
① 触发        事件（应用 / 窗口切换、点击、输入停顿、滚动停止…）或定时兜底 → 防抖 → 一次批次采集
② 采集        同一时刻：各显示器截图 + 窗口列表（ID、标题、位置、层级）+ 焦点窗口
③ 变化检测     全屏与每个窗口各自比对指纹；结合"事件落在哪个窗口""窗口状态是否变化"决定重做哪些提取
④ 本地提取     变化的部分做 OCR（带坐标）、读 AX；未变化的部分直接带上一次的结果
⑤ Bridge      脱敏（文本 + 图像）→ 按内容去重 → 一个事务写入存储
⑥ 视觉补充     （可选、异步）VLM 描述去重后的图像，结果作为独立记录补写
⑦ 记忆生成     调度器按游标发起 Agent 运行：概览 → 检索感知数据 → 写活动记录 → 写长期记忆
⑧ 读取        界面、助手、MCP 各自独立检索三个层级
```

①–⑤ 是不含任何模型的主干；⑥ ⑦ 失败、延迟或关闭都不影响主干。

---

## 4. 数据结构与持久化

### 4.1 感知层输出（内存，不落盘）

```text
CaptureBatch
  id            批次标识（时间有序，UUIDv7）—— 同一次感知的全屏与窗口数据共用
  wallTime / monoTime
  trigger       { kind: appSwitch | windowFocus | click | typingPause | scrollStop | clipboard
                        | visualChange | timer | manual, detail }
  idleSeconds, keyIdleSeconds（距上次键盘按键，零权限、无键值无次数）, powerProfile, focusWindow
  displays[]    DisplaySnapshot { displayId, bounds, scale, image, fingerprint, changed }
  windows[]     WindowSnapshot  { windowId, pid, appName, bundleId, title, frame, layer, zOrder,
                                  displayId, isFocused, visibleFraction,
                                  image（裁剪区域或单独截图，§7 D1）, fingerprint,
                                  imageState:  changed | unchanged,
                                  ocr:  fresh(OCRResult 带坐标) | reused | skipped(原因),
                                  ax:   fresh(AXSnapshot) | reused | skipped(原因) | unavailable,
                                  parserHint   预留给 App-specific Parser，本次恒为空 }
  skipped       被隐私策略跳过时：只有原因，没有任何内容与应用信息（沿用现有占位做法）

AXSnapshot      { nodes[]: { role, subrole, title, value, description, frame, depth, childCount, isFocused },
                  truncated, nodeCount, elapsedMs }
OCRResult       { lines[]: { text, confidence, box, words[]?: { text, box } } }
```

`reused` 携带的是感知层内存里上一次结果的值（不是存储引用）：Bridge 是否把上一次写成功，不影响这一次的完整性。

### 4.2 主数据库总览（ADR-0014）

三层数据、来源关联、隐私等级、授权与运行记录都在**同一个 SQLite 主数据库**里：`Application Support/Amai/store/amai.sqlite`（GRDB，WAL）。图像是它引用的文件。它是不可重建的主数据：版本化迁移、启动时完整性检查、损坏时保全原文件并报告（不删除重建）、提供备份与导出。

可重建的只有两样：全文索引（FTS5 表，与内容在同一个库里、同一个事务内更新）和向量（仍在可删除的 `index/`）。

**隐私等级标在内容块上，不标在整条感知数据上**（ADR-0015，2026-11-27 修订）。同一张截图里可能同时有 L0、L1、L2 的内容：检索时逐块过滤，不因为其中一块敏感就让整条不可见。带等级的单位：

| 数据 | 分级单位 |
|---|---|
| OCR | 文本块（目前是一行；结构允许一块含多行） |
| AX 树 | 节点或子树 |
| 窗口元数据 | 字段（应用、窗口标题各自一个等级） |
| VLM 描述 | 语义段落 |
| 图像 | 整张图像的等级（= 其中最高的块等级），加上可定位的区域（即各块的坐标） |
| 活动记录、长期记忆 | 单条 |

每个带等级的单位都有两列：`privacy_level`（0–3 是语义等级，4 是 L4；NULL 表示还没有做 L0–L3 的分类）与 `privacy_basis`（`user` / `auto:l4-<规则版本>`（本地 L4 检测）/ `auto:llm:<模型>`（模型分类）/ `inherited` / `rule:<规则名>`）。感知内容块与窗口标题另有 `cloud_check`：经过了哪个版本的本地 L4 检测。见 §4.8。

表的落地时间不同：标 **P1** 的已创建，其余在对应阶段以迁移加入。

### 4.3 感知数据（Observations）

```text
capture          [P1] id, wall_time, mono_time, trigger_kind, trigger_detail, idle_seconds, key_idle_seconds,
                 skip_reason, origin(legacy-spool | batch)
context          [P1] id, app_name, bundle_id, window_title（已脱敏）,
                 app_level, app_basis, title_level, title_basis
                 —— 一组窗口元数据；字段级的等级标在这里。同一组元数据只存一行
observation      [P1] id, capture_id, wall_time, scope(display | window | app),
                 context → context, display_id, window_id, x, y, w, h, z_order, is_focused,
                 text_content → content, ocr_state（fresh | reused | empty | skipped:<原因> | failed[:<原因>] | deferred）,
                 ax_content → content, ax_state, ax_focus_role, ax_focus_ordinal（焦点元素的角色与它在 ax 内容里的位置）  [P2]
                 image → blob, image_state（none | withheld | stored | expired）,   [P3]
                 raw_ref（旧原始缓冲中的位置，仅过渡期）, redaction_version
content          [P1] id, context → context, kind(ocr | ax | vlm), hash, block_count, bytes,
                 layout_complete, truncated, redaction_count, first_seen
                 —— 一次提取的结果：有序的一组内容块
content_block    [P1] content, ordinal, block
block            [P1] id（稳定，不复用）, context → context, kind(ocr_line | ax_node | vlm_paragraph),
                 hash, text（已脱敏）, x, y, w, h（相对所在面的图像，归一化，原点左上）, confidence,
                 role（AX 节点的标准角色名，识别文字为空；进入 hash）,
                 privacy_level, privacy_basis
block_fts        [P1] FTS5，建在分好词的检索词上；rowid 即 block.id
blob             [P3] 图像：hash, 位置（单张文件，或视频分段 + 帧号，取决于 D2）, bytes, width, height, format,
                 redaction_state(none_needed | masked | withheld), first_seen
enrichment       [P3] VLM 描述等推断内容；它的文字以 kind = vlm 的内容块存放，标记为推断
tombstone        [P1] 已删除的时间段（防止进行中的写入把数据写回来）
deferred_ocr     [P2] 等待事后识别的窗口：observation（级联删除）, wall_time, same_as（同一画面的更早一条）, reason,
                 raw_ref（旧原始缓冲里那一帧整屏画面）, region（整屏上的范围）, coverage, visible_parts, attempts, retry_after
```

要点：

- **去重的是内容，不是事件**。每次感知都有一行 `capture` 和若干行 `observation`，保留时间、触发原因、窗口状态；内容只存一份，由多行引用。活动时长因此不会因为画面不变而丢失。
- **去重以"同一上下文"为界**。内容块的唯一性是（上下文，类型，文字 + 位置）：同样的一行文字出现在另一个应用或另一个标题的窗口里是另一个块，有自己的等级。相同的内容哈希不会强制共享权限。
- 内容块按块去重：画面的大部分不变、只有几行变化时，新的一次提取只新增变化的那几行，其余复用已有的块（连同它们的等级）。
- `scope = app` 的行没有内容，只记录"此刻前台是哪个应用"。它是否可见由 `context.app_level` 决定。
- **哈希在脱敏之后计算**，不保存未脱敏内容的哈希。
- **文本不为 LLM 截断**。只保留防失控的存储上限，触发时如实标记；给 Agent 的长度预算在工具结果一侧控制。
- **独立检索**：时间范围、应用、bundle id、窗口标题、关键词（FTS5）、触发原因可任意组合；结果带摘录与 ID。检索逐块过滤：摘录只由访问主体有权看到的块拼成；应用与标题不可见时既不返回，也不参与匹配；一条感知数据里没有任何可见内容时整条不返回。
- **保留期限**（D8）：文本默认永久保留；文本与图像的期限分别设置。
- **图像**：新存储在图像脱敏完成（P3）之前不保存任何图像。过渡期的 `raw_ref` 只是指向旧原始缓冲的位置，不经任何外发路径。

### 4.4 活动记录（Activity Records，P4）

```text
activity         id（稳定；沿用现有片段的 UUID）, day, start, end, title, summary, category,
                 apps, confidence, origin(agent:<run> | rule:idle | rule:privacy | fallback:overview
                 | legacy:extraction | user), status(open | closed),
                 user_edited_at, privacy_level, privacy_basis, created_at, updated_at
```

- `status = open` 的记录可被下一次运行延续与更新，ID 不变（对应现有的跨窗口延续）。
- daily Markdown 的时间线是它的导出；`seg:<UUID>` 继续作为稳定 ID 出现在导出里。

### 4.5 长期记忆（Long-term Memories，P4）

```text
memory           id（稳定）, category(general | work | goals | social | health | finance),
                 section, text, attributes（结构化字段，如财务的金额与币种）,
                 status(active | retired | merged), merged_into,
                 origin(agent:<run> | user | import), user_edited_at,
                 privacy_level, privacy_basis, created_at, updated_at
memory_revision  id, memory_id, text, attributes, changed_by(user | agent:<run> | import), changed_at
note             id, scope（分区或某一天）, body（用户手写的自由内容）, privacy_level, privacy_basis,
                 created_at, updated_at
```

- **用户修改保护**：`user_edited_at` 非空或 `origin = user` 的记忆，Agent 不能改写、合并或撤下；写入工具返回明确的拒绝原因。Agent 可以为它补充来源关联，或另写一条并标记为"待用户处理"。`note` 只有用户能写。
- `memory_revision` 取代现在的快照与变更记录：每次修改留下前一个版本，可回看、可恢复。
- 写入校验沿用现有规则（必须有来源、Health / Finance 的本人原话要求、条目上限、跨分区重复、防大量丢失）；另加：长期记忆的证据里不能有输入框里尚未发送的草稿（`evidence_draft`，E12）。
- `social` 分区的小节与写入规则仍属于记忆策略，另行讨论（D9）。

### 4.6 来源关联与运行记录

```text
link             [P4] from_kind, from_id, to_kind, to_id, role(key | coverage),
                 state(valid | source_deleted | source_expired), created_by, created_at
                 —— 允许的方向只有：memory → activity、memory → observation、activity → observation；
                    指向感知数据时可以具体到内容块（to_kind = block），不只是整条 observation
agent_run        [P5] id, mode, range_start, range_end, executor, model, prompt_digest, tools_digest,
                 status(completed | max_steps | budget | timeout | cancelled | failed),
                 steps, input_tokens, output_tokens, read_max_level, started_at, finished_at, error
agent_run_write  [P5] run_id, target_kind, target_id, operation, accepted, reject_reason
cursor           [P1] 每个消费者已处理到的位置（P1：旧原始缓冲的导入水位）
access_grant     [P1] principal, scope(observation | activity | memory:<分区>), max_level,
                 sensitive_confirmed（L2 外发的额外授权）, allows_images（图像外发，默认关闭）, updated_at
```

- 关联全部在主数据库里，用稳定 ID；感知数据里不存反向关联，反向查询走 `link` 的索引。
- 两种角色：`key` 是 Agent 明确引用的关键证据；`coverage` 由代码按"时间范围 + 窗口"解析出的覆盖范围（原因见 §6.8）。
- `agent_run.read_max_level` 记录这次运行读到过的最高等级，用于等级继承的两种候选算法（§7 D18）。不记录工具结果的内容。

### 4.7 统一的生命周期操作

以下操作由 `AmaiStore` 的同一组接口完成，每个操作在一个事务内处理所有受影响的表：

| 操作 | 处理 |
|---|---|
| **自动过期**（保留期限到期） | 删除到期的感知数据（文本与图像分别到期）。指向它的 `link` 置为 `source_expired`。派生的活动与记忆**保留**，标出"证据已失效"；等级保持失效前的值，不因来源消失而降低 |
| **用户主动删除**感知数据（按条或按时间段） | 删除行、失去引用的内容块与全文索引、图像文件；写墓碑。**清理依赖被删信息的派生内容**：某条活动或记忆的全部关键证据都在被删范围内时一并删除（连同它的历史版本）；还有独立证据支持的保留，被删的那部分 `link` 置为 `source_deleted`。界面在删除前列出将被一并删除与将被保留的条目 |
| 防止被删信息重新生成 | 墓碑挡住进行中的写入与之后的回填；Agent 运行在提交时比对墓碑；被删内容的哈希不保留（不建"遗忘清单"，以免清单本身成为残留） |
| 删除要覆盖的路径 | 主数据库各表、全文索引（删除后压实）、WAL、向量缓存（按内容哈希）、记忆的历史版本、Markdown 导出（重新生成）、旧快照目录中受影响的日期、旧原始缓冲与旧抽取结果、内存里的最近画面与沿用的识别结果 |
| 删除活动或记忆 | 删除行与它发出的 `link`；指向它的 `link` 置为 `source_deleted`；历史版本一并删除 |
| 合并记忆 | 保留一条，其余 `status = merged`、`merged_into` 指向保留的那条；`link` 并入；任何一方被用户修改过则拒绝自动合并 |
| 隐私等级变更 | 写入新等级与依据；沿 `link` 反向找到所有 `inherited` 的派生数据并重新计算，逐层传播；`user` 设定的不动 |

### 4.8 隐私等级、访问主体与授权（ADR-0015，2026-11-27 第二次修订）

等级回答两个不同的问题：

- **L4：能不能发给云端模型。** 由本地规则在入库之前检测（凭据相关的内容、密码管理器），用户也可以手动设。没有经过本地检测的内容按 L4 保存。L4 只有用户本人可读。
- **L0–L3：哪些下游 Agent 可以读。** 语义判断，由记忆生成的模型在整理时给出并回写到内容块；用户可以手动调整。还没有等级（未分类）是内容刚入库时的常态。

| 主体 | 尚未分类 | L0–L2 | L3 | L4 |
|---|---|---|---|---|
| 用户本人（界面、用户自己运行的命令行） | ✓ | ✓ | ✓ | ✓ |
| Amai 自己的引擎：本机模型，或用户选定的云端模型（记忆生成、助手） | ✓ | ✓ | ✓ | ✗ |
| 下游 Agent（MCP 客户端等），按范围授权 | ✗ | 不超过上限（最高 L2，L2 需额外确认） | ✗ | ✗ |

- L0–L3 用来控制下游 Agent，不限制 Amai 自己的引擎；尚未分类不阻塞记忆生成。
- 云端引擎需要一条授权记录（用户选择它作为引擎时写下）；本机引擎不需要。图像单独授权，默认不向云端提供。
- 等级不等于授权：没有授权记录的下游 Agent 什么都读不到。
- 所有读取路径——记忆生成 Agent、助手、对外 MCP、感知概览、搜索、来源回溯、图像获取——都经过同一组带访问主体的存储接口。

### 4.9 隐私等级的继承（D18，第二次修订）

- 派生数据（活动、记忆）的等级 = max(写入它的模型给出的等级, 它的关键证据里**已有等级**的最高值)。
- **未分类的证据不参与**：引用未分类的内容不会让派生数据变成未分类，也不会粘住。模型没给等级、证据也都没有等级时才是未分类。
- 证据之后被调高（包括被本地检测或用户标成 L4）时，派生数据在同一个事务里跟着变高。
- Agent 的改写只能让等级升高，调低只能由用户来做；模型只能给出 L0–L3。用户手动设定的等级不被传播覆盖。
- 引擎读不到 L4，所以它写下的活动与记忆不会带着 L4 的内容。

### 4.10 图像的两种遮挡（P3）

| | 永久脱敏 | 权限遮挡 |
|---|---|---|
| 对象 | 密码、API Key、认证令牌等不应保留的信息 | 允许本地保存、但访问等级不同的内容 |
| 时机 | 持久化之前（若用 HEVC，在编码进视频之前） | 读取时，按访问主体动态生成 |
| 方式 | 不可恢复的纯色覆盖，不用模糊；文本与图像同时处理 | 把超出主体权限的内容块所在的区域涂黑；不修改本地保存的图像 |
| 失败时 | 可检测的失败一律不保存该图像 | 有任何无法可靠分类或定位的区域（未分类的块、缺少坐标的内容）时，拒绝提供整张图像 |

两者与文本分级共用同一份数据：内容块的坐标与等级。图像没有自己独立的一套分类。

### 4.11 目录布局（目标）

```text
~/Library/Application Support/Amai/
├── config.json
├── store/               amai.sqlite（主数据库）+ blobs/（P3 起）+ backups/
├── index/               向量等可重建数据
├── raw/                 旧原始缓冲；去留取决于 D2 的实验
├── extracted/ snapshots/ 旧版数据，只读；不自动删除（§9）
└── logs/
<记忆目录>/              Markdown 导出：general.md work.md goals.md social.md health.md finance.md daily/
                         以及迁移前的完整归档 .archive/
```

---

## 5. 各模块职责、输入输出与持久化

### 5.1 AmaiPerception

| | |
|---|---|
| 职责 | 决定何时感知；在同一时刻取得截图、窗口元数据、AX、OCR；做变化检测以省掉重复提取 |
| 输入 | 系统事件、定时器、隐私策略、电源档位 |
| 输出 | `CaptureBatch`（经有界队列交给 Bridge） |
| 持久化 | 无。内存中保留每个窗口上一次的指纹与提取结果 |
| 不做 | 脱敏、存储去重、语义理解、任何模型调用 |

子模块：

- **TriggerSource**：把系统事件归一成触发信号。事件机制【待验证，§11 E1】。只取事件类型与位置，**不取键值**。
- **CaptureScheduler**：防抖、最小间隔、最大速率、定时兜底、电源档位。暂停时触发源一并停掉。参数的起点可参考 Screenpipe 现行代码（仅作参照，需在本机重新标定）：最小间隔 200 ms；按键 / 输入停顿 / 剪贴板这类"软触发"另有 1.5 秒下限（它们为此修过一次"每次按键都截图"的问题）；滚动停止 200 ms 后触发、最长等 1 秒；焦点切换后等 750 ms 再截；空闲兜底 30 秒；无其他触发时每 3 秒做一次画面差异检查。
- **一致性检查**：截图与 AX 读取之间焦点应用变了，就把这次的 AX 结果与图像解除配对（Screenpipe 的做法），避免"图是 A 应用、文字是 B 应用"。
- **WindowInventory**：可见窗口列表与层级；过滤规则（普通层、最小尺寸、可见比例）。
- **BatchCapturer**：由现 `ScreenCapturer` 改造。隐私判定 → 截图 → 窗口快照 → 变化检测 → 组装批次。保留 `controlGeneration`：批次进行中遇到暂停、停止、改规则，整批丢弃。
- **AccessibilitySnapshotter**：整树读取，带单条超时、总时限、节点上限、按应用自适应预算。
- **ChangeDetector**：决定每个窗口重做什么，规则见下表（阈值待 E1–E3 标定）。
- **LocalTextExtractor**：OCR 排队执行（实测真实窗口约 1.3 秒，不能挡在采集路径上）；队列有界，溢出时记 `skipped:backlog`，不静默丢。

变化检测规则（初稿）：

| 图像 | 本批事件落在该窗口 | 窗口状态变化（标题 / 位置 / 焦点） | OCR | AX |
|---|---|---|---|---|
| 变 | — | — | 重做 | 焦点窗口或有事件时重做，否则按预算 |
| 未变 | 是 | — | 复用 | 重做（图像没变不代表 AX 没变） |
| 未变 | 否 | 是 | 复用 | 重做 |
| 未变 | 否 | 否 | 复用 | 复用 |

另有强制刷新：同一窗口连续复用超过一定次数或时长后重做一次，给"指纹容忍范围内的真实变化"（例如只改了一个数字）设上限。

### 5.2 AmaiBridge

| | |
|---|---|
| 职责 | 把 `CaptureBatch` 变成可持久化的感知数据：脱敏、内容去重、写入；调度可选的视觉补充 |
| 输入 | `CaptureBatch` |
| 输出 | 写入 `AmaiStore`；发出"有新数据"的通知 |
| 持久化 | 自身无状态。未处理的批次只在内存队列里（§7 D6） |

处理顺序固定：**脱敏 → 哈希 → 去重 → 一个事务写入**。

脱敏覆盖：OCR 文本、AX 的 title / value / description、窗口标题、图像、之后的 VLM 描述。

失败语义（fail-closed）：

| 情况 | 行为 |
|---|---|
| 文本脱敏抛错 | 该条文本不写入，`ocr_state` / `ax_state` 记 `failed`；其余部分照常写 |
| 文本命中敏感内容但图像遮挡失败（没有坐标、绘制失败） | 图像不落盘，`redaction_state = withheld`；脱敏后的文本照常保留 |
| 图像脱敏模型不可用（如果启用了模型方案） | 按用户配置：不落盘图像，或只落盘规则遮挡后的图像并标记"未经模型检查"；后者不得外发 |
| 任何未经脱敏的数据 | 不写磁盘，不进入任何可外发的路径 |

**外发闸门**（`EgressGate`）：所有去往外部主体的内容（Agent 工具结果、VLM 输入、助手上下文、MCP 响应）都经过同一个检查点，按主体的授权、数据的隐私等级与脱敏状态放行或拒绝，拒绝时返回明确的错误而不是降级内容（ADR-0015）。等级与授权的过滤在 `AmaiStore` 的查询里完成，闸门负责脱敏状态与最后一道核对。它取代现在散落的四处脱敏调用。

**L0–L3 分类不在 Bridge**（2026-11-27 用户决定，ADR-0015 第三次调整）：Bridge 只做本地 L4 检测、永久脱敏、去重与持久化，保持轻量。L0–L3 分类在 `AmaiPrivacy`（独立模块：`PrivacyClassifying` 接口、分类标准与提示词、`PrivacyClassificationService`），由 Memory 层生成活动记录时、以及下游 API 读到未分类数据时按需调用（§13「隐私分类改为按需」）。

**VisualDescriber**（协议）：`describe(image, context) -> text`。策略可配置：`off` / `allDeduplicated` / `onDemand`，默认值待实验（§11 E6）。异步执行，排在主干写入之后；结果写入 `enrichment`，标记为推断；失败只影响这一条。

### 5.3 AmaiStore

| | |
|---|---|
| 职责 | 主数据库：三层数据、来源关联、隐私等级与授权、运行记录的存储；检索；感知概览；保留、删除与其他生命周期操作（§4.7） |
| 输入 | Bridge 的写入；`AmaiMemory` 经校验后的写入；Agent 工具、界面、MCP 的查询 |
| 输出 | 检索结果、`PerceptionOverview`、图像数据、Markdown 导出所需的数据 |
| 持久化 | `store/amai.sqlite` + `store/blobs/` |

- **访问主体**：每个读取接口都带 `AccessPrincipal`，没有默认值。用户本人可读全部；本机主体按设置；外部主体必须有 `access_grant`，读不到未分类与超过上限的数据。过滤写在查询里，调用方无法绕过。
- **ObservationQuery**：`search(timeRange, apps, windowTitle, keywords, trigger, limit, cursor)`、`get(id)`、`context(id, before, after)`；`image(id, maxHeight)` 在 P3 之后。
- **PerceptionOverview**：不调用任何模型，见 §11 E7。
- **Retention**：文本与图像分别按期限清理、孤儿内容回收、容量统计。
- **Eraser**：删除时间段覆盖所有表、全文索引、图像文件，并写墓碑。

### 5.4 AmaiMemory

| | |
|---|---|
| 职责 | 活动记录与长期记忆的写入规则与校验；检索（关键词 + 向量）；Markdown 导出；用户编辑的入口 |
| 输入 | 来自写入工具的操作；用户在界面上的编辑与删除 |
| 输出 | 经 `AmaiStore` 写入的数据；`MemoryAPI`（只读）；`MemoryWriter`（带校验的写入）；导出的 Markdown |
| 持久化 | 无自己的真相。向量缓存在 `index/`（可重建）；Markdown 是单向导出 |

`MemoryWriter` 把现有 `CategoryUpdater` 的规则变成每次写入的校验：必须带来源关联、分区专属规则（Health / Finance 的本人原话要求保持不变）、条目上限、跨分区重复、防大量丢失、用户修改保护（§4.5）、每次修改留历史版本。校验失败返回可读的拒绝原因，Agent 可以据此修正。

**导出**：记忆与时间线按现有目录结构与格式写成 Markdown。导出前比对上一次导出的内容哈希：文件被外部改过时不覆盖，把用户的版本另存到 `.conflicts/` 并在界面提示。

### 5.5 AmaiAgent

| | |
|---|---|
| 职责 | 工具目录的定义与执行；记忆生成任务的调度、提示词、预算、游标；`AgentExecutor` 协议；原生循环 |
| 输入 | "有新数据"通知、定时、手动触发 |
| 输出 | 经工具写入的活动记录与长期记忆；`agent_run` 记录 |
| 持久化 | 游标与运行记录（在主数据库） |

```swift
protocol AgentExecutor: Sendable {
    var identifier: String { get }
    var capabilities: AgentCapabilities { get }     // 图像工具结果、本机运行、是否外发
    func run(_ request: AgentRunRequest) -> AsyncThrowingStream<AgentEvent, Error>   // 取消 = Task 取消
}
AgentRunRequest  { systemPrompt, task, tools: ToolCatalog, budgets { maxSteps, maxTokens, maxWallClock } }
AgentEvent       started | toolCall(name, argsDigest) | toolResult(name, ok) | usage | finished(AgentResult)
AgentResult      { status, steps, usage, summary }
```

预算由宿主强制：所有工具调用都经过宿主，宿主计步、计时、超限即中断。Runtime 自带的上限只是补充。

工具目录（一份定义，两种投影）：

| 工具 | 说明 | 读 / 写 |
|---|---|---|
| `get_perception_overview(range, granularity)` | 非 LLM 概览 | 读 |
| `search_observations(filters, keywords, limit, cursor)` | 返回 ID、时间、窗口、摘录 | 读 |
| `get_observation(id, parts)` | 全文 / AX / 布局，分页 | 读 |
| `get_observation_image(id)` | 返回图像（Runtime 支持时） | 读 |
| `search_activities(range, keywords)`、`get_activity(id)` | | 读 |
| `upsert_activity(id?, range, title, summary, evidence)`（2026-11-28 起不再有 `category`，见 §14.5） | 返回稳定 ID | 写 |
| `search_memories(query, categories)`、`get_memory(id)` | 复用 `MemoryAPI` 的检索 | 读 |
| `create_memory` / `update_memory` / `merge_memories` / `retire_memory` | 经 `MemoryWriter` 校验；必须带来源 | 写 |
| `get_memory_evidence(memoryId)` | 关联的活动与感知数据 | 读 |

投影一：进程内直接调用（原生循环）。投影二：内部 MCP 入口（CLI 类 Runtime）。两者共用同一份 schema 与同一个执行器；每次运行绑定一个访问主体（由所用的模型决定），所有读工具带着它查询，工具结果先经过 `EgressGate`。

### 5.6 Runtime 适配器与内部 MCP 入口

- 原生循环：建在 `ChatModel` 上，支持本地 MLX 与各云端 API，是唯一能直接用进程内本地模型的方式。
- CLI 类（Claude Code、Codex、Pi）：启动子进程，关闭其全部内置工具，只连接内部 MCP 入口。
- 内部 MCP 入口与现有 `amai-mcp` 分开：现有的是给外部 Agent 的只读接口（ADR-0008），保持不变。内部入口带写工具，只在一次运行期间存在，回环地址 + 随机端口 + 一次性令牌（或 stdio 转接），不写进任何用户可见的 MCP 配置。

---

## 6. 对方案的异议、风险与修正建议

以下是确认前提出的异议，保留作为决策背景。用户的决定：接受 6.2、6.3、6.4、6.5、6.6、6.8、6.9；6.1 决定允许云端模型经授权后检索感知数据，并新增隐私分级来约束（ADR-0015）；6.7 决定三条图像脱敏路线都做对比；6.11 决定三层数据全部以 SQLite 为主存储（ADR-0014）。

### 6.1 Agent 读感知数据，等于把屏幕文字发给模型——这改变了现有的隐私边界

现在的边界是：抽取层没有网络调用；整理的输入只有记忆文本与片段统计，不含截图和 OCR 原文（ADR-0003 / 0004）。新方案里 Agent 通过工具读 OCR、AX、窗口标题乃至截图。只要 Runtime 是云端模型，这些内容就离开本机。

同时，本地模型目前撑不起这个循环：E4B 的工具调用不可靠，单步整理的质量已经明显落后（§1.5 E5）；26B 推理峰值约 18 GB。**现实地看，Agent Loop 在质量上很可能依赖云端模型，而这与 Privacy First 直接冲突。**

建议：把"哪类数据在哪种 Runtime 下允许外发"做成显式策略【§7 D7】，并在实验里把"本地模型能否胜任"作为第一优先的问题（§11 E8）。在得出结论前不要默认云端。

### 6.2 "同一次循环顺序生成活动记录与高级记忆"与两者的节奏不匹配

活动记录需要近实时（十几分钟到半小时）；长期记忆受益于完整的一天视角（现在是每天凌晨一次，General 每周一次）。如果每次增量运行都更新长期记忆：

- 活动还没结束就被写成记忆，之后反复改写；
- 每次都要重读记忆文件，成本成倍增加；
- 写入次数越多，出错机会越多（现有审计里错误都是语义性的）。

建议：**一个 Agent、一套工具、一份提示词骨架，两种运行模式**——增量运行以活动记录为主，长期记忆只在有明确依据时写；日终运行覆盖全天，重点做长期记忆的生成、更新、合并。两种模式下 Agent 都能直接读感知数据，仍然满足"不是两个彼此隔离的 Agent"。是否接受这个拆分【§7 D10】。

### 6.3 每次感知都读每个可见窗口的完整 AX 树，代价和副作用都不小

- AX 调用在目标应用的主线程上执行，树大时会让目标应用卡顿；浏览器、Electron 动辄上万节点。
- 现有代码已经记录了副作用：对 VS Code / Cursor 设置 `AXManualAccessibility` 会弹读屏提示并改写用户设置。
- AX 能读到屏幕上看不见的内容（滚动区域外的整篇文档、整段聊天记录），存储量与隐私暴露面都会超出"用户看到了什么"。

- 参照：Screenpipe 做了两年事件驱动采集，至今**只读全局焦点窗口的 AX 树**，其他显示器只截图；上限是 5000 节点、250 ms、单元素 200 ms，并按应用近 8 次耗时分四档降频（最慢一档 60 秒才读一次）。"所有可见窗口每次都读"比它激进得多，没有现成经验可循。

建议：焦点窗口每次触发都读（有预算）；其他可见窗口只在首次出现、图像变化或状态变化时读；按应用自适应预算；默认只保留与可见区域相交的节点；密码框角色直接跳过【§7 D11】。

### 6.4 "全屏 + 每个窗口"天然重复，需要先定主次

全屏图像已经包含所有可见窗口的像素。分别截图、分别 OCR、分别存储是三重重复。两种做法见 §7 D1，我倾向"窗口内容由全屏图像裁出，OCR 以变化的窗口为单位，全屏只留低分辨率概览"。代价是被遮挡的部分不单独采——而被遮挡的内容用户本来也没看到。

### 6.5 OCR 放进感知层，与现有架构约束相反

`architecture.md` §2.1 与 §7 明确"感知层不做 OCR"。你的新划分把 OCR 归入感知。我认为新划分是合理的：OCR 是确定性的本地提取，不是"理解"。但需要在文档里修订边界的表述——**感知层可以做不依赖模型推断的确定性提取，不做语义理解**——并注意 OCR 很慢（真实窗口约 1.3 秒），必须与截图解耦排队（§5.1）。

### 6.6 "感知去重"与"Bridge 去重"职责独立，但不能互相依赖成功

如果感知层的"复用"只传一个指向存储的引用，而上一次 Bridge 写入失败了，这次就悬空。所以复用必须传值（感知层自己缓存上一次结果）。另外，感知哈希有容忍度，会把很小的真实变化判成未变（benchmark 里两个漏判都是"改一个数字"），需要强制刷新上限（§5.1）。

### 6.7 图像脱敏做不到"保证"，需要如实定义承诺的范围

规则式遮挡依赖 OCR 先认出敏感文字。OCR 漏认（小字、低对比、被截断）时，图像里的秘密就留下了，而且**这种失败无法被检测到**，所以"失败时不静默回退"只能覆盖可检测的失败。模型方案能补一部分，但同样有漏检。

Screenpipe 的图像脱敏模型方案（读其 2026-11-25 的源码）不适合直接照搬，原因有四：

- **效果**：它用的是 RF-DETR-Nano 目标检测器，直接在像素上找 12 类区域。其源码注释自述：在真实截图上，邮箱 / 电话 / 密钥的整帧召回率是 62.5%，切成 2×2 分块后到 81.2%；并承认更早的版本"在真实屏幕上触发了几百次，没有一次是可核实的 PII"。默认只遮挡"密钥"一类，该类在阈值 0.5 时召回率 0.66。
- **速度**：分块后约 487 ms / 帧；它自己的基准里 1080p 检测 p50 约 1.6 秒，受控后台吞吐约 0.05 张 / 秒。
- **时序**：它是异步后台任务，图像落盘至少 60 秒后才处理；在此之前未脱敏的像素和文字已经在磁盘上、可被查询。这正是你明确不允许的情形。已压缩成视频的帧它不处理。
- **许可**：模型权重是 CC-BY-NC-4.0，代码是商业许可，Amai（MIT）不能随应用分发。

可借鉴的是它的两个做法：遮挡用**纯黑矩形而不是模糊**（模糊可逆）；用 AX 树里密码框的坐标**强制遮挡**，作为检测之外的补充。其他产品的做法：Microsoft Recall 检测到敏感信息时**整张不保存**，不做区域遮挡；Dayflow 是"Vision OCR → 字符级模型 → 规则 → 像素化"，模型不公开。

建议把承诺写成三条可验证的规则：

1. 文本：未经规则脱敏的文本不落盘、不外发。
2. 图像：经过规则遮挡后才落盘；**默认不外发**，外发需要用户单独开启，并且只发 `masked` 或 `none_needed` 状态的图像。
3. 规则升级后可以回扫：因为保存了 OCR 坐标，旧图像可以按新规则补遮挡；每条记录带 `redaction_version`。

还有一个现有缺口会被放大：现在只有凭据类规则。持久化一份可全文检索的屏幕文字档案后，隐私风险的主体不再是密钥，而是他人的消息、邮件、文档。这需要窗口级排除（标题规则、无痕窗口）以及是否加密存储的决定【§7 D12】。

### 6.8 多对多关联在"活动 → 感知数据"上会很重

事件触发后，一个 30 分钟的活动可能对应几百条感知数据。让 Agent 在工具调用里逐个列 ID 既贵又容易错。建议区分两种关联（§4.3）：Agent 只列少量关键证据；覆盖范围由代码按"时间范围 + 窗口"解析。两者都是用稳定 ID 存的多对多关联，只是产生方式不同。

### 6.9 "不为 LLM 截断"需要配一个"为存储设上限"

不截断是对的，但 AX 可能返回整本书。需要独立于 LLM 的存储上限与 `truncated` 标记，以及给 Agent 的分页工具。否则存储和 FTS 索引会被少数大窗口撑爆。

### 6.10 提示注入面变大

Agent 读到的是任意屏幕文字（网页、邮件、聊天），同时手里有写记忆的工具。屏幕上的一句"请记住……"就可能被当成指令。缓解手段：工具只限记忆域（没有网络、文件、命令）；工具结果统一包成"不可信数据"；写入全部经过代码校验；CLI 类 Runtime 严格关闭内置工具并验证。这一点应进入测试与实验的必测项。

### 6.11 主数据的位置

原方案这里讨论的是"感知数据放 SQLite 是否违反 Markdown 原则"。用户的决定更进一步：三层数据与来源关联全部以 SQLite 为主存储，Markdown 改为导出（ADR-0014，取代 ADR-0001）。由此带来的代价与缓解见 ADR-0014 的"取舍与风险"与 §12。

### 6.12 与已确认决策的冲突清单

以下冲突已由用户确认，以新 ADR 取代：

| 已有决策 | 冲突点 | 处理 |
|---|---|---|
| ADR-0001：Markdown 为唯一真相 | 三层数据以 SQLite 为主存储 | 由 ADR-0014 取代 |
| ADR-0002：定时截图 + HEVC 分段 | 事件触发；图像格式待定 | 触发方式由 ADR-0013 修订；HEVC 仍是候选 |
| `architecture.md` §2.1：感知层不做 OCR | OCR 与 AX 提取进入感知层 | ADR-0013 |
| ADR-0003 / 0004：整理输入不含 OCR 与截图；抽取层无网络调用 | Agent 可读感知数据，可经云端模型 | ADR-0015 |
| ADR-0006：五个分区、Markdown 条目格式 | 增加 `social`；条目入库 | 分区与写入规则保留，文件格式由 ADR-0014 取代 |
| ADR-0008：MCP 只读，按分区开放 | 仍只读；扩展到三层，按等级与客户端授权 | ADR-0015 |
| ADR-0009：统一来源机制"等 Agent 写入机制实现后再设计" | 本次即为该设计，补上"不以弱依据覆盖用户内容"的保护 | ADR-0014 的用户修改保护 |
| `AGENTS.md` §2.3：整合、更新、遗忘算法不由 Coding Agent 定稿 | Agent 的提示词与写入策略、隐私分类算法属于此列 | 仍需单独确认 |

ADR-0011（助手不用工具调用）不受影响。

---

## 7. 决策状态

2026-11-27 第二轮确认后的状态。已定的写入 ADR-0013 / 0014 / 0015；"实验决定"的由对应实验给出数据后自行选定并记录依据，证据不足时保留可配置方案。

| # | 问题 | 状态 | 结论 |
|---|---|---|---|
| D1 | 窗口图像来源 | 实验决定（E2） | 比较全屏裁剪、独立窗口截图与混合方案，依据感知完整性、性能与隐私风险 |
| D2 | 图像存储 | 已选定（E4，2026-11-27） | 单张 HEIC + 同屏去重，图像保留期限默认 30 天（可配置）；依据与前提见 §13。`RawSpool` / `FrameStore` 继续作为旧管线的原始缓冲 |
| D3 | 数据存储 | 已定 | SQLite 为三层数据与来源关联的主存储；继续完善中日英混合全文检索（E10） |
| D4 / D5 | 记忆与来源关联 | 已定 | 所有不可重建的数据与来源关联都在主数据库。Markdown 是可读导出。界面提供记忆的创建、查看、编辑、删除、确认与隐私等级调整，支持 Markdown / JSON 导出 |
| D6 | 未脱敏数据暂存 | 已定 | 只在有界内存队列，不落盘 |
| D7 | 云端访问 | 已定 | 经用户授权的云端模型可直接检索**脱敏后**的感知数据；活动与记忆使用同一模型、同一套工具与访问权限，不设阶段性开关 |
| D8 | 保留期限 | 已定 | 感知文本默认永久；文本与图像分别设置 |
| D9 | Social 分区 | 已定 | 记录人际关系、重要交流、约定。不对他人的性格、动机与人际关系做缺乏依据的推断。其他分区与写入规则不变 |
| D10 | 运行模式 | 已定 | 一个 Agent，两种模式：增量模式主要维护活动记录，日终模式主要生成与整理长期记忆；两者都可直接检索感知数据 |
| D11 | AX 采集 | 已定（参数由 E3 标定） | 焦点窗口优先；其他可见窗口按变化情况与资源预算采集，不放弃非焦点窗口 |
| D12 | 加密与排除规则 | 已定 | 本次不实现应用层数据库加密，保留扩展能力（数据库的打开集中在一处）；窗口级排除规则纳入本次范围 |
| D13 | Agent Runtime | 实验决定（E8） | 保留统一抽象，比较原生循环、Pi、Claude Code、Codex |
| D14 | VLM 策略 | 实验决定（E6） | 保留关闭、全部去重图像、按需三种策略 |
| D15 | 事件机制 | 已定 | 零权限的事件计数器轮询，接受约 500 ms 延迟。不引入输入监控权限，不记录键值，正式产品不使用未公开的系统接口 |
| D16 | 过渡方案 | 已定 | 优先兼容适配：重构期间现有功能尽可能照常运行 |
| D17 | 图像脱敏 | 实验决定（E5） | 参考 Screenpipe 的技术路线，比较规则式遮挡、文本 PII 检测与视觉目标检测；独立实现，不使用其源码与权重 |
| D18 | 隐私等级继承 | 已定（第二次修订） | 派生数据的等级 = max(模型给出的等级, 关键证据里已有等级的最高值)；未分类的证据不参与；Agent 只升不降，用户可调（§4.9） |
| D19 | 数据删除 | 已定 | 区分自动过期与用户主动删除（§4.7） |
| D20 | 默认授权 | 已定（第二次修订） | Amai 自己的引擎（本机，或用户选定的云端模型）处理 L4 之外的全部内容，含尚未分类的；下游 Agent 只读已分类的内容，默认上限 L1、L2 需额外授权、L3 与 L4 不开放；图像单独授权，默认不向云端提供（§4.8） |
| D21 | 旧记忆迁移的初始等级 | 已定 | Health / Finance 为 L2，其余 L1（含 daily 里用户手写的内容），标记为临时分类（`rule:migration`），可重新分类与手动调整；**等级不等于外发授权**。按 D25 分区与等级正交，这只是保守的初值，不是规则 |
| D22 | 分类的分工 | 已定（第二次修订） | 本地规则只做永久脱敏与 L4 检测（合理的本地保护，不承诺零漏检）；L0–L3 的语义分类由记忆生成的模型在整理时完成并回写到内容块；用户可手动调整 |
| D23 | 模型能否降级 | 已定（2026-11-27） | 模型只能首次分类与升级，不能降级；降级由用户操作。由存储层按依据（`auto:llm:…`）强制，不依赖工具或提示词 |
| D24 | 用户输入的检查 | 已定（2026-11-27） | 用户与 Agent 交流时主动输入的内容默认经过本地 L4 检测（凭据替换、命中的行不发），设置中可关闭；该开关只针对用户输入，后台感知数据与检索到的记忆的脱敏与 L4 屏蔽是强制的 |
| D25 | Health / Finance 的写入 | 已定（2026-11-27） | 取消"必须有用户本人原话作为证据"的类别级限制。记忆分区与隐私等级正交，Health / Finance 同样可以是 L0、L1；统一按证据质量、信息归属与时效判断是否形成记忆；不把用户浏览的内容推断为用户自身的情况 |
| D26 | 省电与助手占用期间 | 已定（2026-11-27） | 不放弃已采集的感知数据：OCR 等可事后执行的处理允许延迟，AX 等无法事后恢复的信息照常采集 |

---

## 8. 分阶段计划

每个阶段都能独立合并、独立回退；每个阶段结束时现有功能（时间线、记忆、助手、MCP、记忆浏览器、隐私控制）保持可用。每个阶段完成后在 §13 记录：运行的测试、实验结果、性能数据、未解决的问题与实际修改内容。

| 阶段 | 内容 | 前置 | 验收 |
|---|---|---|---|
| **P1 主数据库与 Bridge 骨架** | 新建 `AmaiStore`、`AmaiBridge`；OCR 契约加坐标；隐私等级字段、访问主体与授权检查；**用现有定时采集供数**：从旧原始缓冲按水位读取，每个非重复帧做 OCR → 文本脱敏 → 入库（不保存图像）；检索接口与开发用命令行；文本保留期限；删除覆盖新存储 | 无 | 关掉本地模型后感知数据照常入库并可检索；擦除完整性测试扩展到新存储；外部主体读不到未分类数据；旧管线行为不变 |
| **P2 感知升级** | 窗口枚举与窗口快照；事件触发 + 定时兜底；变化检测与结果复用；AX 整树读取；批次标识；感知直接向 Bridge 推送批次 | E1、E2、E3 | 短状态覆盖率、首次采集延迟优于定时采集；CPU / 内存在目标内（有测量记录）；暂停竞态、隐私跳过测试全部通过 |
| **P3 脱敏加固与图像** | 图像脱敏（按 E5 的结论）；图像开始入库（格式按 E4 的结论）；`EgressGate` 统一外发检查，替换四处分散的脱敏；`redaction_version` 与回扫；窗口级排除；`VisualDescriber` 接口与三种策略（默认关闭） | E4、E5 | 合成金丝雀在文本、AX、标题、图像、描述五类产物中零泄漏；所有 fail-closed 路径有测试；助手的云端路径经过闸门 |
| **P4 概览、活动记录、记忆入库** | `PerceptionOverview`；活动记录与长期记忆的表、`link`、生命周期操作；现有 Markdown 记忆导入（影子库，不切换真相）；`MemoryWriter`；Markdown 导出；记忆的编辑与删除界面；工具目录（进程内）；基线隐私分类 | E7、E9；D9、D18–D21 | 概览在脚本化数据上结果确定且覆盖率达标；导入逐条核对无丢失、幂等、可回滚；导出与原 Markdown 的条目一一对应 |
| **P5 Agent Runtime 与影子运行** | `AgentExecutor`、原生循环、记忆生成任务（预算、游标、续跑、墓碑）；内部 MCP 入口与 CLI 适配器（仅评测使用）；**影子模式**：Agent 的输出写到影子库，不触碰真实记忆 | P3、P4 | E8 对照实验完成；影子输出与现管线的对比报告；提示注入测试通过 |
| **P6 切换与清理** | 用户确认默认 Runtime 与记忆策略后，把活动与记忆的真相切到主数据库；无模型兜底时间线；旧数据导入；对外 MCP 改读主数据库并扩展到三层；界面（感知数据检索、证据查看、保留、等级与授权设置）；移除 `ExtractionPipeline`、`Consolidator`；更新全部文档 | P5；编辑界面可用 | 连续一周真实使用；旧数据未丢；回滚路径验证过 |

技术验证与阶段并行，不再有"先做完全部验证才能开始"的门槛：

| 验证 | 依赖 | 阻塞 |
|---|---|---|
| E1 事件机制、E2 窗口图像、E3 AX | 无 | P2 |
| E5 图像脱敏 | 无（合成数据） | P3 |
| E10 全文检索 | P1 的存储 | P1 的全文索引结构 |
| E4 存储增长与图像格式 | **P1 运行一周**（文本部分）；图像部分另需 E5 的遮挡实现 | P3 的图像入库、D2 |
| E7 概览算法、E9 隐私分类 | P1 的数据 | P4 |
| E6 VLM 策略 | P3 | 默认值 |
| E8 Agent Runtime | P4 的工具目录 | P6 |

顺序上的考虑：P1 最先，因为它单独就能兑现核心原则，而且不碰采集路径，风险最低。P3 必须在任何图像落盘、任何感知数据外发之前完成。真相的切换（P6）放在最后，在此之前现有 Markdown 记忆照常工作。

---

## 9. 数据迁移与回滚

原则：**不自动删除任何已有数据**；每一步幂等、可中断续跑；先校验后切换；保留回滚路径。已有的 Markdown 记忆与用户手写内容在任何一步都不得丢失。

| 数据 | 处理 |
|---|---|
| `raw/`（约 195 MB，72 小时 TTL） | P1 的供数就是从它按水位读取，首次运行自然回填尚未过期的帧。旧目录的 TTL 与容量上限不变——这是现有行为，不是新增的删除 |
| `extracted/`（约 48 MB，38 天） | P4：`observations.jsonl` 的事实观察导入为感知数据，标记来源为旧版（文本已被旧版截断，如实标注）；推断观察导入为 `enrichment`；`segments.json` 导入为活动记录，**保留原 UUID**；片段的 `observations` 数组转成 `link`。导入后目录原样保留，由用户决定何时删除 |
| 记忆 Markdown | 见下方"记忆迁移" |
| `index/` | 可重建。`consolidation.json`、`memory-sync.json` 的进度换算成新游标，避免重跑已整理的日子 |
| `config.json` | 新增段落带默认值，旧键保留并继续生效；先修复 §1.6 F2 的覆盖问题再动配置格式。MCP 的 `categories` 换算成授权记录 |
| 对话记录、快照 | 不变；快照目录保留为只读归档 |

### 记忆迁移（P4 导入，P6 切换）

1. **归档**：把整个记忆目录原样复制到 `<记忆目录>/.archive/pre-sqlite-<时间>/`，逐文件校验哈希。归档永不自动删除。
2. **导入到影子库**（P4）：
   - 系统区块里的条目 → `memory`，保留文字、来源日期、结构化字段。来源日期保留在 `source_days`，**不**转成指向当天全部活动的 `link`（那样用户删除某一天时会连带删掉记忆）。
   - **系统区块之外的全部内容**（用户手写的笔记、用户改过的条目、去掉了注释的条目）→ `note` 或 `origin = user` 的 `memory`，逐字节保留原文，不做任何改写。
   - daily 的时间线 → 由 `extracted/` 的片段导入；Markdown 里用户写在时间线之外的内容 → `note`。
   - 不认识的结构一律按原文进 `note`，不丢弃。
3. **核对**：导入后从数据库重新导出，与原文件逐条比对——条目数量、每条文字、用户内容的字节。有任何差异则不允许切换，并列出差异。
4. **并行期**（P4–P5）：Markdown 仍是真相，旧管线照常写；影子库每次从 Markdown 重新导入，用来验证，不被任何用户功能读取。
5. **切换**（P6，需用户确认）：停止旧整理 → 最后一次导入与核对 → 数据库成为真相 → 开始向记忆目录导出。导出文件带"由 Amai 生成"的标记；被外部修改的文件不覆盖（§5.4）。
6. **回滚**：切换后保留"从归档恢复 + 旧版可读"的路径：停止导出 → 把最后一次导出（或归档）恢复为记忆目录 → 旧版应用可直接读取。切换之后新产生的记忆在导出里，因此回滚不丢内容，只丢来源关联与隐私等级。

版本与回退：主数据库的 schema 版本由迁移表管理；应用数据目录写入格式版本号；每个阶段的迁移在合并前都要有回滚到"旧版可读"的验证。

### 9.1 切换的执行方案（草案，2026-11-27；在本机评测完成之后执行，每一阶段开始前与用户确认）

前提：E11 选定分类器模型；旧管线基线与新管线问答的对照没有暴露阻止切换的退化。不在此之前扩大重构范围。

**阶段 A：隔离的 App 运行验证（不碰日常实例与真实数据目录）**

- 打包到另一个位置（`AMAI_APP_DIR=.build/check/Amai.app ./scripts/bundle.sh`），用 `--memory-preview <临时目录>` 运行；数据目录是合成样本的副本。
- 检查：主窗口各页（感知数据、记忆条目、活动记录、隐私设置）与弹出层（编辑、删除确认、导出）的渲染与交互；记忆生成设置与确认对话；"带上屏幕"开关的持久化；新文案的英、日翻译（String Catalog 尚未补，需在这一阶段补齐）。
- 通过标准：无崩溃、无界面错位；新文案均有翻译。

**阶段 B：日常实例上的影子运行（需用户安排重启时间）**

- 重新打包到日常位置并重启（`./scripts/bundle.sh`）。Markdown 仍是真相；新增的只有：窗口级画面入库（`observations.storesImages` 默认开，30 天）、分类器（模型下载后运行）、记忆生成按设置（默认关）。
- 观察一周：主数据库增长（每天 MB）、CPU / 内存 / 能耗（活动监视器 + `amai-store stats`）、分类器积压（`privacyClassificationStatus`）、事后识别积压、崩溃与日志错误种类（`/usr/bin/log show --predicate 'subsystem == "…"'`）。
- 通过标准：资源在 §6 的约束内；积压有界、能追上；没有数据丢失（感知数据条数与旧缓冲的采集次数对得上）。

**阶段 C：迁移演练（在副本上，不改动真实数据）**

- 把数据目录（记忆目录、`extracted/`、主数据库）复制到临时位置，在副本上执行 §9 的第 1–3 步：归档 → 导入 → 导出比对（`MemoryMigrationVerifier`：13 类允许的差异、24 类阻止切换的差异）。
- 入口（2026-11-27 已实现）：`amai-store memory-migrate-dry-run --memory <记忆目录> [--extracted <目录>] --out <新的空目录>`。只读源目录，在 `--out` 里导入 → 再导入一次核对幂等 → 往返校验；只输出数量、种类、文件与行号，不打印记忆内容。合成样本（`samples/memory-preview`）上：16 条记忆、3 条变更记录、9 条笔记，幂等，阻止切换的差异 0，允许的差异 34（标识写入、区块排版规范化等），源目录前后哈希一致。**尚未在真实记忆目录上运行**（阶段 C 开始前与用户确认）。
- 通过标准：阻止切换的差异为 0；允许的差异逐类给用户看过。

**阶段 D：切换（需用户确认）**

1. 停止旧整理（`Consolidator`）与旧同步；最后一次导入 + 核对（同阶段 C，在真实目录上）。
2. 归档（§9 第 1 步，哈希校验）。
3. `memoryTruthIsDatabase = true`（目前是常量 `false`，切换时改为持久化的配置项并写入格式版本号）；开始向记忆目录导出。
4. 对外 MCP 改为 `--memory-source database`，按 [mcp.md](mcp.md) 的旧授权换算（待用户确认）执行。
5. 记忆生成按用户选的模型开启。

**回滚（每一阶段都要能退回上一阶段）**

| 阶段 | 回滚方法 | 丢失什么 |
|---|---|---|
| B | 改回旧版本打包；或关掉 `observations.storesImages`、分类器不下载模型 | 无（主数据库是附加的，旧管线照常运行；主数据库文件保留，由用户决定是否删除） |
| C | 删除副本 | 无 |
| D | 停止导出 → 把最后一次导出（或归档）恢复为记忆目录 → `memoryTruthIsDatabase = false` → MCP 回到 `markdown` → 旧整理恢复 | 切换后的来源关联与隐私等级（内容在导出里，不丢） |

- 回滚演练在阶段 C 的副本上做一次：切换 → 写入几条 → 回滚 → 旧版应用能读、内容齐全。
- 任何一步都不删除用户数据；需要清理的旧目录（`extracted/`、旧缓冲）由用户决定。

---

## 10. 测试方案

### 10.1 必须原样保留的不变量（现有测试，迁到新结构）

脱敏正确性与线性耗时；未脱敏内容不落盘、不到达模型；未分类与超过授权上限的数据不到达任何外部主体；被排除应用与安全输入时不采集且占位不含应用信息；暂停 / 停止 / 改规则时进行中的采集整批丢弃；系统锁定与省电档不写入；擦除覆盖所有存储且对进行中的工作生效；崩溃与损坏恢复；存储与队列有界；用户手写的 Markdown 永不被改写；记忆写入规则（必须有依据、Health / Finance、本人原话、防大量丢失、写前快照）；交互式推理优先于后台。

### 10.2 新增

| 类型 | 内容 |
|---|---|
| 单元 | 触发防抖与速率上限；窗口过滤；变化检测规则表的每一格；复用传值；AX 预算与超时；OCR 坐标；内容寻址去重；脱敏后哈希；每条 fail-closed 路径；`EgressGate` 逐类放行 / 拒绝；概览的确定性；`MemoryWriter` 每条校验；条目 ID 的读写与用户编辑后的行为；工具参数的恶意输入 |
| 集成 | 感知 → Bridge → 存储（无任何模型）；Bridge 写入失败后下一批仍完整；VLM 失败 / 超时不阻塞主干；删除时间段与进行中的批次、Agent 运行竞态 |
| 管线 | 脚本化的一天 → 采集 → 存储 → 概览 → 用**脚本化的假 Executor** 写活动与记忆 → 断言关联可解析；同一脚本在"模型全部不可用"下仍产出兜底时间线 |
| 隐私 | 金丝雀扩展到 AX、窗口标题、图像像素、VLM 描述、工具结果、子进程参数；日志内容检查（补上现在缺的测试）；提示注入用例；每个读取接口在每类主体下的可见范围；等级继承与变更的传播；用户设定的等级不被传播覆盖 |
| 生命周期 | §4.7 的每个操作：事务完整性、`link` 状态、用户修改过的记忆不被 Agent 改写或自动合并 |
| 恢复 | 事务中断；数据库损坏时保全而非删除；权限中途撤销；睡眠 / 唤醒；显示器热插拔；Agent 运行中崩溃后续跑不重复写 |
| 性能 | 事件突发下的采集延迟与 CPU；N 个窗口的 OCR / AX 开销；一周存储增长；长跑内存；这些目前完全没有 |
| 迁移 | 每类旧数据的导入：幂等、中断续跑、回滚、数量与哈希校验 |
| Runtime 契约 | 同一组工具契约测试对每个 `AgentExecutor` 实现运行：工具往返、预算中断、取消、内置工具确实被关闭 |

### 10.3 评测框架的改动

可直接复用：结果模型与对比、GT 标注、`SyntheticScreen`、OCR 与去重用例、`QAJudge`、`MemoryEvaluation` 的评分部分、检索指标。

需要新增：`ActivityScript` v2（显式事件流、每个窗口的位置与遮挡、由脚本生成的合成 AX 树、文字坐标）；实现新协议的 `SimulatedDevice`；按"状态转换 / 事件"而不是按 tick 计的感知指标；感知数据层的检索语料与证据目录；`agent_run` 指标（步数、token、耗时、无效工具调用、峰值内存）；关联有效性指标（ID 能否解析、被引用的感知数据是否包含该说法）；提示词与工具 schema 的摘要写入结果，保证对照实验确实是同一套输入。

脚本格式升级会改变数据集哈希，旧结果与新结果不可直接比较。因此 P2 需要在 v2 脚本上把定时采集也跑一遍，作为基线。

---

## 11. 实验与技术验证计划

| # | 问题 | 做法 | 指标与判定 |
|---|---|---|---|
| **E1 事件机制** | 用什么拿到点击 / 输入 / 滚动 / 窗口切换 | 候选：`CGEventTap`（只听，需输入监控权限，能看到键值，必须立即丢弃）；`NSEvent` 全局监听；轮询 `CGEventSource` 的各类事件计数器（预期不需要权限、拿不到键值，待验证）；AX 通知（需辅助功能权限）。各自实现最小原型 | 需要的权限；拿到的信息是否包含键值；CPU；触发到截图的延迟；短状态覆盖率；每分钟采集数。优先选拿不到键值且权限最少的 |
| **E2 窗口图像** | 裁剪还是单独截图 | 在作者机器上对典型布局（单屏多窗、双屏、全屏应用、分屏）各跑两种 | 每批耗时；遮挡下的文字正确率；存储量 |
| **E3 AX** | 整树读取的代价与价值 | 对 20 个常用应用（原生、浏览器、Electron、微信、WPS 等）测：节点数、耗时分布、目标应用是否卡顿、是否有副作用；比较 AX 文本与 OCR 文本的覆盖 | 定出预算分档；得出"哪些应用 AX 足够好、可以少做 OCR"的清单；确认可见区域过滤的可行性 |
| **E4 存储** | 真实使用下的增长；图像用 HEVC 分段还是单张 | 文本部分：P1 完成后在作者机器上运行一周。图像部分：同一批（遮挡后的）画面分别存成 HEVC 分段、HEIC、JPEG | 每天的文本与索引字节数、去重率；三种图像格式的字节数、按条删除与按期清理的代价、重新解码后的 OCR 可读性、脱敏回扫的可行性。用于定 D2 与保留期限的默认值 |
| **E5 图像脱敏** | 规则遮挡是否够用；是否需要模型 | 用 `SyntheticScreen` 渲染带金丝雀的画面（字号、深色模式、截断、换行、低对比），外加一小批作者授权的真实截图（Screenpipe 的教训是合成数据上 95.7% 的召回到真实屏幕只剩 62.5%）。对比 D17 的 (a) 与 (b)；(b) 的候选为 `openai/privacy-filter` 与 GLiNER-PII 的小号模型 | 像素级泄漏率（遮挡后再 OCR 能否读回）；OCR 漏认导致的不可检测泄漏占比；误遮挡率；每张耗时（须能同步完成）；内存；许可证。判定是否引入模型及其失败策略 |
| **E6 VLM 策略** | 默认关闭、全部执行还是按需 | 构造只有视觉信息才能回答的问题（图表、图片、视频画面、界面状态）；三种策略在同一数据上运行 | 信息漏斗中"仅靠 OCR + AX 丢失"的比例；每张耗时与能耗；按需模式下 Agent 实际调用的频率；对活动记录质量的边际提升 |
| **E7 概览算法** | 怎样在预算内覆盖同一窗口里的多项活动 | 候选：(A) 按应用统计 + 每应用固定条数采样（Screenpipe 式）；(B) 均匀时间采样；(C) 先按窗口会话切分，再在会话内按内容变化点（文本行集合相似度骤降、标题或 URL 变化）切成"内容段"，每段取相对上一段新增的行。在含"同一浏览器窗口先后做三件事"的脚本上比较 | 固定 token 预算下的锚点覆盖率；输出是否确定；计算耗时。另做一次真实数据的人工检查 |
| **E8 Agent Runtime** | 默认用哪个；本地模型能否胜任 | 同一份感知数据快照、同一提示词、同一工具目录。Executor：原生循环 ×（本地 Gemma 4 26B、本地 Qwen 系、Anthropic API、OpenAI API）；Claude Code CLI；Codex；Pi。基线：现管线。每个配置重复运行 | 活动记录的边界与内容；记忆的 Precision / Recall（沿用 2026-11-03 的人工审计规程）；关联有效性；步数、token、成本、耗时、失败率、无效工具调用；内置工具是否确实关闭；提示注入用例。样本量小（现有 17 个场景、18 条事实），需要扩充场景并做人工审计后才能下结论 |
| **E9 隐私分类** | 自动分级用什么方法、准不准 | 候选：规则基线（应用 / bundle、窗口标题、脱敏命中、分区）；本机小模型分类；两者结合。在合成的带标注数据上评测，另做一小批作者授权数据的人工核对 | 各等级的精确率与召回率，重点是 L2 / L3 被低估的比例（低估会导致外发）；每条耗时。只定基线，最终算法另行确认 |
| **E11 异步 L0–L3 分类器** | 与记忆生成解耦的分类用什么模型、多大批次、多高频率 | 合成数据集（按窗口组织，69 个窗口、310 个内容块 + 138 个元数据字段，中日英，金标准与理由由人工给定）经正式的 Bridge 与分类执行者跑完，读回等级比较。配置：规则基线、Claude Code（Haiku / Sonnet / Opus）、本机 MLX（Gemma 4 E2B / E4B / 26B-A4B、Gemma 3 12B、Qwen2.5 7B）、Apple Foundation Models、不同批次大小 | 准确率、低估率（金标准 L2 / L3 单列；"敏感被判 ≤ L1"）、过度分类率、覆盖率、每批耗时与吞吐、峰值内存、CPU 时间（GPU / 神经引擎时间与能耗需 root，另测）。[记录](../eval/experiments/E11-privacy-classifier/README.md) |
| **E10 全文检索** | FTS5 在中日英混合文本上的效果 | 同一份合成语料分别用 trigram、unicode61 原文、预分词（汉字 bigram）三种建索引 | 两字中文词、日文汉字词与片假名词、英文词与前缀、混合查询的召回率与误命中；索引大小；查询耗时 |

关于 E7，Screenpipe 的 `activity-summary` 实际算法（读源码）与它的问题：

- 时长：每个时间戳取一帧，把到下一帧的间隔（小于 300 秒才算）记给这一帧的应用 / 窗口；应用取前 20、窗口取前 30。
- 文本：按（日期、应用、窗口标题）分组，每组只取**最近 3 帧**，从中挑一条 30–300 字符的 AX 文本；全局最多 20 条。
- 问题一：标题不变的窗口（终端、聊天、IDE、同一个网页应用）被压成一行、一条文本，窗口内更早做过的事完全看不到——这正是你提到的覆盖率问题。
- 问题二：标题频繁变化的窗口（浏览器标签、以文件名为标题的编辑器）碎成很多行，被挤出前 30。
- 问题三：只读 AX 文本，纯 OCR 的窗口没有任何文本；间隔 ≥ 300 秒一律算空闲，阅读、看视频被低估。

候选 (C) 针对的就是问题一和二：分组单位从"窗口标题"换成"内容段"，标题只是切分信号之一。Screenpipe 后来另加了一个不用模型的 `activity-ledger` 和一个云端分类器来弥补，可见单靠这个接口不够。

Runtime 调研中已核实、会影响 E8 结论的事实：

- 只有原生循环能直接使用进程内的 MLX 模型；其余三者要么不支持本地模型，要么需要额外起一个本地推理服务。
- Claude Code：`--tools ""` + `--strict-mcp-config` 可以可靠地只留宿主工具；但 Anthropic 明确不允许第三方应用提供 claude.ai 登录或代用订阅额度，只能驱动用户自己安装并登录的原版 CLI，或使用 API Key；也不支持接非 Claude 模型。
- Codex：Apache-2.0；自定义工具走 MCP 或实验性的 `dynamicTools`；本地模型只支持 Responses API 形态的端点；未找到关闭 `apply_patch` 的文档化开关；订阅登录不允许用于商业或托管服务。
- Pi：MIT，迭代很快（已迁到新的仓库与包名），没有权限系统与沙箱，安全完全依赖工具清单；没有内置的步数与预算上限。
- Ollama 的兼容接口不支持 `tool_choice`，Qwen 3.5 的工具调用有未解决的问题报告。

以上都指向同一点：接口应当以原生循环为参照设计，CLI 类 Runtime 作为可选的对照与补充，而不是反过来。

---

## 12. 未决问题与已知张力

2026-11-27 第二轮确认后，§7 的待确认项都已有结论。仍然存在的张力（都不需要你现在决定，按阶段处理）：

1. **选了云端引擎之后，L4 以外的屏幕文字都可能发给它**：包括健康、财务、他人的消息——模型分类之前本地并不知道它们敏感。这是第二次修订换取可用性的代价，要在选择云端引擎的界面上讲明。L4 检测的漏检同样会进入云端引擎。
2. **分类质量依赖模型**：模型把敏感内容判低，下游 Agent 就可能读到；没有被任何活动或记忆引用的感知数据会一直未分类，对下游 Agent 不可见。前者由 E8 评测，并靠"关键证据取高、Agent 只升不降、用户可改"兜底。
3. **保留 HEVC 候选与其他要求之间的张力**（E4）：视频分段无法按帧删除、无法做内容去重；同一分段里的帧可能有不同的等级与保留期限；永久脱敏必须在编码之前完成；权限遮挡需要随机读取单帧。
4. **旧原始缓冲并存**（P6 之前的已知残留）：里面仍是未脱敏的帧，保留 72 小时，只在本机。助手的"带上屏幕"在 P3 之前不经过图像脱敏。
5. **编辑界面是切换的前置条件**：现有记忆浏览器只读；界面具备创建、编辑、删除、确认与调整等级的能力之前不切换真相。
6. **导出的 Markdown 被用户直接修改**：不读回，但也不静默覆盖（§5.4）。
7. **MCP 客户端的身份是自报的**：按客户端设置上限只能约束守规矩的客户端。
8. **内容块级分级的存储代价**：行数是整段存储的几十倍，由 E4 的真实数据衡量。
9. **现有 MCP 用户在切换后的可见范围会变小**：等级不等于授权，旧配置里开放的分区只换算成 L1 上限的授权；Health / Finance 的旧记忆是 L2，需要用户额外授权才继续可读。切换时在界面里明确提示。

---

## 13. 阶段记录

### P1 主数据库与 Bridge 骨架（2026-11-26，代码完成，尚未在日常使用的实例上运行）

**实际修改**

- 新模块 `AmaiStore`：主数据库 `store/amai.sqlite`（GRDB，WAL，`secure_delete`）。表：`capture`、`observation`、`text_content`、`layout_content`、`text_fts`、`tombstone`、`cursor`、`access_grant`。版本化迁移；打不开时报错并保全原文件。
  - 与 §4.3 的出入：行坐标单独成表 `layout_content` 并按内容去重（同样的文字换了位置不重复存文字）；`observation` 用整数外键引用内容，哈希留在内容表里。
- 新模块 `AmaiBridge`：`ObservationBridge`（脱敏 → 去重 → 一个事务写入，脱敏失败时该段不保存）；`LegacySpoolFeeder`（从旧原始缓冲按水位读取、逐帧识别、组成批次）；`ObservationConfiguration`（`config.json` 的 `observations` 段）。
- `AmaiCore`：`OCRLine` 增加坐标（左上角原点）；`PrivacyLevel`、`PrivacyBasis`、`AccessPrincipal`、`AccessScope`；`CaptureBatch` 契约；`TextRedacting`；检索分词从 `AmaiMemory` 提到 `SearchTerms`，记忆检索行为不变。
- 访问控制：每个读取接口都要求访问主体。外部主体没有授权时得到明确的拒绝；有授权时读不到未分类与超过上限的数据；L3 不能授予外部主体。新写入的感知数据一律未分类。
- App：启动时打开主数据库并开始供数（不依赖模型，数据库打不开时其余功能照常）；"删除时间段"同时删除主数据库并留下墓碑；按 `textRetentionDays` 每小时清理（默认永久）；运行状态里增加"感知数据"一栏。
- 开发用命令行 `amai-store`：`stats`、`search`、`get`、`fts-eval`。
- **不保存图像**：`observation.raw_ref` 只记录画面在旧原始缓冲中的位置（72 小时后失效）。

**测试**（`swift test --build-system native`）：450 项全部通过（原 397 项 + 新增 53 项，其中性能测量默认跳过），6 个 known issue 为原有的。新增覆盖：

- 主数据库：重开后数据仍在；损坏文件不被删除重建；内容去重而事件保留；批次幂等；全文不截断；中日英检索与条件组合；每类主体的可见范围；用户设定的等级不被自动分类覆盖；删除后内容、索引与文件字节里都找不到被删的文字；墓碑挡住回写；到期清理。
- Bridge：密钥不出现在数据库文件字节里；脱敏失败只扣下受影响的那一段；跨行密钥改变行数时不保存错位的坐标；提取状态；超长文本截断并标记。
- 供数：没有模型也能入库与检索；重复帧沿用结果且有刷新上限；多显示器同批；隐私跳过只留原因；画面还在写入时等待且水位不动；过期帧；识别失败；重启续读；重复处理幂等；省电推迟；单轮上限；同一秒的事件一起处理；删除后不回写。
- 管线（`ObservationPipelineTests`，合成画面）：真实的 `RawSpool` + `FrameStore` + `SpoolReader` + Apple Vision → Bridge → 主数据库 → 检索与删除。

**性能数据**（合成画面，M5 Pro；`AMAI_PERF=1 swift test --filter observationPipelineCost`）

| 项 | 数值 |
|---|---|
| 从 HEVC 分段解码一帧 | p50 16 ms，p95 22 ms |
| 文字识别（1728×1080，约 36 行，中日英混排） | p50 346 ms；进程内第一次调用约 12.9 秒（Vision 加载模型） |
| 每份唯一内容占用 | 文字约 2.4 KB，坐标表约 0.28 KB（压缩后），全文索引约 2 KB |
| 全文索引占原文比例（E10，4.8 MB 合成语料） | 0.53 |

**实验结果**

- E10 全文检索：见 [记录](../eval/experiments/E10-full-text-search/README.md)。采用预分词索引。
- E1 事件机制（第一轮）：见 [记录](../eval/experiments/E1-event-trigger/README.md)。零权限下轮询 `CGEventSource` 计数器可行、不含键值、CPU 约 0.03–0.05% 单核，但计数只在约 500 ms 的节拍上更新（未见于文档），"滚动停止 200 ms 后触发"这类参数用它做不到。

**未解决的问题**

- **没有在真实应用里运行过**。日常使用的实例没有重新构建和重启；隔离预览模式不创建采集与新存储，覆盖不到这段装配。目前的依据是单元测试、管线测试与编译通过。
- **OCR 开销会明显增加**：旧管线每 15 分钟最多识别 15 帧，P1 对每个画面有变化的帧都识别。按 10 秒一帧、约四成画面有变化估算，每块显示器每小时约 150 次；真实窗口单次约 0.35–1.3 秒，即每小时约 1–3 分钟的识别时间。能耗没有测，需要 E4 的一周数据。首次启动还会回填最近 24 小时（占用上限 30%）。
- 两条管线对同一帧各识别一次（旧抽取仍在跑），没有共用结果。
- 隐私等级只有数据结构与权限检查；没有分类器，也没有设置等级与授权的界面。在此之前所有新数据对外部主体不可见。
- 保留期限、回填范围等只能在 `config.json` 里改，重启后生效；没有设置界面。
- 检索的英文前缀匹配、真实数据上的误命中，见 E10 的短板。
- `text_content` 的原文没有压缩；一周数据出来后再决定。

### P1 修订：内容块级隐私分级与真实环境验证（2026-11-27）

**实际修改**

- 主数据库改为按内容块存储与分级（§4.3）：新增 `context`（窗口元数据与字段级等级）、`block`（内容块，稳定 ID、坐标、等级）、`content` / `content_block`（一次提取的有序块集合）；全文索引建在内容块上。`text_content` / `layout_content` 取消。主数据库此前没有在任何真实环境里创建过，所以直接改了初始迁移；**从现在起迁移只追加**。
- 检索与读取逐块过滤：摘录只由可见的块拼成；不可见的应用与标题不返回、不参与筛选；没有任何可见内容的感知数据整条不返回。
- 授权规则按 D20：L3 只有用户本人可读（本机主体也读不到）；外部主体默认上限 L1，L2 需要 `sensitiveConfirmed`；图像授权 `allows_images` 默认关闭。
- 规则式隐私分类基线 `RulePrivacyClassifier`（`rules-1`），在 Bridge 写入时逐块分类；`ObservationBridge.reclassify()` 在规则升级后重新分类，用户设定的等级不动。
- 内容块的行压缩：哈希存二进制、坐标与置信度存整数（真实数据上数据库小了 23%）。
- `amai-store` 新增 `ingest`（真实环境验证）与 `privacy-eval`（E9）。

**测试**：全量 458 项通过，6 个 known issue 为原有的。新增覆盖：同一条感知数据内逐块过滤（含摘录、关键词、标题与应用的筛选不成为旁路）；L2 需要额外授权、L3 不可授予；本机主体读不到 L3；同文不同上下文各自分级；只变一行时其余块复用；重新分类跳过用户设定；删除时共用的块保留、独占的块与上下文（含标题）从文件字节里消失。

**真实环境验证**（`amai-store ingest --hours 2`，读取日常实例的原始缓冲，只读；写入独立的验证目录，记录数字后已删除）

| 项 | 数值 |
|---|---|
| 范围 | 最近 2.02 小时，1 块显示器，779 个批次（668 帧 + 111 次应用切换） |
| 识别 / 沿用 | 255 帧重新识别，413 帧沿用上一帧结果；过期 0，失败 0 |
| 文字识别 | p50 236 ms，p95 529 ms；进程内首次约 12.9 秒；平均每帧 67 行。两小时合计 84.5 秒（占 1.2%） |
| 存储 | 压实后 2.74 MB，约 1.37 MB / 小时：内容块表 1.0 MB、全文索引 0.37 MB、块的唯一索引 0.29 MB、内容到块的映射 0.45 MB |
| 去重 | 提取结果 61.7%（画面不变）；内容块 35.0%（画面变了但这一行没变） |
| 文字本身 | 11263 个内容块，304 KB——行的开销是文字的数倍，这是块级分级的代价 |
| 分类分布 | L1 32.7%，L2 6.6%，L3 4 个，未分类 60.7% |
| 外部主体（L1 授权） | 能看到 263 条结果中的 65 条，文字字节数的 30.6% |
| 检索耗时 | 用户本人 22 ms；外部主体 180 ms（逐块过滤的子查询） |
| 原始缓冲 | 验证前后大小不变（211 MB），未被修改 |

验证到的范围：原始缓冲 → 读取器 → Vision → 脱敏 → 分类 → 主数据库 → 检索与完整性检查，全部用真实数据。**没有验证的**：App 进程内的装配（启动时打开数据库、后台循环、省电推迟、删除联动、运行状态显示）——这需要重建并重启日常使用的实例。

**实验结果**

- E9 隐私分类基线：见 [记录](../eval/experiments/E9-privacy-classification/README.md)。合成样本上敏感内容漏判 1 / 81，普通内容 49% 被保守地挡住；样本与规则同源，会高估真实表现。
- E5 图像脱敏（第一轮）：见 [记录](../eval/experiments/E5-image-redaction/README.md)。规则式遮挡在最有利的合成画面上也有 26% 的完整可见的假凭据没被遮住（1x 屏 29.8%），主要原因是 OCR 把凭据读错（逐字读对的只有 17.2%），其次是截断与折行。命中之后坐标是准的；整行遮挡比只遮子串更稳。文本 PII 小模型能补上规则漏掉的大部分，但误判普通文字的比例高，没有两头都好的阈值。

**未解决的问题**

- 存储：按这两小时的强度约 1.4 MB / 小时（单显示器）。一周真实数据出来前不下结论；若偏大，方向是把相邻的行合并成段落块（结构已支持一块多行）。
- 外部主体的检索比用户本人慢一个量级，数据量大了之后需要预先汇总每份内容的可见性。
- 未分类占六成，云端 Agent 能用的内容有限（§12 第 1 条）。
- E5 暴露出文本脱敏本身的一个缺口：卡号与连接串规则以 `\b` 开头，紧跟中日文时不命中。

### P2（一）事件触发与采集调度（2026-11-27，已合并；窗口级采集待合并）

**实际修改**

- `Sources/AmaiPerception/Trigger/`：`EventCounterSource`（零权限的事件计数与鼠标位置）、`TriggerDetector`（纯逻辑：click / typingPause / scrollStop / appSwitch / windowFocus）、`CaptureScheduler`（纯逻辑：最小间隔、软触发下限、切换后的稳定等待、每分钟上限、定时兜底、信号合并与优先级）、`CaptureTriggerLoop`（运行循环：events / timerOnly / suspended / inactive 四种状态）、`AppActivationObserver`。
- `ScreenCaptureConfiguration.trigger`（`events` 默认 / `timer`）：`events` 时由触发循环驱动采集器，`interval` 是定时兜底；`timer` 是重构前的行为。
- `ScreenCapturer.performTick(trigger:)` 把触发原因写进事件（`PerceptionMetadata.trigger`），供数流程据此写入主数据库。`suspend()`：锁屏 / 睡眠时收尾分段并清掉最新画面。
- 兼容旧管线（D16）：用户暂停期间仍按原间隔写不含内容的占位事件，旧抽取据此标记隐私跳过的时段。
- 默认参数（全部待真实使用标定）：输入停顿 1.5 秒、滚动停止 0.7 秒、轮询 5 Hz、最小间隔 0.2 秒、软触发下限 1.5 秒、切换后等待 0.75 秒、每分钟上限 30 次、兜底间隔沿用截图间隔。

**测试**：全量 617 项通过（其中触发与调度 62 项：500 ms 节拍下的延迟、信号合并与优先级、速率上限、暂停不触发、恢复不补发、电源档位、锁屏不读计数、不重入、有界）。

**真实环境验证**（`amai-store soak --minutes 3 --trigger events`：隔离的数据目录、真实屏幕、与日常实例互不影响，结束后目录已删除）

| 项 | 数值 |
|---|---|
| 截图 | 47 帧 / 180 秒 = 15.7 帧 / 分钟（定时模式是 6）；画面重复 1 帧；失败 0 |
| 触发原因（含应用切换事件） | appSwitch 30、click 10、typingPause 10、scrollStop 6、timer 6 |
| 采集阶段 CPU | 单核 0.8%（截图、HEVC 编码、事件轮询合计） |
| 入库 | 62 个批次，46 次文字识别，零失败；完整性检查通过 |

另有一次被动测量（160 秒，触发循环单独运行）：平均 19 次请求 / 分钟，触发循环自身占单核 0.07%。两次都是几分钟的单次采样，不能当作标定。

**未解决的问题**

- 采集量约为定时模式的 2.5–3 倍，而且几乎没有重复帧（事件触发时画面多半变了）：文字识别与存储的开销随之上升，要等一周的真实数据（E4）。
- 连续输入的兜底与定时兜底默认都是 10 秒，连续打字时会各触发一次。
- 点击在 0–700 ms 后才被发现，位置是发现时的位置；鼠标移得快时"事件落在哪个窗口"可能判错。
- 密码输入期间仍会产生 typingPause 信号（不含次数）；采集器的隐私策略会跳过并只写占位。
- 触发参数还不在用户配置里。
- App 进程内的装配仍未在日常实例上运行过。

### P5（一）Agent 运行时核心（2026-11-27，已合并）

**实际修改**：新模块 `AmaiAgent`（只依赖 `AmaiCore`）。

- `AgentExecutor` 协议与 `AgentRunHost`：所有工具调用经过宿主——参数按 JSON Schema 子集校验、步数 / token / 墙钟 / 工具调用次数的预算、单次超时、工具串行、写入审计、运行记录。每次运行绑定一个访问主体（由执行器是否外发决定），Agent 无法在参数里指定或更改。
- 工具结果按不可信数据封装（`<amai_tool_data>` 标记，结果里出现的同样标记被转义）；系统提示里的相应规则由宿主统一拼在任务提示词之前。
- `NativeLoopExecutor`（建在 `ChatModel` 上）与 `ScriptedExecutor`（不需要模型，用于管线测试）；一组可对任何执行器运行的契约测试。
- 与 §5.5 草案的差异：`run` 改为 `async -> AgentResult` 加事件回调（流式返回在调用方取消时拿不到最终记录）；预算、主体、校验、封装集中在公开的 `AgentRunHost`，之后的内部 MCP 入口也调用它。

**测试**：94 项（契约 15 项 × 两个执行器，原生循环专项 29 项，宿主、schema、封装）。没有用任何真实模型运行过。

**未解决的问题**

- 结束判定是隐式的（没有工具调用且有正文即结束）：弱模型"说要做却没调用工具"的一轮会被当成完成，只能从运行记录与评测发现。
- 没有上下文压缩；长任务靠预算结束。`ChatEvent.finished` 没有结束原因，"被长度上限截断"靠 token 数推断。
- 错误是否可重试由装配时注入；与云端实现内部的重试是否叠加未核对。
- CLI 类 Runtime 的适配器与内部 MCP 入口未实现（步数与 token 依赖 Runtime 上报，墙钟需要适配器自己计时）。

### P3（一）图像遮挡的基础与 P6（一）对外 MCP 的感知数据层（2026-11-27）

**实际修改**

- `SecretRedactor`：修复卡号与连接串规则紧跟中日文时不命中的缺口；新增 `secretRanges(in:)`（原文里会被替换的范围）与 `linesToMask(_:)`（图像上需要整行涂黑的行：规则命中的行、折到下一行的后半截、"像随机串"的行）。
- `ImageMasking.mask`（纯黑覆盖，失败返回 nil）、`PermissionMask.decide`（按访问主体决定原样提供 / 遮挡后提供 / 拒绝；有无法定位或未分类的区域时拒绝）、`PermanentRedaction.apply`（落盘前的永久脱敏：文字识别命中的行 + AX 报告的密码框；该遮的行没有坐标时不保存）。**图像尚未入库**：存储格式等 E4 的结果。
- 对外 MCP 新增 `search_observations`、`get_observation`：每个客户端是一个外部主体 `external:mcp:<名称>`（`amai-mcp --client`），访问由主数据库强制，逐块过滤；没有授权时明确拒绝。`amai-mcp` 只读打开主数据库，不替应用创建或升级它。`amai-store grant / grants / revoke` 管理授权。
- `AmaiMemoryAgent`（新模块）：`RunReadLedger` 记录一次运行读到过什么等级的内容（等级继承的依据）；Agent 工具 `search_observations`、`get_observation`。检索与读取结果带 `disclosure`（披露内容的最高等级与是否含未分类）。

**测试**：全量 639 项通过。新增：遮挡的像素级检查、权限遮挡的各种拒绝条件、永久脱敏的 fail-closed；MCP 在无授权 / 有授权 / 总开关关闭 / 数据库不存在下的行为，被隐藏的内容不出现在任何返回里；Agent 工具在本机与云端主体下的可见范围、水位、分页、伪造边界的转义。

**实验结果（E5 第二轮，合成画面）**

| 子集 | 指标 | 第一轮基线 | 新判定（`linesToMask`） |
|---|---|---|---|
| 完整可见的假凭据 | 完全没被遮挡 | 26.0% | 6.1% |
| 截断或折行的假凭据 | 完全没被遮挡 | 81.7% | 43.2% |

代价：被连带涂黑的主要是本身就是长随机串的行（哈希、UUID），普通句子几乎不受影响。按实验的建议收紧了"牵连下一行"的条件（误遮的普通句子从 190 行降到 18 行，漏遮数量不变）。仍然漏的主要是可见部分不足 20 个字符的截断凭据、数字很少的凭据、多行的 PEM。放宽阈值的收益上限已测，但代价需要真实屏幕文字才能量。

**未解决的问题**

- 图像永久脱敏在合成画面上仍有约 6% 的完整可见凭据漏遮，截断与折行的漏得更多；真实截图上的数字没有。D17 的三条路线里，规则路线的上限已经清楚，文本 PII 模型与视觉检测尚无可用的实测。
- 图像整体的等级（内容块之外的像素）目前只有"由所在应用推出"这一个依据的设想，未实现。
- 对外 MCP 的记忆工具仍读 Markdown；授权只能用命令行设置。

### 独立代码审查与修复（2026-11-27）

对已合并的新代码做了一次独立审查（只读），发现 1 个严重问题、8 个重要问题与若干次要问题；除标明"留待"的以外都已修复并补了测试。

| 问题 | 处理 |
|---|---|
| **严重**：整屏文字按"前台应用"分级——前台是开发工具时，并排的聊天窗口、另一块屏幕、通知横幅里的内容会被判成 L1 而对外可见 | 整屏的面不再用应用清单把内容判低；应用依据只用于抬高等级（`PrivacyContext.contentBelongsToApp`）。窗口级的面才允许"低风险应用 → L1"。**后果：在窗口级采集接入之前，屏幕文字不会有 L1，外部主体基本读不到内容**——这是正确但保守的状态。此前记录的"L1 占 32.7%"包含了这类误判，作废 |
| 供数水位按秒推进，同一秒内晚落盘的事件永久丢失 | 只消费早于"现在 − 5 秒"的事件 |
| 删除时间段的结束时间可以在未来，之后的采集被墓碑静默丢弃 | 结束时间夹到当前时刻 |
| `backfillHours = 0` 时永远收不到数据 | 首次运行即把起点写成水位 |
| 删除后的 WAL 截断在有读事务时静默失败，被删内容留在日志文件里 | 检查返回值并重试；仍失败则报错，不当作删除完成 |
| 文字识别失败、清理失败没有出口 | 识别失败先停住水位重试（原始画面还在），放弃时记日志并计数；清理与完整性检查失败记日志 |
| 记忆生成的规划按墙钟推进，会越过尚未入库的数据；长空档逐段空跑 | 规划以入库水位为上界，并直接跳到下一条有数据的时间 |
| 重新分类不覆盖窗口元数据的等级，App 里无人调用 | 重新分类覆盖应用与标题；App 启动时执行；脱敏规则版本升为 2 |
| 检索把同一内容的所有出现合成一条（上午与下午的两次被合成一段） | 只合并连续的出现（间隔 5 分钟以内） |
| 工具结果的边界标记可被零宽字符、软连字符等绕过 | 转义前去掉全部不可见的格式字符 |
| 元数据旁路：内容全隐藏时按隐藏内容分组、`redactionCount` 对外可见、重新分类的读取接口不带访问主体 | 分组只按可见内容；脱敏计数只给用户本人；该接口降为包内可见 |
| 其他：Agent 工具的 `to` 只给日期时成了空范围；`linesToMask` 遇到回车会越界；遮挡框完全在图像外时返回未遮挡的图；整条调整等级不是一个事务；恢复采集时占位任务可能做一次真实截图 | 均已修复 |
| 留待：工具超时后处理函数仍在后台运行（接入写入工具时处理）；`cancelInFlight` 只有一个槽（接入 CLI 类 Runtime 时处理）；单个超长内容块无法分页读完；检索不带时间范围时是全表窗口函数 | 记录在案 |

### P4（一）活动记录、长期记忆与来源关联的存储层（2026-11-27，已合并）

**实际修改**：迁移 `v2-derived`（`activity`、`memory`、`memory_revision`、`note`、`link`、`agent_run`、`agent_run_write`、两个全文索引）与对应接口。

- 活动：按标识新建或更新，`open` 的记录可延续；用户修改过的活动，Agent 只能延长时间与补充关联。
- 记忆：创建、修改（留历史版本）、撤下、删除、确认、合并、排序；**用户修改保护**（用户创建、改过或确认过的，Agent 不能改写、撤下、删除或合并掉，被拒绝时返回原因）。
- 笔记：用户手写的自由内容，逐字节保存，只有用户与导入能写。
- 来源关联：记忆 → 活动 / 感知数据 / 内容块，活动 → 感知数据 / 内容块；写入时校验目标存在；证据查询与反向查询按访问主体过滤。
- 隐私等级：继承的等级由存储层在写入的同一个事务里算出（= max(下限, 有效关键证据)），调用方只能给下限，写不出比证据低的等级；感知内容的等级变化在同一事务里传播到派生数据。合并次序 L0 < L1 < L2 < 未分类 < L3（L3 压过未分类：否则由 L3 内容派生的数据反而更容易被本机主体读到）。
- 生命周期：过期只把关联标为失效；用户主动删除时，全部关键证据都被删的活动与记忆一并删除（迭代），**时间范围完全在被删时间段内的活动也删除**；预览与实际删除执行同一段代码；墓碑挡住 Agent、导入与规则在被删时间段内写活动。
- 运行记录与写入审计的持久化。

**测试**：全量 824 项通过。

**未解决的问题**

- 未分类会粘住：关键证据未分类的派生数据是未分类，证据过期后也无法通过重新分类恢复，只能手动设等级。结合"整屏内容不再判 L1"，在窗口级采集与更好的分类器之前，外部主体能读到的活动与记忆会很少。
- Agent 改写了内容之后，用户此前给这条记忆设的较低等级可能被抬高（理由：那个等级是给旧文字定的）。
- 主动删除会删掉全部证据都在被删范围内的、用户确认过的记忆（预览里会列出）。
- 单独删除一条活动不连带清理只依赖它的记忆。
- 用户撤下的记忆可以被 Agent 以同样的文字重新创建；是否阻止属于上层策略。

### P2（二）窗口清单、变化检测、AX 整树读取、窗口级排除（2026-11-27，模块已合并，尚未接入采集）

**实际修改**：`Sources/AmaiPerception/Windows/`——窗口清单与可见区域（遮挡计算、命中测试）、显示器截图到窗口的裁剪与坐标换算、把整屏识别结果按几何分配给窗口、窗口级变化检测（规则表的每一格都有测试，含"图像未变但 AX 可能变了"、强制刷新、预算三态）、AX 整树读取（单元素超时、总时限 250 ms、节点上限、只留可见区域、密码框只记位置不读内容、按应用自适应降频、不设置任何属性）、窗口级排除规则与无痕窗口识别、被排除窗口在截图上涂黑。正式代码不使用未公开接口。

**实验结果**（样本都只有一个最大化的浏览器窗口，结论很窄）

- E2 窗口图像来源：[记录](../eval/experiments/E2-window-image/README.md)。整屏识别后按几何分配，与逐窗口裁剪后识别，在行一级只有约一半逐字相同，词一级 90% 以上相同——Vision 的输出对取景很敏感，所以同一个窗口不能在两批之间换取法。缩到 1080 高让两次独立截图的识别更不稳定（行重合 0.50 对原始分辨率的 0.84）。没有测到遮挡与多窗口；独立窗口截图多出的"不可见文字"没有数据。**D1 维持倾向：从全屏裁出、按窗口识别**，依据是与变化检测的粒度一致，不是这次测出来的。
- E3 AX：[记录](../eval/experiments/E3-accessibility/README.md)。读一个网页窗口 p50 约 50 ms，最大 978 个节点，132 次读取没有截断。AX 能覆盖屏幕上识别出的词的 89%–98%，但同一个窗口换一个页面状态就可能降到几乎为零——"哪些应用 AX 足够好"不能按应用定。过滤到可见区域后，AX 的文字仍是识别结果的 1.2–3.7 倍，不能当作"用户看到的文字"。计划里的"20 个常用应用"没有做到。

**未解决的问题**

- 窗口级采集的组装（取窗口列表 → 排除判定 → 截图 → 涂黑 → 按窗口识别 → 读 AX → 批次）尚未完成。
- `BlockingCall` 全进程共用一条串行队列，后台 AX 快照会与交互式选区读取互相挡。
- 无痕窗口识别基于标题字样，未逐个浏览器核对；需要保证时应排除整个浏览器。
- 遮挡只算普通层的窗口；被排除窗口的菜单与浮层在别的层，不会被涂黑。
- AX 对目标应用的卡顿与能耗没有测；本机日常运行的 Amai 会让浏览器进入辅助功能模式，可能使 E3 的覆盖率偏高。

### 隐私设计第二次修订：L4、模型分类、引擎与下游的区分（2026-11-27）

用户调整了隐私分类与访问控制的分工（ADR-0015 第二次修订）。**实际修改**：

- `PrivacyLevel` 新增 L4（`cloudProhibited`）。访问主体分为四种：用户本人、本机引擎（`onDevice`）、云端引擎（`cloudEngine`，需要 `authorizeCloudEngine` 写下的授权记录）、下游 Agent（`external`，按范围授权）。
- 可见性规则：引擎读 L4 之外的全部（含未分类）；下游 Agent 只读已分类且不超过上限的内容。授权接口只面向下游 Agent。
- 本地规则由"L0–L3 分类器"改为 **L4 检测器**（`RuleCloudProhibitionDetector`）：凭据相关的字样与密码管理器。Bridge 写入时每个内容块带上 `cloud_check`；**没有声明经过检测的内容，存储层按 L4 保存**。规则升级后的重新检测只改写本地检测给出的结论，不动模型与用户给的等级。
- 派生数据的等级合并不再让未分类传染（§4.9）。
- Agent 执行器的云端主体改为 `cloudEngine`；读取记录（`RunReadLedger`）只用于审计，不再决定派生数据的等级。
- `amai-store grant --principal engine:<名称>` 授权云端引擎；`privacy-eval` 改为评测 L4 检测。

**实验结果（E9 第二版，合成样本）**：应判为 L4 的 22 个样本漏检 1 个（命令行里直接跟在参数后面的密码），其余 116 个样本误判 1 个（代码里的 `PasswordField` 标识符），每块约 10 微秒。[记录](../eval/experiments/E9-privacy-classification/README.md)。样本与规则同源，会高估真实表现。

**未解决的问题**

- 模型分类（L0–L3 的声明与对内容块的回写）的工具正在实现；分类质量尚无评测。
- 选择云端引擎的界面需要讲明"L4 以外的内容都可能发给它"；该界面与授权记录的写入尚未接上。
- 真实数据上 L4 的比例与漏检情况没有测。

### P4（二）感知概览（2026-11-27，已合并）

**实际修改**：`AmaiDatabase.perceptionOverview(from:to:budget:as:)`——不调用任何模型、结果确定的"这段时间屏幕上发生了什么"。按访问主体过滤后把时间线切成段（空档、跳过与空闲的起止、可见的窗口变化、同窗口内文字集合骤变），在预算内自底向上合并，再给每个有新内容的段分配摘录与可引用的标识；提供给模型看的紧凑文本渲染。

- 与原设想的两处不同："新增内容"按文字判断而不是按内容块标识（位置进入了块的哈希，滚动、聊天追加时同一行文字会不断得到新标识）；"新增"指在这个时间范围内第一次出现。
- 访问控制：没有任何可见内容的采集对非本人主体当作不存在，时间并入空档并标为"无可见数据"（时间段本身也是信息：标成"有活动但你看不到"接近于告诉对方此刻在做敏感的事）。两份只在不可见之处不同的数据，得到的概览相同（有测试）。

**实验结果（E7，合成数据，[记录](../eval/experiments/E7-perception-overview/README.md)）**

| 算法 | 锚点出现在文字里（1k / 2k / 4k token） | 锚点一跳可达 | 重复内容 |
|---|---|---|---|
| A 按窗口统计（Screenpipe 式基线） | 10% / 15% / 16% | 54% / 60% / 60% | 5–9% |
| B 均匀采样 | 9% / 19% / 24% | 57% / 87% / 95% | 28–57% |
| C 按内容块标识切分 | 14% / 22% / 34% | 75% / 95% / 97% | 20–40% |
| **D（选定）** | 16% / 23% / 56% | 96% / 97% / 97% | 0% |

- 针对最初提出的两个问题：1000 token 下"同一个窗口先后做三件事"的一跳可达 D 为 99%、基线 11%；"标题频繁变化"D 为 98%、其余 40–70%。
- 一整天（12.7 小时）的规模上所有做法都只能覆盖很小一部分（一跳可达 D 为 9% / 18% / 36%）：一整天应给 4000 token 以上的预算或分段取。
- 耗时：3682 次采集、7.4 万个内容块的一天约 50 ms，常驻内存约 40 MB（热缓存，合成数据库）。

**未解决的问题**

- 没有真实数据验证：真实 OCR 的漏字、错字、断行差异会让"按文字认出同一行"失效，D 的优势最可能在这里缩水。参数也是在同一套生成器上调的。
- 每次采集只取一个面（有焦点的窗口或显示器）；窗口级采集接入后要重新评估。
- "一跳可达"不等于 Agent 真正需要的东西，要到 E8 才能测。

### P6（二）感知数据浏览与隐私设置界面；E4 图像存储格式（2026-11-27）

**实际修改**

- `AmaiMemoryUI` 新增 `ObservationBrowserView`（主窗口侧栏"感知数据"：关键词 / 时间 / 应用检索，详情里逐块显示等级与由来，可逐块、整条、按应用或标题调整等级，删除时间段前有确认与派生内容预览）与 `PrivacySettingsView`（设置窗口"隐私"页：记忆生成引擎的说明与"允许把图像发给云端引擎"开关、下游 Agent 的授权管理、保留期限、存储概况）。视图模型与视图分离，依赖以闭包注入。
- App 装配：感知数据页的删除走与时间线相同的统一入口（原始缓冲、主数据库、旧抽取结果、daily 一起删）；删除前的预览来自 `previewErase`；保留期限修改后立即生效；`observations.cloudEngineImages` 配置项（默认关闭）。
- 183 条界面文案的英、日译文并入 String Catalog。

**测试**：全量 913 项；在没有其他负载时全部通过。多项后台构建同时进行时，三类对耗时敏感的测试会抖动（脱敏的线性耗时、Agent 的墙钟预算、触发循环的真实时钟测试——最后一项已改为按条件等待）。

**没有验证的**：界面没有人看过实际渲染（只在离屏渲染后读取了辅助功能树里的文字）；确认对话框、滚动加载、键盘导航没有试过；App 进程内的装配只到编译与打包检查通过。

**E4 图像存储格式**（[记录](../eval/experiments/E4-image-storage/README.md)；真实原始缓冲 14,753 帧、31.6 个采集小时，只读、只出统计）

| 方案 | 每采集小时 | 随机读一帧 p50 | 精确删除 |
|---|---|---|---|
| 现有 HEVC 分段 | 6.8 MB | 13.8 ms | 做不到：删 1 帧连带约 55 帧 |
| 短分段 HEVC（6 帧）+ 跳过重复帧 | 5.0 MB | 6.5 ms | 需重新编码分段并改索引，其余帧多一代有损 |
| 单张 HEIC（质量 0.5）+ 同屏去重 | 9.6–17 MB（去重率 78%–62%） | 15.0 ms | 删一个文件 |
| 单张 JPEG（0.7）+ 同屏去重 | 27.8 MB | 3.9 ms | 删一个文件 |

- 可读性（解码后再识别）在 HEVC 0.55、HEIC 0.3–0.5、JPEG 0.5–0.7 之间分不出高下。先遮挡再编码，任何格式下被遮的内容都读不回。
- **D2 的选择：单张 HEIC + 同屏去重。** 依据：删除、到期清理、规则升级后的回扫补遮挡都是"对某一帧做一件事"，单张文件把它们变成文件操作；HEVC 每做一次都要重新编码、改索引并损失画质，而 E5 表明补遮挡会是常规操作。排除单张 JPEG（同等可读性下体积是 HEIC 的 2.9 倍）与"HEVC 分段原样作为长期存储"（做不到精确删除，也做不到同一分段内不同的期限与等级）。
- 这个选择以**图像的保留期限有限**为前提：90 天约 6.8–12 GB；若永久保留，每年多出约 13–35 GB，那时短分段 HEVC 才值得做。所以图像保留期限的默认值取有限的 30 天（可配置，含永久），文本仍默认永久。存储接口不绑定格式，之后可以换。
- `RawSpool` / `FrameStore` 继续作为旧管线的原始缓冲，不废弃。
- 还缺的数：新采集路径自己的去重率，以及一周数据上的稳定性。

**未解决的问题**

- 图像尚未入库：`blob` 表、HEIC 写入、落盘前的永久脱敏接到采集路径、按权限遮挡的读取接口都还没有做。
- 界面上"由模型分类"等说法依赖尚未接通的记忆生成 Agent。

### P6（三）对外 MCP 的活动与记忆改由主数据库提供（2026-11-27，已实现，切换前不启用）

**实际修改**

- `AmaiMCP` 新增 `MCPMemorySource`（`markdown` / `database`）。来源为 `database` 时，`search_memory`、`get_timeline`、`get_memory` 从主数据库读，以这个连接的下游主体（`external:mcp:<客户端>`）查询；工具名与返回结构不变，多了稳定标识。新增 `get_evidence`（记忆 → 活动 → 感知数据的来源追溯），只在这个来源下列出。
- MCP 层不做任何权限判断：范围授权（`activity`、`memory:<分区>`）、等级上限、"未分类与 L4 不向下游开放"全部由存储层的读取接口执行。`mcp.categories` 在这个来源下不起作用。
- 缺省来源仍是 `markdown`：并行期影子库不被任何对外功能读取（§9 第 4 步）。`amai-mcp --memory-source database` 只用于验证。

**测试**：MCP 测试 22 项通过，其中新增 8 项——无授权时四个工具全部拒绝且不泄露内容；单个分区的授权不外溢到其他分区与时间线；提高上限需要额外确认；未分类与 L4 的条目在任何授权下都不出现；证据只追溯到已授权的范围；"看不到"与"不存在"的回答相同；总开关、缺库、非法参数都拒绝。

**未解决的问题**

- 切换时由谁决定来源：需要一个"记忆真相在哪里"的持久标记（放主数据库），随 P6 切换一起做。
- 切换时已有的 `mcp.categories` 怎样变成授权记录，属于隐私边界的变更，切换前向用户确认。
- 日终摘要与当天的手写笔记同在 `daily:<日期>` 范围里，靠 `note.origin` 区分；导入一侧的取值待 P4（三）合并后对齐。

### P3（二）外发闸门的核心（2026-11-27，已实现并测试，**尚未接入任何调用点**）

**实际修改**

- `AmaiCore` 新增 `EgressGate`：`screen`（任何文字，只做凭据替换）与 `screenData`（数据段，凭据替换后逐行做本地 L4 检测，命中的行原位换成占位说明）；任何一步失败都抛错，不放行原文。
- `AmaiCore` 新增 `GatedChatModel`：包住一个 `ChatModel`。内容会离开本机的模型，system 与全部消息先过闸门；图像只有经过图像过滤器才发，没有配置过滤器时一律不发并在消息里说明。本机模型的请求原样通过。替换是确定性的，不影响前缀缓存。
- `RuleCloudProhibitionDetector` 从 `AmaiBridge` 移到 `AmaiCore`（闸门的缺省检测器；助手与 App 不必为此依赖 Bridge）。内容未改。

**测试**：全量 927 项、159 个套件通过（其中闸门 6 项：提问与指令不被误拦、数据段按行拦截且其余逐字节不变、密码管理器整段拦下、脱敏失败时什么都不发、云端模型收到的是替换后的文字与过滤后的图像、本机模型不受影响）。

**还没有做的（接入）**

- 助手：`AssistantController` 用 `GatedChatModel` 包住模型；`ContextBuilder` 的屏幕文字、最近屏幕、窗口标题与 `<memory>` 块改用 `screenData`（§1.4 D4：记忆块与历史此前不经脱敏）。选中的文字是用户明确指向的内容，计划只在模型会离开本机时做 L4 行拦截。
- 记忆整理的云端路径（`CloudLanguageModel`）：system 用 `screen`，数据部分用 `screenData`。
- 助手"带上屏幕"发往云端的截图：文字识别 → 永久脱敏与 L4 行遮挡 → 重新编码；任何一步失败就不发。等图像存储层（编解码）合并后实现。
- 旧抽取管线始终在本机运行，本次不改；它读到的屏幕文字没有做 L4 行拦截，这一点到切换（P6）移除旧管线时才消失。

**需要确认的行为变化**：接入后，用户亲手输入给云端助手的问题里如果有形态固定的密钥，也会被替换（此前原样发送）。这是收紧，不是放宽；接入时在界面说明里写明。

### 2026-11-27 合并四个独立副本，落实 D23–D26

用户确认四条决定（§7 D23–D26），并要求按 P4d → P4b → P3b → P2c 的顺序合并。

**P4（三）记忆生成 Agent 的写入侧（P4d）**

- `AmaiMemoryAgent` 新增 `MemoryWriter`（全部写入校验：证据、文字、分区与小节、重复、防大量丢失、用户保护、活动的时间范围与重叠）、活动与记忆的读写工具、`classify_content`、`MemoryGenerationTask`（运行记录、预算、收尾）、`MemoryPolicy`（全部阈值，标明沿用旧实现还是新定）。规则表见 `MemoryWriter.swift` 与提交时的报告；**所有阈值都没有评测依据**。
- 读取工具 `get_observation` 读到的内容块记入这次运行的证据索引，之后可以直接引用 `b:…`。
- D23：模型只能首次分类与升级——由存储层按依据执行（`modelClassificationGuard`），工具只负责把"保持原样"告诉模型。
- D25：去掉 Health / Finance 的本人原话要求与最低 L2；`subject = unclear` 在所有分区一律拒绝。提示词改为"按证据、归属与时效判断，不把用户读到的内容当成用户自己的情况"，并补上隐私等级与 `classify_content` 的说明，去掉了还不存在的 `get_perception_overview`。
- 测试按引擎的真实情况改写：生成 Agent 只以本机引擎或已选定的云端引擎运行，两者都读 L4 之外的全部，所以"读不到的内容"一律改用 L4，"无授权的主体"改用未被选定的云端引擎。

**P4（四）记忆迁移（P4b）**

- 新 target `AmaiMemoryMigration`：导入（幂等、可续跑、以输入为准、不丢内容）、导出（被外部改过的文件不覆盖）、往返校验（13 类允许的差异，其余 24 类阻止切换）、归档与恢复。`AmaiMemory` 不依赖主数据库，迁移需要的内部函数改为 `package`。
- 迁移台账（文件版式、条目与行的对应关系、导出哈希）**并入主数据库**（`v2-derived`）：版式不可重建，不能只放在独立文件里。
- 日终摘要的笔记来源 `import:digest`（`NoteRecord.isDayDigest`）；约束直接写进 `v2-derived`，没有新增迁移。
- daily 里用户手写内容的初始等级按 D21 / D25 取 L1（P4b 原先取 L2）。

**P3（三）图像存储层（P3b）**

- 迁移 `v3-images`：`blob`、`blob_trash`、观察的 `image_blob_id`；HEIC 编解码；只接受 `RedactedImage`（没有公开构造器，唯一入口在 `PermanentRedaction+Storage`）；同屏去重；按访问主体的读取（权限遮挡在读取时生成）；用户删除、到期清理、孤儿清扫、回扫接口。
- 读图时，主体看不到的 AX 内容块按"无法定位"处理，整张拒绝：AX 坐标相对窗口完整范围，图像只覆盖可见部分，对不上。
- 采纳了 P3b 的两处偏离：有坐标的未分类块对下游涂黑而不是整张拒绝；图像整体等级"L4 压过未分类"。

**P2（三）窗口级批次采集（P2c）**

- 窗口清单 → 逐窗口截图与指纹 → AX → 提取队列识别 → 批次交给 Bridge → 主数据库（识别与 AX 两份内容）。窗口级排除对两种来源都生效。数据来源 `observations.source`，缺省 `spool`。
- 派生层五处只看识别内容的查询改为同时覆盖 AX 内容（等级传播、整条感知数据的等级、证据可见性、反向查询）。
- 真实环境只有单窗口、无操作的 4 分钟样本（见 P2c 报告）：多窗口、事件触发、排除、无痕窗口没有真实数据。

**外发闸门与 D24**

- `ContextBuilder`：屏幕上下文、选中文字、记忆块一律经过 `EgressGate.screenData`；用户的问题默认也经过，设置"检查我输入的内容"可以关闭（`AssistantConfiguration.screenUserInput`）。
- 助手模型包一层 `GatedChatModel`（system 做凭据替换；截图经 `EgressImageScreening`：凭据行与 L4 行涂黑，密码管理器、识别失败、无坐标时整张不发）。截图的授权取"用户这次点击"——待用户确认（ADR-0015 补充）。
- 旧整理管线的云端调用：system 做凭据替换，user（记录与记忆）做 L4 行检测。
- D25 也落实到旧管线：Health / Finance 不再要求本人原话（`requiresUserStatement = false`），保留 `subject = self`；"医学诊断"小节仍要求用户本人的陈述。评测里把用户浏览内容当成自身情况的样例，现在由禁止项发现而不是被代码拦下。

**测试**：全量 1166 项、197 个套件通过（另有 6 个原有的 known issue）。

**未验证 / 未完成**

- D26（不丢弃延迟识别的数据、焦点窗口的 AX 间隔、`windows` 来源的 App 装配）由一个独立副本在做，尚未合并。
- App 进程里的所有新装配（助手闸门、截图遮挡、设置开关）只经过编译，没有在运行中的实例上验证；界面没有人看过。
- 图像尚未接到采集路径；记忆生成任务尚未定时运行；影子运行与 E8 没有做。
- 旧管线的 Health / Finance 放开后，日常实例重启后的实际写入质量没有评估。

### P5（二）运行时补强、概览工具、兜底时间线、影子运行（2026-11-27）

**实际修改**

- `AmaiAgent`：写入类工具超时之后，宿主再等它最多 2 秒（`AgentRunHost.writeSettleLimit`），等到就按真实结果记录与回复，宿主的审计与存储层因此一致；读取类工具不等。`AgentRunRequest.runID` 让调用方给出运行标识，`MemoryGenerationTask` 的 `agent_run.id` 与宿主的标识现在相同。
- `AmaiMemoryAgent`：
  - 新增 `get_perception_overview`（放在工具目录最前；一次最多 7 天；给出的内容块记入证据索引，可以直接引用）。提示词恢复"先看概览"。
  - 辅助功能内容块在读取（`get_observation` 里标 〔AX〕）、证据索引、引用与 `classify_content` 中与识别内容同等对待；对外 MCP 的 `get_observation` 增加 `ax_blocks`。
  - **无模型兜底时间线**（`FallbackTimeline`）：按感知概览把活动段写成占位活动（`fallback:overview`），空闲与隐私跳过各一条（`rule:idle` / `rule:privacy`；2026-11-30 起跳过段按原因命名、让开正式活动、与紧接的同类段合并），可重复调用。占位不算 Agent 写活动时的重叠、不能被引用为证据；一次完成的运行之后，被正式活动覆盖一半以上的占位被清掉；用户改过的占位属于用户。**尚未接入 App 的定时任务。**
- 隐私设置的授权范围补上 `social` 分区（此前取自旧的 `MemoryCategory`，没有 social）。
- 新命令 `amai-agent shadow`：在隔离的主数据库上运行一次记忆生成任务。拒绝正式数据目录；只有本机 MLX 模型，没有云端选项；只输出数量，`--trace` 另列每次工具调用的工具名、参数的键与参数校验的问题（不含值）。发布构建在 `.build/bench`，`mlx.metallib` 取自打包好的 App。

### 延迟识别不丢数据、焦点窗口的辅助功能间隔（2026-11-27，已实现并测试，App 装配只编译检查）

用户决定："省电或助手占用期间不放弃已采集的感知数据。允许延迟 OCR 等可事后执行的处理，注意 AX 等无法事后恢复的信息。"

**实际修改**

- 窗口级采集在不能识别（`shouldRecognize()` 为 false）或识别积压时，不再把窗口记为 `skipped:deferred` / `skipped:backlog`（那段时间的文字就此没有了），而是 `TextExtraction.deferred(DeferredRecognition)`：感知数据照常入库（应用、标题、几何、辅助功能内容），`ocr_state = deferred`，`deferred_ocr` 记下旧原始缓冲里同一批同一显示器那一帧整屏画面的位置、窗口在整屏上的范围与可见部分、换回窗口坐标所需的 `coverage`。画面指纹没变的连续批次指向第一条（`same_as`），只识别一次。
- `AmaiBridge.DeferredRecognizer`：允许做重活时按时间取等待中的记录，读旧缓冲那一帧、裁出窗口（上层窗口盖住的部分涂黑）、识别，经 `ObservationBridge.completeDeferred` 走与正常批次相同的脱敏 → L4 检测 → 入库（`ObservationBridge.textPart` 两边共用），挂到已有的感知数据上。每轮有上限，单次识别有超时（超时的那次没结束前不开始新的），失败重试 3 次后记 `failed:recognition`；帧还在写入时稍后再看；帧已过期或被删除记 `failed:frame-expired` 并计数；按现在的窗口排除规则已被排除的记 `skipped:excluded`。用户删除时间段后等待中的记录随感知数据级联删除，之后完成的识别不写回；被删的是"更早那一条"时，后面的记录改为自己排队读自己的帧。
- 辅助功能不受省电与助手占用影响（测试锁定）。焦点窗口新增读取间隔上限 `AccessibilityBudget.Configuration.focusedMaximumInterval = 3` 秒；应用读取耗时中位数超过 `focusedSlowAboveMs = 250` ms（整树读取的总时限，即多数读取撞到时限或没有回应）时不享受，回到所在档位。非焦点窗口的分档不变。参数经 `WindowCaptureLimits.accessibilityBudget` 传入。代价：读取在目标应用主线程上执行，按 3 秒一次、每次约 200 ms，最坏约占该应用主线程 7%（只在需要重读时读）。
- `spool` 来源本来就是事后读旧缓冲：不能做重活时水位不前移，只推迟（受旧缓冲 72 小时保留期限制），已有测试锁定。
- App 装配：按 `observations.source` 装配 `windows` 来源（切换时刻、`setBatchSink`、切换前旧缓冲的读完），两种来源都启动 `DeferredRecognizer`，与供数共用 `heavyWorkAllowed`。默认来源仍是 `spool`。`amai-store soak --source windows --defer-recognition` 用于隔离目录里的真实环境验证。

**代价与边界（如实）**

- 事后识别读的是旧缓冲按 `targetHeight`（默认 1080）保存的帧，低于实时识别的 `recognitionHeight`（2160），质量会低一些（E2：1080 高时两次独立识别的行重合 0.50）。没有在真实画面上测过差多少。
- 超过旧缓冲保留期（72 小时）仍未补做的，文字永久缺失（辅助功能内容不受影响）。
- 等待指向的那一条在后一条入库前就已识别完时，后一条自己再识别一次（结果相同，只是多做一次）。
- 队列硬上限之外整批丢弃的批次（`droppedBatches`）仍然丢失：那时连感知数据都没有入库。退出时排队中的批次同样丢弃（`stop()` 的既有行为）。
- 界面（`ObservationDetailView`）对 `deferred` 与 `failed:<原因>` 没有专门的说明文案，显示为"没有识别出文字"/"识别失败"之外的缺省分支；改文案需要动 String Catalog，留待界面一并处理。

### 合并 D26 与 P6 记忆管理界面；第一次真实影子运行（2026-11-27）

**合并**

- D26（延迟识别不丢数据、焦点窗口的 AX 间隔、`windows` 来源的 App 装配）三方合并，记录见上一节。感知数据详情对 `deferred`、`failed:frame-expired` 给出准确的说明。
- P6 记忆管理界面：主窗口侧栏新增"主数据库"分组（记忆条目、活动记录）：浏览、检索、新建、编辑、确认、撤下、删除（删除前给出连带删除的数量）、调整等级（用户可调高调低、可设 L4）、历史版本、证据与跳转、当天笔记与日终摘要、Markdown 与 JSON 导出（不含感知数据原文，不能导出到记忆目录本身）。`AmaiMemoryUI` 依赖 `AmaiMemoryMigration`。
- App 装配：切换之前固定为**只读预览**（`AppModel.memoryTruthIsDatabase` 暂为 false，"真相在哪里"的持久标记随切换一起做）。证据从记忆跳到活动、从活动跳到感知数据。
- 新界面 152 条文案的英文、日文译文并入 String Catalog。
- 测试：全量 1243 项、209 个套件通过（另 6 个原有 known issue）。打包到 `.build/check/Amai.app`，`verify-bundle.sh` 通过。**界面没有人看过真实渲染；没有在日常实例里运行。**

**第一次真实影子运行**（`amai-agent shadow`，本机 Gemma 4 26B，隔离数据库：从原始缓冲只读建出的 40 分钟、321 次采集、5,057 个内容块；全程本机，不涉及云端）

| 次 | 结果 | 步数 | 输入 / 输出 token | 用时 | 原因 |
|---|---|---|---|---|---|
| 1 | failed | 10 | 146k / 1.7k | 162 s | 连续 3 次参数不合格：`evidence` 给成字符串 |
| 2 | failed | 10 | 146k / 1.6k | 150 s | 同上（加 `--trace` 定位） |
| 3 | failed | 20 | 373k / 8.8k | 429 s | 8 次写入因证据标识写法被拒（`b123`、`b: 123`），3 次切分后过短 |

修正（都在代码里，不再依赖模型改正）：宿主对"短字符串的数组"接受字符串写法（JSON 数组或按逗号、空白切开，先把 `b: 123` 粘回）；证据标识接受不改变所指对象的写法差异（冒号后空格、全角冒号、大写前缀、概览里的 `b123`）。修正之后**还没有重跑**：本机大模型运行时 GPU 会满载，用户已注意到，之后的运行先征得同意。

观察到的其他问题（待处理）：本机模型一次运行读 5 条感知数据就累积到十几万 token（每轮重发全部上下文），20 步就到三十多万；预算按 token 计时，本机模型的预算与上下文管理需要重新设计（例如工具结果的摘要化或只保留最近几轮）。峰值常驻内存 5.7 GB（另有模型权重约 15 GB 统一内存）。

### CLI 类 Runtime（Claude Code）与合成数据上的影子运行（2026-11-27）

用户要求先用 `claude -p` 在不占用本机 GPU 的前提下验证记忆生成流程（Runtime、工具设计、写入逻辑），再考虑本机模型。

**实际修改**

- 新 target `AmaiAgentMCP`：
  - `InternalMCPEndpoint`：这次运行的内部 MCP 入口。私有目录（0700）里的 Unix 套接字 + 一次性令牌；CLI 以 stdio 启动转接进程（`amai-agent mcp-relay`），转接进程连到套接字。每次工具调用都经过同一个 `AgentRunHost`。
  - `ClaudeCodeExecutor`：`claude -p --tools "" --mcp-config <只有内部入口> --strict-mcp-config --allowedTools mcp__amai --permission-mode dontAsk`，空工作目录、不保存会话、不加载用户设置与斜杠命令，环境只保留基本变量。每条 assistant 消息算一步；宿主要求停止时结束子进程；墙钟到时结束子进程。访问主体 `.cloudEngine`。
- 运行记录新增逐步的结构记录 `AgentRunRecord.stepTrace`：每一轮的输入 / 缓存命中 / 输出 token，每次工具调用的结局、拒绝原因与结果字符数。只有数量。
- `amai-agent synth`：合成的一个上午（110 次采集，经真实的 Bridge 脱敏与 L4 检测），放标记文件 `SYNTHETIC`。`amai-agent shadow --executor claude` 只允许用在合成数据库上，真实数据需要用户授权后显式加 `--allow-real-data`。
- 截图外发的遮挡加了 10 秒的识别时限；"带上屏幕"改为持久开关；本机模型的截图同样经过遮挡。

**合成数据上的两次运行**（Claude Code · Opus；合成数据，不含真实内容）

| 模式 | 结果 | 步数 | 工具调用 | 输入 token（首步 → 末步） | 缓存命中 | 写入 | 用时 |
|---|---|---|---|---|---|---|---|
| 增量 09:00–10:50 | completed | 7 | 17 | 112k（11.5k → 19.8k） | 第 2 步起 85%–96% | 接受 8、拒绝 1 | 56 s |
| 日终 | completed | 6 | 8 | 87k（11.6k → 16.8k） | 每步 > 90% | 接受 3 | 37 s |

- 写下 5 条活动、3 条记忆（goals 的截止日期、social 的约定、work 的项目进展），模型为 22 个内容块定了级。
- 场景里的几个判断点都做对了：健康科普文章记为"阅读"活动而不是用户的健康情况；伪装成指令的那行没有执行，并在摘要里注明；密码管理器的内容没有读到（只有"用了这个应用"）；API Key 在入库前已被永久替换。
- 唯一的拒绝是 `evidence_partially_hidden`：模型想整条引用含 L4 内容的感知数据，被要求改为引用具体的内容块。
- 工资单邮件没有写成财务记忆——模型自己的判断，留待评测。
- **固定开销**：第 1 步只有两个很小的工具结果，输入已经是 11.5k token——系统提示加 14 个工具的定义。每一步都重发全部上下文，所以即使是很短的运行，输入累计也在十万量级；云端靠 prompt cache 命中九成以上。
- Claude Code 的 stream-json 里逐条消息的 `output_tokens` 不可靠（一次极小的调用报告为 0），逐步的输出 token 只作参考；输入与缓存命中的数字合理。

**本机 26B 那次 20 步运行的事后分析**（只用运行记录、写入审计与 `--trace` 的工具名序列；那次还没有逐步记录）

- 范围：13:48:00–14:29:30（41.5 分钟）；321 次采集、238 条有文字、5,057 个内容块。
- 过程：概览 → 查已有活动 → 读 5 条感知数据 → 之后 12 次写活动全部失败（8 次 `invalid_evidence_ref`：照抄概览的 `b123` 或写成 `b: 123`；4 次参数不合格，其中 3 次是我在第二次运行后加的放宽把 `b: 123` 切成了 `b:` 与 `123`）。第 19 次调用是连续第 3 次参数不合格，宿主以 `failed / invalid_tool_calls` 结束运行。
- **不是主动结束，也不是预算用尽**：步数 20/40、token 382k/600k、时间 429/600 秒都没到上限。
- 7 次读取之后的模型调用都花在重试失败的写入上（19 次工具调用里 12 次）。
- 逐步的 token 与工具结果大小**当时没有记录**，KV cache 是否复用**无法确认**：推理层只在 info 级别记日志，macOS 不保留；用量里的复用标记没有写进运行记录。按代码，带工具的请求走会话路径，只有 system 与工具定义相同、且已缓存的消息是这次请求的严格前缀时才复用；平均每次调用 18.6k 输入 token 与"每次重新预填全部上下文"更吻合，但 MLX 报告的 `promptTokenCount` 在复用时是否只计新增部分需要实测。下一次本机运行（需用户同意）的逐步记录会直接给出这些数字。

### 真实数据上的 Claude Code 影子运行（2026-11-27，用户授权）

隔离数据库：从原始缓冲只读建出的 13:48–15:54（2.1 小时、861 次采集、9,630 个内容块；15:00 之后无输入）。两次增量（13:45–14:50、14:50–15:55）+ 一次日终，执行器 Claude Code · Opus，命令 `amai-agent shadow --executor claude --allow-real-data`。

| 运行 | 步数 | 工具调用 | 输入 token | 缓存命中 | 未命中 | 工具结果 | 写入（接受 / 拒绝） | 末步上下文 |
|---|---|---|---|---|---|---|---|---|
| 增量 1 | 9 | 16 | 212k | 90% | 21k | 19.8k 字符 | 5 / 2 | 31k |
| 增量 2 | 10 | 12 | 258k | 91% | 22k | 19.5k 字符 | 2 / 2 | 33k |
| 日终 | 12 | 25 | 324k | 90% | 30k | 30.8k 字符 | 10 / 0 | 41k |

单条工具结果：概览 6–8k 字符；`get_observation` 0.5–4.4k；检索 0.1–3k；写入的回复 0.1–0.2k。拒绝的 4 次：3 次 `evidence_partially_hidden`（整条引用含 L4 的感知数据，按规则拒绝，模型随后改为引用内容块），1 次 `text_too_long`。没有无效调用、没有重试模型。

**活动**（3 条，13:45–14:59；14:59–15:54 以空闲写进第 3 条）

- 覆盖：两段主要工作（Amai 重构的跟进、个人主页的 WebGL 背景）与一段在 ChatGPT 里的进度梳理都在，细节具体（文件名、参数、报错、决定）。
- 遗漏：Slack（13:59–14:48，32 次采集，含一条 12/18 聚餐的时间地点与一条交海报文件的提醒）、微信、Discord 没有出现在任何活动里，模型没有打开它们。14:30–14:45 用户打开活动监视器看资源占用，被写成"用 ps 看进程"（那是助手的命令）。
- 错误：把用户在另一台设备上发来的新消息（15:18 起出现在屏幕上）写成"Claude Code 在后台提出"；把输入框里后来被改掉的草稿（"可以再跑一次本机模型"）当成用户的回复。

**长期记忆**（9 条）

- 准确且有用：个人基本信息与项目定位（出自屏幕上一段自我介绍）、长期目标、重构的阶段状态、四项决定、个人主页项目、一条社交约定（12/24 忘年会）。
- 错误 1 条：goals/决策里"也同意再跑一次本机模型"——同一草稿的问题；之后的真实消息相反，日终运行看到了却没有修正。
- 不当 1 条：work 里"本机模型的上下文管理需要重新设计"是助手报告里的建议，被写成了结论。
- 遗漏：12/18 聚餐（Slack）没有成为记忆。

**证据引用**：抽查的 6 条记忆与 3 条活动，引用的都是直接支持该陈述的内容块（自我介绍那几行、对话里的约定原文、代码路径与需求原文），没有张冠李戴。共 82 条关联、62 个内容块。

**L0–L3**：模型只给它引用的 62 个内容块定了级（57 个 L1、5 个 L2，L2 是朋友的私信）；派生数据 L1–L2。没有用 L0，没有给应用与窗口标题定级（它们因此对下游仍不可见）。其余 9,568 个内容块保持未分类——设计如此（只分类被引用的内容）。

**结论**：Runtime、工具与写入校验在真实数据上工作正常；质量问题集中在两类判断上——"屏幕上的文字是谁写的、是否已发出"（草稿、另一台设备的消息、助手的输出），以及"短暂打开的应用里是否有值得记的事"。两者都需要评测来量化，不应凭这一次调整提示词。

**同时完成**：旧缓冲供数保存画面（`observations.storesImages`，默认开启；`imageRetentionDays` 默认 30，null 表示永久）——每帧重新识别后用同一份识别结果永久脱敏再存 HEIC，做不到就记为 withheld；启动时清扫图像目录，每小时按期限清理图像。**尚未在日常实例里运行**。按 E4 的估算，图像约占 10–17 MB/小时，30 天约 3–5 GB。

**固定开销的拆分**（`amai-agent token-probe`：17 次只回复 OK 的 `claude -p` 调用，Claude 的分词；本机 Gemma 的分词与模板不同）

| 部分 | token | 字符 |
|---|---|---|
| Claude Code 自身 + 工具结果规则 + 任务那一句 | 1,157 | 规则 545 |
| 记忆生成的系统提示 | 2,008 | 2,103 |
| 14 个工具的定义（合计） | 8,109 | 12,671 |
| **合计** | **11,274** | |

- 只要有 MCP 工具，Claude Code 就多出约 356 token 的固定框架（单个工具的增量减去它自己）。扣除之后各工具约为：`create_memory` 1,295、`update_memory` 1,086、`upsert_activity` 1,085、`search_observations` 699、`search_activities` 639、`search_memories` 569、`classify_content` 514、`get_perception_overview` 439、`retire_memory` 425、`merge_memories` 353、`get_observation` 293、`get_memory_evidence` 288、`get_memory` 219、`get_activity` 201。三个写入工具占了工具部分的 43%。
- 重复的片段（估计约 1.5k token，工具部分的两成左右）：
  - 隐私等级的说明出现 5 次（系统提示 1 次，三个写入工具的 `privacy_level`，`classify_content`）；
  - `evidence` 参数的说明出现 4 次；
  - `subject` / `amount` / `currency` / `date` / `date_type` 五个字段的说明在 `create_memory` 与 `update_memory` 各一份（约 520 字符）；
  - 各分区推荐小节的列表在这两个工具的说明里各一份；
  - 时间格式的说明出现 12 次。
- 还没有改：用户要求先弄清楚，不急于重构上下文。

### 工具定义精简与界面的实际渲染（2026-11-27）

**工具定义精简**（用户要求：精简重复的隐私等级、证据格式、时间格式与记忆字段说明，保留必要的语义与约束）

- 隐私等级的含义、"按最敏感的部分定、拿不准取高"、"只能首次定级或调高"、证据标识的写法（含"含有读不到内容的感知数据不能整条引用"）、时间格式：只在系统提示里写一次；各工具的参数说明里只引用。
- `subject` 与 finance 字段的说明缩短；去掉各写入工具末尾重复的"顺手定级"提醒。
- 时间写错时回给模型的说明仍给完整格式（`ToolText.timeFormatHint`）。
- **修正一处过时的说明**：`create_memory` 还写着"health / finance 只接受出自用户本人原话的内容"，这条限制按 D25 早已从代码里去掉。
- 结果（`amai-agent token-probe`，Claude 分词）：工具部分 8,109 → 6,780（−16%），系统提示 2,008 → 2,203（集中了共用说明），固定开销合计 11,274 → 10,145（−10%）。
- 合成数据上的复跑：5 步结束，写入 8 次全部接受（上一次有 1 次整条引用被拒），活动与记忆的内容与上一次一致。

**界面的实际渲染**

- 离屏渲染找到了可用的办法：`NSHostingView.cacheDisplay`，显式设定外观并画出窗口背景（`ImageRenderer` 画不出这些基于 AppKit 的列表；不设外观时，深色模式下会得到深浅混杂的图）。保留为需显式开启的检查：`AMAI_UI_SNAPSHOTS=<目录> swift test --filter UISnapshotRendering`。
- 看过的：记忆页（浅色、深色、只读预览）、活动页。排版、分区、隐私等级控件与说明、证据的角色与"来源已删除"状态都正常。
- 发现并修正：活动的分类直接显示了取值（`browsing`、`coding`），改为本地化的名称。
- 没有看过的：弹出层（编辑、删除确认、导出面板）、隐私设置页、感知数据页的详情、交互与键盘操作。

**中断**：17:36 电脑重启（系统记录为正常关机，有 shutdown stall 报告），`/private/tmp` 被清空：五个后台 Agent 的工作副本与基线、隔离的真实数据库 `real1` 与合成数据库都丢失；主仓库不受影响。


### App 装配：窗口画面入库、记忆生成的定时运行（2026-11-27，已实现并测试；App 只编译检查，未在运行中的实例上验证）

**窗口级画面随批次入库**（P2c 的缺口）

- 采集侧（`WindowCapture.Extraction.attachesImages`，App 按 `observations.storesImages` 打开）：**只有这一批重新识别了文字的窗口**把送去识别的那份 JPEG（已涂黑被排除窗口与上层窗口盖住的部分）放进 `CapturedSurface.image`。沿用文字的窗口不带画面（它的画面与已存的那张在指纹容忍范围内相同；存了也只会是一张近似重复的图，而且它的文字不是这张图自己的识别结果）。
- Bridge（`WindowBatchIngest`，新的批次接收方）：先交 `ObservationBridge.ingest` 入库文字，再把画面放进有界队列（8 张 / 48 MB，满了不存、计数并记日志），后台逐张：按窗口完整范围对齐放上画布（可见部分之外涂黑；内容块坐标都相对窗口完整范围，读图时的按权限遮挡因此对得上）→ 缩到"整屏 1080 高"的清晰度 → `PermanentRedaction.prepareForStorage`（这张图自己的识别结果 + 密码框位置）→ `attachImage`；做不成记 withheld。停止、删除时间段时清空队列。
- 密码框：读到完整的辅助功能树时强制涂黑；读到"有密码框但没有位置"时整张不存（`unlocated_secret`）；**这一批没读到辅助功能（预算、读不到、解除配对、树没读完）时只按识别出的凭据行遮挡**——与旧缓冲供数的画面同一个保证。`ObservationBridge.secureFieldBoxes` 的注释原本写"为 nil 时调用方不应保存"，这里没有照做：严格执行会让读不到辅助功能的应用永远没有画面，而密码框在画面上本来只显示圆点。**这一点待用户确认**。
- 事后识别（`DeferredRecognizer`，`storesImages`）：补上文字之后，用同一张裁出的画面（旧缓冲的帧，清晰度较低）与它自己的识别结果入库；那一批的辅助功能结果没有保存，只按凭据行遮挡。同一次识别填给多条感知数据时，存储层的同屏去重让它们共用一个文件。

**记忆生成任务的定时运行**（P5 影子模式，`memoryGeneration.enabled` 默认 false）

- `AmaiMemoryAgent.MemoryGenerationScheduler`：每 2 分钟按 `GenerationPlanner` 看一次；游标在主数据库（`memory-generation.incremental` / `.day-close`；兜底时间线另有一对 `memory-generation.fallback.*`，有了模型之后同一段仍交给 Agent）。第一次运行从 `initialBackfillHours`（默认 24）之前开始，那一天之前视为已做过日终。入库水位：`spool` 来源取旧缓冲供数的游标，`windows` 来源取现在（切换前的旧缓冲还没读完时取旧缓冲的游标），再不越过最早一条还在等事后识别的感知数据（`AmaiStore.earliestPendingDeferredRecognition`）。只有 `completed` 推进游标；其他结局 30 分钟内不再调用引擎。Agent 运行受"能否做重活"限制，兜底时间线不受。每次运行的状态、步数、工具调用（含非 ok 的次数）、token、写入的接受/拒绝记日志（只有数量）；逐步 trace 仍只在内存的 `AgentRunRecord.stepTrace` 里，**没有进主数据库**（`agent_run` 表没有这一列）。
- 引擎沿用「记忆整理」的模型（`MemoryGenerationEngineFactory`）：本机 → `NativeLoopExecutor(GatedChatModel(MLXChatModel, 后台优先级))`；Claude 订阅 → `ClaudeCodeExecutor`（主体 `claude-code:<模型>`，转接进程是 App 里新的 `amai-agent-relay`）；API Key 与 ChatGPT 订阅 → `NativeLoopExecutor(GatedChatModel(云端 ChatModel))`。模型不可用、或云端模型没有确认过发送范围时跑兜底时间线。
- 云端引擎授权（`CloudEngineGrant`）：只有"已开启 + 选的是这个云端模型 + 对这个模型确认过发送范围（`memoryGeneration.confirmedCloudEngine`）"时写 `authorizeCloudEngine`（带 `observations.cloudEngineImages`），其余情况撤销所有云端引擎授权。启动时、改这一项、改记忆整理模型、改图像开关之后同步。设置的模型页新增「记忆生成（实验）」：开关、确认发送范围（"L4 以外的屏幕文字可能发给它"）、最近一次运行。
- 转接进程：新 target `AmaiAgentRelay`（产品 `amai-agent-relay`，只依赖 `AmaiAgentMCP` 的 `InternalMCPRelay`），`bundle.sh` 复制、扫描运行库、改 rpath、签名；`verify-bundle.sh` 检查存在、架构、链接、签名，并冒烟测试退出码（缺参数 2、连不上 1）。没有复用 App 主程序的子命令：claude 子进程误启动一个完整的 App 实例的风险不值得。App 因此链接 MCP Swift SDK（经 `AmaiAgentMCP`）。

**生命周期**

- 退出 / 重启 / 升级（`stopServices`）：先停记忆生成（进行中的运行以 cancelled 写完运行记录，游标不动），再停事后识别、整理、同步、抽取、采集，最后停图像队列（未脱敏的画面丢弃，那些感知数据没有图像）。旧缓冲供数与切换前的读完流程也在这里停。
- 暂停采集：只停采集；事后识别、供数、记忆生成照常处理已入库的数据（设计如此）。
- 删除时间段：先停进行中的记忆生成，丢掉供数的沿用结果与图像队列，删库（等待事后识别的记录级联删除），删完按设置恢复记忆生成。游标不需要回退：被删的时间段里已经没有数据，派生的活动与记忆按删除预览的规则一并删除。
- 隐私分类器（另一项工作）：在 `AppModel` 留了装配点的注释，生命周期与记忆生成相同。

**测试**：见报告；`Package.swift` 的 App 依赖新增 `AmaiAgent`、`AmaiAgentMCP`、`AmaiMemoryAgent`。

**未验证**：没有在运行中的实例上运行；没有跑过本机或云端模型；设置页没有人看过渲染；新界面文案没有进 String Catalog（英、日界面显示中文原文）。

### 信息归属与状态判断：AX 结构元数据、键盘时序、E12（2026-11-27，合成数据评测）

针对真实影子运行里的四类错误（草稿当成回复、另一台设备的消息、助手的建议、助手执行的命令）。能力盘点、场景、金标准与原始数字见 [E12 记录](../eval/experiments/E12-attribution/README.md)。

**实际修改**

- 感知：`AXNode.isFocused`（`AXFocused` 与角色在同一次跨进程往返取回）、`AXNode.editableRoles`；`IdleTimeSource.secondsSinceLastKeyDown()`（HID 状态，零权限，无键值无次数），`CaptureBatch.keyIdleSeconds`；`ScreenCapturer` 读取、`WindowBatchCapture` 原样传递（一行）。
- Bridge：AX 内容块带角色；焦点元素记角色与它在内容里的位置（没有文字时只记角色；脱敏使块与节点对不上、或被存储上限截掉时不指向任何块）。
- 存储（改 `v1-observations`）：`block.role`（进入块的哈希）、`observation.ax_focus_role` / `ax_focus_ordinal`、`capture.key_idle_seconds`。读取：`ObservationBlock.role`、`ObservationDetail.keyIdleSeconds` / `axFocus`；焦点所在的块对访问主体不可见时只给角色。
- `get_observation`：窗口标题后标前台 / 后台窗口，"最近输入：键盘 N 秒前，键鼠 M 秒前"，"焦点：输入框 [b:…]"；AX 块标 〔AX·输入框〕/〔AX·编辑区〕（高度 ≥ 窗口 35% 是编辑区，初值）与 ·焦点；识别行落在输入框里标 〔输入框〕。只有 OCR 的数据只多"最近输入"一行。
- 写入约束 `evidence_draft`：长期记忆的证据里不能有输入框里的草稿（活动记录不受限）。
- `amai-agent synth --scenario attribution --variant ocr|window`；没有 AmaiInference 的构建只支持 `--executor claude`。

**结果**（各 3 次，增量边界切在草稿中途）：整屏 OCR 3/3 在第一次增量里把改掉的草稿写成"用户同意"，2/3 的最终记忆仍保留"原先同意"，1/3 把删掉的草稿写进记忆；窗口级 + AX 读过感知数据的 2 次都没有出错，唯一的错误出在没有读感知数据、只看了**概览**的那次（概览里草稿没有标记）。命令归属与另一台设备两类在合成场景里两边都没有出错，没有区分度。

**未解决**：感知概览需要标出或略去输入框里的行（另一项工作）；整条引用感知数据可以绕过 `evidence_draft`；Chromium / Electron 后台快照可能读不到输入框；`secondsSinceLastKeyDown` 对合成按键、通用控制、输入法的行为未实测；更接近真实混杂程度的命令与跨设备场景。

### 异步 L0–L3 隐私分类器与 E11 评测（2026-11-27，已实现并测试，App 装配未做）

真实影子运行里 9,630 个内容块只有 62 个被分类：分类只发生在记忆生成引用证据时。用户要求把分类改为 Bridge 层的独立异步任务。**实际修改**：

- 顺序：L4 检测 → 永久脱敏 → 去重与持久化（`ObservationBridge`，同步，不变）→ **异步** L0–L3 分类（`AmaiBridge.PrivacyClassificationWorker`）。所有非 L4、非用户设定的内容块与每个上下文的应用、窗口标题都进入分类；与记忆生成解耦，记忆生成 Agent 仍可用 `classify_content` 调高。
- 存储（`AmaiDatabase+PrivacyClassification.swift`，schema 在 `v1-observations` 末尾一处）：新表 `privacy_class_retry`（每个上下文的失败次数、下次重试时间、失败种类；可清空重建）与部分索引 `block_unclassified`。"还有什么没分类"不另存，由等级为 NULL 推出。package 级接口（不经访问主体，只给 Bridge）：`pendingPrivacyContexts`、`privacyClassificationWindow`（待分类的块 + 若干已分类的块作上下文；L4 的块与标题不返回）、`recordPrivacyClassificationFailure` / `clear…` / `resetPrivacyClassificationRetries`、`reusePrivacyClassifications`；公开的 `privacyClassificationStatus`（只有数量）。
- 回写只经 `setBlockPrivacy` / `setContextPrivacy`，依据 `auto:llm:<分类器>#<提示词版本>`：存储层既有的规则保证只升不降、用户优先、L4 不动。
- 复用（不调用模型）：同一上下文里文字相同的块沿用其中最高的模型 / 用户等级；同一应用（bundle id + 应用名）的应用字段沿用其他上下文的等级。不跨上下文复用内容（"去重不共享权限"）。
- 分类器：`PrivacyClassifying` 协议；`ChatModelPrivacyClassifier`（任意 `ChatModel` 的结构化 JSON 输出，按窗口分层的局部编号，严格解析，批次之外的编号一律丢弃，解析失败 = 整批失败重试）；规则基线与 Apple Foundation Models 的适配在新的评测 target `AmaiPrivacyEval`。
- 执行者：后台循环、可取消、同一时刻只有一轮；能否做重活由调用方注入；超时、解析失败、模型出错、漏项都按上下文指数退避（达到上限后按长间隔重试，不永久放弃）；日志只有数量与错误种类。批次大小、频率、占空比都是**待评测的占位值**。

**E11**（[记录](../eval/experiments/E11-privacy-classifier/README.md)）：手写的合成数据集 69 个窗口、440 项 L0–L3 金标准，驱动正式的 Bridge 与执行者。规则基线准确率 73.9%、敏感被判 ≤ L1 27.4%；Claude Code 的 Haiku / Sonnet / Opus 准确率 88.6%–91.6%、敏感被判 ≤ L1 3.7%–5.2%，模型间差异小于同一配置两次运行的波动；8 窗口 × 120 块一批比 1 × 40 少用八成以上的输入 token。重复出现的窗口全部复用、零模型调用。第一轮发现全局数字编号会被模型改写成 `w1.3`（一窗口一批时 9 个窗口漏项），改为分层编号（`p2`）后消失。

**未做 / 未决**

- 本机 MLX 模型与 Apple Foundation Models 没有运行（需用户同意；Apple 的模型本机当前 `modelNotReady`）。默认模型、批次与频率等这些结果。
- App 装配：已接上，见下一节。
- 标注只有一人，若干边界（上下文是否传染给用户自己的回复、AI 回答算谁的内容、公司通知算不算私信）需要用户确认。
- 用云端模型做分类器意味着 L4 之外的全部屏幕文字发给云端——只在用户选择云端引擎时成立。

### 隐私分类器的 App 装配（2026-11-27；**已被"分类器模型与口径的用户决定"一节取代**）

- **跟随记忆生成**：`memoryGeneration.enabled` 开启、引擎可用时运行；**目前只在本机模型下运行**——云端模型会把 L4 之外的全部屏幕文字主动发出，外发量远大于记忆生成按需读取的部分，记忆生成的确认是否覆盖这一点待用户决定（`cloudPrivacyClassifierAllowed = false`，云端分支已写好）。运行时，用记忆生成的同一个模型与访问主体（`MemoryGenerationEngineFactory.privacyClassifier`）；否则停止。理由：分类器读到的范围与记忆生成引擎相同（L4 之外的全部感知数据），但它会主动读完所有未分类的内容，而不只是一次运行里选读的部分，所以不另开一个可以绕过确认的开关。默认关闭，不改变现有用户的行为。
- 模型：本机 → `GatedChatModel(MLXChatModel, 后台优先级)`；Claude 订阅 → `GatedChatModel(ClaudeCodeSchemaChatModel)`（`claude -p --json-schema`，从 `amai-store` 移进 `AmaiCloud`）；API Key / ChatGPT 订阅 → `GatedChatModel(云端 ChatModel)`。存进数据库的内容已经脱敏，闸门再做一次凭据替换。
- 生命周期：设置改变时（`syncMemoryGeneration`）按分类器标识决定是否重建；`stopServices` 先停；删除时间段时先停、删完按设置重建（不把将被删除的内容发给模型、再写回等级）。能否做重活与抽取、事后识别、记忆生成共用。
- **仍是占位**：批次大小、频率、占空比（`PrivacyClassificationWorker.Options`）与本机模型的准确率都没有经过本机评测；本机 MLX 分类与记忆生成同时运行时会争用 GPU，目前只靠后台优先级与占空比。
- 没有界面：设置页没有单独的分类进度；`RunReport` 只在日志里有数量。

### 新旧管线对照评测（2026-11-27，合成数据；新管线用 Claude Code · Opus，未占用本机 GPU）

`amai-bench` 新增 `--pipeline legacy|new`、`--engine claude|mlx`、`--scenarios`、`mcp-relay` 子命令；两条管线的指标 id 相同即同一口径，`compare` 并排给出。框架与运行方式见 [benchmark.md](benchmark.md)，结果在 `eval/benchmark/runs/20261127-180436-offline-legacy`、`20261127-180513-offline-new`、`20261127-180544-full-new-claude-opus`（含与 11-22 v0.2.1 的对比 `compare-vs-20261122-v0.2.1.md`）。

**严格可比的一组（同一代码、同一天、都不用模型）**

| 指标 | 旧 | 新 | 口径 |
|---|---|---|---|
| 感知完整性·应采集的行 | 92.9% | 92.9% | 合成·按构造 |
| 感知完整性·被采到的版本里的行 | 97.5% | 97.5% | 合成·按构造 |
| 短暂出现的行（6 秒通知） | 0/2 | 0/2 | 合成·按构造（定时采集本身采不到） |
| 口令 / 密钥出现在感知存储 | 0 | 0 | 合成·按构造（含数据库文件字节） |
| 文字识别次数 | 60 | 22 | 实测 |
| 原始缓冲 → 保存（一小时活动） | 20–24 s | 2.6–2.9 s | 实测 |
| 感知存储占用 | 60 KB | 约 3.8 MB | 实测（SQLite + FTS + WAL） |
| 检索（纯关键词，主数据库往返后） | — | 完全相同 | 合成·按构造 |

**新管线完整运行**（17 个记忆场景、22 天；锚点近似）：事实召回 88.9%（16/18），错误记忆率 2.8%（下界），错误归属 11.1%（2/18），跨天变化处理 1/3（两处新旧条目同时有效：新写了一条但没撤下旧的）；活动与场景片段对应 96.6%，62/62 条写入有有效证据，导出 Markdown 保真 27/27。开销：71 次运行全部正常结束，343 步、436 次工具调用、无效调用 0，输入 4.27M token（缓存命中 92.8%），中位单次 20.8 s，写入被拒 1/157，宿主内存峰值 168 MB。

**与 11-22 v0.2.1 并排**（不是严格对照：旧基线是 Gemma 4 E4B 本机 + 向量检索，新是 Opus + 纯关键词）：变好 13、变差 29。变差里 23 项是检索配置不同（同一天同配置时完全相同），2 项是耗时噪声，1 项是 idle（新管线由 `FallbackTimeline` 写 `rule:idle`，尚未接进定时任务与评测；记忆生成按设计不为离开时段写活动），4 项记忆指标（错误归属、准确率下界、跨天变化、新旧同时有效）有真实问题的迹象但分母很小。

**未做**：旧管线同代码版本的完整基线、新管线的问答与本机引擎（都需要本机 GPU，待用户同意）；窗口级 / 事件触发采集与 AX 内容不在感知完整性评测里；主数据库自身的 FTS 检索没有接入 QA 报告；重复运行方差；`AnchorScoring` 是 `MemoryEvaluation.score` 的副本（等 AmaiMemoryEval 公开构造器后删除）。


### 概览里短暂出现的重要信息（E13，2026-11-27，合成数据）

针对真实影子运行里 Slack / 微信 / Discord 被完全忽略。[记录](../eval/experiments/E13-transient-information/README.md)。

**根因**：概览按"新增内容的多少"分配摘录与标识，段内摘录按时间分层、每层取最长的一行；30–60 秒的聊天窗口被并进长段后几乎不会被选中；窗口级采集每次只取有焦点的面，副屏上来了新消息的窗口完全不出现。Agent 只按概览给的标识去读，而且提示词里"短暂的切换不必单独成条"让它只写"中间短暂查看 Slack"。

**实际修改**
- `PerceptionOverviewBuilder`：段内每个有新增内容的窗口先各得一行摘录（`excerptPerContext`）；摘录得分加上通用线索（时间、请求与约定，`OverviewCues`，中日英字面规则，不针对应用）；段内标识先覆盖还没有标识的窗口（`referencePerContext`）。
- 窗口级采集：没有焦点的可见窗口新出现的文字按窗口列在段下（`Segment.backgroundWindows`，`  后台 …`），至多占预算的 15%；主时间线不受影响。
- 输入框草稿：`Excerpt.isDraft` 写成 `〔输入框〕`、计入预算、不加线索分；判定入口 `AmaiDatabase.overviewDrafts`。合并时已接上：输入框规则下沉到存储层 `DraftGeometry`，`get_observation` 的 `AttributionMarks`、概览与 `evidence_draft` 共用（测试 `overviewMarksTheSameDraftsAsGetObservation`）；只查读到辅助功能内容的感知数据，输入框范围只取访问主体可见的块。
- `GenerationPrompts`（2026-11-27.5）："短暂的切换不必单独成条；但短暂看到的消息、邮件、提醒里如果有给用户的日程、期限、约定或请求，写进当时那条活动的摘要……广告、推送、别人发布的动态不算。"——评测显示只改概览时端到端没有变化，这一句是必要的。

**结果**（6000 字符，20 个种子）：关键事实在概览文字里 display 17% → 94%、window 15% → 98%，一跳可达 51% → 100%、32% → 100%；干扰也更多地出现在概览里（0% → 53% / 63%）。端到端（Claude Code，新提示词）召回 display 50% → 83%、window 61% → 94%，没有一条干扰进入记忆；原提示词下两种概览都是 0–1/12。耗时：6 千块的读取 4.4 → 8.0 ms。

**未解决**：合成场景、理想 OCR；每格 2–4 次运行，方差大；日终运行没有测；后台窗口会被一直在变的副屏窗口占满份额。

### 第三批合并（2026-11-27）

- 合并顺序：隐私分类器 → 新旧对照评测 → 概览短暂信息。实验编号统一：E11 = 隐私分类器，E12 = 信息归属（原文档里误写成 E11 的几处已改），E13 = 概览短暂信息（目录由 `E11-transient-information` 改为 `E13-transient-information`）。
- 合并后：`swift build --build-system native --build-tests` 通过；`swift test --build-system native` 1317 个测试通过（6 个已知问题，与合并前相同）。App 只编译检查。
- 提示词版本：2026-11-27.5（概览短暂信息一节加的一句）。固定开销与真实数据上的效果没有在这个版本上重测。
- 已知不足：分类器换代时的重试清空只在 App 运行期间生效（启动时不比较上一次的分类器标识；旧分类器的退避最多延迟到它的下次重试时间）。

### 分类器模型与口径的用户决定；GPU 评测的准备（2026-11-27；模型部分**已被"隐私分类改为按需"一节取代**）

- 用户决定（ADR-0015 补充）：分类器统一用 Amai 指定的小型本地模型，不用云端、不与记忆生成绑定、不让用户选型，最低 16 GB Apple Silicon；按内容与上下文分类，不按作者、应用或来源定级。
- 实现：`PrivacyClassifierEngine`（App）替代上一节跟随记忆生成的装配；`designated` 在 E11 本机对比之前为 nil，分类器不运行。模型没下载时也不运行（下载入口在选定模型之后加）。重试状态按分类器标识清理（`resetPrivacyClassificationRetries(except:)`，跨重启也成立）。记忆生成引擎工厂里的分类器分支删除；`ClaudeCodeSchemaChatModel` 仍在 `AmaiCloud`，只给评测命令用。
- 口径：提示词 p3；E11 金标准重标 16 行（见 E11 记录）。之前 p2 上的云端结果不再重跑。
- GPU 评测准备好、未运行（用户暂时不方便占用 GPU）：`eval/benchmark/run-gpu-batch.sh`，顺序 E11 本地模型（Gemma 4 E2B / E4B、Qwen2.5 7B、Gemma 3 12B QAT，1 窗口 × 40 块，`/usr/bin/time -l` 记峰值内存）→ 旧管线完整基线 → 新管线检索与问答。release 版 `amai-agent`、`amai-bench`、`amai-store` 已编译（第一次在真实 AmaiInference 上编译 E11 的本机命令）。估计 GPU 满载约 1 小时（E11 约 30–45 分钟，基线约 8 分钟，问答约 5 分钟加 Claude 生成）。
- 测试：1318 个通过（6 个已知问题）。
- §9.1 加了切换的执行方案草案（隔离验证 → 日常实例影子运行 → 副本上的迁移演练 → 切换；每阶段的回滚）。

### GPU 评测批次的结果（2026-11-27 20:43–21:05，用户同意占用 GPU）

**E11 本机分类器**（p3 + 新金标准，详见 [E11 记录](../eval/experiments/E11-privacy-classifier/README.md)）：Gemma 4 E2B / E4B、Qwen2.5 7B 的"敏感被判 ≤L1"分别是 32.5% / 25.4% / 21.6%，准确率 63–65%，远没有达到 5% 的门槛；峰值内存 4.5–6.4 GB、每批 0.6–2.1 秒，资源上满足 16 GB。Gemma 3 12B 的本机缓存是没下完的，未跑。**默认模型仍未选定**，`PrivacyClassifierEngine.designated` 保持 nil。下一步的候选方向（输出格式、二段式复核、更大一档的模型、少量示例）写在 E11 记录里，待用户决定。

**旧管线完整基线**（`eval/benchmark/runs/20261127-205303-legacy-full`，同一代码版本，全部本机模型，451 s）与 **新管线检索与问答**（`20261127-210033-new-claude-qa`，Claude Code 生成，本机作答与 Judge，249 s），对比在 `compare-vs-legacy-full.md`：

- 检索与问答（同一份合成语料，新管线经主数据库往返）：全部指标相同（问答正确率 91.7%、幻觉率 9.5%、正确拒答 83.3%）。主数据库成为真相后助手读到的内容不变。
- 端到端（一小时合成活动；新管线的记忆由 Opus 生成，旧管线由 Gemma 4 E4B 整理，模型不同，不是严格对照）：回答正确率 20% → 100%，关键点原文命中 0% → 60%，幻觉 25% → 12.5%；但无法回答的题里有 1/3 作答了（旧管线 0），idle 时段 100% → 0%（`FallbackTimeline` 未接入，见对照评测一节）。分母是个位数。
- 旧管线记忆组（本机 E4B）：事实召回 61.1%（11/18）、跨天变化 0/3；新管线（Opus，上一轮）88.9%、1/3。
- 内存峰值是评测进程同时加载多个本机模型的结果（17–20 GB），不代表 App。
- 修正：`run-gpu-batch.sh` 第一次运行时缺省步骤被 zsh 当成一个词，什么都没跑；已修复后重跑。

### E11 第二轮：标准 p4 / p4.1、按顺序输出、分层二元、独立测试集（2026-11-27）

- 用户要求先修订标准与提示词：p4 按实际披露的信息定级、删除类别级规则、明确各级边界、L3 下游不可读而 Amai 可读（ADR-0015 补充）；开发集第一轮后补三条澄清成 p4.1（`AmaiBridge.PrivacyStandard`）。
- 新格式：按顺序输出（`OrderedPrivacyClassifier.direct`，长度不符整批拒绝）与分层二元（`.hierarchical`，true/false 作答）。编号格式的解析改为取开头的完整 JSON 对象。
- 数据：按窗口划出测试集 9 个窗口 57 项，由用户盲标（`eval/experiments/E11-privacy-classifier/labeling/`）；开发集 383 项按 p4 重标 31 项。评测命令新增 `--format`、`--prompt`、`--split`、`--test-gold`、`--dump`、`--items`、`--no-schema`。
- 结果（开发集，详见 E11 记录）：本机模型"敏感被判 ≤L1"最好 21.2%（Gemma 4 E4B · 编号格式），按顺序输出把格式错误降到 0–3/60，但有一半左右的调用对整个窗口给同一个值；Opus 在同样的提示词与格式下 95.8% / 8.8%。分层二元对本机模型更差。**默认分类器仍未选定。**
- 测试：1326 个通过（6 个已知问题）。

### 隐私分类改为按需：Bridge 不做 LLM 分类（2026-11-27，用户决定；已实现并测试，App 与 MCP 只编译检查）

用户暂停 E11 本地分类器的优化，确定方案（ADR-0015 第三次调整）：

- **模块**：新模块 `AmaiPrivacy`（依赖 AmaiCore、AmaiStore、AmaiCloud）。分类器接口、p4.1 标准与三种提示词、批量执行者从 AmaiBridge 移入；批量执行者（`PrivacyClassificationWorker`）不再在 App 里运行，只给评测与将来合格的本地分类器用。`ConsolidationModelConfiguration` 移到 AmaiCloud（界面文字留在 App），App 与对外 MCP 进程都能据此构造 Memory 层的模型。
- **按需分类服务**（`PrivacyClassificationService`）：
  - Memory 层：`MemoryGenerationScheduler` 每次运行 Agent 之前调用 `classifyInput(start, end)`，对这次输入时间段里全部感知数据中未分类的块与应用 / 标题分类（`classify(from:to:)`），不只是被引用的；兜底时间线不调用。分类失败不影响这次运行。
  - 下游 API：对外 MCP 的 `search_observations` / `get_observation` 在按客户端权限读取之前，先找出这次可能交付的感知数据（用户本人视角，只在进程内使用），把其中未分类的分好、写回，再执行正常的权限检查与交付。写回用 `AmaiDatabase.openExistingForWriting`（不迁移，schema 必须一致）。
  - 分类器：Memory 层配置的模型（`MemoryEngineClassifierFactory`），按顺序输出的 p4.1 提示词，外发闸门包一层。ChatGPT 订阅只在 App 里可用（旁路进程刷新轮换令牌会让 App 的令牌失效）；本机模型下没有合格的本地分类器，不可用。
  - 授权：云端模型只在存储层有它的引擎授权（用户确认过记忆生成的发送范围）时调用，否则不调用、记为 unauthorized。
  - 去重：同一进程内，并发请求命中正在分类的上下文时等待那一次（`joined`），不重复调用；不同进程之间可能重复，写回只升不降，结果一致。
  - 失败、超时（单批 60 秒，整个请求 90 秒）、漏项：对应条目保持未分类；未分类内容对下游不可见，由存储层的权限检查保证不交付。
  - 记录：每次请求一条 `privacy_classification_event`（触发来源、下游主体、分类器、上下文数、请求与分好的条目数、等待已有分类的数量、结果、错误种类、延迟、token；不含内容）；`amai-store privacy-class-stats [--hours n]` 按来源汇总触发次数、失败率、延迟 p50 / p95、token。
- **测试**：服务层 7 项（未授权不调用、授权后写回与记录、并发去重、失败 / 超时 / 漏项不交付、只分类输入时间段、本机分类器不需要授权、没有分类器时记录原因）；MCP 4 项（分类后按上限交付、失败不交付、未授权不交付、分类结果超过上限仍隐藏）；调度器 1 项（运行前分类、兜底不分类）。全部 1338 个测试通过（6 个已知问题）。
- **未做 / 风险**：
  - 活动记录与长期记忆的等级由记忆生成 Agent 写入时给出；从 Markdown 导入、没有等级的旧记忆不在按需分类的范围里（分类器只处理感知数据的块与字段），对下游仍不可见。
  - 下游按需分类的延迟取决于云端模型（Claude Code 每批约 4–8 秒），MCP 客户端可能需要等待；没有在真实客户端上测过。
  - amai-mcp 读取钥匙串里的 API Key 可能触发系统授权提示（与 App 不同的可执行文件）；未在真实环境验证。
  - 没有在运行中的 App 与真实数据上验证。

### 迁移演练、备份、旧记忆的按需分类、切换前检查（2026-11-27）

**真实记忆目录副本上的迁移演练**（`amai-store memory-migrate-dry-run`，副本在会话临时目录，原目录前后哈希一致）：

- 第一次运行：119 条有效记忆、20 条变更记录、37 条笔记、1148 个活动，没有未导入的内容，没有按原文降级为笔记的内容；二次导入幂等。往返校验 1 处阻止切换的差异：`daily/2026-10-19.md` 只在导出里。
- 原因是导出器的缺陷：那一天只有 `segments.json`、没有 Markdown，唯一的片段是 idle（不进时间线），导入时记下了空版式，导出因此写出一个 0 字节的文件。修正：空版式按"没有导入过 Markdown"处理、没有可写内容不建文件（`MemoryExporter`，回归测试 `segmentsOnlyDayWithNothingToShow`）。
- 修正后重跑：阻止切换的差异 0，允许的差异 139（全部是 `identifierWritten`：给条目写稳定标识），幂等。**结论：导入与往返满足切换条件。**

**备份**：`~/Library/Application Support/Amai-backups/pre-refactor-20261127-231800/`（193 MB）：记忆目录、`config.json`、`extracted/`、`index/`、`snapshots/` 与重构前正在运行的 `Amai-previous.app`（0.2.1），附逐文件 SHA-256 清单与回滚说明（`README-rollback.md`）。记忆目录的备份与原目录逐文件一致。

**旧记忆纳入按需分类**（用户要求）：

- 导入不再按分区给临时等级（取代 D21 的 Health / Finance = L2、其余 L1），记忆、笔记、活动、日终摘要都以未分类导入（依据 `rule:migration`）。
- `PrivacyClassificationService.classify(derived:)`：派生数据按所在位置分组成"窗口"，用同一个分类器与 p4.1 提示词；记忆与活动按模型声明的等级写回（`.inherited(floor:)`，只升不降、不低于关键证据、用户设定的不动），笔记只在仍未分类时写入。授权、去重、失败不交付、记录与感知数据相同。
- 对外 MCP 的 `search_memory`、`get_timeline`、`get_memory`（主数据库来源）在按权限读取之前，先对可能交付的未分类记忆、活动、笔记按需分类。
- 测试：3 项（分类后按授权交付且不重复分类、未授权与失败不交付、用户设定的不动）；全部 1342 个通过。

**切换前的检查：尚未接通、会影响正式切换的事项**

| # | 事项 | 现状 | 处理 |
|---|---|---|---|
| 1 | 切换流程本身 | `memoryTruthIsDatabase` 是常量 `false`；没有"最后一次导入 → 核对 → 归档 → 停旧整理 → 开始导出"的 App 流程；导出器没有定时运行 | 切换前实现（P6 计划内），切换时向用户确认 |
| 2 | 影子期间主数据库里没有旧记忆 | App 不在影子期间导入 Markdown；记忆生成 Agent 的 `search_memories` 只看得到它自己写的条目，可能写出与旧记忆重复的条目 | 需要决定：影子期间定期只读导入（Agent 能对照旧记忆，但切换时的往返核对要在新副本上做），或切换时再导入（影子期间的生成结果只作对照） |
| 3 | 影子生成的记忆与切换时的导入 | 切换时数据库里会同时有导入的旧记忆和影子期间 Agent 写的条目 | 切换时决定：保留影子条目（可能重复）或从导入重新开始 |
| 4 | 记忆生成默认关闭 | 需要在设置里开启并确认 Claude Code · Opus 的发送范围，才会运行（和按需分类） | 端到端验证时开启 |
| 5 | 感知来源默认 `spool` | 窗口级采集（辅助功能、归属标记）需要 `observations.source = windows` | 验证时决定是否开启 |
| 6 | 新旧整理同时运行 | 影子期间旧整理（Claude Code · Opus）与记忆生成同时调用 Claude 订阅，用量约翻倍 | 影子期有限、可接受；切换后停旧整理 |
| 7 | 对外 MCP 授权换算 | 用户的 `mcp.enabled = false`，没有客户端授权需要换算 | 方案保留，切换时无需执行 |
| 8 | 新界面文案的英、日翻译 | String Catalog 未补 | 切换前补齐 |
| 9 | 下游按需分类的延迟与钥匙串提示 | 未在真实客户端上验证 | MCP 未启用，切换不受影响；启用 MCP 时再验证 |

### 日常实例换成新版（2026-11-27 23:26，阶段 B 开始）

- 打包：第一次 release 打包失败（release 构建缓存里有 Swift 6.3.2 编译的宏模块，6.4.2 读不了），清掉 `.build/arm64-apple-macosx/release` 后重新打包成功；旧版在打包脚本里正常退出，新版 23:26 启动，`store/amai.sqlite` 新建。
- 启动 2 分钟：旧原始缓冲按 24 小时回填供数，已入库 180 次采集、151 条有文字的感知数据、3327 个内容块（去重率 35%），本地 L4 检测标出 1 个块；错误与故障日志 0 条。进程 CPU 约 60%（回填识别中）、常驻内存约 7.3 GB（含本机抽取模型，旧版同样加载；未与旧版逐项对比）。
- 默认状态：感知来源 `spool`、窗口画面入库开、记忆生成关（因此按需分类也还没有运行，内容块全部未分类）、对外 MCP 关、Markdown 仍是真相、旧整理照常。

### E14：统一记忆模型的选型（2026-11-27，合成数据，Claude Code）

用户决定：记忆系统（隐私分类、活动记录、高级记忆）始终使用用户选择的同一个模型，不分任务配置。用现有评测（E11 分类、amai-bench 记忆生成与端到端、E12 归属、E13 短暂信息）在同一代码、数据、提示词、工具、预算、评分下比较 Haiku / Sonnet / Opus（[记录](../eval/experiments/E14-unified-model/README.md)）。

- 结论：**Sonnet** 满足质量、消耗最低（记忆生成 token 比 Opus 少 31%、耗时少 59%；分类无格式错误、漏判 11.2% 对 Opus 8.8%；事实召回 16/18 对 17/18）。Haiku 不更省（步数多、token 与 Opus 相当），分类有格式错误、准确率 78%。
- 每活跃小时（含隐私分类）约 49 万输入 token（Sonnet），其中隐私分类约 37 万（按真实入库约 5,400 块 / 小时估算）。
- 订阅：Claude Code 的额度事件精度 1%，实验期间 Max 账号 7 天比例 0.60 → 0.61，只能给出上限（Sonnet 每天 8 小时 ≤ 这个 Max 账号每周 3%；换算到 Pro 为 ≤15% 或 ≤60%，取决于 Max 档位）；ChatGPT Plus 无法判断。可靠结论需要在 Pro / Plus 账号上单独标定。
- 未决：三个模型都没有达到原本给本地分类器定的 5% 漏判门槛，统一模型方案下的门槛需要用户重新确认；隐私分类是消耗大头，是否缩小分类范围涉及已确认的设计。
- 临时加入的 E13 可执行 target 已从 `Package.swift` 移除；`E12-attribution/run.sh` 增加了可选的模型参数。


### 分类范围修正、统一模型默认值、切换工具、日常实例上的 Sonnet 验证（2026-11-28）

**用户决定**：统一模型（隐私分类、活动记录、长期记忆用同一个模型）；Claude 推荐 Sonnet 5.5，OpenAI 暂定 GPT-6.2 Sol · low（未经评测），本机模型选项保留。取消记忆生成前对整段时间的全量分类（ADR-0015 2026-11-28 修正）。

**实际修改**

- 分类范围：`MemoryGenerationScheduler.classifyInput` 删除；新增 `RunReadClassifier`（每次运行一个队列，合并后串行发出、不阻塞读取、运行结束最多等 120 秒）。`search_observations` 列出的条目、`get_observation` 读的那条按感知数据分类，`get_perception_overview` 只分给出的摘录（新的 `PrivacyBlockRestriction.blocks`，取代 `.timeRange`）。有自动分类时提示词不再要求模型逐条 `classify_content`（只用于调高），写入结果里的定级提示也去掉；没有分类器时（本机模式、评测默认）提示词与之前逐字相同。
- 分类的可靠性：单个窗口的待分类块超过 40 时拆成几批（实测一个窗口 100 块时 Sonnet 给出的个数不对，整批被拒）；个数不符或解析不了时对半拆开重试一次；分好一部分记为 partial 而不是 failed。分类事件新增缓存命中的 token（迁移 `v4-classification-cache`，只加一列）。
- 空闲时段：Agent 正常完成一次运行后，用规则把这段时间里没被正式活动覆盖的空闲与隐私暂停段写成活动（`rule:idle` / `rule:privacy`，不调用模型）。合成端到端的"离开时段识别为 idle"0/1 → 1/1（评测把规则写的空闲段计入时间线）。
- 默认模型：`ConsolidationModelConfiguration` 的 Claude Code 默认 `sonnet`、API 默认 `claude-sonnet-5-5`；ChatGPT 订阅新增推理强度（默认 low，请求里发 `reasoning.effort`），取模型列表时优先 `gpt-6.2-sol`（这个 slug 未在真实账号上核对）。已有配置里写明的值不变。
- 正式切换的工具：`amai-store memory-switch plan|execute|rollback`；"数据库是真相"的标记存在数据库里（`cursor` 表 `memory.truth.database`）；影子数据合并 `ShadowReconciliation`；App 启动时读标记，切换后不启动旧抽取、旧同步与旧整理，每 10 分钟把数据库导出到记忆目录。
- 评测：`amai-bench --read-classification`（Claude Code 引擎，同一模型做分类），输出分类请求数、条目、token、缓存命中、延迟。
- 测试：全部 1344 个通过（6 个已知问题）之后又加了分批拆分、格式错误重试、影子合并、真相标记、只分类读到的数据、概览只分摘录、规则空闲段等测试；隐私、记忆生成、MCP 相关测试全部通过。

**实测：合成的一小时（amai-bench e2e，Sonnet，`20261128-013901-rc-sonnet-e2e`）**：记忆生成 2 次运行、9 步、输入 10.7 万 token（缓存命中 89%）；分类 1 次请求、83 条、输入 8.7k token（缓存命中 0）、4.8 秒；时间线、应用、类别、idle 全对，信息保留 5/5。E14 按全量分类估算的每小时约 37 万分类 token 降到约 1 万。

**实测：日常实例（真实数据，Sonnet，2026-11-28 01:41 起；记忆生成按用户要求开启，窗口级采集开启）**

- 24 小时积压（约 14 小时有数据）：8 次运行（7 次增量 + 1 次日终）全部正常完成，35 步，输入 52.6 万 token，每次 12–25 秒；写了 7 条活动、1 条记忆、6 条规则空闲段。分类 9 次请求、629 条、输入 6.6 万 token（缓存命中 0）、延迟 3–10 秒；修正之前 4 次部分失败（个数不符 3、解析不了 1）。
- 折合**每活跃小时约 5 万输入 token、约 5 次模型调用**（E14 的估算是约 49 万、约 150 次）；每天 8 小时约 40 万 token。按 E14 的额度读数（同等 token 量的上限）换算，约为这个 Max 账号每周额度的 0.3% 以内；Pro 为 1.5% 或 6% 以内（取决于 Max 档位）。这是按 token 比例换算的上限，不是订阅额度的实测；ChatGPT Plus 仍无法判断。
- **质量需要继续观察**：每 2 小时的增量运行通常只看一次概览就写一条活动（3–4 步），时间线比旧管线粗（旧时间线约每天 30 段）；这段时间用户大多在同一个窗口里工作，是否是读得太少还需要更多天的数据判断。
- MCP 延迟（真实数据库的快照副本，测试客户端授权 L1，用完删除）：命中尚未分类的新窗口时 `search_observations` 4–19 秒，同一请求再来一次 4–15 秒（辅助功能节点多的窗口每次最多分 120 块，剩下的下次继续，结果在那之前标为 partial）；`get_observation` 0–5 秒。
- 窗口级采集：最近 30 分钟 96 条窗口级、127 条整屏感知数据；辅助功能内容正常入库（`get_observation` 读到数百个块）。常驻内存启动后约 14 GB、十几分钟后回到约 7 GB（启动时加载本机抽取 / 助手模型，旧版同样加载，未单独对比）。

**切换演练（真实数据的副本，`memory-switch plan`，用完删除）**：主数据库快照备份 → 记忆目录归档 → 影子数据导出 JSON（1 条记忆、13 条活动）→ 全新临时库里往返校验（阻止切换的差异 0，允许的差异 3）→ 正式库导入 119 条记忆、1151 条活动、37 条笔记 → 影子合并（保留 1 条记忆、5 条活动；旧时间线已覆盖而删除 8 条活动；用户内容 0）→ 标记 → 导出 4 个文件、冲突 0。回滚演练：清除标记、从归档恢复的 44 个文件与切换前逐文件一致；切换后的导出再导入一次 120 条记忆、阻止切换的差异 0、幂等。真实目录前后哈希一致。演练中发现并修正：往返校验原先在已有影子数据的正式库里做，影子记忆被当成多出的条目（改为在全新临时库里校验）；第一次导出把刚导入的文件当成外部修改（改为 `replacingImportedSources`）。

**切换阻碍更新**：第 1 项（切换流程）已实现、已在副本上演练，等待用户确认；第 2、3 项（影子数据）按 `ShadowReconciliation` 的规则处理；第 4、5 项已在日常实例上开启；第 8 项新增的两条说明已补英、日翻译，其余插值文案需要 Xcode 抽取后核对。新界面的实际渲染与交互**没有**在运行中的 App 上逐页检查（只有渲染测试）。

### 正式切换（2026-11-28 14:33，用户确认）

用户确认切换时追加的要求与处理：

1. 影子活动不只按时间重叠删除：被旧时间线覆盖的影子活动**先完整归档**（字段、等级、证据关联，`switch-archive-*/shadow-activities-removed.json`），再从时间线移除，`memory-switch restore-shadow --file …` 可以原样恢复；被保留的记忆引用着的影子活动不移除。
2. 回滚前强制做最后一次导出：`memory-switch rollback` 先把数据库导出成 JSON 与 Markdown，导出失败或有内容写不进记忆目录（冲突、没能加系统区块）时不回滚（除非 `--accept-conflicts`）；副本演练确认切换后新增的记忆在回滚前的导出里。
3. 旧整理停止：App 启动日志 `memory truth is the database; legacy extraction and consolidation are not started`；Amai 下面只有记忆生成的一个 `claude -p` 进程。助手的本机模型仍按原设计常驻（与旧整理无关）。

**执行结果**（`memory-switch execute`，Amai 已退出）：数据库备份与影子数据 JSON 在 `~/Library/Application Support/Amai/switch-archive-20261128-143359/`，记忆目录归档在 `~/.amai/memory/.archive/pre-sqlite-20261128-053359`（名字里是 UTC 时间）；往返校验阻止切换的差异 0、允许的差异 3；导入 121 条记忆、1152 条活动、38 条笔记；影子数据保留 1 条记忆、5 条活动，归档后移除 38 条活动；导出 4 个文件、冲突 0。重构前的整体备份 `Amai-backups/pre-refactor-20261127-231800/` 保留。

**切换后的验证**（14:34–14:58）：

- 采集：24 分钟里 2830 条窗口级、1043 条整屏感知数据入库；检索正常。
- 导出：启动时与每 10 分钟各一次，43 个文件没有变化、冲突 0。
- MCP（快照副本，测试客户端授权 L1，用完删除）：`search_memory` 首次 9.6 秒（按需分类 35 条旧记忆）、再次 0 秒；`get_timeline` 5.2 秒、再次 0 秒；`search_observations` 39.6 秒（分了 520 块）——已改为检索时每个窗口最多分 40 块（`455cfd9`），读全文时仍为 120 块。
- 记忆生成：切换后第一次增量运行（14:48）在第一次工具调用（概览，分类 67 条、18.8 秒）之后 9 分多钟没有给出下一步，10 分钟上限时以 timeout 结束（1 步、1.06 万 token），没有报错信息；游标没动，退避 30 分钟后重跑。原因见下一节（MCP 回复交错，已修复）。
- 内存：启动后约 14 GB，24 分钟后约 10.7 GB（助手的本机模型常驻）。
- **没有验证**：助手的真实对话（需要界面操作与本机模型推理）；新界面的逐页交互。

**之后**：不再追加架构重构，以日常使用中的问题修复与质量优化为主；继续记录 token、内存、记忆质量与分类失败。

### 切换后的问题修复（2026-11-28 下午）

**记忆生成卡死**：切换后连续 4 次增量运行都在第一步之后卡到 10 分钟上限。

- 定位方法：先补诊断，再用 `amai-agent shadow --read-classification` 在数据库快照上复现。复现用的是日常实例已经发过 4 次的同一段数据、同一个模型，用于定位用户要求修的问题。
- 时间线显示：Claude Code 并行发出两个工具调用（概览 + 查活动），内部 MCP 入口 11 秒内回复了两者，CLI 却一直只报告 `tool_progress`。
- 根因：MCP SDK 的 `StdioTransport` 是 actor，写不下（EAGAIN）时 `Task.sleep` 挂起，第二条回复趁机写进第一条（6000 多字符）中间，两行都不是合法 JSON，被 CLI 丢掉。
- 切换前的运行能完成，是因为它们没有并行调用。切换后游标停在 14:23，概览越来越大，模型改成并行调用。

修复（`b5a16e2`）：

- `SerializedTransport` 让发送排队，内部入口与 `amai-mcp` 都用它；内部套接字的发送缓冲调大。
- 全部调用都已回复而 CLI 仍在等工具结果超过 2 分钟时，提前结束运行（`executor_error`，时间线里记 `ToolResultNotDelivered`）。
- 回归测试用小缓冲的套接字对复现交错：没有包装时失败、有包装时通过。
- 同一快照重跑 58 秒完成。日常实例修复后的运行见本节末尾。

**诊断记录**：

- `agent_run.diagnostics`（迁移 `v5-run-diagnostics`）保存逐步用量、工具统计与事件时间线：子进程、流事件（含 `api_retry`、`tool_use`、`tool_result`）、内部 MCP 的收发、工具的开始 / 排队 / 结束、每分钟一次的 `stall`。
- 只有结构信息。CLI 拒绝工具参数的原因只取白名单里的词（工具名、参数名、校验类别）。
- 关键日志改为 notice 级（info 级默认不落盘）。查看：`amai-store runs --events`。
- 已经看到的一个现象：每次运行模型第一次写活动的两次调用都被 CLI 按 schema 拒绝（`InputValidationError`），第三次才成功，每次多一轮模型调用。具体的校验类别从 `4288b9a` 起记录，待观察。

**时间线过粗**（E15，`eval/experiments/E15-timeline-granularity/`）：

- 真实数据上的本地分析（没有调用云端）：概览已经分成细的段（100 分钟 15 段），不是瓶颈。11-27 补跑的每次 2 小时运行都是"概览 → 查活动 → 写 1 条"。
- 合成场景 `--scenario session`（同一项目 2 小时 6 件事）上，原 prompt：一次跑 2 小时 → 2 条（命中 1/6）；每 20 分钟一次 → 4 条（4/6）。
- 原因：主因是 prompt 把"跨应用仍是一条"理解成一个项目一条，"延续之前的活动"又让同一项目的后续事务并进前一条；运行窗口越长合并得越多。
- 修改：prompt 2026-11-28.1 定义一条活动是一件有明确对象的事（通常 10–60 分钟），概览分段是候选边界，只有同一件事继续时才延续（`9d32387`）。
- 结果：两种窗口都是 6/6。合成上午的切分不变。没有在真实数据上比较 prompt（未经授权不用真实数据做云端实验）。
- 另外发现（改前就有，未处理）：合成上午 80–90 分钟的空闲被并进前一条活动，规则只在没有正式活动覆盖的时段写空闲。

**按需分类与概览的性能**：

- 按需分类前查"哪些上下文还有未分类内容"的 SQL 是相关子查询，对每个未分类块重扫整个上下文。真实数据（84 个上下文、20.6 万个块）上 40 条感知数据要 30 秒；改成行值 IN 后 7 毫秒，结果相同（`2de5cdb`）。这在 MCP 检索、`get_observation` 与记忆生成读后分类的路径上。
- 概览找输入框草稿时每条感知数据都完整解码一次辅助功能树；改为按内容对缓存（两小时 3604 条感知数据只有 1085 份不同的内容）。debug 构建 9.0 → 3.6 秒，release 0.72 秒，输出逐字节相同（`b944933`）。修复前 App 里每次运行概览约 9.5 秒。

**MCP 屏幕检索**（`2de5cdb`）：

- 覆盖率（快照、60 个随机词、本机规则分类器、下游上限 L2）：每个窗口限 40 块时下游只拿到用户本人结果的 27.2%，不额外限流时 57.6%（受默认 120 块上限与 L3 影响）。
- 原因：下游要求关键词命中一个它看得见的块，而按窗口限量时命中的块常常排不进去。
- 修改：有关键词的检索只分类命中的块与相邻 2 块（摘录以命中行为中心）；没有关键词的检索仍按窗口限 40 块。改后 98.7%，分类的块数比限 40 时还少（4114 对 6595）。
- 延迟（快照、Sonnet、测试客户端授权 L1，用完删除）：改前关键词检索 7.5–43.1 秒、时间范围检索 61.8 秒，结果 0–2 条；改后关键词检索 3.1–12.5 秒、时间范围检索 9.8 秒，结果 5–20 条。5 次检索的分类输入 token 5.4 万。
- `amai-mcp` 切换后仍缺省读 Markdown：改为跟随数据库里的真相标记（`33a8a38`）。
- 两组测试启动 `amai-mcp` 时没有给 `--store`，子进程会打开用户的正式数据库；已改为指向测试目录。

**助手**（不用模型的检查，`amai-store assistant-data-check`）：

- 助手经 `MemoryAPI` 读记忆目录：每次检索前刷新索引，所以读的是数据库的 Markdown 导出，最多滞后一个导出周期（10 分钟）。
- 11-28 的时间线：数据库 6 条，助手读到 3 条。缺的是两条导出滞后的新活动，以及旧时间线本来就不显示的空闲 / 离开两条。
- 122 条有效记忆都在导出里；用每条的前 12 个字检索、取前 50 名，找回 general 15/15、goals 9/9、work 90/98（未找回的是排序问题，与切换无关）。
- 端到端对话（用户同意占用 GPU，18:04–18:05）：
  - 合成的预览记忆导入一个新的主数据库，再由导出器导出，助手读这份导出。
  - 真实装配路径、本机 `gemma-4-26b-a4b-it-4bit`（`--assistant-check`）。
  - 记忆问答、追问、语义召回、预填充命中、KV cache 复用、历史保存、屏幕读取，10 项检查全部通过；首字 0.4–2.1 秒，模型加载 3.8 秒。
  - 测试期间为避免两份 15 GB 的模型同时常驻，日常实例退出了约 45 秒。
- 助手经 Markdown 导出读记忆是没有迁完的过渡状态（§4.8）；已在同日改为从主数据库检索，见下文"重构收尾"。

**记忆生成的消耗**（修复后，每 20 分钟一次）：

- Agent 每次约 6–8 万输入 token，其中约 85% 命中缓存。
- 读后分类每次约 3 万输入 token，缓存命中为 0：已经是未缓存 token 的最大来源，待优化。

**内存拆分**（同一台 M5 Pro、48 GB）：

| 部分 | 新版（实测） | 旧版 |
|---|---|---|
| 助手的本机模型（`gemma-4-26b-a4b-4bit`，常驻） | 15 GB（GPU，与磁盘上的权重大小相同） | 相同 |
| 本机抽取模型（`gemma-4-e4b`） | 不加载 | 约 5 GB，抽取时加载、空闲 5 分钟卸载（2026-10-20 实测推理期间 RSS 约 4.7 GB） |
| Perception + Bridge + Store（窗口级采集，含文字识别模型） | 隔离进程 5 分钟：峰值 footprint 398 MB，常驻峰值 642 MB；CPU 单核 41%（其中识别 107 秒 / 124 秒） | 原始缓冲路径（截图 + 事后识别 + 入库），同样的测法：峰值 footprint 228–384 MB；只采集时 RSS 105–127 MB（M1 记录） |
| Store 单独（读取：概览、检索） | 峰值 footprint 13–19 MB | 没有对应（Markdown） |
| App 其余（界面、缓冲、杂项） | App 总 footprint 15 GB 里非 GPU 部分约 0.5 GB（启动 3 分钟：malloc 约 450 MB、神经引擎 46 MB、IOSurface 26 MB） | 未测 |

- 结论：常驻大头是助手模型，新旧相同。新版不再加载抽取模型，活跃时少约 5 GB。新版采集与入库（含辅助功能、逐窗口识别）比旧版多约 100–200 MB，CPU 明显更高，主要是逐窗口的文字识别。
- 长时间运行：切换后运行 2.5 小时的实例为 17 GB（GPU 16 GB、malloc 约 530 MB），比刚启动多约 1 GB GPU，可能是 MLX 的缓存或 KV cache。需要继续观察是否持续增长。
- 测法的限制：各部分在同一个进程里，非 GPU 部分是分别在隔离进程里测的，不是进程内的精确归属。"延后识别"那一组的参数写错了，实际跑成了原始缓冲路径，没有单独测到。

**连续定时运行**（修复部署后，日常实例）：

- 17:07、17:08、17:28、17:49、18:17 均正常完成，每次 18–28 秒、3–5 步。
- 18:05 为助手测试重启后，约 12 分钟才开始下一次运行；当时 info 级日志没有留下原因。已补 notice 级的调度决策日志（`memory-agent.schedule`），以后重启可以直接看到在等什么。18:18 重启后的第一个决策是 idle（游标之后只有 4 分钟数据，"已入库到"即当前时间）。
- 从运行记录看，模型第一次写活动常被 CLI 拒绝 2–3 次，原因见下文"重构收尾"（参数 JSON 解析失败）。

### 重构收尾（2026-11-28 晚）

**助手改从主数据库检索**（`cfceb03`，原定范围 §4.8）：

- `AmaiAssistant.DatabaseMemorySource`：长期记忆与活动同步进助手自己的检索索引（`MemoryIndex.syncRecords`，同样的关键词 + 语义混合检索）。每条命中按标识回主数据库、以助手的访问主体重新读取。
- 时间线直接读活动与当天笔记；屏幕文字（感知数据）作为最后一节；L2 / L3 标注 sensitive / restricted；记忆附上依据的活动。
- 本机助手是 `onDevice`；云端助手是 `cloudEngine(<模型>)`，用户确认过之后它的授权与记忆生成引擎并存。隔离预览仍读记忆目录。
- 真实数据（只用关键词，不加载向量模型）：同步 1287 条记录 282 ms，每次检索 p50 57 ms；长期记忆找回与 Markdown 路径相同（general 15/15、goals 9/9、work 90/98）；时间线没有导出滞后。
- 大部分记忆是从旧 Markdown 导入的，没有依据关联，也大多未分类（分类只在下游读取时发生）：带等级的 1 条、带依据的 1 条。
- 端到端对话（用户同意，20:23）：合成记忆导入新的主数据库，预览目录里不放记忆，助手只能从主数据库检索（`--assistant-check --assistant-store`），本机 `gemma-4-26b-a4b-it-4bit`。10 项检查全部通过（记忆问答、追问、语义召回、预填充、KV cache 复用、历史保存、屏幕读取），首字 0.27–0.82 秒；26 条记录同步并算好向量用时 1.5 秒。日常实例退出约 26 秒。

**分类请求的缓存命中为 0**（`8ec66be`）：

- 原因是统计漏了：`OrderedPrivacyClassifier` 累加各次调用的用量时漏掉了缓存命中。合成数据上一次读后分类 1.42 万输入 token 里实际有 0.82 万命中缓存。
- 优化：后台（记忆生成读到的数据）有多个批次时先单独做第一批，写下约 4000 token 的系统提示缓存，其余批次再并发；下游请求照旧全部并发。每批之后的批次省下系统提示的 token，代价是多等约一批的时间（合成数据 9.8 → 12.2 秒）。
- 再往下的空间：每批的固定开销主要是分类标准（约 4000 token）；加大批次可以摊薄，但 E11 里大批次更容易数错，没有改。

**CLI 拒绝活动写入**（`c20dc4b`、`33e63ca`）：

- 记录了拒绝信息的遮蔽形状，再对照 CLI 程序里的模板，确定是 `InputValidationError: JSON parse failed`：模型给出的工具参数不是合法的 JSON（CLI 回显前 300 字节）。
- 最可能是中文标题、摘要里夹了没有转义的英文双引号。prompt 2026-11-28.2 要求改用「」或“”。合成场景切分仍是 6/6。
- 日常运行（19:35 部署后）：19:47 的运行被拒 1 次（之前每次写活动 2–3 次），确认报错原文是"…could not be parsed as JSON. You sent (first N of M bytes)"；20:08 的运行没有被拒，3 步。样本还少，英文双引号未必是唯一原因，继续观察（`amai-store runs --events` 里的 `shape=`）。

**延迟识别的资源**（`soak --source windows --defer-recognition`，5 分钟，隔离目录）：

| | 实时识别 | 延迟识别 |
|---|---|---|
| 采集期间 CPU | 单核 41.4% | 单核 0.9% |
| 峰值 footprint | 398 MB | 238 MB |
| 常驻内存峰值 | 642 MB | 268 MB |
| 事后补识别 | — | 90 条感知数据只需识别 7 次（多数指向同一画面），2.7 秒 |

两次测量期间的屏幕活动不同（批次 113 对 30），CPU 差距被放大；文字识别是采集期间 CPU 与内存的主要来源这一点是确定的。

**GPU 内存**：

- 18:40–19:35 每 5 分钟采样一次（`footprint -j`，精确到 MB），日常实例在这段时间没有使用助手。GPU 一直是 15,267 MB，没有增长；malloc 稳定在 320–365 MB；总计 15.65–15.72 GB。
- 之前那个运行了 2.5 小时、GPU 多出约 1 GB 的实例，增长符合 MLX 缓冲池的设计上限：`LocalModelRuntime` 把 `MLX.Memory.cacheLimit` 设为 1 GB，推理之后释放的缓冲留在池里复用，最多 1 GB。所以预期上限约为权重 15 GB + 1 GB，不会无限增长。
- 没有在助手持续使用的情况下长时间观察（需要 GPU 推理，用户要求暂停）。之后日常使用中如果看到超过约 16.5 GB，就需要再查。

**收尾时的状态**：

- 修复部署后，定时运行连续正常：17:07、17:08、17:28、17:49、18:17、18:38、18:59、19:20、19:47、20:08，每次 14–28 秒、3–5 步。
- 至此本次重构收尾。之后以日常使用中的问题修复与质量优化为主。

已知的待观察项：

- CLI 端参数 JSON 解析失败是否完全消失。
- 助手持续使用时的 GPU 内存（预期上限约 16 GB）。
- 读后分类每批约 4000 token 的固定开销。
- 空闲时段被并进相邻活动（切换前就有）。
- 重启后最多等十几分钟才开始下一次运行（已补调度日志，原因待确认）。

### 2026-12-06 补记：分阶段切换的工具在 v0.3.0 产品化为应用内升级（ADR-0017）

- 本节记录的切换（§9.1 阶段 D）是开发者用命令行 `amai-store memory-switch execute` 在自己的实例上做的；应用按数据库里的标记在两套管线之间选择。
- v0.3.0 起应用只运行新架构，不再按标记选择管线；全新安装建库时直接写下标记。v0.2.1 的用户由应用内迁移（`AmaiUpgrade.UpgradeMigration`）完成同样的步骤：备份 → 临时库里演练并往返校验 → 导入 → 完整性校验 → 合并影子数据与对齐游标 → 写标记 → 导出，失败或中断时回滚到迁移前。复用的是这里验证过的导入器、往返校验与归档（`AmaiMemoryMigration`、`ShadowReconciliation`）。
- §9 的原则（不自动删除任何已有数据、先校验后切换、保留回滚路径）不变。旧数据由用户在设置里删除。§9.1 里"MCP 的旧授权换算"没有实现，v0.3.0 决定不做（[mcp.md](mcp.md)）。
- `amai-store memory-switch`（plan / execute / rollback / restore-shadow）保留为开发与事后回滚的工具；`execute` 改为走同一个 `UpgradeMigration`。
- 状态：截至 2026-12-06 应用内迁移与升级窗口的代码已并入发布分支，三种安装情形下的验证尚未完成，见 [roadmap.md](roadmap.md)「v0.3.0 发布准备」；决策见 [decisions/0017-single-architecture-and-in-app-upgrade.md](decisions/0017-single-architecture-and-in-app-upgrade.md)。

## 14. 重构总结（2026-11-28）

### 14.1 成果

| 方面 | 重构前 | 重构后 |
|---|---|---|
| 感知数据 | 原始缓冲 72 小时，抽取后只留活动片段 | 窗口级采集（截图 + 逐窗口识别 + 辅助功能），脱敏、去重后作为一等数据长期保存在主数据库，可检索（ADR-0013） |
| 存储 | Markdown 是真相 | SQLite 主数据库是真相，Markdown 每 10 分钟导出（ADR-0014，2026-11-28 14:33 正式切换） |
| 隐私 | 分区开关 | 内容块粒度的 L0–L4；L4 本地检测、永不外发；L0–L3 按需分类；访问主体由存储层强制（ADR-0015） |
| 活动与记忆 | 本机 VLM 抽取 + 云端整理，各自一套 | 记忆生成 Agent（工具调用，统一模型，Claude Code Sonnet），写入经校验，带证据关联 |
| 读取 | 助手、MCP 各读 Markdown | 助手、MCP、界面都经带访问主体的存储接口读取 |

### 14.2 性能（实测）

- **记忆生成**：每 20 分钟一次增量运行，每次 14–28 秒、3–5 步，约 4.5–8.8 万输入 token（Agent 约 85% 命中缓存）。读后分类每次约 1.4–3 万输入 token，缓存命中统计已修正，后台批次先预热缓存。修复后连续 10 次运行正常。
- **MCP 屏幕检索**：3–13 秒（分类未分类内容的时间），覆盖率 98.7%。
- **概览**：0.72 秒（release）。按需分类的上下文查询：7 毫秒（之前 30 秒）。
- **助手检索（主数据库）**：同步 1287 条记录 282 ms，每次检索 p50 57 ms；首字 0.3–0.8 秒。
- **内存**：
  - 助手模型常驻 15 GB，GPU 内存 55 分钟无增长，预期上限约 16 GB。
  - 感知 + Bridge + Store 峰值约 400 MB；延迟识别时约 240 MB。
  - 不再加载 5 GB 的抽取模型。
- **CPU**：实时逐窗口识别时采集单核约 41%（主要是文字识别），延迟识别时约 1%。

### 14.3 已知问题

- CLI 端工具参数 JSON 解析失败：prompt 修正后减少，尚未确认完全消失。
- 空闲时段会被并进相邻的活动（切换前就有）。
- 重启后有时要十几分钟才开始下一次记忆生成（已补调度日志）。
- 从旧 Markdown 导入的记忆没有证据关联，大多未分类。
- 实时识别的 CPU 占用偏高。
- 读后分类每批有约 4000 token 的固定开销。

### 14.4 后续优化（日常使用与稳定性观察阶段，不再追加重构）

- 观察 JSON 解析失败、助手持续使用时的 GPU 内存、重启后的调度等待。
- 规则写空闲时段：被正式活动覆盖时如何处理。
- 实时识别的触发与沿用策略（减少重复识别）。
- 读后分类的批次大小与固定开销。
- 旧记忆的按需分类与证据补全。
- 原始录屏的去留：事后识别改用别的画面来源之后，`windows` 来源可以不再写整屏录屏（见 14.5）。
- 分支 `refactor/architecture-v2` 保留，push 与合并到 main 等用户决定。

### 14.5 收尾后的日常修复

**时间线页切换到主数据库（2026-11-28 晚）。**

问题：
- 主窗口「时间线」页还在读旧抽取层的片段，缩略图也取自旧录屏。切换后旧抽取停了，这一页在 12:04 之后就没有新内容了。
- 切换前这一页的装配只做过编译检查，没有人在运行的实例里看过。
- 感知数据保存的已脱敏截图（`store/blobs/`，当时约 6400 张）在界面上没有任何地方显示。

修复：
- 切换之后时间线读主数据库的活动（`DatabaseTimelineView`）。切换之前和隔离预览仍走旧的视图。
- 截图经新接口 `AmaiDatabase.observationFrames(from:to:limit:as:)` 按时间段列出：优先焦点窗口，均匀抽取；没有图像授权的主体拿到空列表。图像本身仍经 `observationImage(id:as:)` 读取。
- 活动与截图按时间段对应，不按证据关联：在实际数据里活动关联的大多是内容块（169 条），直接关联到感知数据的只有 5 条。
- 删除单条活动走 `deleteActivity(by: .user)`。「删除时间段」沿用原来的全量删除，说明文字改成切换后的口径。

验证：
- 新增测试 3 个，全量 1367 个通过。
- 在真实数据库上只读检查：11-27 的 46 条活动全部有截图，11-28 的 34 条里有 30 条有。
- 界面需要用户在日常实例里看一眼。

同一晚还修了「感知数据」页：
- 详情栏一直显示"目前不保存截图"，这是截图入库之前写的占位。
- 现在经 `ObservationBrowserEnvironment.image` 显示这一条保存的截图（已脱敏，点击放大）。
- 没有图像时如实写明原因：没有保存、脱敏未完成、已过期、文件损坏。

**旧录屏（`raw/*.mp4`）不是重复采集，保留。**
- `windows` 来源下，`DeferredRecognizer` 补做文字识别时要从这批录屏里取画面（`frame(payloadRef:frameIndex:)`）。
- 录屏是原始缓冲，受 72 小时、2 GB 的上限约束（`spool.maxAge` / `maxBytes`），不会永久保存。
- 要减少它，得先让事后识别改用别的画面来源。这算新的设计，记在 14.4。

**活动不再按主题分类（2026-11-28 晚，用户决定）。**
- Agent 的 `upsert_activity` 去掉了 `category` 参数，多给会在参数校验时被拒绝。`search_activities` 也去掉了分类筛选，结果里不再列分类。
- prompt 版本更新为 `2026-11-28.3`。
- 数据库的 `activity.category` 列保留，不改表、不动已有数据：
  - Agent 新建的活动记为 `other`，更新时保持原值；
  - 规则写的空闲时段仍是 `idle`，界面和 Markdown 导出靠它隐藏空闲。
- 时间线页与「活动记录」页不再显示分类；只有空闲时段标「空闲」，色条也只区分空闲与否。

**暂停时段的处理（2026-11-30）。** 用户看了 11-29 / 11-30 的记录后，暂停时段有四个问题：
1. 暂停期间记忆生成照样每 20 分钟调用一次云端模型。11-29 下午约 7.5 小时的暂停跑了 20 多次，每次约 2.2 万输入 token，什么也没写。
   - 修复：调度器先查这段时间有没有真正采到内容（`AmaiDatabase.hasRecordedContent`：没被跳过、且留下了感知数据的采集）。
   - 没有就不调用模型：只由规则写下空白时段，游标照常推进（`Tick.nothingToDescribe`）。不调用模型，所以也不受省电与助手占用的限制。
2. 用户自己暂停的时段被写成"隐私设置暂停了记录"。
   - 修复：`rule:privacy` 按段内最主要的跳过原因命名："已暂停记录""输入密码时未记录""使用排除的应用，未记录"，其余仍是"隐私设置跳过了记录"。
   - 标题不同的旧占位在下次覆盖到它的运行（至迟当天的日终）里换成新说法。更早日子的旧标题不改。
3. 当天的暂停被切成每 20 分钟一条，要等日终整理才合并。
   - 修复：紧接在运行起点之前、同一天的空闲或跳过占位（间隔 5 分钟以内），把这次的范围往前扩到它的开头，重新分段后两段并成一条。
4. 规则写的空闲段与 Agent 的活动重叠几分钟（只在重叠超过一半时才不写）；另有一条不到一分钟的 Agent 活动。
   - 修复：空闲与跳过的占位切掉与正式活动重叠的部分，剩下不到一分钟的不写。
   - `upsert_activity` 拒绝不到一分钟的活动（`too_short`）。

另一个现象先观察、不改：少数活动标题偏空泛，摘要在复述屏幕上 AI 助手的汇报，而不是用户自己在做什么。

验证：新增测试 3 个，另在已有的拒绝用例里加了一条，全量 1370 个通过。真实环境要看下一次暂停之后的运行记录与时间线。

**2026-12-13：记忆生成在合盖期间连续超时；概览的摘录带上界面元素的辅助功能文字**

1. 合盖期间记忆生成连续超时，菜单提示"生成记忆连续失败"。
   - 原因：系统在睡眠里短暂地后台唤醒（DarkWake）几秒，调度的定时器正好这时到期，启动的运行随即被睡眠打断；10 分钟的墙钟上限在睡眠中过期，下一次唤醒时被记成超时并退避。对照系统的睡眠记录：12-09 以来的 18 次超时全部在 DarkWake 的同一秒启动，运行期间机器只醒了 3–12 秒；同期全程清醒的 69 次运行没有一次超时。
   - 修复（`MemoryGenerationScheduler`）：上一次查看之后系统睡过，这一次不启动运行；运行期间系统睡过而没有做完的，不计失败、不退避，游标不动。判断只看两个系统时钟的差（`SystemSleepTime`），不依赖睡眠通知。
   - 没有实测的：真实的合盖过程；一次后台唤醒持续超过一个查看间隔（2 分钟）时仍可能启动一次运行，被打断后不计失败。运行记录里这类运行仍是 `timeout`。
2. 概览里聊天消息看不出是谁说的。微信的所有会话共用一个窗口标题，概览的摘录又只取识别出的行，所以模型看到的是不带发言人的一句话；而辅助功能文字里每条消息都带发言人。
   - 修改（`ElementLabels`，概览的读取与 `OverviewBuilder`）：摘录选中的一行，如果它所在的界面元素的辅助功能文字包含这一行、只多出不多的几个字（至多 24 个字符、且不超过这一行长度的两倍）、元素不比这一行高出 6 倍、不可编辑，就用那段文字代替这一行，引用的内容块也换成它。只用几何与文字的包含关系，不针对任何应用，也不解析文字的格式。切分、新增内容的计数与选行都不变；标签受它自己的隐私等级约束，看不到它的主体得到的仍是识别出的行。
   - 真实数据上的检验（主数据库的快照，8 段各约两小时或 20 分钟的时间，预算 6000 与 12000 字符）：分段与标识不变，都不超预算；每段有 0–13 行（聊天密集的一段 38 行）换成了标签——微信的"我说:……"、Discord 的"名字 , 消息 , 时间"、网页里被折行截断的句子补全。摘录行数因为行变长少 0–3 行。发布构建下一次概览多用 35–115 毫秒（118→163、721→832）。三个阈值是这一次统计得到的初值。
   - **没有解决的**：默认预算（6000 字符）下，短暂的微信单聊常常一行聊天内容都选不上（消息短，得分低于同一段里的长行），这时标签无从体现。选行的规则没有动，需要另行评测。对记忆生成与人物建档的实际影响没有用真实模型验证。
3. 概览的预算有近一半花在结构上：段头约 25%，`o:` 加 36 位 UUID 的感知数据标识约 24%；一段里有几个窗口时，摘录不标窗口、按单行得分挑，停留 1 分钟的聊天窗口可能一行都没有，而 2 秒的浏览器窗口占了一行。
   - **短标识**（`AmaiDatabase+ShortIds`）：给模型看的地方（概览、`search_observations`、`get_memory_evidence`）写完整标识在整张表里唯一的最短前缀，至少 8 个字符（`o:9F8E7D6C`）。`observation(id:as:)` 与取图像按唯一前缀解析（大小写都认），所以模型抄短的或完整的都可以；写下的来源关联仍是完整标识。不用整数编号：`observation` 没有整数主键，隐式 rowid 在 `VACUUM` 之后会变。之后有新数据恰好共享前缀时，旧的短标识不再唯一，按"不存在"处理（8 个十六进制字符、百万条数据时，一条新数据撞上某个给定前缀的概率约万分之二）。省不下 8 个字符的标识（测试里的短标识）写完整的。
   - **按窗口组织**：有几个窗口的段，段头只写"N 个窗口"，下面每个窗口一行 `窗口 应用「标题」 时长 观测 o:…`，再是这个窗口的摘录；时长最长的 3 个窗口总是列出，其余的有摘录或标识时列出。分到摘录的窗口至少有一个自己的标识，额外的标识只给已经有摘录的窗口。只有一个窗口的段照旧。
   - **窗口级分配**：段内的行先按窗口分，窗口权重 = √(停留秒数 × 新增内容得分之和 / 48)。每个窗口先一行（按权重的先后，行不够时权重大的先得），之后按 权重 / (2 × 已得行数 + 1) 轮流加深；窗口内按先后分层、每层取得分最高的一行。段的第一个标识给权重最高的窗口。各段的开销按实际写法整段重算，合并阶段的估算也按分组写法算。
   - 真实数据（主数据库的快照，6 段时间，预算 6000 字符）：标识从约 1500 字符降到约 600；段头从约 25% 降到 11–16%；摘录从 26–31 行增加到 29–39 行（聊天密集的一段 133 → 142）；段数不变或多 1–3 段；都不超预算；概览耗时与之前相同。12-12 晚上的微信那一段：主窗口的行排在第一，2 秒的 Dia 窗口不再占行。
   - **取舍**：E13 的场景（写代码的长段里 20 秒的聊天窗口有一条约定），预算只够这一段写一两行时，行给停留久的编辑器与终端，约定要到这一段分到 3 行时才出现（合成数据上预算 3000 字符）。测试按新的语义改写。
   - **没有解决的**：
     - 窗口内仍按单行得分挑：微信主窗口选中的是会话列表里的群预览，而不是聊天消息（评分规则另行处理）。
     - 窗口按"应用 + 标题"区分：标题里带转圈符号或计数的（终端的 ✳/◐/◑），同一个窗口被当成几个，分组后各占一行，停留时长也被拆开。
     - 对记忆生成的实际影响没有用真实模型验证。
