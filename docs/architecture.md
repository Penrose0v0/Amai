# Amai 系统架构

> 状态：草案（2026-10-19 初版；2026-12-06 按 ADR-0017 更新）。描述整体架构、模块职责、数据契约与进程模型。技术栈选型见 [decisions/0002-tech-stack.md](decisions/0002-tech-stack.md)。
>
> **v0.3.0 起应用只运行一套架构（ADR-0017）**：窗口级感知 → Bridge → SQLite 主数据库 → 记忆生成 Agent，Markdown 是导出。这套架构来自 2026-11 的底层重构（ADR-0013 / 0014 / 0015；过程、实验与实测数字见 [refactor-plan.md](refactor-plan.md)）。v0.2.1 及更早的管线（整屏截图 → 本地视觉模型抽取 → 同步与整理写 Markdown → Markdown 浏览窗口）不再由应用创建，相关模块只留给开发工具（§2.2）；旧版用户的数据经应用内迁移进入主数据库（§2.8）。

> **Host–Client 架构（2026-12-15 起，ADR-0019 / 0020 / 0021）**：1 Host + N Clients，Host 用 Go，macOS Client 继续用现有的 Swift 实现。阶段 0–5 已在分支 `refactor/host-client` 上实现，由开关 `hostReadPath` 控制，**缺省关闭**；**正式切换尚未执行**，日常使用的仍是单进程实现。§1–§10 描述开关关闭时的 v0.3.x 单进程实现（也是现在的缺省行为）；开关打开时的进程、模块、契约与数据流见 §11。计划与各阶段的验收见 [host-client-architecture.md](host-client-architecture.md) 与 [audits/2026-12-16-host-client-acceptance.md](audits/2026-12-16-host-client-acceptance.md)。

## 1. 总览

```text
Perception 感知层                   Bridge                    AmaiStore 主数据库（SQLite）
事件触发（定时兜底）                 凭据脱敏                   感知数据 · 活动记录 · 长期记忆 · 笔记 · 人物
截图 · 窗口清单 · 窗口级排除   ──▶  逐块 L4 检测       ──▶   来源关联 · 脱敏后的图像 · 隐私等级与授权
逐窗口文字识别 · 辅助功能读取        按内容去重
原始缓冲（短期，未脱敏）             图像永久脱敏
                                                                  ▲ 工具读写              │ 每 10 分钟
                                                        记忆生成 Agent（记忆模型）         ▼
                                                                                   Markdown 导出（记忆目录）

读取方（每次读取都带访问主体）：主窗口（用户本人）· 内置助手 · 对外 MCP（按客户端授权）
横切：Config · PrivacyPolicy · PowerProfile · EgressGate（外发闸门）· Logging · Clock
```

- **主干不含任何模型**：触发 → 采集 → 文字识别与辅助功能读取 → Bridge → 主数据库。记忆模型没选、没装或出错时，屏幕记录照常保存并可检索（ADR-0013）。
- **记忆生成挂在主干之后**：记忆生成 Agent 用用户选定的记忆模型读感知数据，写活动记录与长期记忆；写入全部经代码校验。
- **主数据库是唯一的真相**（ADR-0014）；Markdown 是每 10 分钟更新一次的可读导出，不被读回——直接改导出的文件不会改变记忆，被外部改过的文件不覆盖、记为冲突。
- **读取都带访问主体**（ADR-0015）：用户本人读全部；Amai 自己的引擎读 L4 之外的全部；外部 Agent 必须有授权记录。
- AGENTS.md 的三层职责在这里的对应：感知层 = `AmaiPerception`（含不依赖模型的确定性提取）+ `AmaiBridge`；"把感知数据变成活动记录"（抽取）与长期记忆的生成、维护由同一个记忆生成 Agent 完成（ADR-0013 第 6 条），数据都在 `AmaiStore`。

内置助手（ADR-0010，2026-11-18）在这条后台流水线旁边，是只读的使用方：

```text
用户（快捷键） → 助手面板（App）
                    │
            AmaiAssistant：上下文组装 · 记忆检索 · 会话存储
              │ ChatModel            │ LiveContextReading        │ AssistantMemorySource（只读）
   AmaiInference（本地 MLX）   AmaiPerception（交互式读取）      主数据库（按助手的访问主体读取）
   AmaiCloud（云端来源）       与后台采集共用截图 / OCR / AX / 隐私策略
```

助手不写记忆、不操作其他应用。打开聊天面板之前唯一可能的操作，是辅助功能读不到选区时执行一次目标应用的菜单"拷贝"（随后恢复剪贴板）。详见 §2.6。

## 2. 模块职责

### 2.1 Perception（感知层）

| 模块 | 输入 | 输出 | 职责 |
|---|---|---|---|
| 事件触发（`Trigger/`） | 系统事件计数、应用切换 | 截图请求 | 零权限地轮询系统的事件计数（不读键值），识别点击、输入停顿、滚动停止、应用切换，经调度后请求一次截图；没有任何事件时按固定间隔兜底（默认 10 秒，可配置，按电源档位拉长）。`screen.trigger` 可改回只按固定间隔（`timer`） |
| ScreenCapture | 系统屏幕 | `PerceptionEvent(kind: .screenFrame)`、窗口批次 | ScreenCaptureKit 单帧截图，**每次截取所有已连接的显示器**（省电档同样全部截取，只拉长间隔）；每帧附显示器编号、焦点屏（前台应用面积最大的窗口所在显示器，取不到时用鼠标所在显示器；只用窗口几何）、前台应用元数据、"距上次输入秒数"；去重按显示器独立进行，用 `AmaiCore.ScreenFingerprint`（dHash 判版式 + 128×128 灰度网格判文字变化，macOS / iOS 共用）比较；显示器断开时收尾其分段并清除去重状态 |
| 窗口级采集（`Windows/`） | 截图、窗口清单、AX | 窗口批次（`CaptureBatch`） | 窗口清单与窗口级排除（被排除的窗口在截图上涂黑，原始缓冲里的画面也是）、逐窗口的变化检测（没变的窗口沿用上一次的识别结果）、逐窗口文字识别（Apple Vision）、辅助功能整树读取（按应用分档的预算；没有辅助功能权限时只靠文字识别）。批次直接推给下游（Bridge）。省电档、用户正在用助手或识别积压时不当场识别，记为待事后识别 |
| FrameStore | 截图帧 | HEVC/MP4 分段 + 帧号 | 原始缓冲里的整屏画面：每块显示器一个写入中的分段（`<时间戳>_d<显示器>.mp4`），每段 600 帧或 600 秒或尺寸变化时轮换；写入中为 `.part`，完成后改名 `.mp4` |
| AudioCapture（未实现） | 系统音频、麦克风 | `PerceptionEvent(kind: .audioChunk)` | 按语音活动切块；静音跳过；来源标记（system / mic）；两者独立开关 |
| InteractionCapture | 焦点变化、空闲时长 | `PerceptionEvent(kind: .interaction)` | 空闲时长（无需权限）、应用 / 窗口切换；**不记录按键内容** |
| 权限（`ScreenRecordingPermission`、`AccessibilityReader`） | 系统权限状态 | 授权状态 | 屏幕录制（必需）与辅助功能（可选）的状态与申请；不信任 preflight 结果，以实际采集成功与否为准 |
| RawSpool | PerceptionEvent | 落盘的原始缓冲 | 按日目录，`events.jsonl` 索引一行一个事件，payload 为视频分段；72 小时 / 2 GB 双上限（可配置），到期自动删除。**未脱敏，只短期保留**：供事后识别（`DeferredRecognizer`）取画面，升级时读完旧版留下的画面（`LegacySpoolFeeder`）。它不是屏幕记录的存储——屏幕记录在主数据库 |

设计约束：
- 可以做**不依赖模型推断的确定性提取**（文字识别、读取 AX 树，ADR-0013）；不做语义理解，不调用任何生成模型。空闲判定也不在感知层做，只记录"距上次输入秒数"。
- 每个采集器可独立启停，缺少某个权限时其余继续工作。
- 采集器必须响应 `PrivacyPolicy` 的"跳过"信号（安全输入、排除应用与窗口、用户暂停），并且 **fail-closed**：排除规则无法确认已生效时宁可丢帧。
- 采集参数（截图间隔、是否当场识别）由 `PowerProfile` 与"能否做重活"的判断统一下发。
- 时间戳使用单调时钟 + 墙钟双记录。

参考依据：Dayflow 验证了 ScreenCaptureKit 单帧截图模式低侵入且不触发系统录屏指示器（[references/dayflow.md](references/dayflow.md)）；事件驱动采集 + AX 文本参考 Screenpipe（[references/screenpipe.md](references/screenpipe.md)），触发方式、AX 预算与识别分辨率的实验依据见 refactor-plan.md §11（E1–E3）。

### 2.2 Extraction（抽取）

v0.3.0 起应用里没有独立的、基于模型的抽取层（ADR-0013、ADR-0017）：

- **确定性提取**（文字识别、辅助功能读取）在感知层完成（§2.1），经 Bridge 入库（§2.7）。
- **语义抽取**（这段时间在做什么）由记忆生成 Agent 在增量运行里完成，产出主数据库里的活动记录（§2.3）。没有可用的模型时，只按屏幕记录写不经模型的占位时间线（`FallbackTimeline`）。

**旧抽取层 `AmaiExtraction`（仅开发工具）**：v0.2.1 及更早用它把原始缓冲里的整屏画面变成活动片段——`Batcher`（15 分钟窗口）→ `FrameSelector`（每窗口最多 15 帧）→ `ScreenUnderstanding`（OCR 事实 + 本地 VLM 推断）→ `ActivitySegmenter`，结果写在 `extracted/<日期>/`。应用不再创建、也不再链接它；模块留在包里，供 `amai-bench` 的旧管线基线（[benchmark.md](benchmark.md)）与 `amai-extraction eval` 使用。旧版留下的 `extracted/` 由升级迁移只读导入（§2.8），之后由用户决定是否删除。

### 2.3 Memory（记忆）

详见 [memory.md](memory.md)。记忆由四个模块组成：

| 模块 | 职责 |
|---|---|
| `AmaiStore` | 主数据库 `store/amai.sqlite`：活动记录、长期记忆（含历史版本）、笔记、人物、来源关联、隐私等级与授权、Agent 运行与写入审计；检索、保留与删除（§2.7） |
| `AmaiMemoryAgent` | 记忆生成：工具目录、`MemoryWriter`（全部写入校验）、`MemoryGenerationTask`（一次运行）、`GenerationPlanner` / `MemoryGenerationScheduler`（增量与日终的调度，游标在主数据库） |
| `AmaiMemoryMigration` | Markdown 与主数据库之间的导入、导出（Markdown / JSON）、往返校验、归档与恢复。应用用它做定期导出，升级迁移用它导入 |
| `AmaiMemory` | Markdown 的格式类型与读写（`MemoryLibrary`、`MemoryAPI`、`SchemaMigration`、`MemoryIndex`）。运行时用在：导出的格式、助手自己的检索索引（`MemoryIndex`，输入是主数据库的记录）、迁移之前的 MCP 来源、iOS 原型。不依赖主数据库 |

运行时的行为：

- **增量运行**：约每 20 分钟一次，把新的屏幕记录整理成活动记录；长期记忆只在有明确依据时写。这段时间没有采到内容（暂停、全被隐私策略跳过）时不调用模型，只由规则写下空白时段。
- **日终运行**：覆盖完整的一天，生成、更新与合并长期记忆。
- **引擎**是用户选的记忆模型（四种来源，`MemoryGenerationEngineFactory`）：本地模型走 `NativeLoopExecutor(MLXChatModel)`，Claude 订阅走 `ClaudeCodeExecutor`（经 App 内的 `amai-agent-relay`），API Key 与 ChatGPT 订阅走 `NativeLoopExecutor(GatedChatModel(云端 ChatModel))`。云端引擎只有在用户确认过发送范围之后才有读取主数据库的授权；未确认时不调用，只写占位时间线。
- **调度的约束**：省电档、用户正在用助手时整批推迟；运行失败后退避 30 分钟；上一次查看之后系统睡过（合盖期间的短暂后台唤醒）时不启动运行，运行被系统睡眠打断时不计失败、不退避；云端失败不改用其他模型。
- **导出**：`MemoryExporter` 每 10 分钟把主数据库导出到记忆目录（没有变化的文件不重写；被外部修改过的文件不覆盖，数据库里的版本另存到 `.conflicts/`）。
- **用户的操作**（新建、编辑、确认、撤下、删除、调整隐私等级、人物的合并与关联）在主窗口里进行，经 `MemoryManagementEnvironment` 以用户本人的身份写入主数据库；用户改过的内容 Agent 不能改写。

**旧的 Markdown 整理（仅开发工具）**：`AmaiMemory` 里的 `MemoryStore`（daily 时间线区块）、`MemorySync`、`Consolidator`（日终摘要、类别路由、分区整理，ADR-0003 / ADR-0006）与评测 `AmaiMemoryEval` 是 v0.2.1 的记忆管线，应用不再创建；保留给 `amai-bench` 的旧管线基线与 `amai-memory eval`。它们的规则见 memory.md 附录 A。

设计约束：
- 所有不可重建的数据（含来源关联与隐私等级）在主数据库里；全文索引、向量、助手的检索索引都可删除重建，不是任何信息的唯一来源。
- 助手的检索索引里有记忆与活动的正文、分词与向量：用户删除记忆、活动或时间段之后，在同一个编排里把已删除的记录从索引里删掉并清除文件里的残留（`RecallIndexCleaner`，标准与主数据库相同），应用启动时也清一次；这不依赖助手是否启用。助手的对话记录不随删除清理（现有行为，见 `docs/memory.md` §7）。
- 导出的 Markdown 被外部修改时不覆盖。

### 2.4 App Shell

- **菜单栏**（面向普通用户）：一行运行状态与"记忆整理到 …"（记忆生成没有开启时显示"记忆生成未开启"）；暂停 / 继续记录；打开 Amai（主窗口）；问 Amai；设置；退出。正常运行时只显示状态，出现异常（缺权限、截图连续失败、本地模型没下载、记忆模型没确认发送范围或不可用、生成记忆连续失败、配置无效、主数据库打不开）时才列出问题与建议操作，图标同时变为警示。有新版本时图标变蓝，菜单最上方出现「更新到 vX」（见 [release.md](release.md)「应用内更新」）。引导或升级没有完成时，菜单只有"继续设置…"/"继续升级…"与退出。
- **设置窗口**（原生 ⌘,）：顶部七个标签，均为 grouped Form。
  - 通用：记录状态与暂停 / 继续、界面语言与记忆语言（见 memory.md §3.7）、Markdown 导出的位置与上次导出时间。
  - 感知：采集间隔、显示器、原始缓冲的上限，屏幕录制与辅助功能权限，不记录的内容（密码输入、排除的应用）。采集参数与排除名单在配置文件中修改，这里只读展示。
  - 模型：记忆生成的开关与状态；记忆模型（四种来源并列：本地模型、API Key、ChatGPT 订阅、Claude 订阅，只显示当前来源的配置，不标注倾向性标签）；本地模型列表（下载大小、内存占用、是否超过本机内存；下载与选用）。保存云端来源时，如果还没有对这个模型确认过发送范围，确认与保存是同一步。
  - 助手：Agent 模型（无默认值）、访问授权（六个记忆主题、活动记录、屏幕历史各一个等级上限：禁止访问 / L0 / L1 / L2，附各主题的等级示例）、语义检索模型、快捷键、辅助功能权限、对话记录删除。开放 L2 时单独确认；选用云端模型时确认一次发送范围，范围变大时重新确认。
  - 隐私：记忆生成引擎与"是否允许把图像发给云端引擎"；助手的访问授权（只读显示，在「助手」里修改）；外部 Agent 的访问授权（按客户端、按范围、带等级上限，授权记忆主题时显示该主题的等级示例；感知数据、活动与记忆的授权都由主数据库强制执行）；感知文本的保留期限与图像的实际保留期限；存储概况。
  - 运行状态：屏幕采集、感知数据、记忆生成、Markdown 导出的详细指标；菜单中出现异常时的"查看运行状态…"直接打开该页。
  - 高级：文件（Markdown 导出、数据文件夹、配置文件）；升级前的数据（只在确实留有旧数据时出现：显示占用、在访达中显示、确认后删除，见 §2.8）；诊断（重新启动、重新显示首次使用引导）。
- **首次使用引导**（2026-12-06 按 ADR-0017 重写）：全新安装首次启动时打开，六步——语言（界面语言、记忆语言）→ 会记录什么、数据去向 → 权限（屏幕录制必需、辅助功能可选）→ 记忆模型 → 助手（可选）→ 开始记录。
  - 记忆模型一步与设置里是同一个组件：四种来源并列、不预选；选定并"保存并应用"（云端来源同时确认发送范围）后记忆生成开启，或选"稍后设置"——只保存屏幕记录、不生成记忆，之后在设置的「模型」里选。
  - 完成前不采集：菜单只有"继续设置…"与"退出"；点"开始记录"才写入采集意图并开始。新授予的屏幕录制权限或改选的本地模型需要重启才生效时，完成时自动重启一次。
  - 判断新用户：`amai.onboardingCompleted` 未设置且从未记录过采集状态（`amai.captureIntent`）。有旧版数据等待迁移的安装先走升级窗口，不显示引导。
  - 隔离预览可截图检查每一步：`--memory-preview <目录> --onboarding-tour <输出目录>`（预览中授权、下载、改界面语言与完成都不生效）。
  - 引导完成之前不生成记忆，菜单里也不提示模型相关的问题。
- **升级窗口**（`UpgradeView` / `UpgradeController`）：从 v0.2.1 及更早升级后第一次启动时出现，五步——这次升级改了什么 → 备份并迁移 → 权限 → 确认记忆模型 → 重新启动。流程与失败处理见 §2.8。隔离预览里用 `--memory-preview <目录> --upgrade-tour <输出目录>` 截取每一步与迁移的各种结果（只摆状态，不执行迁移）。
- **主窗口**（菜单"打开 Amai"，2026-12-05 重新设计）：没有侧栏，窗口顶部中央一个三段的导航，对应三层信息——
  **活动**（你做了什么）、**记忆**（Amai 从你的活动里了解到了什么）、**屏幕记录**（Amai 实际看到了什么）。默认打开「记忆」。
  数据都来自主数据库，不读导出的 Markdown；界面上不出现"主数据库""记忆条目"之类的内部概念。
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
  - 截图都来自隔离预览里的合成数据（`docs/assets/main-window/`）；另有[活动详情 · 英文 · 深色](assets/main-window/activity-inspector-en-dark.png)。
  - 隔离预览（`--memory-preview <目录>`）：不打开任何数据库，主窗口与设置页的闭包接到内存里的合成数据（`src/node/macos/Sources/Amai/Preview/`：`PreviewSeed` 生成全部是编出来的内容，包含各种边界情况；`PreviewData` 按主数据库的规则读写——去重、等级、证据、合并、人物、删除时间段；`PreviewFixture` 提供 `MemoryManagementEnvironment`、`ObservationBrowserEnvironment` 与 `PrivacySettingsEnvironment`）。预览里的修改只在这次启动里有效，退出后不保留；导出 Markdown / JSON 在预览里不可用；预览不看开关 `hostReadPath`（不连接任何 Host）。`--memory-preview-tour <输出目录>` 依次截取三个页面、各记忆分类、Inspector、空状态与不同窗口大小（`MainWindowTour`；`--tour-appearance light|dark`、`--tour-only <前缀>`），`--tour-only flow` 在真实窗口里走查证据跳转、助手引用跳转、编辑、删除与隐私调整并把结果记进 `tour.log`。`--preview-recording paused|generation-off` 用来看活动页的另外两种状态。`--preview-scale empty|large` 换成空库或数据很多的合成数据（几百条记忆、十几个项目、几十份人物档案），用来检查空状态与大量数据下的排版；`--tour-only flow` 还会检查 Inspector 的连续开合与三个页面的方向键（往窗口发真实的按键）。预览里的设置窗口只有模型页：`-preview-model-source local|apiKey|chatgptPlan|claudeCode` 直接选中一个来源，`-preview-claude ok|loggedOut|missing` 给出 Claude Code 的检测结果（预览不启动外部程序、不读钥匙串）。
- 不包含业务逻辑；通过各层公开接口工作（`AppModel` 是装配根）。原来写在 `AppModel` 里的几段逻辑已归位（host-client-architecture §8.3 的 1.7）：能否做重活 `HeavyWorkPolicy`（AmaiPerception）、文本与图像的保留清理 `RetentionJobs` 与时间段删除的跨存储编排 `EraseCoordinator`（AmaiStore）、启动维护 `StartupMaintenance`（AmaiBridge）、Markdown 定期导出 `MarkdownExportJob`（AmaiMemoryMigration）。仍留在 `AppModel` 的有：引擎授权同步与调度器启停、菜单问题列表与运行状态的推导、采集意图的持久化（审计见 `docs/audits/2026-12-15-host-client/audit-app-assistant-mcp.md` §1.4）。

### 2.6 模型运行时与内置助手（ADR-0010、ADR-0011，2026-11-18）

**模型运行时（`AmaiInference`）**

| 模块 | 职责 |
|---|---|
| `LocalModelRuntime` / `LocalModelHost` | 每个本地模型标签在进程内只有一个持有者；记忆生成与助手选了同一个模型时共用一份权重。按需加载、空闲 5 分钟卸载、内存压力卸载（用户刚对话过时暂缓）。助手的本地对话模型例外（参考 Eira）：启动时后台预加载并常驻，只在 critical 内存压力时释放；向量模型随之常驻 |
| `InferenceGate` | 本机推理的串行闸门，交互式请求先于后台请求出队。后台任务在开始一批工作前检查最近是否有交互式请求，有则推迟 |
| `MLXModelProvider` | 单次调用，每次新建会话。应用里不再有调用方（旧的抽取与整理用它），留给开发工具 |
| `MLXChatModel` | 对话：流式、跨轮复用 KV cache；`prepare` 可以在用户提交之前把已确定的前缀算进缓存。一次性请求（快速操作）不读写对话的缓存 |
| 前缀缓存（`LocalModelHost`） | 纯文字的对话请求（普通问答，以及带工具的多轮调用——记忆生成的负载）：自己持有 KV cache 与 token 账本，每次把调用方给的完整消息列表渲染成 token，按 token 比较只处理新增部分。预填充做在上一轮缓存的副本上，作废时不需要回退（Gemma 的滑动窗口层超过窗口后不能回退）。带工具时另留一份"提示词处理完、生成之前"的副本：模型的输出不能被对话模板原样渲染回来时（调用前说了话、结束符不同），从这份副本接着算，只重算模型上一轮的输出。本轮交互里有图片的请求与一次性请求交给 mlx-swift-lm 的 `ChatSession`（它在 3.32.3 上对带掩码的输入每轮整段重算，且自己另存一份对话记录，所以带工具的纯文字请求不交给它） |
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
| `VisionTextRecognizer` | Apple Vision OCR。契约 `TextRecognizer` 在 AmaiCore，后台采集（逐窗口识别、事后识别）与交互式读取用同一个实现 |
| OCR 结果复用 | 画面哈希与上一次识别时基本相同、且在 90 秒内，直接返回上次的文字。交互式读取的 OCR 只在助手面板唤出时进行（后台采集的逐窗口识别是另一条路径，见 §2.1） |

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
| `MemoryRecall` | 调用模型之前检索记忆：问题里的日期取那几天的时间线（逐条作为候选），加上混合检索的结果，按 token 预算（默认 4K）依优先级选取并去重（ADR-0012）；限定日期时结果只保留那几天的；给过的条目不重复给。只经过 `AssistantMemorySource`：应用里是 `DatabaseMemorySource`（从主数据库检索，按助手的访问主体重新读取，见 memory.md §6.1），隔离预览与问答评测里是 Markdown 上的 `MemoryAPI` |
| `DateMentions` | 用规则认出问题里的日期（中英日；单独的某天与一段时间） |
| `ContextBuilder` | 固定的 system；`<context>` 块（时间、应用 / 窗口、选区、屏幕文字、最近状态）；整条 user 消息的排列。屏幕文字没变不重复，最近状态只带新的 |
| `ScreenLook` | 用户打开"带上屏幕"时取截图，随消息直接发给模型（现有来源都能看图） |
| `ChatSessionStore` | 对话记录（SQLite）：提问、回答、来源；不含截图与屏幕文字 |

今后要加 Agent 能力时，`ChatModel` 的工具调用契约与各来源的实现都在，在这条流水线之上加循环即可；普通问答不需要它。

App 中的 `AssistantController` 负责装配：按 `config.json` 的 `assistant` 段创建模型与会话，持有聊天面板与全局快捷键（默认 ⌘⇧Space 打开对话）；面板唤出前读一次焦点（经复制读到的选区交给聊天面板），唤出时触发 `prepare()` 并在后台给新增的记忆补算向量。聊天界面移植自 Eira。

问答评测 `AmaiQAEval`（开发用，`amai-memory qa-eval`，见 `docs/qa-eval.md`）：在真实记忆的只读副本上出题，让题目经过同一个 `AssistantSession`（不读屏幕、时钟固定），再由独立的本地模型按固定的评分规则判定。只依赖 AmaiCore、AmaiMemory 与 AmaiAssistant；Judge 用的纯文本模型由 `AmaiInference/MLXTextChatModel` 加载，不进入 App 的模型登记。

统一 Benchmark `AmaiBenchmark`（开发用，`amai-bench`，见 `docs/benchmark.md`；2026-12-13 重新设计）：四个评价维度（完整性、正确性、资源效率、下游有效性）、十五个评价项。用带事实 ID 的合成场景与控制变量的压力实验驱动应用正式运行的代码——事件触发与窗口级采集、Bridge、主数据库（概览、检索、访问控制）、记忆生成、助手问答——模拟的只有操作系统一侧；按事实追踪信息漏斗（从屏幕到问答的十级），每个指标标明 Ground Truth 来源，隐私违规是硬性条件，不计算总分。旧版评测与 v0.2.1 的旧管线基线在 `Legacy/`（`amai-bench legacy`），复用 `AmaiMemoryEval` 与 `AmaiQAEval`。为了观测 Agent 实际读到的内容，`AmaiAgent.AgentTool` 多了一个旁听用的 `observed(by:)`，应用不使用。依赖所有层，但 App 不链接它。

### 2.7 主数据库、Bridge 与记忆生成（ADR-0013 / 0014 / 0015 / 0016）

这是应用运行的唯一一条管线（ADR-0017）。分阶段落地的过程与实测数字见 [refactor-plan.md](refactor-plan.md) §13–§14。

```text
事件触发 ──▶ ScreenCapturer ──┬─▶ 窗口清单 · 逐窗口识别 · AX ──（CaptureBatch，未脱敏）──▶ Sealer（AmaiSealing）
（定时兜底）  截图 + 窗口排除   │                                                     脱敏 → L4 判定 → 存储上限
                              │                                                     图像：永久脱敏 → HEIC
                              └─▶ RawSpool（短期原始缓冲）                                    │（SealedBatch / SealedImage）
                                    └─▶ DeferredRecognizer（事后识别）─（RecognitionCompletion）─┤
                                                                                              ▼
                                                     AmaiStore（主数据库）：墓碑 → 幂等 → 去重 → 写入；未声明 L4 判定的按 L4 保存
                                                     感知数据 · 活动 · 记忆 · 笔记 · 人物 · 来源关联 · 图像
                                                                                              ▲ 每次读取都带访问主体
                       记忆生成 Agent（AmaiMemoryAgent）· 对外 MCP · 内置助手 · 主窗口 · amai-store ──────┘
```

- **感知到入库**（host-client-architecture §8.3 的 1.5，2026-12-15）：分成**封装**与**入库**两段。采集器把窗口批次（`CaptureBatch`，未脱敏，只在内存里）推给 `WindowBatchIngest` → `ObservationBridge`，后者先交给 `AmaiSealing.Sealer` 封装（标题、识别文字、AX 文字逐段凭据脱敏，AX 逐节点与整段两遍；逐块与标题做 L4 规则判定；存储上限与截断），得到不含任何未脱敏内容的 `SealedBatch`（AmaiCore；字段与 `src/proto/amai/v1/ingest.proto` 一一对应，编解码在 `AmaiSealing`），再交给存储层的 `AmaiDatabase.write(_:origin:)` 入库（墓碑、幂等、按内容去重、一个事务；批次没有声明 L4 规则版本时全部按 L4 保存）。画面在有界队列里由 `ImageSealing` 封装（放上与窗口对齐的画布 → 按未脱敏的识别原文与密码框永久脱敏 → HEIC 编码，做不成就是 withheld），再经 `AmaiDatabase.ingestImage` 同屏去重后落盘——进程内图像与文字分开交付，契约里对应 `ImageRef` 与先行上传的图像字节。当场没识别的窗口由 `DeferredRecognizer`（1.6 起在 `AmaiSealing`，设备侧）在允许做重活时从原始缓冲补做识别，同样先封装（`Sealer.sealRecognition`、`ImageSealing`），再经 `RecognitionCompletionSink`（AmaiCore 的协议，进程内由 `ObservationBridge` 实现）以已封装的补写（`RecognitionCompletion`）入库；它不直接访问存储。阶段 1 里等待中的任务仍记在主数据库的 `deferred_ocr`（schema 未变），所以这个接口还包括取出与推迟两项。开关 `hostReadPath` 打开时（阶段 5），批次的接收方换成 `AmaiHostIngest` 的 `OutboxBatchIngest`：同样先经 `Sealer` / `ImageSealing` 封装，然后写进设备上的发件箱、经 `IngestService` 交给 Host，本机主数据库不写感知数据；等待事后识别的任务也在发件箱里。只在采集设备上有意义的两项（原始缓冲的位置、事后识别的裁剪范围）作为本机字段随批次进入存储（schema 未变），不进入契约。
- **`AmaiStore`**：主数据库 `store/amai.sqlite`，不可重建，版本化迁移（最新为 `v7-p6-recheck-l0`：分类标准 p6 的数据迁移，把旧标准下由模型给出的 L0 改回未分类，只改数据，见 ADR-0018）。
  - 感知数据：`capture`、`observation`（显示器、窗口或应用级的面）、`context`、内容块 `block`（文字识别的行与 AX 节点，按"上下文 + 文字 + 位置"去重）。文本默认永久保留，可在「隐私」里改成只保留一段时间。
  - 派生数据：活动 `activity`、长期记忆 `memory`（含历史版本）、笔记 `note`、人物（`person` 等）、来源关联 `link`、Agent 运行与写入审计；记忆迁移的台账（文件版式、对应关系、导出哈希）。
  - 图像：单张 HEIC（`blob` + `store/blobs/`），只接受经过永久脱敏的图像（采集路径是已封装的 `EncodedImage`，回扫与合成数据用未编码的 `RedactedImage`）；读取时按访问主体动态遮挡；默认保留 30 天（`observations.imageRetentionDays`），到期清理、用户删除、孤儿清扫。
  - **隐私等级标在内容块、元数据字段与每条派生数据上**。L4 由本地规则在入库前检测；L0–L3 由记忆模型给出（只能首次分类与升级，存储层强制）或用户调整；含义按分类标准 p6，即合理可预见的伤害及其发生概率（ADR-0018）。每个读取接口都要求访问主体：用户本人读全部；Amai 自己的引擎读 L4 之外的全部，含未分类；下游 Agent 必须有授权记录，只读已分类且不超过上限的内容。
  - "数据库是记忆的真相"的标记（`cursor` 表的 `memory.truth.database`）存在数据库自己里：全新安装建库时写下，旧版用户由升级迁移在校验通过后写下（§2.8）。
- **`AmaiSealing`**（只依赖 `AmaiCore`，设备侧）：`Sealer`（文字的封装）、`DeferredRecognizer`（事后识别）、`ImageSealing` 与 `PermanentRedaction`（图像的永久脱敏与编码）、`SealedBatch` / `RecognitionCompletion` 与 protobuf 二进制的相互转换（手写的最小线格式实现，与 Go 的生成代码交叉核对过）。L4 的规则检测 `RuleCloudProhibitionDetector` 与凭据规则 `SecretRedactor` 在 `AmaiCore`。
- **`AmaiBridge`**（进程内的入库路径）：`ObservationBridge`（封装 → 入库，统计；事后识别补写的接收方）、`WindowBatchIngest`（图像队列）、`EgressImageScreening`（截图外发前的遮挡）、`LegacySpoolFeeder`（只在升级后读完旧版留在原始缓冲里的整屏画面，以及开发工具）。
- **按需隐私分类（`AmaiPrivacy`）**：Bridge 不做 LLM 分类。记忆生成每次运行对实际读到的感知数据分类；对外 MCP 命中未分类内容时先分类再交付（[mcp.md](mcp.md)）。分类用记忆模型，云端模型只在它有引擎授权时调用；记忆模型是本地模型时不自动分类，由 Agent 用 `classify_content` 定级。
- **外发闸门**（`AmaiCore.EgressGate`、`GatedChatModel`）：凭据替换 + 数据段逐行 L4 检测，失败即不发。接在助手（屏幕上下文、记忆块、用户输入——后者可在设置中关闭——与截图）与记忆生成的原生循环（本地、API Key、ChatGPT 订阅）上；Claude 订阅经内部 MCP 入口读取，由存储层按访问主体过滤 L4。
- **`AmaiAgent`**：Agent 运行时（预算、参数校验、工具串行、访问主体、写入审计、原生循环、脚本化执行器）。`AmaiAgentMCP`：Claude Code 作为执行器时的内部 MCP 入口，转接进程 `amai-agent-relay` 随 App 打包。
- **`AmaiMemoryAgent`**：见 §2.3。工具目录包括感知数据的概览与检索、活动与记忆的读写、`classify_content` 与人物工具。
- **人物（ADR-0016，2026-12-06）**：`AmaiStore` 里人物是一级对象（`person` 等七张表，迁移 `v6-people` 只新增表）：稳定标识、别名、属性，与任何分区的记忆多对多关联；不按名字去重，合并只有用户能做并且可以撤销，档案归在社交分区的授权下并有自己的等级。`AmaiMemoryAgent` 增加人物工具（`search_person`、`get_person`、`create_person`、`update_person`、`link_person_memory`、`unlink_person_memory`、`merge_person`）与由用户发起的"识别人物"运行（`GenerationMode.people`，工具只有读记忆、读证据与读写人物）。对外 MCP 与内置助手不暴露人物。
- **对外 MCP**：`amai-mcp` 跟随数据库里的真相标记，标记写下之后从主数据库读取活动与记忆，权限按客户端的授权记录判断；屏幕文字经 `search_observations` / `get_observation`（见 [mcp.md](mcp.md)）。
- **界面**：主窗口的活动、记忆、屏幕记录三个页面（§2.4「主窗口」）与隐私设置页。
- **Health / Finance**（refactor-plan §7 D25）：不设"只引用用户本人原话"的类别级限制，按证据、归属与时效判断。

### 2.8 安装状态与升级（ADR-0017，模块 `AmaiUpgrade`）

**启动时判定安装状态**（`InstallationState`，`AppModel.init`），只看主数据库里的标记与磁盘上有没有旧数据：

| 状态 | 条件 | 启动时做什么 |
|---|---|---|
| 全新 `fresh` | 没有标记，也没有旧数据 | 建库后**立即**写下标记，然后才启动其余流程（先于第一次 Markdown 导出：否则导出写下文件后崩溃，下次启动会把导出当成待迁移的旧记忆） |
| 需要迁移 `needsMigration` | 没有标记，但记忆目录里有 Markdown 文件或 `extracted/` 里有片段文件；或迁移日志显示上一次迁移被中断 | 不采集、不建库，不启动记忆生成、导出与助手（新版本检查照常），只显示升级窗口 |
| 已在新架构 `current` | 标记已写 | 正常启动 |
| 主数据库不可用 `databaseUnusable` | 数据库文件存在但打不开或读不出标记 | 不当作全新安装，也不在它上面迁移；原文件原样保留，菜单与主窗口报告错误 |

**应用内迁移**（`UpgradeMigration`，升级窗口的第二步；代码已并入发布分支，三种安装情形下的验证尚未完成，状态见 [roadmap.md](roadmap.md)「v0.3.0 发布准备」）。迁移日志在 `<Application Support>/Amai/upgrade-journal.json`，每一步开始之前写入，进程在任何一步被杀掉都能恢复：

1. **预检**：没有迁移过、记忆目录可读、磁盘空间够；旧布局的记忆目录先迁到 Schema v1（`SchemaMigration`）。记忆目录里不归迁移管的文件（不是分区文件也不是 daily 的文件，以及符号链接）会列给用户，确认后才继续——这些文件不迁入，也不改动或删除。
2. **备份**：`upgrade-backup-<时间>/`（配置文件副本、已有主数据库的快照、记忆目录与 `extracted/` 的逐文件 SHA-256 清单）；记忆目录归档到 `<记忆目录>/.archive/pre-sqlite-<时间>/`。
3. **演练**：在全新的临时库里导入并逐条往返校验（`MemoryMigrationVerifier`）。发现阻止迁移的差异时到此为止，正式库不动。
4. **导入**正式库。
5. **完整性校验**：`quick_check`、数量与演练一致、源文件哈希未变。
6. **合并与对齐**：合并影子数据（`ShadowReconciliation`）；把记忆生成的游标对齐到导入的旧时间线末尾，避免重新处理已经整理过的日子。
7. **写标记**（提交点）。
8. **导出 Markdown**。

- **失败与中断**：提交点之前任何一步失败或进程被中断，主数据库恢复到迁移前的状态（恢复快照，或删除迁移创建的库）；源数据（记忆目录除新增的归档外、`extracted/`、配置文件）不被改动，旧版本仍可直接读取——等待迁移的安装启动时也不按新格式重写 `config.json`。被中断的迁移在下次启动时先恢复再继续。提交点之后不回滚，未完成的导出在下次启动第一次导出之前补做。
- **失败时用户的出路**：重试、复制诊断信息（只有步骤、数量、错误类型、文件名与行号，不含记忆内容）、查看备份、下载旧版本或退出。迁移成功之前不记录屏幕。
- **迁移之后**：记忆生成先关闭；用户在升级窗口里确认记忆模型（预先选中原来的来源；云端模型同时确认新的发送范围）后才开启，选"稍后设置"则只保存屏幕记录。完成后重新启动一次，旧版留在原始缓冲里、还没入库的整屏画面由 `LegacySpoolFeeder` 读完（只读到窗口级采集开始的时刻为止，往回最多 `observations.backfillHours`，默认 24 小时）。
- **不删除旧数据**：`extracted/`、`snapshots/`、记忆归档、升级备份与旧的 Markdown 索引留在磁盘上。`UpgradeRemnants` 列出它们的占用，用户在「设置 → 高级」确认后删除；在主窗口里删除一段时间的记录不会改动这些副本。
- **开发与事后回滚**：`amai-store memory-switch plan|execute|rollback|restore-shadow`（命令行，要求应用已退出）保留；其中 `execute` 走的是同一个 `UpgradeMigration`。

### 2.5 横切模块

| 模块 | 职责 |
|---|---|
| Config | `config.json`（`ConfigStore`）：采集参数与排除列表、记忆目录与记忆语言、记忆模型（键名 `consolidationModel` 为兼容保留）、本地模型（`extraction.modelTag`，键名来自旧架构，其余两个字段只为旧版本兼容而原样读写）、`observations`（保留期限、是否保存图像等；`source` 与 `enabled` 不再被应用读取，固定为窗口级采集、总是入库）、`memoryGeneration`（开关、确认过发送范围的云端引擎、首次回溯范围；文件里没有 `enabled` 时按开启处理，引导与升级流程会显式写入）、`assistant`、`mcp`。缺字段补默认值、未知键忽略；JSON 损坏或值非法时回退默认值并提示 |
| PrivacyPolicy | 统一判定"当前是否应采集 / 当前数据是否可外发"：安全输入状态、排除应用 / 窗口、无痕窗口、用户暂停、外发开关 |
| PowerProfile | 根据电源（电池 / 插电）、电量、热状态、低电量模式决定采集档位（例如 Performance / Balanced / Saver / Paused），以广播方式下发给采集；文字识别、记忆生成等重活在省电档与用户使用助手时推迟 |
| Storage | 目录布局与生命周期（见第 4 节） |
| Logging | 结构化日志；**禁止**记录 OCR 文本、转录文本、窗口标题等内容字段；只记录计数、耗时、错误 |
| Clock | 可注入的时间源，便于测试与回放 |

## 3. 数据契约

主数据库里三层数据的表与字段见 §2.7 与 refactor-plan.md §4；窗口批次的契约是 `AmaiCore.CaptureBatch`。下面是 `AmaiCore` 里的概念定义：`PerceptionEvent` 仍是原始缓冲的索引格式；`Observation` 与 `ActivitySegment` 是旧抽取层（§2.2）的输出格式，应用运行时不再产生，升级迁移与开发工具仍读它们。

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

```text
~/Library/Application Support/Amai/
├── config.json                 配置
├── store/                      主数据库 amai.sqlite 与脱敏后的图像 blobs/：屏幕记录、活动、记忆、笔记、人物、授权。不可重建
├── raw/                        原始缓冲：按日目录，events.jsonl + HEVC 分段；未脱敏，72 小时 + 2 GB 上限，到期自动删除
├── index/                      助手的检索索引 assistant-recall.sqlite（可重建）与对话记录 assistant.sqlite（不可重建，只存在这里）
├── claude-cli/                 调用 Claude Code 时的工作目录
├── logs/                       结构化日志（不含内容字段）
├── upgrade-journal.json        升级迁移的日志（只有步骤与数量）
│
│  以下只在从 v0.2.1 及更早升级的安装上存在，迁移后不再读写，由用户在「设置 → 高级」里删除：
├── extracted/                  旧抽取层的结果（全新安装上是一个空目录）
├── snapshots/                  旧整理的改写前快照
├── upgrade-backup-<时间>/      升级前的备份（配置副本、数据库快照、哈希清单）
└── index/memory.sqlite 等      旧 Markdown 记忆的索引与同步、整理状态

<记忆目录，默认 ~/.amai/memory/，可配置>    Markdown 导出，每 10 分钟更新；.conflicts/ 是被外部改过而没有覆盖的文件对应的数据库版本，
                                            .archive/ 是迁移前的归档（升级的安装）
```

- 主数据库在 Application Support 里，记忆目录里的 Markdown 是导出：卸载时 `brew uninstall --zap` 会删除前者、保留后者（见 [release.md](release.md)）。
- 记忆目录的路径可配置（`memory.root`）。

## 5. 进程与并发模型

- **单进程**菜单栏应用：采集、Bridge 入库、记忆生成的调度、导出与助手在同一进程内以独立任务运行。例外是两个随 App 打包的短命进程：`amai-mcp`（外部 Agent 以 stdio 启动）与 `amai-agent-relay`（记忆模型是 Claude 订阅时由 Claude Code 启动，转接到 App 进程里的内部 MCP 入口）。
- 文字识别、图像脱敏、记忆生成与导出在后台任务里执行，不阻塞采集与 UI。
- 各队列有容量上限（未脱敏的画面只在有界队列里）；识别跟不上时记为待事后识别，不丢窗口记录。
- 模型调用带预算、超时与取消；记忆生成失败时游标不动，退避后重试同一段时间。
- 流式模型调用的瞬时失败（网络错误、HTTP 408/429/5xx、流在结束之前中断）由原生循环在一轮之内重试：错误经 `AmaiCore.TransientFailure` 说明自己是否瞬时，默认最多重试 2 次，指数退避加抖动，遵守 `Retry-After`（超过 60 秒的不在这次运行里重试）。一轮模型调用在成功返回之前不执行任何工具，所以整轮重放不会重复执行工具或重复写入。鉴权、参数错误、内容被拒等不重试。重试用尽与不可重试的失败进入同样的退避，运行记录与日志里分开（`modelFailureTransient`）。助手只在输出第一段文字之前重发一次。
- 后续如需将采集拆为独立 daemon（例如为了崩溃隔离或登录即启动），作为单独的架构决策处理。
- 以上是开关 `hostReadPath` 关闭时（缺省）的进程模型。打开时的进程模型见 §11.1。

## 6. 错误与恢复

| 场景 | 行为 |
|---|---|
| 屏幕录制权限缺失或被撤销 | 不记录，菜单提示并给出授权入口；已有的记录仍可查看 |
| 没有辅助功能权限 | 只靠文字识别记录；助手读不到选区 |
| 显示器变化 | 采集器重新枚举显示器，断开的显示器收尾其分段 |
| 记忆模型不可用（本地模型没下载、云端没确认发送范围、调用失败） | 屏幕记录照常保存；只写不经模型的占位时间线，菜单与运行状态页说明原因；云端失败不改用其他模型，稍后重试 |
| 进程崩溃 / 重启 | 先恢复写入中的视频分段，再恢复采集；记忆生成从游标继续，上次停在 running 的运行记录先收尾为失败（`interrupted`）；被中断的升级迁移先恢复现场（§2.8） |
| 主数据库打不开 | 不记录、不迁移，原文件原样保留并报告（§2.8） |
| 用户在外部修改了导出的 Markdown | 不覆盖该文件，数据库里的版本另存到 `.conflicts/`；修改不会进入记忆 |

## 7. 模块边界检查清单

实现或评审代码时逐条确认：

- [ ] 感知层只做确定性提取（文字识别、AX），没有引入生成模型、主数据库或 Markdown 相关依赖。
- [ ] `AmaiSealing` 只依赖 `AmaiCore`；`AmaiBridge` 只面向 `AmaiCore` 的契约，不依赖感知层的实现与任何模型。未脱敏的数据（`CaptureBatch`）不越过封装：存储只接收 `SealedBatch`、`SealedImage`、`RecognitionCompletion`。
- [ ] 只有 `AmaiStore` 直接读写主数据库；每个读取接口都带访问主体。
- [ ] App 不链接 `AmaiExtraction` 与 `AmaiMemoryEval`（ADR-0017）。
- [ ] 外部网络调用与外部程序调用（`claude`）只用于记忆生成、按需隐私分类与内置助手，且仅在用户确认过该云端来源的发送范围之后发生（ADR-0004 / 0005 / 0010 / 0015）；发给云端的内容经过外发闸门或存储层的 L4 过滤。
- [ ] 交互式屏幕读取经过与后台采集相同的隐私策略；助手只读记忆，以下游主体 `assistant` 读取，授权（`assistant.memoryAccess`，每个范围一个等级上限）写在授权表里由存储层执行。
- [ ] 不读取、不保存其他程序的凭据（Claude Code、Codex 等）；ChatGPT 令牌只经官方 SIWC 获得并存钥匙串。
- [ ] 日志中不存在内容字段。
- [ ] 所有队列 / 缓冲有上限。

## 8. 实现层约定

单个 Swift Package，依赖方向在包层面强制（`src/node/macos/Package.swift`）。

| Target | 职责 | 依赖（包内） | App 是否链接 |
|---|---|---|---|
| `AmaiCore` | 数据契约（含已封装批次）、时钟、日志、路径、外发闸门、凭据与 L4 规则、图像编解码与涂黑 | — | 是 |
| `AmaiPerception` | 采集、触发、窗口级采集、确定性提取、原始缓冲、隐私策略、交互式读取 | Core | 是 |
| `AmaiInference` | 本地模型运行时（MLX） | Core | 是 |
| `AmaiInferenceWire` / `AmaiInferenceService` / `AmaiInferenceClient` | 推理服务的线上格式、服务端（`amai-inference`，`AmaiInferenceServer`）与客户端（`RemoteChatModel`）；接口以 `ChatModel` 为准（E20） | Core（/ Inference） | 服务端是独立可执行文件，随 App 打包 |
| `AmaiStore` | 主数据库 | Core（GRDB） | 是 |
| `AmaiSealing` | 封装：凭据脱敏、L4 判定、图像永久脱敏与编码、契约的二进制编解码；事后识别（设备侧） | Core | 是 |
| `AmaiBridge` | 进程内的入库路径（封装 → 入库）、图像队列、事后识别补写的入库、旧缓冲供数 | Core、Sealing、Store | 是 |
| `AmaiPrivacy` | L0–L3 按需分类 | Core、Store、Cloud | 是 |
| `AmaiProtocol` | `src/proto/amai/v1` 的 swift-protobuf 生成代码（不手改） | — （swift-protobuf） | 是 |
| `AmaiHostClient` | Go Host 的协议客户端：Unix socket 上的 Connect 一元调用与服务端流、设备身份（本地令牌或设备密钥）、错误、超时与取消（host-client-architecture §8.7） | Core、Protocol | 是 |
| `AmaiHostSupervisor` | 一体形态下启动与监管 `amai-host`、`amai-inference`：布局与 socket 路径、接管、握手、退避重启、按需 Host 的交接（host-client-architecture §8.8） | HostClient | 是 |
| `AmaiHostReadPath` | 阶段 4 的读路径：界面接口的协议实现，开关 `hostReadPath` 默认关闭 | Core、HostClient、Protocol、Store、MemoryUI、MemoryMigration | 是 |
| `AmaiHostIngest` | 阶段 5 的摄入 Client（同一个开关）：持久化的有界发件箱（只存已封装的内容）、上传器（`HEAD` / `PUT` 图像、`Submit`、逐条结论、缺口、墓碑）、采集批次与事后识别的接收方（host-client-architecture §8.3 阶段 5） | Core、Sealing、HostClient、Protocol、GRDB | 是 |
| `AmaiAgent` / `AmaiAgentMCP` | Agent 运行时；Claude Code 的内部 MCP 入口 | Core（/ Agent、MCP SDK） | 是 |
| `AmaiMemoryAgent` | 记忆生成的工具、任务与调度 | Core、Agent、Store | 是 |
| `AmaiMemory` | Markdown 格式与读写、检索索引 | Core（GRDB） | 是 |
| `AmaiMemoryMigration` | Markdown ↔ 主数据库的导入、导出、校验、归档 | Core、Memory、Store | 是 |
| `AmaiUpgrade` | 安装状态判定、应用内迁移、升级后遗留数据的清理 | Core、Memory、Store、MemoryMigration、MemoryAgent | 是（`amai-store` 共用） |
| `AmaiMemoryUI` | 主窗口三个页面与隐私设置页 | Core、Memory、Store、MemoryMigration | 是 |
| `AmaiCloud` | 云端与订阅来源的客户端、钥匙串 | Core | 是 |
| `AmaiAssistant` | 助手的逻辑（不含界面） | Core、Memory、Store | 是 |
| `AmaiMCP` / `AmaiMCPServer` | 对外只读 MCP（`amai-mcp`）；开关打开时换成 `amai-host mcp` 的薄转发（§11.1） | Core、Memory、Store、Privacy、Cloud、HostClient（MCP SDK） | 否（独立可执行文件，随 App 打包） |
| `AmaiAgentRelay` | `amai-agent-relay` | AgentMCP | 否（独立可执行文件，随 App 打包） |
| `AmaiExtraction` | 旧抽取层（§2.2） | Core、Inference | 否，仅开发工具 |
| `AmaiMemoryEval`、`AmaiQAEval`、`AmaiBenchmark`、`AmaiPrivacyEval` | 评测 | — | 否，仅开发工具 |
| `amai-store`、`amai-memory`、`amai-extraction`、`amai-bench`、`amai-agent` | 开发用命令行 | — | 不随 App 分发 |

- iOS（探索中）：包声明了 iOS 18，目前只有 `AmaiCore` 与 `AmaiMemory` 以库的形式提供给 `src/node/ios-poc`（屏幕感知 PoC，见 `references/ios-screen-capture.md`）；其余 target 仍只面向 macOS，跨平台拆分尚未开始。
- `swift build` 编译；`scripts/bundle.sh` 组装 `.app`（缺省是开发变体 "Amai Dev"，`AMAI_VARIANT=official` 是正式身份，见 `docs/switch-to-host.md`；含 MLX metallib、`amai-mcp`、`amai-agent-relay`、`amai-inference`、经 `scripts/build-host.sh` 构建的 Go `amai-host`、Swift 运行库、签名）；`swift test` 运行不依赖 MLX 权重的测试。
- 分发：`scripts/release.sh` 以 Release 配置组装到 `.build/dist/Amai.app`、用 `scripts/verify-bundle.sh` 检查后打包，经 GitHub Releases 与 Homebrew Cask（`Penrose0v0/tap/amai`）分发；版本号唯一来源是 `src/node/macos/Resources/Info.plist`。安装与升级用 `scripts/verify-instance.sh` 在隔离环境里验证。见 `docs/release.md`。
- 日志统一用 `os.Logger`，subsystem `com.amai.app`，category 为模块名；内容字段一律不记录。
- 外部接口（ADR-0008、ADR-0015）：可执行文件 `amai-mcp`（`AmaiMCPServer`）由外部 Agent 以 stdio 启动，是独立的短命进程，不与 App 通信；总开关在 `config.json` 的 `mcp.enabled`，每次调用重新读取。数据库里有真相标记时从主数据库读取，权限按客户端的授权记录判断，并可为按需分类写回等级；没有标记（旧版数据尚未迁移）时只读 Markdown，按 `mcp.categories` 开放分区。接入说明见 `docs/mcp.md`。

## 9. 待确认事项

- 音频采集的时机与范围（roadmap 的 M5，未开始）。
- 原始缓冲的去留：事后识别改用别的画面来源之后，可以不再写整屏录屏（refactor-plan.md §14.4）。

## 10. 后续方向（不承诺）

- 音频观察并入活动时间线。
- 实时识别的触发与沿用策略（减少重复识别，降低采集时的 CPU 占用）。
- ~~独立采集 daemon（崩溃隔离、登录即启动）~~：由 Host–Client 架构取代（§11）。

## 11. Host–Client 的实现（开关 `hostReadPath`，缺省关闭）

2026-12-15 确认方向（ADR-0019、0020、0021），2026-12-15–16 在分支 `refactor/host-client` 上实现阶段 0–5。
**开关缺省关闭；关闭时应用与 v0.3.x 相同，是 §1–§10 描述的单进程实现。正式切换（日常实例改由 Go Host 持有主数据库）尚未执行。**
阶段的计划、验收与没有做的事项见 [host-client-architecture.md](host-client-architecture.md) §8.3、§8.7、§8.8 与验收报告。

不变的：记忆算法、提示词、工具定义、隐私等级体系、主数据库的数据模型（ADR-0014、0015、0016、0018），以及数据目录、图像路径规则、Markdown 导出的格式、对外 MCP 的工具名与返回形状。

### 11.1 进程（一体形态，开关打开时）

```text
Amai.app（Swift Client）── 子进程监管（AmaiHostSupervisor）──┬─▶ amai-host serve（Go Host，唯一打开主数据库的进程）
  感知 · 封装 · 发件箱 · 界面 · 助手面板 · 交互式读屏         └─▶ amai-inference（Swift，MLX 本地推理服务）
        │ Unix socket，Connect RPC（protobuf）                         ▲ Unix socket + 令牌（Host 调用）
        └──────────────────────────────▶ amai-host ────────────────┘
外部 Agent ──stdio──▶ amai-mcp ──exec──▶ amai-host mcp（薄转发）──▶ Host 的对外 MCP（只读，每客户端一个令牌）
                       App 不在时：转发进程按需起 amai-host serve --memory-generation=off --exit-when-idle 10m
```

| 进程 | 实现 | 职责 |
|---|---|---|
| `amai-host` | Go，`src/hub/cmd/amai-host`，随 App 打包在 `Contents/MacOS`（`scripts/build-host.sh`，纯 Go、正式构建不含测试控制与故障注入） | 摄入与复检、去重、主数据库、访问控制、记忆生成、按需隐私分类、人物、检索、助手的检索与模型编排、对外 MCP、导出、保留与清扫、备份、接管与回滚（`adoption`） |
| `amai-inference` | Swift，`AmaiInferenceServer`，与 `mlx.metallib` 同目录 | 本地 MLX 推理服务，接口以 `ChatModel` 契约为准（E20）；令牌每次启动重新生成 |
| Amai.app | Swift | 采集、封装、发件箱与上传、界面、助手面板（经 `AssistantService`）、交互式读屏与外发闸门、子进程监管 |
| `amai-mcp` | Swift 可执行文件 | 开关打开时把进程换成 `amai-host mcp --token-file <令牌>`，外部客户端的配置不用改；找不到令牌时以退出码 2 结束，不退回进程内实现 |

- **监管**：App 启动时清理上次遗留的子进程 → 启动推理服务 → `amai-host adoption run`（已接管时立即返回）→ `serve` → 轮询 `SessionService.Hello` 直到协议版本兼容；
  意外退出按 1、2、5、10、30、60 秒退避重启；App 退出时 SIGTERM（宽限 25 秒），Host 随之停止。不用 LaunchAgent（理由见 host-client-architecture §8.8）。
- **互斥**：同一个数据目录同一时刻只有一个 Host（`<数据目录>/host.lock` 的 flock，拿不到时退出码 3）。按需起的 Host 不运行记忆生成，App 启动时先让它退出再起自己的。
- **位置**（`ManagedHostLayout`）：Host 的数据目录就是 `~/Library/Application Support/Amai/store`；socket 在数据目录里，路径超过 `sun_path` 时改放 `/tmp/amai-<uid>-<哈希>/`；
  Host 的日志 `logs/host.log`、`inference.log`；运行信息 `host-run/`。Host 在数据目录里另有 `host-adoption.json`、`host.lock`、`tombstones.journal`、`identity/`（TLS 身份）、
  `mcp-tokens/`、`index/assistant.sqlite`（对话记录）与 `index/assistant-recall.sqlite`（检索索引）。发件箱在 `~/Library/Application Support/Amai/outbox/`。
- 独立形态（家用主机上单独运行 Host、其他设备经 TLS 连接）的代码路径存在（`listen`、配对、设备密钥），**没有作为产品形态验证**，属于阶段 6。

### 11.2 Host 的包划分（`host/`，Go 模块）

| 包 | 职责 |
|---|---|
| `cmd/amai-host` | 命令：`serve`、`pair`、`doctor`、`settings`、`mcp-token`、`mcp`、`backup`、`restore`、`adoption`、`version`；启动配置 |
| `internal/app` | 装配、启动顺序、后台任务清单、管理端点、记忆生成的接线、按需模式 |
| `internal/transport`、`internal/auth` | Unix socket 与 TLS 1.3 监听、拦截器、图像上传端点；Host 身份、设备配对、P-256 挑战登录、短期令牌、同机对端校验 |
| `internal/ingest` | `IngestService`：复检（L4 规则版本、脱敏版本）、幂等、墓碑、连续确认水位、缺口（ADR-0021） |
| `internal/store`、`internal/blob` | 唯一可以导入 SQLite 驱动的包；全部表、访问过滤、等级继承、生命周期、人物、全文检索、墓碑日志、设备与流；图像目录、解码与按主体遮挡 |
| `internal/domain`、`internal/textrules` | 隐私等级、访问主体与范围、错误类别；与 Client 必须一致的确定性规则（凭据、L4、分词），由 `spec/` 的向量保证 |
| `internal/overview`、`internal/memorygen`、`internal/agent`、`internal/agentmcp` | 感知概览；记忆生成的工具、提示词、写入校验、计划与调度；Agent 运行时；Claude Code 执行器的内部 MCP 入口（回环 HTTP + 一次性令牌） |
| `internal/privacy` | p6 标准、分类器、唯一的按需分类服务 |
| `internal/llm`、`internal/secrets` | 模型调用的唯一出口（Anthropic、OpenAI 兼容、ChatGPT 订阅、推理服务）与外发闸门；凭据存储（钥匙串或文件） |
| `internal/query`、`internal/assistantrpc`、`internal/assistant`、`internal/retrieval` | 面向界面的查询与管理服务；`AssistantService`；助手的记忆检索与上下文组装；混合检索与删除后的索引清理 |
| `internal/mcpserver`、`internal/export` | 对外只读 MCP（无状态 Streamable HTTP，每客户端一个令牌）与 stdio 转发；Markdown 与 JSON 导出（与 Swift 逐字节相同） |
| `internal/jobs`、`internal/backup`、`internal/adopt`、`internal/dirlock` | 后台任务调度；备份与恢复（恢复时重放当前的墓碑日志）；接管 Swift 的主数据库与两种回滚；数据目录锁（Windows 上是占位） |
| `internal/testcontrol` | 只在 `amai_testcontrol` 构建标签下编译的测试控制服务（Benchmark 的 Host 驱动用），正式二进制里没有它的符号 |

### 11.3 Client（Swift）一侧的新 target

`AmaiSealing`（封装，设备侧，阶段 1）、`AmaiProtocol`（生成代码）、`AmaiHostClient`（协议客户端）、`AmaiHostReadPath`（界面接口与助手面板的协议实现）、
`AmaiHostIngest`（发件箱与上传）、`AmaiHostSupervisor`（子进程监管）、`AmaiInferenceWire` / `Service` / `Client`（推理服务）。依赖见 §8。
开关关闭时这些 target 除 `AmaiSealing` 外都不参与运行；Host 侧的 Swift 模块（`AmaiStore`、`AmaiMemoryAgent`、`AmaiPrivacy` 等）仍在，留给开关关闭时的单进程实现，阶段 7 才删除。

### 11.4 契约

`src/proto/amai/v1`（[src/proto/README.md](../proto/README.md)）：会话与配对、摄入、感知数据、活动、记忆、笔记、证据、人物、隐私、设置、模型账户、状态与变更、导出、助手，共 14 个服务；
图像走 `PUT /v1/blobs/{sha256}` 与 `GET /v1/observations/{id}/image`。Connect RPC（一元调用 `application/proto`，服务端流 `application/connect+proto`）。
只追加、不改编号与含义，`buf lint` 与 `buf breaking` 检查；访问主体由连接的认证得出，请求里没有主体字段。`testcontrol.proto` 只在测试构建里。

### 11.5 数据流

```text
采集（窗口批次，未脱敏，只在内存）
  → 封装 Sealer / ImageSealing（凭据脱敏、L4 判定、图像永久脱敏与 HEIC 编码）——未脱敏的内容到此为止
  → 发件箱 Outbox（outbox.sqlite + blobs/，只存已封装的内容；5 万条 / 2 GiB / 30 天，超出时裁到 90% 并声明缺口）
  → 上传 OutboxUploader（先补做待执行的删除 → 图像 HEAD / PUT → Submit → 逐条结论、确认水位、墓碑）
  → Host IngestService（复检 L4 与脱敏版本、幂等、墓碑、去重、一个事务）→ 主数据库
  → 记忆生成（Host 的调度器；引擎按设置现取：推理服务、API Key、ChatGPT 订阅、Claude Code）→ 活动与记忆
  → 读取方：界面（经 RPC）、助手（AssistantService）、对外 MCP（令牌）、Markdown 导出（Host 的后台任务）
```

- 开关打开时 App 不打开本机主数据库：Host 是唯一打开它的进程。删除时间段依次删原始缓冲、发件箱与 Host 上的数据；Host 删除之后执行 `VACUUM`。
- 事后识别的等待队列在发件箱里；补写作为记录上传。原始缓冲的位置与事后识别的裁剪范围留在设备上，不进入契约。
- 设置的归属：开关打开时记忆模型、助手模型、记忆语言、云端确认、API Key、是否保存画面以 Host 为准（API Key 只在 Host 的凭据存储里，设置页只看到掩码）；
  采集参数、排除名单、快捷键、助手的授权选择留在本机配置（授权同步到 Host）。
- 首次打开开关时由 `amai-host adoption run` 接管现有的主数据库：预检、备份、演练、原地追加迁移、核对、提交点；可以回滚（缺省原地撤回，保留接管后的数据）。

### 11.6 开关 `hostReadPath`

开发者设置：UserDefaults（或启动参数 `-hostReadPath YES`）与环境变量 `AMAI_HOST_READ_PATH`，环境变量优先；不进配置文件。
没有显式给出 Host 的位置时为一体形态（`hostLaunch` 缺省 `managed`，App 启动并监管 Host）；给出 `hostSocket` / `hostDataDirectory` 时连接外部启动的 Host。
关闭开关、重启 App 即回到单进程实现。关闭开关不会自动回滚接管：接管提交之后要先停止 Host、执行 `amai-host adoption rollback`（缺省原地撤回追加的迁移，回到 v7 schema），再以开关关闭启动（host-client-architecture §8.5、§8.8）。

## 界面本地化（2026-11-05）

- 界面语言：简体中文（源语言）、English、日本語，或跟随系统。设置写入本应用偏好的 `AppleLanguages`，与 macOS 系统设置中"按 App 设置语言"是同一个设置，选择后立即生效、不需要重启：启动时主 bundle 被换成 `InterfaceLanguageBundle`，所有文字查找（`String(localized:)` 实测走非公开的 `_localizedStringForKey:value:table:localizations:`，公开入口也一并转发）转到所选语言的 `.lproj`；各界面入口套 `followsInterfaceLanguage()`，语言变化时以新 locale 重建。系统将来不再经过这些入口时，退化为按启动语言显示（需重启），不会出错。与记忆语言相互独立。
- 文字集中在 `src/node/macos/Resources/Localizable.xcstrings`（String Catalog）。SwiftUI 文本字面量会自动查找翻译；代码中拼出来的字符串使用 `String(localized:)`。记忆内容、提示词与语言自称（"简体中文"等）不走界面本地化。
- `./scripts/localize.sh` 让编译器提取全部可本地化字符串（含插值占位符）并同步到 String Catalog，已有翻译保留，最后统一回仓库的 JSON 格式。新增界面文字后运行它，再补英文与日文翻译。
- 品牌名与 OpenAI 规定的英文按钮文字（"Continue with ChatGPT"、"Manage usage" 等）标为 `shouldTranslate: false`，各语言相同。同一中文在不同位置含义不同、日文需要不同译法时，用带 `defaultValue` 的独立键（旧时间线视图用过这种键；该视图随 ADR-0017 删除后，目前代码里没有这样的键）。
- `src/node/macos/Tests/AmaiCoreTests/LocalizationTests.swift` 检查每个需翻译的键都有英文与日文译文、占位符一致、日文中没有简体字，以及三种语言的权限说明齐全。界面排版用隔离预览检查：`--memory-preview <目录> --memory-preview-tour <输出目录> -AppleLanguages '(ja)'`（`--onboarding-tour` 同理；合成数据的语言跟随界面语言）。
- 日期与时间一律用系统格式化（`formatted(...)`），随界面语言显示；界面语言设置识别带地区的标签（`ja-JP`、`en-GB` 等）。
- `scripts/bundle.sh` 把 String Catalog 编译成各语言的 `.lproj` 放进 App 主 bundle，权限说明的翻译在 `src/node/macos/Resources/InfoPlist/*.lproj`；`Info.plist` 声明 `CFBundleLocalizations`。

