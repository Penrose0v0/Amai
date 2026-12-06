# Amai 系统架构

> 状态：草案（2026-10-19）。描述整体架构、模块职责、数据契约与进程模型。技术栈选型见 [decisions/0002-tech-stack.md](decisions/0002-tech-stack.md)（提案中，待确认）。本文档尽量保持与具体语言无关，待技术栈确认后补充实现层细节。
>
> **重构进行中（2026-11-26）**：底层架构正在按 [refactor-plan.md](refactor-plan.md) 分阶段重构（ADR-0013 / 0014 / 0015）。本文描述的是当前仍在运行的实现；已落地的新模块见 §2.7，其余章节在对应阶段完成时更新。

## 1. 总览

```text
┌──────────────────────────────────────────────────────────────┐
│                         App Shell（菜单栏应用）                 │
│   状态显示 · 启停控制 · 权限引导 · 设置 · 检查器（最小）          │
└───────────────┬──────────────────────────────┬───────────────┘
                │ 控制                          │ 读取
┌───────────────▼───────────┐  ┌───────────────▼───────────────┐
│       Perception 感知层    │  │          Memory 记忆层          │
│  ScreenCapture            │  │  MemoryStore（Markdown）        │
│  AudioCapture             │  │  MemoryWriter（写入规则）        │
│  InteractionCapture       │  │  MemoryIndex（派生索引）         │
│  → PerceptionEvent        │  │  Consolidator（整理/摘要）       │
│  → RawSpool（短期缓冲）    │  │  Retrieval（检索接口）           │
└───────────────┬───────────┘  └───────────────▲───────────────┘
                │ PerceptionEvent               │ ActivitySegment / Observation
┌───────────────▼──────────────────────────────┴───────────────┐
│                      Extraction 抽取层                        │
│  OCR · ASR · 窗口上下文解析 · 时间窗口聚合 · 活动识别            │
│  ModelProvider（本地 / 外部，可替换）                           │
│  → Observation · ActivitySegment                              │
└──────────────────────────────────────────────────────────────┘
                 横切：Config · PrivacyPolicy · Storage · Logging · Clock
```

数据单向流动：**感知 → 抽取 → 记忆**。上层不反向调用下层内部实现；App Shell 通过各层的公开接口控制与读取。

内置助手（ADR-0010，2026-11-18）在这条后台流水线旁边，是只读的使用方：

```text
用户（快捷键） → 助手面板（App）
                    │
            AmaiAssistant：Agent 循环 · 上下文组装 · 工具
              │ ChatModel            │ LiveContextReading        │ MemoryAPI（只读）
   AmaiInference（本地 MLX）   AmaiPerception（交互式读取）      AmaiMemory
   AmaiCloud（云端来源）       与后台采集共用截图 / OCR / AX / 隐私策略
```

助手不写记忆、不操作其他应用。打开聊天面板之前唯一可能的操作，是辅助功能读不到选区时执行一次目标应用的菜单"拷贝"（随后恢复剪贴板）。详见 §2.6。

## 2. 模块职责

### 2.1 Perception（感知层）

| 模块 | 输入 | 输出 | 职责 |
|---|---|---|---|
| ScreenCapture | 系统屏幕 | `PerceptionEvent(kind: .screenFrame)` | **定时截图**（Dayflow 风格）：ScreenCaptureKit 单帧截图，固定间隔（默认 10 秒，可配置，按电源档位拉长）；**每个 tick 截取所有已连接的显示器**（省电档同样全部截取，只拉长间隔）；每帧附显示器编号、焦点屏（前台应用面积最大的窗口所在显示器，取不到时用鼠标所在显示器；只用窗口几何，不读窗口标题）、前台应用元数据、"距上次输入秒数"、dHash 与同屏上一帧的哈希距离；去重按显示器独立进行，用 `AmaiCore.ScreenFingerprint`（dHash 判版式 + 128×128 灰度网格判文字变化，macOS / iOS 共用）比较，画面与同屏上一帧相同时标记 `duplicateOf` 供抽取层跳过，但帧仍然编码；版式不变、只换了文字的画面不算重复；显示器断开时收尾其分段并清除去重状态 |
| FrameStore | 截图帧 | HEVC/MP4 分段 + 帧号 | 每块显示器一个写入中的分段（`<时间戳>_d<显示器>.mp4`），帧按顺序追加（第 N 帧在第 N 秒），每段 600 帧或 600 秒或尺寸变化时轮换；写入中为 `.part`，完成后改名 `.mp4`；相邻相似帧由编码器压缩，磁盘增长约为逐帧 JPEG 的 1/3（Dayflow 实测约 10 MB / 小时） |
| AudioCapture | 系统音频、麦克风 | `PerceptionEvent(kind: .audioChunk)` | 按语音活动切块；静音跳过；来源标记（system / mic）；两者独立开关 |
| InteractionCapture | 键鼠事件、焦点变化 | `PerceptionEvent(kind: .interaction)` | 空闲时长（无需权限）、应用 / 窗口切换；可选的活动强度统计（按键次数、鼠标移动、滚动，需输入监控权限）；**不记录按键内容** |
| PermissionMonitor | 系统权限状态 | 权限状态事件 | 检测屏幕录制、麦克风、辅助功能 / 输入监控权限变化并通知；不信任 preflight 结果，以实际采集成功与否为准 |
| RawSpool | PerceptionEvent | 落盘的原始缓冲 | 按日目录，`events.jsonl` 索引一行一个事件，payload 为视频分段或其他块文件；容量 / 时间双上限；容量清理删最旧的 payload 文件但保留索引行；供抽取层消费 |

设计约束：
- 不做 OCR、不做语义理解。空闲判定也不在感知层做，只记录"距上次输入秒数"供抽取层使用。
- 每个采集器可独立启停，缺少某个权限时其余模态继续工作。
- 采集器必须响应 `PrivacyPolicy` 的"跳过"信号（安全输入、排除应用、用户暂停），并且 **fail-closed**：排除规则无法确认已生效时宁可丢帧。
- 采集参数（截图间隔、图像质量、是否暂停音频）由 `PowerProfile` 统一下发，采集器只订阅。
- 时间戳使用单调时钟 + 墙钟双记录，便于跨模态对齐。

参考依据：Dayflow 验证了 ScreenCaptureKit 单帧截图模式低侵入且不触发系统录屏指示器（[references/dayflow.md](references/dayflow.md)）。Screenpipe 的事件驱动配对捕获 + AX 文本优先方案（[references/screenpipe.md](references/screenpipe.md)）冗余更少但复杂度更高，按 ADR-0002 作为 M6 之后的优化方向，不进入 MVP。

### 2.2 Extraction（抽取层）

| 模块 | 输入 | 输出 | 职责 |
|---|---|---|---|
| Batcher | PerceptionEvent | `ExtractionBatch` | 处理窗口：目标 15 分钟，相邻截图间隔超过 2 分钟即切开，仍在增长的窗口留到下一轮。窗口只是处理单位，不等于一个活动 |
| IdleClassifier / 隐私规则 | 窗口 | 规则片段 | 以键鼠输入为主：九成帧键鼠空闲超过 60 秒，**且焦点屏**八成帧画面重复，才判为离开（焦点屏在播视频不算离开）；副屏画面变化不参与判定，只作为独立信息写进片段摘要；全为隐私跳过的窗口记为"隐私跳过"。规则片段不调用模型，相邻同类自动合并 |
| FrameSelector | 窗口内的帧 | 选中帧（默认最多 15） | 首帧、末帧、应用切换帧优先；只丢弃"画面重复、无键鼠输入、同一应用"的帧；超限时均匀采样。多屏时先在各屏之间分配总预算（仍最多 15）：每屏保底 1 帧，其余按 0.5×焦点时长占比 + 0.3×焦点屏键鼠活动占比 + 0.2×画面变化占比分配，避免播放视频的副屏占掉预算；键鼠输入只归属焦点屏 |
| ScreenUnderstanding | 选中帧 | 每帧两条 `Observation` | **事实**：感知元数据 + Apple Vision OCR 文本（落盘前凭据脱敏）；**推断**：本地 VLM 的 1–2 句画面描述。都带证据引用（事件 id、视频分段、帧号）。原始帧已过期时只产出元数据事实 |
| ActivitySegmenter | 观察时间线 + 上一个片段 | `ActivitySegment`（可多个） | 纯文本调用模型输出 JSON；校验后裁剪到窗口、消除重叠；第一个片段可声明延续上一个片段，沿用其 id 跨窗口合并。多屏时所有屏幕合起来只产出一份活动记录：时间线中每帧标注 `[屏幕N·焦点]` / `[屏幕N·副屏]`，副屏帧不标前台应用，并附一行各屏焦点时长与画面变化概况 |
| AudioUnderstanding（未实现） | audioChunk 事件 | `Observation` | 本地 ASR；以观察的形式并入同一时间线 |
| ModelProvider | 提示 / 图像 / 音频 | 模型输出 | 抽象接口；MVP 实现为 mlx-swift-lm 嵌入式本地 VLM（Gemma 4）；外部实现可替换；记录数据外发边界。提示词分 cacheable / dynamic 两段以复用 KV cache（Eira 经验） |
| WorkingContext | 近期 ActivitySegment | 短期上下文 | 抽取层的短期工作记忆，有容量上限，不持久化为长期记忆 |

流水线（`ExtractionPipeline`）每 60 秒检查一次就绪窗口，每轮最多处理 4 个：

- **增量**：`extracted/state.json` 的水位线记录已处理到的最后事件，重启后从断点继续。一批的观察、片段与新水位线经预写日志 `pending-commit.json` 一起提交（`ExtractionStore.commit`），中途退出后由日志补完，同一批不会写两遍。
- **等待**：窗口内有帧所在的视频分段仍在写入时，整窗推迟到下一轮。
- **失败**：同一窗口失败 3 次后按前台应用连续段写入低置信度兜底片段（`fallback:metadata`），流程不卡住；帧描述在重试间缓存，不重复推理。模型未安装不算失败，流水线停在原地等待。
- **节流**：电源档位为 saver / paused 时推迟，插电后追赶；手动"立即处理"忽略档位。
- **存储**：`extracted/YYYY-MM-DD/observations.jsonl` 与 `segments.json`；片段按 id 覆盖更新，观察按 id 去重，`updatedAt` 供记忆层增量读取。读不出的 `segments.json` 移到 `segments.corrupt-<时间>.json` 保留，不被覆盖。

设计约束：
- 任一模态缺失时流水线仍可运行。
- 增量处理：已处理的事件标记进度，重启后从断点继续。
- 每条输出必须带时间范围、来源事件引用、`kind: fact | inference`、置信度、生成它的 provider 标识。
- 不组织跨事件的长期关系，不直接写 Markdown。

### 2.3 Memory（记忆层）

详见 [memory.md](memory.md)。本层对外暴露：

| 接口 | 说明 |
|---|---|
| `ingest(ActivitySegment)` | 接收抽取结果，按写入规则决定写入哪些文件、以何种形式 |
| `retrieve(query, categories, limit)` | 根据问题返回相关记忆片段及来源，按分区（general / work / health / finance / goals / daily）过滤 |
| `consolidate(trigger)` | 日终 / 周期性整理：daily 摘要、分区文件更新、general 刷新 |
| `delete(timeRange | entryId)` | 删除指定时间段或条目的派生记忆 |
| `reindex()` | 从 Markdown 重建派生索引 |

M3 实现（`AmaiMemory`）：`MemoryStore` 写 daily 时间线区块；`MemoryIndex` 负责 trigram 全文索引与 `retrieve`（浏览窗口的查找），以及条目粒度的混合检索 `search`（关键词 + 语义向量，ADR-0011，见 `memory.md` §6）；`MemorySync` 每 60 秒以片段 `updatedAt` 为水位线同步有更新的日期并刷新索引。记忆层通过 `SegmentSource` 协议读取片段，由 App 用抽取层的存储实现，记忆层不依赖抽取层。开发用命令行：`swift run amai-memory search <查询>`。

Memory Schema v1（ADR-0006）：每个分区一个 Markdown 文件；`MemoryLibrary` 是统一只读接口（按分区读文档与系统条目、读 daily、按分区检索），Browser 与今后的外部 Agent 接入都复用它；`SchemaMigration` 在启动时把旧布局无损迁移到 v1，归档在记忆目录的 `.archive/`。

分区整理（ADR-0006 阶段 2）：`Consolidator` 先做日终摘要与类别路由，再只对路由到的分区调用整理器；整理器通过 `SegmentSource.observations(on:)` 读取抽取层的 `fact` 观察（只用应用名与时间，不读屏幕文字），与片段推断、用户手写内容一起构成依据清单（`EvidenceLedger`）；模型只能引用依据编号，条目的来源日期由代码根据引用推导（`CategoryUpdater`）。条目不记录依据类型（ADR-0009）。评测工具 `AmaiMemoryEval` 只在开发时使用（`amai-memory eval`、App 的 `--memory-eval`），在临时目录中运行。

设计约束：
- Markdown 是唯一真相来源，索引可随时删除重建。
- 用户外部编辑 Markdown 必须被尊重（文件监听 + 重新索引，而非覆盖）。

### 2.4 App Shell

- **菜单栏**（面向普通用户，2026-10-22 简化）：运行状态与上次记忆更新时间；暂停 / 继续记录；打开 Amai（主窗口）；立即同步（处理积压活动并同步记忆）；设置；退出。正常运行时只显示一行状态，出现异常（缺权限、截图连续失败、模型不可用、记忆写入或整理出错、配置无效）时才列出问题与建议操作，图标同时变为警示。有新版本时图标变蓝，菜单最上方出现「更新到 vX」（见 [release.md](release.md)「应用内更新」）。
- **设置窗口**（原生 ⌘,，2026-11-04 重构；2026-11-18 增加「助手」）：顶部六个标签，均为 grouped Form，设置行统一为左侧名称、右侧值或操作。
  - 通用：记录状态与暂停 / 继续、界面语言与记忆语言（见 memory.md §3.7）、记忆存储位置。
  - 感知：截图间隔、显示器、原始截图保留，屏幕录制权限，隐私（密码输入跳过、排除的应用）。采集参数与排除名单仍在配置文件中修改，这里只读展示。
  - 模型：屏幕理解（本地模型选择、下载、资源需求）与记忆整理（来源选择，只显示当前来源的配置）。
  - 助手：Agent 模型（无默认值）、可读取的记忆分区、快捷键、辅助功能权限、对话记录删除。选用云端模型时确认一次发送范围。
  - 运行状态：采集、屏幕理解、记忆同步、记忆整理的详细指标。
  - 高级：手动维护（处理积压活动、同步记忆、整理今日记忆、更新综合档案）、文件、诊断（重新启动、重新显示首次使用引导）。
- **首次使用引导**（2026-11-06）：新用户首次启动时打开，六步——语言（界面语言、记忆语言）→ 会记录什么（截图间隔与原始截图保留、不记录的情形、Markdown 记忆、云端边界）→ 屏幕录制授权（静默轮询授权状态）→ 屏幕理解模型（复用设置中的选择与下载）→ 记忆整理模型（复用设置中的来源配置；不预选来源，用户选定并"保存并应用"成功后才能继续）→ 助手（2026-11-18；选 Agent 模型与可读分区，可跳过，跳过则助手不可用）→ 开始记录。
  - 完成前不采集：菜单只有"继续设置…"与"退出"；点"开始记录"才写入采集意图并开始。新授予的屏幕录制权限或改选的模型需要重启才生效时，完成时自动重启一次，重启后按采集意图开始记录。
  - 判断新用户：`amai.onboardingCompleted` 未设置且从未记录过采集状态（`amai.captureIntent`）。引导出现之前就用过 Amai 的用户直接视为已完成。
  - 隔离预览可截图检查每一步：`--memory-preview <目录> --onboarding-tour <输出目录>`（预览中授权、下载、改界面语言与完成都不生效）。
- **主窗口**（菜单"打开 Amai"，2026-12-05 重新设计）：没有侧栏，窗口顶部中央一个三段的导航，对应三层信息——
  **活动**（你做了什么）、**记忆**（Amai 从你的活动里了解到了什么）、**屏幕记录**（Amai 实际看到了什么）。默认打开「记忆」。
  数据都来自主数据库，不读 Markdown 记忆；界面上不出现"主数据库""记忆条目"之类的内部概念。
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
    - 然后是**尚未关联人物**：所有没有关联到任何人的有效社交记忆，按小节列在一张卡片里（[截图](assets/main-window/memory-social-unlinked.png)）；有人物档案时超过六条只先显示五条，没有人物档案时全部列出。这里有一行"有 N 条社交记忆还没有关联到人物 · 识别人物…"：确认后由记忆生成的模型运行一次"识别人物"（`AppModel.identifyPeople` → `MemoryGenerationScheduler.identifyPeople`），界面自己不调用模型；记忆生成没有开启、模型不可用或另一轮整理正在进行时给出说明。
    - **人物页**（[截图](assets/main-window/memory-person.png)、[带详情](assets/main-window/memory-person-inspector.png)、[英文 · 深色 · 最小窗口](assets/main-window/memory-person-en-dark-min.png)）：点一个人，在社交分类里换成这个人的档案，顶部"‹ 人物"返回。最上面是名片（圆形标记、名称、关系 · 机构、别名、受保护的标记，右侧是编辑、隐私等级 L0–L4 与"更多"里的合并其他人物…、删除…）；宽度够时基本信息（推荐的六项用界面语言，其余键原样）在左侧一栏，右边依次是与你的关系 / 重要交流 / 约定（按 `MemoryOrganizer.knownSections("social")` 三种语言的小节名认）、相关项目（工作记忆按项目）、其他关联记忆（标出分类）各一张卡片，然后是历史（已撤下，收起）与"档案记录"（来源证据与档案的修改记录默认收起，合并记录"已并入：X"可撤销）；每部分只在有内容时出现。页面上的记忆照常打开记忆详情，可以解除关联。编辑见[截图](assets/main-window/memory-person-editor.png)；删除只删档案，关联的记忆保留。
    - **任何分类的记忆详情**里都有"相关人物"：一人一行，点开跳到人物页，右侧可以解除关联；标题旁的"+"添加已有的人或新建并关联。工具栏的搜索在任何分类里都同时找人物，人物在前、记忆在后；社交分类的"+"可以新建记忆或新建人物。
    - 界面只呈现存储层给出的关联，不从文字里比对人名。读写经 `MemoryManagementEnvironment.people`（`PeopleEnvironment`）注入，一律以用户本人身份；为 nil 时社交分类退回按小节显示。状态与操作在 `MemoryPageModel+People.swift`，视图在 `PeopleViews.swift`，路由是 `MainWindowModel.showPerson(id:)`。删除时间段的确认面板会列出将一并删除的人物档案。
    - 隔离预览的合成数据里有七份人物档案与四条未关联的社交记忆；`--tour-only people` 截取人物相关的画面，`--tour-only flow` 走查打开、编辑、关联与解除、合并与撤销、新建、删除，`--preview-identify fail` 看识别失败的样子。
  - **屏幕记录**（`ScreenHistoryView`，[截图](assets/main-window/screen-history.png)、[详情](assets/main-window/screen-history-inspector.png)、[检索](assets/main-window/screen-history-search.png)）：时间范围与应用筛选；没有关键词时是按时间分组的缩略图（同一天按小时，跨天按日期），一张缩略图是一张小卡片；有关键词时是一张卡片里带摘录的列表。没有截图的记录在缩略图的位置显示文字摘录并标明原因（没保存、没能脱敏、已过期、损坏）。Inspector 里是大图、屏幕文字与逐块的等级调整；识别状态、辅助功能读到的文字、各种标识收在最下面的"技术细节"里。页面按"时间 → 一组记录 → 一条记录"组织，以后加入其他设备或感知方式时多一个筛选项即可；这一版只有屏幕。
  - 路由集中在 `MainWindowModel`：证据跳转（记忆 → 活动 / 屏幕记录）、助手回答里的来源（某个分类，或某一天的活动）、活动页发起的时间段删除（走屏幕记录的删除流程：先预览、再单独确认，删完各页重新读取）、工具栏的搜索框。
  - 视图都在 `AmaiMemoryUI`，状态与操作在三个视图模型里（`ActivityPageModel`、`MemoryPageModel`、`ObservationBrowserModel`），存储操作以闭包注入（`MemoryManagementEnvironment`、`ObservationBrowserEnvironment`）；视图不直接接触数据库。
  - **还没有切换到主数据库的安装**（`AppModel.memoryTruthIsDatabase == false`）仍用旧窗口 `MemoryBrowserView`：侧栏的时间线、每日总结与五个 Markdown 分区（加上屏幕记录页）。那里 Markdown 仍是记忆的真相、活动只在旧抽取层的存储里，换成新窗口会让这些用户看不到自己的数据。所有安装切换之后，旧窗口与 App 里的旧时间线（`TimelineView.swift`）可以一起删除。
  - 截图都来自隔离预览里的合成数据（`docs/assets/main-window/`）；另有[活动详情 · 英文 · 深色](assets/main-window/activity-inspector-en-dark.png)。
  - 隔离预览（`--memory-preview <目录>`）打开的是新窗口：在预览目录里建一个独立的主数据库并写入合成数据（`PreviewDatabaseSeed`，全部是编出来的内容，包含各种边界情况）。`--memory-preview-tour <输出目录>` 依次截取三个页面、各记忆分类、Inspector、空状态与不同窗口大小（`MainWindowTour`；`--tour-appearance light|dark`、`--tour-only <前缀>`），`--tour-only flow` 在真实窗口里走查证据跳转、助手引用跳转、编辑、删除与隐私调整并把结果记进 `tour.log`。`--preview-recording paused|generation-off` 用来看活动页的另外两种状态；`--memory-preview-legacy` 不建库，用来检查旧窗口。`--preview-scale empty|large` 换成空库或数据很多的合成数据（几百条记忆、十几个项目、几十份人物档案），用来检查空状态与大量数据下的排版；`--tour-only flow` 还会检查 Inspector 的连续开合与三个页面的方向键（往窗口发真实的按键）。
- **运行状态**：采集、抽取、记忆、整理的详细指标在"设置 → 运行状态"；菜单中出现异常时的"查看运行状态…"直接打开该页。
- 不包含业务逻辑；通过各层公开接口工作。

### 2.6 模型运行时与内置助手（ADR-0010、ADR-0011，2026-11-18）

**模型运行时（`AmaiInference`）**

| 模块 | 职责 |
|---|---|
| `LocalModelRuntime` / `LocalModelHost` | 每个本地模型标签在进程内只有一个持有者；抽取、整理、Agent 选了同一个模型时共用一份权重。按需加载、空闲 5 分钟卸载、内存压力卸载（用户刚对话过时暂缓）。助手的本地对话模型例外（参考 Eira）：启动时后台预加载并常驻，只在 critical 内存压力时释放；向量模型随之常驻 |
| `InferenceGate` | 本机推理的串行闸门，交互式请求先于后台请求出队。后台任务在开始一批工作前检查最近是否有交互式请求，有则推迟 |
| `MLXModelProvider` | 单次调用（抽取、整理），每次新建会话 |
| `MLXChatModel` | 对话：流式、跨轮复用 KV cache；`prepare` 可以在用户提交之前把已确定的前缀算进缓存。一次性请求（快速操作）不读写对话的缓存 |
| 前缀缓存（`LocalModelHost`） | 纯文字、不带工具的对话请求：自己持有 KV cache 与 token 账本，按 token 比较只处理新增部分。预填充做在上一轮缓存的副本上，作废时不需要回退（Gemma 的滑动窗口层超过窗口后不能回退）。带图片或工具的请求交给 mlx-swift-lm 的 `ChatSession` |
| `MLXTextEmbedder` | 记忆语义检索用的向量模型（Qwen3-Embedding-0.6B 4bit，可选下载）。经过同一个闸门：问题的向量按交互式优先级，批量补算按后台优先级 |

`ChatModel`（AmaiCore）是对话的统一接口，本地实现在 `AmaiInference`，云端实现在 `AmaiCloud`（Anthropic、OpenAI 兼容接口、ChatGPT 订阅、Claude Code）。请求无状态、消息只追加，云端因此命中前缀缓存，本地因此接着用 KV cache。

**感知层的交互式读取（`AmaiPerception`）**

| 模块 | 职责 |
|---|---|
| `LiveContextReader` | `LiveContextReading` 的实现：焦点（应用、窗口标题、选区）、即时截图（完整显示器 / 前台窗口）、屏幕文字（OCR）、最近状态。经过与后台采集相同的隐私策略 |
| 最新帧缓存 | 采集器每次截图后把画面留在内存；交互式读取在 2 秒内且前台应用没变时复用，否则现截。不依赖正在写入的视频分段 |
| `RecentContextBuffer` | 最近约 5 分钟、最多 5 个状态；应用切换或画面明显变化时新增。只存压缩画面，OCR 在被读取时才做并缓存 |
| `AccessibilityReader` | 窗口标题、选中文字（只读）。只在交互时查询，不监听键盘与选区。读取顺序：`AXSelectedText` → Web Text Marker → `AXSelectedTextRange` + `AXStringForRange` → `AXValue` 截取；焦点控件读不到时搜索子控件（前 20 个）与父控件（10 层）；Chromium / Electron 在 Amai 面板拿着键盘时不报告焦点控件，只剩焦点窗口，此时在窗口内有限搜索网页区域（24 层、400 个节点，包括嵌在网页里的 webview，如 VS Code 的扩展面板）读文档选区。单条消息 250 ms 超时、整次读取 800 ms 时限，应用无响应即放弃。密码框与安全输入时拒绝 |
| `SystemSelectionCopier` | 只在聊天快捷键打开面板之前、且辅助功能读不到选区时调用：只在菜单栏"拷贝"可用时执行它（菜单可用是"有选区"的证据；不发送任何按键）；剪贴板先完整快照、读完立即恢复，只认复制后变化了的剪贴板内容 |
| `TargetAppTracker` | 记住最近一个不是 Amai 自己的前台应用 |
| `VisionTextRecognizer` | Apple Vision OCR。契约 `TextRecognizer` 在 AmaiCore，后台抽取与交互式读取用同一个实现 |
| OCR 结果复用 | 画面哈希与上一次识别时基本相同、且在 90 秒内，直接返回上次的文字。OCR 只在助手面板唤出时进行，不在后台持续做 |

Amai 自己的窗口从所有截图里抠掉（含后台采集）。用户暂停后台采集时交互式读取仍可用，但最近状态清空并停止积累。

**助手（`AmaiAssistant`，不含界面）**

问答是一条固定的流水线，由后端完成检索与组装，模型只做最后一步，不依赖工具调用（ADR-0011）：

```text
读屏幕上下文 ─┐
              ├→ 组装提示词 → ChatModel 流式生成
检索记忆 ─────┘

system（固定） → 历史（只追加） → <context> 屏幕上下文 → <memory> 检索到的记忆 → 问题
```

| 模块 | 职责 |
|---|---|
| `AssistantSession` | 一段对话：每轮调用模型一次，消息只追加，出错或取消时撤回这一轮。`prepare()` 在面板唤出时并行地预热模型、准备记忆索引、读屏幕并 OCR，然后把屏幕上下文预填充进模型的缓存；提交时确认屏幕没变就沿用 |
| `MemoryRecall` | 调用模型之前检索记忆：问题里的日期取那几天的时间线（逐条作为候选），加上混合检索的结果，按 token 预算（默认 4K）依优先级选取并去重（ADR-0012）；限定日期时结果只保留那几天的；给过的条目不重复给。只经过 `MemoryAPI` |
| `DateMentions` | 用规则认出问题里的日期（中英日；单独的某天与一段时间） |
| `ContextBuilder` | 固定的 system；`<context>` 块（时间、应用 / 窗口、选区、屏幕文字、最近状态）；整条 user 消息的排列。屏幕文字没变不重复，最近状态只带新的 |
| `ScreenLook` | 用户打开"带上屏幕"时取截图，随消息直接发给模型（现有来源都能看图） |
| `ChatSessionStore` | 对话记录（SQLite）：提问、回答、来源；不含截图与屏幕文字 |

今后要加 Agent 能力时，`ChatModel` 的工具调用契约与各来源的实现都在，在这条流水线之上加循环即可；普通问答不需要它。

App 中的 `AssistantController` 负责装配：按 `config.json` 的 `assistant` 段创建模型与会话，持有聊天面板与全局快捷键（默认 ⌘⇧Space 打开对话）；面板唤出前读一次焦点（经复制读到的选区交给聊天面板），唤出时触发 `prepare()` 并在后台给新增的记忆补算向量。聊天界面移植自 Eira。

问答评测 `AmaiQAEval`（开发用，`amai-memory qa-eval`，见 `docs/qa-eval.md`）：在真实记忆的只读副本上出题，让题目经过同一个 `AssistantSession`（不读屏幕、时钟固定），再由独立的本地模型按固定的评分规则判定。只依赖 AmaiCore、AmaiMemory 与 AmaiAssistant；Judge 用的纯文本模型由 `AmaiInference/MLXTextChatModel` 加载，不进入 App 的模型登记。

统一 Quality Benchmark `AmaiBenchmark`（开发用，`amai-bench`，见 `docs/benchmark.md`）：用合成数据与脚本化的设备活动驱动各层的正式代码（采集器、抽取管线、记忆整理、问答管线），复用 `AmaiMemoryEval` 与 `AmaiQAEval` 的评分，每个指标标明 Ground Truth 来源，支持重复运行与版本间对比。依赖所有层，但 App 不链接它。

### 2.7 重构中已落地的模块（2026-11-27，ADR-0013 / 0014 / 0015）

与上面的管线并行运行，旧管线的行为不变（例外见下面"外发闸门"与"Health / Finance"）。进度与实测数字见 [refactor-plan.md](refactor-plan.md) §13。

```text
事件触发 ──▶ ScreenCapturer ──┬─▶ RawSpool ──▶ LegacySpoolFeeder ──┐            （来源 spool，缺省）
（定时兜底）  截图 + 窗口排除   │   （旧缓冲）    按水位读取、逐帧识别    ├─▶ ObservationBridge ──▶ AmaiStore（主数据库）
                              └─▶ 窗口清单 · 逐窗口识别 · AX ───────┘    脱敏 → L4 检测 → 去重     感知数据 · 活动 · 记忆
                                  （来源 windows，批次直接推送）                                    · 笔记 · 来源关联 · 图像
                                                                                                      ▲
                       记忆生成 Agent（AmaiMemoryAgent）· 对外 MCP · 界面 · amai-store ────────────────┘ 每次读取都带访问主体
```

- **事件触发**（`AmaiPerception/Trigger/`）：零权限地轮询系统的事件计数（不读键值），识别点击、输入停顿、滚动停止、应用切换，经调度后请求一次截图；没有事件时定时兜底。
- **窗口级采集**（`AmaiPerception/Windows/`）：窗口清单、窗口级排除（被排除的窗口在截图上涂黑，旧缓冲里的画面也是）、逐窗口的变化检测、AX 整树读取（按应用分档的预算），批次经提取队列识别后交给 Bridge。数据来源由 `observations.source` 选择（`spool` 缺省 / `windows`），切换时的衔接见 `ObservationSourceHandoff`。
- **`AmaiStore`**：主数据库 `store/amai.sqlite`，不可重建（版本化迁移 `v1-observations` / `v2-derived` / `v3-images`）。
  - 感知数据：`capture`、`observation`（显示器、窗口或应用级的面）、`context`、内容块 `block`（文字识别的行与 AX 节点，按"上下文 + 文字 + 位置"去重）。
  - 派生数据：活动 `activity`、长期记忆 `memory`（含历史版本）、笔记 `note`、来源关联 `link`、Agent 运行与写入审计；记忆迁移的台账（文件版式、对应关系、导出哈希）。
  - 图像：单张 HEIC（`blob` + `<store>/blobs/`），只接受经过永久脱敏的图像（`RedactedImage`）；读取时按访问主体动态遮挡；用户删除、到期清理、孤儿清扫、规则升级后的回扫接口。**尚未接到采集路径。**
  - **隐私等级标在内容块、元数据字段与每条派生数据上**。L4 由本地规则在入库前检测；L0–L3 由记忆生成的模型给出（只能首次分类与升级，存储层强制）或用户调整。每个读取接口都要求访问主体：用户本人读全部；Amai 自己的引擎读 L4 之外的全部，含未分类；下游 Agent 必须有授权记录，只读已分类且不超过上限的内容。
- **`AmaiBridge`**：`ObservationBridge`（脱敏、逐块 L4 检测、批次与 AX 入库）、`LegacySpoolFeeder`、`RuleCloudProhibitionDetector` 已移到 `AmaiCore`；`PermanentRedaction`（落盘前永久脱敏）、`EgressImageScreening`（截图外发前的遮挡）。
- **外发闸门**（`AmaiCore.EgressGate`、`GatedChatModel`）：凭据替换 + 数据段逐行 L4 检测，失败即不发。已接入助手（屏幕上下文、记忆块、用户输入——后者可在设置中关闭——与截图）与旧整理管线的云端调用。
- **`AmaiAgent`**：Agent 运行时（预算、参数校验、工具串行、访问主体、写入审计、原生循环、脚本化执行器）。
- **`AmaiMemoryAgent`**：记忆生成 Agent 的工具目录（感知数据、活动、记忆的读写与 `classify_content`）、`MemoryWriter`（全部写入校验）、`MemoryGenerationTask`（一次运行的入口）、规划与提示词。**尚未接入 App 的定时任务。**
- **人物（ADR-0016，2026-12-06）**：`AmaiStore` 里人物是一级对象（`person` 等七张表，迁移 `v6-people` 只新增表）：稳定标识、别名、属性，与任何分区的记忆多对多关联；不按名字去重，合并只有用户能做并且可以撤销，档案归在社交分区的授权下并有自己的等级。`AmaiMemoryAgent` 增加人物工具（`search_person`、`get_person`、`create_person`、`update_person`、`link_person_memory`、`unlink_person_memory`、`merge_person`）与由用户发起的"识别人物"运行（`GenerationMode.people`，工具只有读记忆、读证据与读写人物）。对外 MCP 与内置助手不暴露人物。
- **`AmaiMemoryMigration`**：Markdown 记忆导入主数据库、导出 Markdown、往返校验、归档与恢复。单独成 target，`AmaiMemory` 不依赖主数据库（iOS 原型只链接 `AmaiMemory`）。
- **对外 MCP**：`search_observations` / `get_observation`；`search_memory` / `get_timeline` / `get_memory` 已有主数据库后端与 `get_evidence`，切换之前缺省仍读 Markdown（见 [mcp.md](mcp.md)）。
- **界面**：主窗口的活动、记忆、屏幕记录三个页面（见 §2.4「主窗口」）与隐私设置页。
- **Health / Finance**（D25）：新旧两条整理路径都取消了"只引用用户本人原话"的限制，按证据、归属与时效判断；旧管线的"医学诊断"小节仍要求用户本人的陈述。
- 感知链路不依赖任何模型：本地模型没装、抽取出错时感知文本照常保存并可检索。

（上面这一段写于 P1 结束时；图像入库、记忆生成的定时运行、记忆的编辑界面与切换已在之后的阶段落地，见 refactor-plan.md §13。）

### 2.5 横切模块

| 模块 | 职责 |
|---|---|
| Config | 采集模态开关、采样参数、排除列表、Provider 配置、存储路径、TTL；本地文件持久化 |
| PrivacyPolicy | 统一判定"当前是否应采集 / 当前数据是否可外发"：安全输入状态、排除应用 / 窗口、无痕窗口、用户暂停、外发开关 |
| PowerProfile | 根据电源（电池 / 插电）、电量、热状态、低电量模式决定采集档位（例如 Performance / Balanced / Saver / Paused），以广播方式下发给采集与抽取；重计算优先在插电时执行 |
| Storage | 目录布局与生命周期（见第 4 节） |
| Logging | 结构化日志；**禁止**记录 OCR 文本、转录文本、窗口标题等内容字段；只记录计数、耗时、错误 |
| Clock | 可注入的时间源，便于测试与回放 |

## 3. 数据契约

以下为概念定义，字段名在实现时保持一致。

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

## 4. 存储布局（提案）

```text
~/Library/Application Support/Amai/
├── config.json                 配置
├── raw/                        RawSpool：按日目录，events.jsonl + HEVC 分段 / 音频块；72 小时 TTL + 2 GB 容量上限
├── extracted/                  抽取结果（Observation / ActivitySegment），结构化存储，可清理
├── store/                      主数据库 amai.sqlite（感知数据；不可重建，见 §2.7）
├── index/                      记忆派生索引 memory.sqlite（可删除重建）与同步水位线 memory-sync.json
└── logs/                       结构化日志（不含内容字段）

<记忆目录，默认 ~/.amai/memory/，可配置>    Markdown 长期记忆，用户可直接编辑（2026-10-20 用户确认）
```

记忆目录与应用内部数据分离，强调"记忆属于用户"。路径可配置。

## 5. 进程与并发模型（提案）

- MVP 采用**单进程**菜单栏应用：采集、抽取、记忆在同一进程内以独立任务运行。理由：简单、权限只需申请一次、便于调试。
- 抽取与整理任务在后台队列执行，不阻塞采集与 UI。
- 各队列有容量上限；超限时按策略丢弃最旧的低价值数据（如重复帧）并记录计数。
- 模型推理调用必须带超时与取消；失败时事件保留在 spool 中稍后重试，达到重试上限后标记并跳过。
- 后续如需将采集拆为独立 daemon（例如为了崩溃隔离或登录即启动），作为单独的架构决策处理。

## 6. 错误与恢复

| 场景 | 行为 |
|---|---|
| 权限被撤销 | 对应采集器停止，状态显示"权限缺失"，其余模态继续 |
| 显示器 / 音频设备变化 | 采集器重新枚举设备并恢复 |
| 模型不可用（本地服务未启动、外部 API 失败） | 抽取暂停并退避重试，原始数据保留在 TTL 内；状态可见 |
| 进程崩溃 / 重启 | 从 spool 与进度标记恢复，不重复处理 |
| 磁盘空间不足 | 停止采集，提示用户；不删除记忆文件 |
| 用户外部修改记忆文件 | 监听变化并重新索引；整理时以文件内容为准 |

## 7. 模块边界检查清单

实现或评审代码时逐条确认：

- [ ] 感知层没有引入 OCR / 模型 / Markdown 相关依赖。
- [ ] 抽取层没有直接读写记忆目录，也不依赖感知层（只通过 AmaiCore 的 `PerceptionReading` 读取）。
- [ ] 记忆层不依赖任何采集或模型实现。
- [ ] 任何外部网络调用与外部程序调用（`claude -p`）都只发生在 `AmaiCloud`，只用于记忆整理与内置助手，且仅在用户在设置中确认开启云端来源后发生（ADR-0004 / ADR-0005 / ADR-0010）；抽取层没有网络调用。
- [ ] 交互式屏幕读取经过与后台采集相同的隐私策略；助手只读记忆，可读分区由 `assistant.memoryCategories` 决定。
- [ ] 不读取、不保存其他程序的凭据（Claude Code、Codex 等）；ChatGPT 令牌只经官方 SIWC 获得并存钥匙串。
- [ ] 日志中不存在内容字段。
- [ ] 所有队列 / 缓冲有上限。

## 8. 实现层约定（ADR-0002 确认后）

- 单个 Swift Package：`AmaiCore` ← `AmaiPerception` / `AmaiExtraction` / `AmaiMemory` ← `Amai`（App）。三个层 target 互不依赖，只依赖 `AmaiCore`。
- 模型运行时 `AmaiInference` 只依赖 `AmaiCore`，被抽取层与 App 使用；`AmaiCloud` 只依赖 `AmaiCore`；`AmaiAssistant` 依赖 `AmaiCore` 与 `AmaiMemory`（只读 `MemoryAPI`），不依赖感知层、抽取层和具体的模型实现（ADR-0010）。
- 重构中的新模块：`AmaiStore` 依赖 `AmaiCore` 与 GRDB；`AmaiBridge` 依赖 `AmaiCore` 与 `AmaiStore`，只面向 `AmaiCore` 的契约（`PerceptionReading`、`TextRecognizer`），不依赖感知层的实现、抽取层与任何模型。 `AmaiAgent` 只依赖 `AmaiCore`；`AmaiMemoryAgent` 依赖 `AmaiAgent` 与 `AmaiStore`；`AmaiMCP` 增加了对 `AmaiStore` 的依赖（只读打开）。 `AmaiMemoryMigration` 依赖 `AmaiMemory` 与 `AmaiStore`（迁移需要的 `AmaiMemory` 内部函数以 `package` 开放）。
- iOS（探索中）：包声明了 iOS 18，目前只有 `AmaiCore` 与 `AmaiMemory` 以库的形式提供给 `Apps/AmaiIOSPoC`（屏幕感知 PoC，见 `references/ios-screen-capture.md`）；其余 target 仍只面向 macOS，跨平台拆分尚未开始。
- `swift build` 编译；`scripts/bundle.sh` 组装 `.app`（含 MLX metallib、`amai-mcp`、Swift 运行库、签名）；`swift test` 运行不依赖 MLX 权重的测试。
- 分发：`scripts/release.sh` 以 Release 配置组装到 `.build/dist/Amai.app`、用 `scripts/verify-bundle.sh` 检查后打包，经 GitHub Releases 与 Homebrew Cask（`Penrose0v0/tap/amai`）分发；版本号唯一来源是 `Resources/Info.plist`。见 `docs/release.md`。
- 日志统一用 `os.Logger`，subsystem `com.amai.app`，category 为模块名；内容字段一律不记录。
- 外部接口（ADR-0008）：`AmaiMCP`（依赖 `AmaiMemory` 与官方 MCP Swift SDK）把 `AmaiMemory` 的只读 `MemoryAPI` 暴露为 MCP Tools；可执行文件 `amai-mcp`（`AmaiMCPServer`）由外部 Agent 以 stdio 启动，随 App 打包在 `Contents/MacOS`。它是独立的短命进程，只读 Markdown，用自己的内存索引，不与 App 通信、不读写 App 的数据库；开关与可读分区在 `config.json` 的 `mcp` 段，每次调用重新读取。App 本体不链接 MCP SDK，App 内部需要读记忆时直接用 `MemoryAPI`。接入说明见 `docs/mcp.md`。

## 9. 待确认事项

- 活动片段的时间窗口与分类体系的定稿。
- 音频采集是否进入 MVP 第一阶段，还是在屏幕流水线稳定后加入（roadmap 倾向后者）。

## 10. 后续方向（不在 MVP）

- 连续活动理解：参考无障碍电影自动解说（Audio Description）领域的方法改进时序理解，替代"逐帧描述 + 文本归纳"的两步法。
- 音频观察并入活动时间线；KV cache 复用降低每帧推理成本。
- 事件驱动截图 + 辅助功能文本优先（Screenpipe 路线），用于降低冗余采集与 OCR / VLM 成本。
- 独立采集 daemon（崩溃隔离、登录即启动）。

## 界面本地化（2026-11-05）

- 界面语言：简体中文（源语言）、English、日本語，或跟随系统。设置写入本应用偏好的 `AppleLanguages`，与 macOS 系统设置中"按 App 设置语言"是同一个设置，选择后立即生效、不需要重启：启动时主 bundle 被换成 `InterfaceLanguageBundle`，所有文字查找（`String(localized:)` 实测走非公开的 `_localizedStringForKey:value:table:localizations:`，公开入口也一并转发）转到所选语言的 `.lproj`；各界面入口套 `followsInterfaceLanguage()`，语言变化时以新 locale 重建。系统将来不再经过这些入口时，退化为按启动语言显示（需重启），不会出错。与记忆语言相互独立。
- 文字集中在 `Resources/Localizable.xcstrings`（String Catalog）。SwiftUI 文本字面量会自动查找翻译；代码中拼出来的字符串使用 `String(localized:)`。记忆内容、提示词与语言自称（"简体中文"等）不走界面本地化。
- `./scripts/localize.sh` 让编译器提取全部可本地化字符串（含插值占位符）并同步到 String Catalog，已有翻译保留，最后统一回仓库的 JSON 格式。新增界面文字后运行它，再补英文与日文翻译。
- 品牌名与 OpenAI 规定的英文按钮文字（"Continue with ChatGPT"、"Manage usage" 等）标为 `shouldTranslate: false`，各语言相同。同一中文在不同位置含义不同、日文需要不同译法时，用带 `defaultValue` 的独立键（例如时间线的离开类别 `timeline.category.idle`：日文「離席」，运行状态的"空闲"为「待機中」）。
- `Tests/AmaiCoreTests/LocalizationTests.swift` 检查每个需翻译的键都有英文与日文译文、占位符一致、日文中没有简体字，以及三种语言的权限说明齐全。界面排版用隔离预览检查：`--memory-preview <目录> --memory-preview-tour <输出目录> -AppleLanguages '(ja)'`（`--onboarding-tour` 同理；合成数据的语言跟随界面语言）。
- 日期与时间一律用系统格式化（`formatted(...)`），随界面语言显示；界面语言设置识别带地区的标签（`ja-JP`、`en-GB` 等）。
- `scripts/bundle.sh` 把 String Catalog 编译成各语言的 `.lproj` 放进 App 主 bundle，权限说明的翻译在 `Resources/InfoPlist/*.lproj`；`Info.plist` 声明 `CFBundleLocalizations`。

