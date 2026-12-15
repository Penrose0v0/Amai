# 缺陷 Q1 / Q2 / Q4 的独立复核与 L4 的确切行为

日期：2026-12-15。方法：只读代码，逐行追踪；没有构建、没有运行应用或测试、没有读取真实用户数据。
每条结论标注「已验证」（在所列行号处读到）或「推测」（没有在代码里走完，或依赖系统行为）。
唯一运行过的命令是对内存库执行 `/usr/bin/sqlite3 :memory: "pragma secure_delete"`（见 Q4-2）。

| 缺陷 | 结论 | 一句话 |
|---|---|---|
| Q1 交互式读屏没有窗口级排除 | **成立**，且比原说法更宽 | 三条取图路径都没有窗口级判定；"复用最新帧"也可能是未涂黑的画面；窗口标题同样不受窗口规则约束 |
| Q2 云端调用实际不重试 | **部分成立** | 非流式的 `generate` 会重试；流式的 `ChatModel`（记忆生成、助手、隐私分类实际用的那条）不重试，原因与原说法一致 |
| Q4 检索索引与对话记录不随删除清理 | **成立**（对话记录一项是文档写明的行为） | 删除编排不碰 `index/`；索引只在助手被使用时同步；未分类候选以正文形式落盘且没有标记 |

---

## Q1 交互式读屏没有窗口级排除

### 1.1 三条取图路径各自经过的检查

入口是 `capturedScreen`（`Sources/AmaiPerception/LiveContextReader.swift:296-329`），`screen` 与 `screenText` 都走它（:292-294、:333-345）。

所有路径共用的唯一隐私检查是 `checkPolicy`（:300、:373-381）：用 `PrivacyPolicy.decision`，只看**前台应用**是否在排除列表里、是否处于安全输入（`Sources/AmaiPerception/PrivacyPolicy.swift:69-79`）。`userPaused` 固定传 false（:376）。「已验证」

`LiveContextReader.Dependencies` 里没有 `WindowPrivacyPolicy`、没有窗口清单源（:106-143）；全文件没有出现 `WindowPrivacyPolicy`、`WindowInventory`、`WindowRedaction`（全仓 grep，除本文件外的引用都在后台采集侧）。「已验证」

| 路径 | 位置 | 应用级排除 | 窗口级排除（无痕 / 标题规则 / 按应用名排除的非前台窗口） |
|---|---|---|---|
| A 现截前台窗口 | :303-313 → `captureFrontWindow` :22-53 | 只有 `checkPolicy` | **没有** |
| B 复用最新帧 | :315-317 | `checkPolicy` + 帧来源决定 | 取决于这一帧是谁放进去的（见下） |
| C 现截整屏 | :318-328 → `captureDisplays` :383-388 | `checkPolicy` + ScreenCaptureKit 按 bundle id 抠掉 | **没有** |

**路径 A**「已验证」：`captureFrontWindow` 取目标进程在屏幕上**面积最大**的 layer 0 窗口（:30-36），用 `SCContentFilter(desktopIndependentWindow:)` 单独截它（:37、:48）。全过程不读窗口标题、不做任何判定。后果：

- 目标应用是浏览器、最大的窗口是无痕窗口时，无痕窗口被完整截下。
- 命中用户标题规则（`WindowPrivacyRule`）的窗口同样被截下。
- 选的是"最大的"而不是"有焦点的"：用户正在看普通窗口、旁边开着更大的无痕窗口时，截到的是无痕窗口。
- `desktopIndependentWindow` 截的是窗口自己的内容，与它是否被别的窗口盖住无关——被遮住、用户此刻看不到的部分也会进来。「推测：这是 ScreenCaptureKit 的行为，没有在本机验证」

助手实际使用的正是这条路径：屏幕文字固定用 `.focusedWindow`（`Sources/AmaiAssistant/AssistantSession.swift:337`），"带上屏幕"也是 `.focusedWindow`（`Sources/Amai/Assistant/ChatViewModel.swift:218`）。「已验证」

**路径 C**「已验证」：`captureAll` 只把 `excludedBundleIds ∪ alwaysExcludedBundleIds` 交给 ScreenCaptureKit（`LiveContextReader.swift:384-386`；`Sources/AmaiPerception/ScreenFrameSource.swift:70、:91`）。因此屏幕上其他位置的：

- 无痕窗口、命中标题规则的窗口：原样留在画面上。
- 按**应用名**排除的应用（`excludedAppNames`）的窗口：`captureAll` 只认 bundle id，这些窗口不在前台时也原样留在画面上。后台采集对它们会涂黑（`WindowPrivacy.swift:98`）。
- 归属解析不出来的窗口（后台按 `.undetermined` 排除，`WindowPrivacy.swift:94`）：原样留下。
- `ScreenFrameSource.swift:70` 的 bundle id 比较区分大小写，`WindowPrivacyPolicy` 不区分（`WindowPrivacy.swift:95`）。

**路径 B**「已验证」：`latest` 有三个写入点——

1. 后台采集的通知 `didCapture`（:205-211）。`ScreenCapturer` 交过来的是涂黑后的 `capture`（`Sources/AmaiPerception/ScreenCapturer.swift:324-341、:446`）。应用里 `deps.windows` 总是存在（`PerceptionCoordinator.swift:121-124`），所以这一来源是涂黑的。
2. `recordAfterSwitch`（:229-238）：应用切换 1.5 秒后自己调用 `captureDisplays` 现截整屏，**未涂黑**，写入 `latest` 并喂给 `RecentContextBuffer`。
3. 路径 C 自己（:327）：**未涂黑**。

所以原说法"只有复用后台最新帧时才是涂黑后的画面"不准确：被复用的帧可能来自 2 或 3。

### 1.2 画面去了哪里，下游有没有补上

| 去向 | 链路 | 下游检查 | 窗口级排除 |
|---|---|---|---|
| 屏幕文字 | `screenText` → OCR → `SecretRedactor.redact`（`LiveContextReader.swift:390-395`）→ `ContextBuilder.contextBlock`（`Sources/AmaiAssistant/ContextBuilder.swift:119-126`）→ 提示词 | 外发闸门：凭据替换 + 逐行 L4（`Sources/AmaiCore/EgressGate.swift:68-86`） | 没有 |
| 截图 | `ScreenLook.look`（`Sources/AmaiAssistant/ScreenLook.swift:21`）→ `GatedChatModel` 的 `imageFilter`（`Sources/Amai/Assistant/AssistantController.swift:160-165`）→ `EgressImageScreening.screen` | 前台是 L4 应用整张不发；凭据行与 L4 行涂黑（`Sources/AmaiBridge/EgressImageScreening.swift:31-47`） | 没有 |
| 最近状态 | `noteRecent`（:240-247）存 JPEG 于内存 → `recentStates` 按需 OCR（:347-359）→ 提示词"Recent screens"（`ContextBuilder.swift:127-143`） | 同屏幕文字 | 没有 |
| 窗口标题 | `readFocus`（:262-290）经辅助功能读前台窗口标题 → 提示词"Active app … window"（`ContextBuilder.swift:104-108`） | 闸门 | 没有：无痕窗口、命中标题规则的窗口的标题照样进提示词 |

`ContextBuilder`、`EgressGate`、`EgressImageScreening`、`AssistantController` 里都没有窗口级判定（逐文件读过）。它们管的是凭据与 L4，不知道画面来自哪个窗口。「已验证」

### 1.3 后台采集做了什么（对照）

`ScreenCapturer.performTick`（`Sources/AmaiPerception/ScreenCapturer.swift`）「已验证」：

1. 截图前取窗口清单并逐窗口判定，读不到清单整次跳过（:294-307）。
2. 截图后再取一次清单，两次的排除区域都涂黑；第二次读不到同样整次跳过（:327-339）。
3. `prepare` 调 `WindowRedaction.blackout`，涂不了的画面丢弃，不退回原图；清单里没有这块显示器而屏幕上有排除窗口时同样丢弃（:511-547）。
4. 之后的每一步（裁窗口、OCR、写旧缓冲、通知观察者）用的都是涂黑后的画面（:340-341、:446）。

判定规则 `WindowPrivacyPolicy.decision`（`Sources/AmaiPerception/Windows/WindowPrivacy.swift:91-112`）：归属未知 → 排除；bundle id / 应用名在排除列表 → 排除；空标题规则 → 排除；有规则或是浏览器而标题读不到 → 排除；标题命中规则或无痕字样 → 排除。涂黑范围是被排除窗口未被完全不透明窗口遮住的部分（`WindowInventory.swift:188-198`），纯黑、外扩一像素（`WindowImage.swift:152-165`）。

配置更新时两边的差别：`capturer.updateWindowPrivacy(...)` 有，`live` 只收到 `updatePolicy(exclusions.policy)`（`PerceptionCoordinator.swift:275-277`）。

### 1.4 真实影响

触发条件：助手已配置；用户唤出聊天面板（`prepare` 就会读屏，`AssistantSession.swift:167-185`、:325-381）或发送问题。不需要打开"带上屏幕"——屏幕文字默认就带（`TurnOptions.includeLiveContext` 默认 true，:37）。

| 用户操作 | 到达哪里的内容 |
|---|---|
| 前台是浏览器，其最大窗口是无痕窗口（或命中标题规则），唤出助手 | 该窗口的 OCR 文字（最多 6000 字，提示词里截到 3000）与窗口标题进入提示词 |
| 同上并打开"带上屏幕" | 该窗口的截图（经凭据 / L4 行涂黑）发给模型 |
| 后台采集运行中，切换应用时屏幕上有无痕窗口 | `recordAfterSwitch` 的整屏画面（含无痕窗口）进 `RecentContextBuffer`，之后 5 分钟内唤出助手时其 OCR 文字（每个状态 500 字，最多 4 个）进提示词 |

- 模型是本机的：内容不离开设备，但进了模型上下文。
- 模型是云端的（用户已确认发送范围）：内容离开设备。「已验证：`GatedChatModel` 对云端只做凭据替换与图像过滤，`EgressGate.swift:125-145`」
- 落盘：画面与屏幕文字本身不落盘（内存里，`RecentContextBuffer` 5 个 / 5 分钟）。对话记录只存用户的问题与模型的回答（`ChatSessionStore.swift:13-15`），回答若复述了屏幕内容，复述的文字进 `index/assistant.sqlite`。
- 不进主数据库，不进记忆生成。

缓解因素：前台是整应用排除的应用或安全输入时整次读取被拒（:300）；无痕识别本身是尽力而为（`WindowPrivacy.swift:121-126`）。

测试：`Tests/AmaiPerceptionTests/LiveContextTests.swift` 的测试装置只注入 `ExclusionListPolicy`（:66-71），用例覆盖复用、应用切换、OCR 复用、排除应用与安全输入（:85-182），**没有**任何窗口级排除的用例。「已验证」

### 1.5 修复方案（独立于架构迁移）

目标：交互式读取与后台采集用同一套窗口判定，判定不了就不读。

1. **依赖**：`LiveContextReader.Dependencies` 增加 `windowList: any WindowListSource` 与 `windowPrivacy: WindowPrivacyPolicy`；增加 `updateWindowPrivacy(_:)`（同时 `forget()`）。`PerceptionCoordinator` 在构造处（:93-106）与 `apply`（:277）传入 `configuration.exclusions.windowPolicy(ownBundleIds:)`。
2. **路径 C 与 `recordAfterSwitch`**：抽出"清单 → 截图 → 再取清单 → 涂黑"为一个可复用的函数（现在是 `ScreenCapturer` 的私有逻辑，:294-341、:511-547），两处共用。读不到清单抛 `LiveContextError.blocked(reason: "policyUnavailable")`；涂不了丢弃。
3. **路径 A**：`WindowFrameSource.captureFrontWindow` 增加判定参数，在选窗口时对候选逐个调用 `WindowPrivacyPolicy.decision(isOwnerKnown:bundleId:appName:title:)`（`SCWindow` 自带 `title` 与 `owningApplication`，不需要额外的系统调用）。同时把"最大窗口"改成"前台应用最靠前的窗口"，与 `WindowInventory` 的焦点近似一致（`WindowInventory.swift:207`）。最靠前的窗口被排除时返回 skipped，**不回退到整屏**（现在 :311 的回退要改：只有"没有合适的窗口"才回退）。
4. **路径 B**：加了 2 之后 `latest` 的所有来源都是涂黑的，无需另改。
5. **窗口标题**：`readFocus` 与 `noteRecent` 读到标题后用同一判定；被排除时不返回标题与选区。
6. **涉及文件**：`LiveContextReader.swift`、`PerceptionCoordinator.swift`、`ScreenCapturer.swift`（抽函数）、`Sources/Amai/Assistant/AssistantCheck.swift:36`（构造处）、`Tests/AmaiPerceptionTests/LiveContextTests.swift`、`Fakes.swift`。
7. **应新增的测试**：前台窗口是无痕窗口 → `blocked`；前台窗口命中标题规则 → `blocked`；整屏路径上别处的排除窗口区域是黑的；清单读不到 → `blocked`；`recordAfterSwitch` 写进最近状态的画面已涂黑；规则更新后缓存清空。

风险：
- 延迟。`CGWindowListCopyWindowInfo` 每次一到几毫秒，整屏路径要取两次；涂黑是一次整图绘制（`EgressImageScreening.swift:18` 记录的同类操作为 6–18 ms）。相对 OCR 的 0.2–0.7 秒可以接受。「推测：没有在这条路径上测量」
- 窗口路径截到的是窗口自己的内容，被排除的别的窗口不会出现在里面，不需要涂黑，只需要判定——这是最便宜的一条。
- 行为变化：无痕窗口在前台时助手会说"读不到屏幕"。这是期望的结果，但需要一句用户可见的说明（`ScreenLook.describe` 已有 blocked 的文案，`ScreenLook.swift:32-33`）。
- 两处重复实现的风险：必须抽成共用函数，否则后台侧以后的修正（例如第二次取清单）不会带到交互侧。

---

## Q2 云端调用实际不重试

### 2.1 两条调用路径

| 路径 | 实现 | 重试 |
|---|---|---|
| 非流式 `CloudTextClient.generate` | `HTTPTransport.send`（`Sources/AmaiCloud/CloudTextClient.swift:121-141`） | 有 |
| 流式 `ChatModel.stream` | `SSE.events`（`Sources/AmaiCloud/CloudChat.swift:16-60`） | 没有（:15 的注释写明是有意的） |

`isRetryable` 有两个互不相干的定义「已验证」：

- `CloudError.isRetryable`（`CloudTextClient.swift:88-93`）：`rateLimited`、`server`、`network` 为 true。internal，只有两个调用点：`CloudTextClient.swift:133` 与 `ChatGPTPlanClient.swift:61`，都在非流式路径上。
- `NativeLoopExecutor.Configuration.isRetryable`（`Sources/AmaiAgent/NativeLoopExecutor.swift:28`），默认值 `isTransientNetworkError`（:35、:67-76）只认 `URLError` 的六个代码。唯一调用点 :227。

应用里构造 `NativeLoopExecutor` 的三处都用默认配置（`Sources/Amai/MemoryGenerationEngine.swift:50、:62、:66`），没有任何地方传入自定义的 `isRetryable`（全仓 grep）。「已验证」

而流式路径把 `URLError` 包成了 `CloudError.network`（`CloudChat.swift:46-53`），非 2xx 映射成 `CloudError`（:25-28），`GatedChatModel` 原样透传错误（`Sources/AmaiCore/EgressGate.swift:156-162`）。到执行器时没有一个是 `URLError`，默认判定恒为 false。**原说法的机制成立。**

### 2.2 逐条确认

记忆生成（API Key / ChatGPT 订阅，经 `NativeLoopExecutor`）：

| 情况 | 到达执行器的错误 | 重试 | 位置 |
|---|---|---|---|
| (a) 连接失败、DNS、断网、URLSession 超时 | `CloudError.network` | 否 | `CloudChat.swift:46-53` |
| (b) HTTP 429 | `CloudError.rateLimited`（ChatGPT 订阅可能是 `planUsageLimit`） | 否 | `CloudTextClient.swift:155` |
| (c) HTTP 5xx / 529 | `CloudError.server` | 否 | `CloudTextClient.swift:156` |
| (c') 流里的 `overloaded_error` / `rate_limit_error` 事件 | `CloudError.server(529)` / `.rateLimited` | 否 | `Sources/AmaiCloud/AnthropicChat.swift:167-174` |
| (d) 流中途断开（抛错） | `CloudError.network("响应流中断")` | 否 | `CloudChat.swift:54-55` |
| (d') 流干净地结束但没有结束事件 | Anthropic：`CloudError.network`（`AnthropicChat.swift:36`）；ChatGPT 订阅：同（`SubscriptionChat.swift:41-43`） | 否 | |
| 单次调用超过 `modelCallTimeout` | 执行器自己的超时 | **是**，最多 2 次，间隔 1 秒、2 秒 | `NativeLoopExecutor.swift:219-222、:230-235` |
| 流结束而没有 `.finished`、也没有抛错 | `IncompleteStream` | **是** | :207、:227 |

`IncompleteStream` 这条对三个云端客户端实际走不到：它们在这种情况下都自己抛了 `CloudError`。OpenAI 兼容接口有一个相反的问题：连接干净地关闭而没有 `finish_reason` 时，`parser.finish()` 只要见过一个 choice 就产出 `.finished`（`Sources/AmaiCloud/OpenAIChat.swift:139-152`），被截断的输出会被当成完整的一轮。「已验证代码路径；服务端是否会这样断开是推测」

没有任何地方读取 `Retry-After`（全仓 grep 无命中）。「已验证」

非流式路径（对照）：429、5xx、网络错误重试 2 次，间隔 2 秒、4 秒，不读 `Retry-After`（`CloudTextClient.swift:107、:133-139`）；ChatGPT 订阅的 `generate` 同样 2 次（`ChatGPTPlanClient.swift:61-63`）。应用里它用在设置页的连接测试（`Sources/Amai/AppModel.swift:1093-1103`）；是否还有别的运行时调用方没有逐个追踪。「推测」

Claude 订阅走 `ClaudeCodeExecutor`，重试由 CLI 自己做（`Sources/AmaiAgentMCP/ClaudeCodeExecutor.swift:287-288`），不在此列。

### 2.3 各调用方怎样处理失败

- **记忆生成**：执行器返回 `failed` → `outcome.advancesCursor` 为 false → `backoffUntil = now + 30 分钟`（`Sources/AmaiMemoryAgent/MemoryGenerationScheduler.swift:68、:337-347`）。运行期间系统睡过时不计失败（:338-343）。所以一次 429 或一次网络抖动 = 这段时间的记忆生成推迟 30 分钟，已经做完的若干步（工具调用、已接受的写入）下次从同一段时间重做。「已验证」
- **助手**：没有重试，错误显示在横幅上，用户重发（`Sources/Amai/Assistant/ChatViewModel.swift:284-288`）。这一轮从历史中撤回（`AssistantSession.swift:222-228`）。「已验证」
- **隐私分类**：`ChatModelPrivacyClassifier` 把任何模型错误包成 `PrivacyClassificationError.model`（`Sources/AmaiPrivacy/PrivacyClassifier.swift:155-169`）；工作器按批记失败并退避：第 n 次失败等 `60 × 2^(n-1)` 秒、最多 1 小时，第 4 次起 6 小时（`Sources/AmaiPrivacy/PrivacyClassificationWorker.swift:59-71、:282-291`）。没有调用内重试，但退避从 60 秒起，后果比记忆生成轻。「已验证」

### 2.4 测试

- `Tests/AmaiCloudTests/CloudClientTests.swift:119-142` 断言"429 与 529 重试、401 不重试、超过 `maxRetries` 停止"——测的是**非流式** `generate`，`sleep` 被替换成空操作（:69）。测试本身正确，但它覆盖的不是记忆生成用的路径。
- `Tests/AmaiCloudTests/CloudChatTests.swift:78-96` 只断言流式路径把 401 与拒绝映射成 `CloudError`，没有重试的断言。
- `Tests/AmaiAgentTests/NativeLoopExecutorTests.swift:8-12` 的装置每次都注入自定义的 `retryable` 闭包，重试用例抛的是测试自己定义的 `Overloaded`（:212-240）。默认判定 `isTransientNetworkError` 没有被任何用例调用；`ExecutorContract.swift:57-59` 用默认配置但模型是脚本化的。
- 结论：没有一个测试把真实云端客户端抛出的错误类型交给默认配置的执行器。替身掩盖了问题。「已验证」

### 2.5 修复方案

1. **给错误一个跨模块可见的"可重试"标记**。在 `AmaiCore` 定义协议（例如 `TransientFailure { var isTransient: Bool; var retryAfter: TimeInterval? }`），`CloudError` 遵循它（复用现有 `isRetryable` 的三种情况）。`NativeLoopExecutor.isTransientNetworkError` 改为：`URLError` 的现有判断，或错误遵循该协议且 `isTransient`。这样默认配置就是对的，装配处不用改。`AmaiAgent` 仍然不依赖 `AmaiCloud`。
2. **`Retry-After`**：`SSE.events` 的 `mapError` 目前只拿到状态码与响应体（`CloudChat.swift:16-19`），需要把响应头也传进去；`CloudError.rateLimited` 增加可选的等待秒数。执行器的等待取 `max(退避, retryAfter)`，仍受 `remainingWallClock` 限制（`NativeLoopExecutor.swift:235`）。
3. **重试放在执行器里，不放在 `SSE.events` 里**。执行器在 `.finished` 之前不执行任何工具，重试时丢弃半截输出、重发同一份请求（:190、:195-208），对工具调用是安全的。`SSE.events` 层对助手不安全：已经显示的文字会重复。
4. **助手**：只在"还没有向界面产出任何文字"时重试一次（在 `AssistantSession.turn` 的流循环外包一层，以 `answer.isEmpty` 为条件），之后的失败照旧交给用户。
5. **调度器的退避分级**（可选，改动小）：可重试类的失败用短退避（例如 2 分钟起、指数到 30 分钟），其余保持 30 分钟。需要 `AgentResult` 带出失败是否瞬时——目前只带 `errorType` 字符串（:226）。
6. **OpenAI 兼容流的截断**：`finish()` 在没有 `finish_reason` 时应当抛错而不是产出 `.finished`。
7. **涉及文件**：`Sources/AmaiCore`（新协议）、`CloudTextClient.swift`、`CloudChat.swift`、`AnthropicChat.swift`、`OpenAIChat.swift`、`SubscriptionChat.swift`、`NativeLoopExecutor.swift`、`AssistantSession.swift`、可选 `MemoryGenerationScheduler.swift`。
8. **应新增的测试**：
   - 用 `MockURLProtocol` 让流式端点先回 429 / 503 / 抛 `URLError`，再回正常流，交给**默认配置**的 `NativeLoopExecutor`，断言请求次数与最终完成。
   - 流中途断开后重试，断言工具只执行一次、半截文字不进入历史。
   - `Retry-After` 被采用且不超过剩余时间。
   - 401、400、拒绝、截断不重试。
   - 助手：首个文字之前失败重试一次，之后失败不重试。

注意事项：重试会重复计费输入 token（提示缓存能抵消一部分）；`planUsageLimit` 不应重试；重试次数必须有上限且计入墙钟预算。

---

## Q4 助手检索索引与对话记录不随删除清理

### 4.1 索引里存了什么

文件：`index/assistant-recall.sqlite`（`Sources/Amai/AppModel.swift:376`）。表结构（`Sources/AmaiMemory/MemoryIndexDatabase.swift:38-95`）「已验证」：

| 表 | 内容 | 是否正文 |
|---|---|---|
| `chunk` | `file`、`heading`、`content`、`day`、`terms`、`hash`、`ref` | `content` 是正文；`terms` 是正文的分词（汉字 bigram），可还原大部分内容 |
| `chunk_fts` | FTS5，建在 `terms` 上 | 词与位置 |
| `embedding` | `(model, hash) → vector` | 正文的语义向量 |
| `section` / `section_fts` / `file_meta` | Markdown 来源用；数据库来源不写 | 应用里为空 |

写入的记录（`Sources/AmaiAssistant/DatabaseMemorySource.swift:77-125`）：

- 长期记忆：`ref = "m:<id>"`，`content = "- " + memory.text`（:88）。
- 活动：`ref = "a:<id>"`，`content` 是"起止时间 标题 — 摘要"（:107-109、:319-324）。
- **不含屏幕文字**。感知数据的检索直接查主数据库（:272-307），不进索引。

**未分类候选确实写入**「已验证」：分类器可用时，以 `.owner` 读出有授权范围内 `privacyLevel == nil` 的记忆（:94-101）与活动（:115-117），用与普通记录完全相同的 `add` 写入。**没有任何标记**区分"助手能读的"与"候选"——`IndexedRecord` 没有这样的字段（`MemoryIndex.swift:93-110`）。

怎样保证不交给助手：检索只取 `ref` 与分数（`DatabaseMemorySource.swift:178`），每条命中用 `resolve` 以助手的主体回主数据库重新读取（:206-227），读不到的交给分类器后再读一次（:189-194）。`MemoryChunkHit.content` 虽然带着索引里的正文（`MemoryHybridSearch.swift:12`），这条路径没有使用它。保证依赖"调用方不用 `content`"这一约定，没有类型上的约束。「已验证」

"以 `.owner` 读、过滤 `privacyLevel == nil`"意味着 L4 的派生数据不会作为候选进来。「已验证过滤条件；派生数据何时为 L4 见 L4-6」

### 4.2 删除之后索引何时更新

`sync` 的全部触发点「已验证」：

| 触发 | 位置 |
|---|---|
| 面板唤出 → `prepare` | `AssistantSession.swift:174` → `DatabaseMemorySource.swift:159-163` |
| 每次检索 | `DatabaseMemorySource.swift:169` |
| 补算向量 | :153-156，由 `AssistantController.prepareSession` 触发（`AssistantController.swift:197-224`） |

全部由使用助手引发。20 秒节流在 :78。`syncRecords` 的唯一调用方是 :119（全仓 grep）。**用户不唤出助手，索引永远不更新**；应用启动时也不同步。

删除路径「已验证」：

- 时间段删除 `eraseEverything`（`Sources/Amai/AppModel.swift:1179-1202`）：清原始缓冲、内存里的画面与队列、主数据库。不碰 `index/` 下任何文件。
- 删除单条记忆 / 活动：`database.deleteMemory` / `deleteActivity`（`Sources/AmaiMemoryUI/MemoryManagementEnvironment.swift:102、:120`），只动主数据库。
- 撤下：记忆状态变化，下次 `sync` 时仍以助手主体读得到则保留在索引里，`resolve` 以 `status == .active` 挡住（:209）。「推测：没有核对 `searchMemories` 对撤下记忆的默认过滤」

下一次 `sync` 时，不在 `wanted` 里的行被 `DELETE`（`MemoryIndex.swift:130-133`），失去引用的向量一并删除（:149-151）。

**文件里的残留**：

- 索引库用 `DatabasePool` 打开，没有设置 `secure_delete`、没有压实 FTS、没有截断 WAL（`MemoryIndexDatabase.swift:10-21`）。「已验证」
- 本机 `/usr/bin/sqlite3`（3.54.0）对新连接报告 `secure_delete = 2`（FAST 模式）。FAST 模式只在不增加 I/O 时清零：仍在使用的页里被删的单元会清零，整页进入空闲链表的不保证。应用是否链接同一个系统库、行为是否一致，没有验证。「推测」
- FTS5 的删除只是在旧段上打标记，要等合并或 `optimize` 才消失；`DatabasePool` 是 WAL 模式，旧页的副本留在 `-wal` 里直到检查点覆盖。这两点 `secure_delete` 管不到。「推测：SQLite 的一般行为；主数据库的注释与实现与此一致」

主数据库对同样问题的处理（对照）「已验证」：

- 每个连接 `PRAGMA secure_delete = ON`（`Sources/AmaiStore/AmaiDatabase.swift:114`，注释："用户删除数据后不应还能从文件里恢复出来"）。
- 时间段删除后 `scrubDeletedContent`：对 `block_fts` 与三个派生索引做 `optimize`，再 `wal_checkpoint(TRUNCATE)`，检查返回值、重试 10 次，截不断就抛 `residueNotCleared`（`AmaiDatabase+Lifecycle.swift:29、:149-166`）。
- 删除单条记忆 / 活动 / 笔记 / 人物后 `scrubDerivedContent`（`AmaiDatabase+DerivedLifecycle.swift:207-222`；调用点 `AmaiDatabase+Activities.swift:155`、`AmaiDatabase+Memories.swift:167`）。

即：主数据库把"删除后不可恢复"当作要求来实现并检查，索引库里同一批记忆与活动的正文、分词与向量没有任何对应处理。

### 4.3 对话记录

文件：`index/assistant.sqlite`（`AppModel.swift:383`），`DatabaseQueue`，没有设置任何 pragma（`Sources/AmaiAssistant/ChatSessionStore.swift:22-24`）。「已验证」

存的内容（:36-56、:59-77）：

- `sessions`：标题（第一条消息的首行，最多 60 字，:139-142）、创建与更新时间。
- `messages`：角色、`content`（用户的问题原文，或助手的回答全文）、`sources`（JSON：分类、文件路径、小节、日期，`AssistantTypes.swift:7-22`，不含记忆正文）。
- 不存当时的屏幕上下文块、记忆块、截图（:13-15；恢复会话时也只恢复这两种文字，`AssistantSession.swift:135-140`）。

事实（供产品判断）：

- 助手的回答可以逐字复述检索到的记忆、活动与屏幕文字，也可以复述交互式读到的屏幕内容。这些复述在来源被删除后仍留在对话记录里。
- 用户的问题里可能包含粘贴的内容。
- 时间段删除不清对话记录，这是文档写明的（`docs/memory.md:300`）；清理入口是"助手"设置里的删除单个 / 全部对话（`ChatViewModel.swift:183-191`），以及超过 200 个会话的自动清理（`ChatSessionStore.swift:18、:127-137`）。
- 对话记录没有与来源记录的关联（`sources` 只到"分类 + 日期"），所以无法精确找出"复述了被删内容的回答"；能做的最细粒度是按消息时间或按引用的日期。
- `deleteAll` / `deleteSession` 之后没有压实，也没有显式的 `secure_delete`（:112-124）。「已验证」

### 4.4 文档的承诺与实际

| 文档 | 说法 | 与实际 |
|---|---|---|
| `docs/memory.md:294-297` | 删除一条记忆或活动：从主数据库删除；删除时间段：列出清理的各项 | 没有提索引。字面不冲突，但读者会理解为"删掉了" |
| `docs/memory.md:300` | 删除时间段不清理助手的对话记录 | 一致 |
| `docs/memory.md:244、:257-258` | 索引可随时删除重建；删掉的、撤下的、无权读的不返回 | "不返回"成立（`resolve`）；没有说内容在索引文件里留到下次同步 |
| `docs/architecture.md:98` | 全文索引、向量、助手的检索索引都可删除重建，不是任何信息的唯一来源 | 一致，但这说的是可重建性，不是删除 |
| `docs/product.md:123` | 用户可删除任意时间段的屏幕记录，以及只以它们为证据的活动与记忆 | 活动与记忆的正文仍在 `assistant-recall.sqlite` 里，直到下次使用助手；之后还可能留在空闲页、FTS 旧段与 WAL 里 |
| `AmaiDatabase.swift:113-114` 的注释 | 用户删除数据后不应还能从文件里恢复出来 | 对主数据库成立，对索引库不成立 |

没有一处文档写明"未分类的记忆与活动会以正文形式写进助手的索引文件"；`docs/memory.md:259` 只说它们"也进索引作为候选"。

结论：与文档的字面冲突不多，实质冲突在 `product.md:123` 与主数据库自己立下的标准。

### 4.5 修复方案（独立于架构迁移）

1. **删除时同步清索引**。给 `DatabaseMemorySource` 加 `purge()`：`sync(force: true)` 之后对 `chunk_fts` 做 `optimize`、`wal_checkpoint(TRUNCATE)`（检查返回值，做法照抄 `scrubDeletedContent`）。`AssistantController` 暴露它；`AppModel.eraseEverything` 在 `observationStore.erase` 成功后调用。单条删除、撤下、调整隐私等级经 `MemoryManagementEnvironment` 的闭包走同一个入口。
   - 更简单的替代：删除时直接删掉三个文件（`assistant-recall.sqlite`、`-wal`、`-shm`）并重建。索引是可重建的缓存（`MemoryIndexDatabase.swift:33`），代价是向量要重算；记录数在千到万的量级时可以接受。「推测：没有测重算耗时」
2. **索引库开启 `secure_delete`**。`MemoryIndexDatabase` 用带 `prepareDatabase` 的 `Configuration`，与 `AmaiDatabase.configuration()` 一致。一行改动，不需要迁移。
3. **启动时同步一次**，并在记忆生成一轮结束后同步，使索引不依赖助手被使用。
4. **未分类候选**，三个选项：
   - a. 不落盘：候选只在内存里参与当次检索。最干净，代价是每次检索重读未分类记录并重算它们的向量。
   - b. 落盘但只存 `terms` 与向量，不存 `content`：`terms` 仍可还原大部分文字，意义有限。
   - c. 维持落盘，加一列 `candidate` 并在类型上把候选命中与可交付命中分开（候选命中不带 `content`）。改动最小，解决"靠约定"的问题，不解决落盘。
   - 判断依据应当是"助手的索引文件算不算主数据库之外的又一份副本"。若按主数据库的标准，选 a。
5. **对话记录**（产品判断）：
   - a. 维持现状，在删除确认面板上加一句"对话记录不受影响，可在助手设置里删除"。
   - b. 时间段删除时一并删除该时间段内产生的消息（按 `createdAt`）。
   - c. 时间段删除时删除 `sources` 引用了被删日期的回答。漏掉没有引用来源的复述。
   - d. 提供"同时清空对话记录"的勾选项。
   - 无论选哪个：`ChatSessionStore` 开启 `secure_delete`，删除后压实。
6. **涉及文件**：`MemoryIndexDatabase.swift`、`MemoryIndex.swift`、`DatabaseMemorySource.swift`、`AssistantController.swift`、`AppModel.swift`、`MemoryManagementEnvironment.swift`、`ChatSessionStore.swift`、`docs/memory.md` §6 与 §7。
7. **应新增的测试**：
   - 删除一条记忆 / 一个时间段后，不经过任何助手调用，`chunk` 里没有对应的 `ref`、`embedding` 里没有对应的向量。
   - 删除并清理之后，在索引的三个文件的原始字节里搜不到被删记忆的一段独特文字（主数据库若已有同类测试，照它的做法）。
   - 未分类候选：按所选方案断言文件里没有它的正文，或候选命中拿不到正文。
   - 清理因读者占用而截不断 WAL 时如实报错。

---

## L4 的确切行为

### L4-1 检测器

协议（`Sources/AmaiCore/PrivacyLevel.swift:181-185`）：`version` 与 `isCloudProhibited(text:in:)`。输入是**一段文字 + `PrivacyContext`**（应用名、bundle id、窗口标题、`contentBelongsToApp`，:161-175）。输出是布尔值，没有区间、没有原因。「已验证」

`RuleCloudProhibitionDetector`（`Sources/AmaiCore/RuleCloudProhibitionDetector.swift`）：

- 版本 `"rules-2"`（:19）。
- 判为 L4 的条件只有两个（:43-50），满足任一即是：
  1. `context.bundleId` 命中本地专用应用名单 `localOnlyApps`（:29-32：1Password、AgileBits、Bitwarden、LastPass、Dashlane、KeePassXC 的前缀，钥匙串访问、系统"密码"应用）或 `additionalApps`。匹配不区分大小写，以 `.` 结尾的是前缀（:53-59）。**此时不看文字**，空字符串也是 L4。
  2. 文字命中 `credentialPattern`（:35-41）：中日文的密码、口令、验证码、助记词、私钥等，英文的 password / passwd / pwd / otp / 2fa / verification code / recovery code / seed phrase / private key / secret key / api key / access token / client secret / cvv / cvc 等。不区分大小写。
- **`contentBelongsToApp` 没有被这个检测器读取**：:44-48 只要有 bundle id 就套用应用依据，注释说明这是有意的（"应用依据可以用来收紧"）。这个字段的实际使用方是 L0–L3 的分类提示词（`Sources/AmaiPrivacy/PrivacyClassifier.swift:271`、`PrivacyStandard.swift:122`）。「已验证」
- `additionalApps` 没有任何调用方传值（全仓 grep 只有定义处）：用户追加 L4 应用的能力没有接上。「已验证」

### L4-2 Bridge 里的检测

`ObservationBridge.ingest`（`Sources/AmaiBridge/ObservationBridge.swift:60-185`）「已验证」：

- 上下文：`PrivacyContext(appName, bundleId, windowTitle: 脱敏后的标题, contentBelongsToApp: scope == .window)`（:78-81）。
- 顺序固定是"先脱敏、再检测"，检测看到的是将要保存的文字（:76、:287）。
- **标题**：脱敏后的标题整段送检，结果写进 `titlePrivacy`（:86）。脱敏失败则不保存标题（:69-74）。
- **OCR 行**：`textPart`（:295-312）先整段脱敏再切回行（:317-342），每行一块、逐块送检（:306）。只有脱敏前后行数一致且没有截断时，块才带原来那一行的坐标（:335-339）；否则整份内容的块都没有坐标。
- **AX 节点**：每个带文字的节点一块（标题、值、描述用换行拼起来，:362），逐块送检（:133-138）。
- `contentBelongsToApp` 的含义：窗口级的面为 true；整块显示器的面为 false，因为那上面的文字可能来自别的窗口（`PrivacyLevel.swift:165-167`）。如上，对 L4 判定没有影响。
- **检测器为 nil**：`verdict` 不给结论（:288-293），`cloudCheck` 为 nil；存储层把这样的块与标题一律存成 L4，依据 `auto:l4-unchecked`（`Sources/AmaiStore/AmaiDatabase+Observations.swift:94-95、:141、:157-159`）。没有检测等于不放行。

### L4-3 落库

- 块：`block.privacy_level = 4`、`privacy_basis = "auto:l4-rules-2"`、`cloud_check = "rules-2"`（`AmaiDatabase+Observations.swift:96-107`；依据的格式见 `PrivacyLevel.swift:189`）。**原文照常保存在 `block.text`，分词照常进 `block_fts`**（:110）。没检出的块 `privacy_level` 为 NULL。「已验证」
- 块按（上下文，哈希）去重：已有的块连同它的等级被复用（:87-91）。
- `context.title_level`：标题命中时为 4（:141-150）。
- `context.app_level`：**Bridge 从不设置**——`ContextWrite` 构造时没有传 `appPrivacy`（`ObservationBridge.swift:84-87`），存储层的注释写明"用了哪个应用不属于 L4 检测的对象"（`AmaiDatabase+Observations.swift:140`）。重检也不碰它（`AmaiDatabase+Lifecycle.swift:359-378`）。模型的分类只能是 L0–L3（:244-249）。所以 `app_level = 4` 只来自用户把整条感知数据设为 L4（`setObservationPrivacy`，:254-275）。「已验证所列路径；没有穷举所有写 `app_level` 的语句」
- 推论：密码管理器的窗口，应用名本身对引擎可见（`app_level` 为 NULL，引擎放行未分类），标题与全部内容块是 L4。

### L4-4 图像

**入库时的永久脱敏**（`Sources/AmaiBridge/PermanentRedaction.swift:29-51`；调用链 `WindowImageStorage.store` → `ObservationBridge.storeRedacted`，`WindowImageStorage.swift:79-100`、`ObservationBridge+Images.swift:35-49`）「已验证」：

- 涂：`SecretRedactor.linesToMask` 命中的行——规则命中的凭据所在的每一行、折行的下一行、"像随机串"的行（`Sources/AmaiCore/SecretRedactor.swift:182-227`），整行涂黑；以及辅助功能报告的密码框位置。
- **不涂**：L4 检测命中的行。永久脱敏不调用 `CloudProhibitionDetecting`。"密码：hunter2"这一行若没有被 `linesToMask` 认出，会原样留在保存的图像里。
- 不保存整张图的情况：要遮的行没有坐标（`unlocatedSecret`）；涂黑失败；有密码框但没有报告位置（`WindowImageStorage.swift:83-86`）；解码或画布失败；没有识别结果时不应调用。
- 只有窗口级、这一批重新识别过文字、带着画面的面才存图（`WindowImageStorage.swift:170-177`）。
- 图像被放到与窗口完整范围对齐的画布上，范围之外涂黑（:42-66），所以**块坐标与图像在同一个坐标系里**。

**坐标是否可用**「已验证」：

- OCR 行：有（相对窗口完整范围的归一化值，`ObservationBridge.swift:339`），前提是脱敏没有改变行数。入库 `block.x,y,w,h`（`AmaiDatabase+Observations.swift:103-104`）。
- AX 节点：`AXNode.frame` 是全局坐标，可为 nil（`Sources/AmaiCore/AccessibilitySnapshot.swift:15-16`）。Bridge 在有 `frame` 且有窗口范围时换成窗口内坐标并写入（`ObservationBridge.swift:358-361、:382`）；逐节点脱敏与整段脱敏结果不一致时，所有块都不带坐标（:384-390）。**`ax_node` 块的 `x,y,w,h` 会填**。
- 但读图时 AX 块一律按"没有坐标"处理（`Sources/AmaiStore/AmaiDatabase+Images.swift:261-263、:277`）。注释给的理由是"图像只覆盖窗口可见的部分，与 AX 的坐标对不上"；在画布对齐之后这个理由对窗口级图像是否仍然成立，没有验证。AX 节点的范围可能包含滚动到视口之外或被遮住的内容，与画面上的像素不一定对应。「推测」

**读取时的遮挡**（`AmaiDatabase+Images.swift:237-330`、`Sources/AmaiStore/ImageMasking.swift:78-91`）。对"只能读 L4 之外内容"的引擎主体（`Visibility.engine`：等级为 NULL 或 ≤ 3 放行，`AmaiDatabase+Access.swift:19-20、:30`），按顺序「已验证」：

| 条件 | 结果 |
|---|---|
| 主体没有图像授权（云端引擎默认关闭，`AmaiDatabase+Access.swift:72-81`） | 拒绝 `imagesNotAuthorized` |
| 这条感知数据上没有任何可见内容 | 返回 nil |
| `ocr_state` 不是 fresh / reused / empty（:274） | 拒绝 `textUnavailable` |
| 整体等级不可见：`app_level` 或 `title_level` 为 4（`imageBaseLevel`，:338-344） | 拒绝 `imageLevel` |
| 没有任何 L4 块 | 整张原样给出 |
| 有 L4 块，但这份文字坐标不完整或被截断（:280） | 拒绝 `incompleteLayout` |
| 有 L4 的 OCR 块没有坐标，或**有任何一个 L4 的 AX 块** | 拒绝 `unlocatedContent` |
| 其余：L4 块都是有坐标的 OCR 行 | 把这些行涂黑后给出；涂黑失败则拒绝 `maskingFailed`（:322） |

值得注意的后果：AX 文字比 OCR 多（代码注释里的 1.2–3.7 倍，`ObservationBridge.swift:35`），任何一个 AX 节点含"密码""password""验证码"等字样（登录页的标签、设置页的条目）就会让整张图对引擎不可用。

**实时截图**是另一条路径：`EgressImageScreening`（`Sources/AmaiBridge/EgressImageScreening.swift:31-47`）对凭据行**与** L4 行都涂黑，前台是 L4 应用时整张不发，本机模型也一样。它是目前唯一一处"把 L4 行从图像里去掉"的实现。它在**未脱敏**的行上做检测（:37），Bridge 在脱敏后的行上做，两者的输入不同。

### L4-5 若要在入库之前过滤 L4

**那个时点齐备的信息**「已验证」：

| 信息 | 位置 |
|---|---|
| 未脱敏的 OCR 原文与每行坐标 | `surface.text`（`.fresh` / `.reused`）；存图任务里的 `Job.text`（`WindowImageStorage.swift:135-142、:171`） |
| 脱敏后的行与行号对应 | `ObservationBridge.redact`，仅当行数不变（:335） |
| 窗口画面、覆盖范围、窗口完整范围 | `Job.image / coverage / frame` |
| AX 节点的文字与全局坐标 | `surface.accessibility` 的快照 |
| 密码框位置 | `WindowImageStorage.secureFields(of:)`（:30-35），三态：已知 / 有但没位置 / 不知道 |
| 应用、bundle id、标题 | `surface` |

**可以直接复用的函数**：

| 用途 | 函数 |
|---|---|
| 逐行 / 逐节点的 L4 判定 | `ObservationBridge.verdict`（:288-293）、`textPart`（:295-312） |
| 整张图是否属于 L4 应用 | `detector.isCloudProhibited(text: "", in: context)`（`EgressImageScreening.swift:31` 的用法） |
| 涂黑 | `ImageMasking.mask`（`ImageMasking.swift:14-39`），失败返回 nil |
| "该遮的行没有坐标就不保存"的骨架 | `PermanentRedaction.regions` / `apply`（`PermanentRedaction.swift:29-51`）——把 L4 命中的行号并入 `linesToMask` 的结果即可 |
| "凭据行 + L4 行"并集的现成写法 | `EgressImageScreening.screen`（:36-47） |
| 画布对齐 | `WindowImageStorage.canvas`（:42-66） |
| 记下不保存的原因 | `store.markImageWithheld`、`PermanentRedaction.StorageDecision` |
| 规则变化后回扫 | `PermanentRedaction.version`（`PermanentRedaction+Storage.swift:13`）与 `blob.redaction_version` |

**必须整张放弃的情况**（从现有代码的失败语义推出）：

1. 窗口属于 L4 应用（整窗内容都是 L4）。
2. L4 命中的 OCR 行没有坐标。
3. 脱敏改变了行数：L4 检测在脱敏后的行上做，行号对不回原始行的坐标。可改为像 `EgressImageScreening` 那样在原始行上检测来避开，但那样文字与图像的判定输入不同。
4. 标题是 L4：标题通常画在窗口的标题栏上，它在图上的位置只有 OCR 恰好认出那一行时才知道。「推测」
5. **只有 AX 命中、OCR 没有对应行**：AX 节点的范围不一定对应画面上的像素（见 L4-4）。保守做法是放弃；把 AX 坐标当作可信的去涂是新的假设，需要验证。
6. 没有识别结果（延迟识别、识别失败）：图上有什么不知道。现有代码对这种情况不存图。
7. 涂黑或重新编码失败。
8. 密码框位置未知（现有行为）。

另外两点：

- 事后识别（`completeDeferred`，`ObservationBridge.swift:230-252`）与旧缓冲供数走同一个 `storeRedacted`，改一处即可覆盖。
- 块按（上下文，哈希）去重并复用等级（`AmaiDatabase+Observations.swift:87-91`）。若 L4 块不入库或只留占位，去重键、`content.block_count`、`layout_complete`、证据关联都要重新考虑——占位块没有文字，哈希怎么算决定了同一行会不会反复占位。

**规则升级后的重检**（`recheckCloudProhibition`，`ObservationBridge.swift:191-219`；应用启动时调用一次，`Sources/Amai/AppModel.swift:1395-1397`）「已验证」：

- 取 `cloud_check != 当前版本` 的上下文与块（`AmaiDatabase+Lifecycle.swift:280-305、:343-356`），用**库里已经脱敏的文字**重新检测。
- 新检出的块：设为 L4，除非用户手动设过等级（:319-327）；模型给的 L0–L3 会被覆盖。
- 不再命中的块：只有当它的 L4 来自本地检测时才放开为未分类（:329-335）。
- 块的等级变化在同一个事务里传播到派生数据（:337）；标题的变化没有调用传播（:359-378）。
- **文字**：原文留在 `block.text`，只是等级变了。
- **已存的图像**：文件不动。之后的读取由 `PermissionMask` 按新等级处理——该行涂黑后给出，或整张拒绝。用户本人看到的仍是原图。

若改成"入库前过滤"，存量里新检出的 L4 没有对应机制：需要一次性的回扫来改写或删除文字（连同 `block_fts`，并按主数据库的做法压实与截断 WAL），并重新涂黑或删除图像文件。`blob.redaction_version` 是为图像回扫预留的；文字没有对应的版本字段，只有 `cloud_check`。

### L4-6 今天谁在读 L4

「已验证」：

- **用户本人的界面**：屏幕记录页的检索、详情与图像都以 `.owner` 读取，看到全部（`Sources/AmaiMemoryUI/ObservationBrowserModel.swift:52-60`）；主窗口的证据详情与活动页的截图同样（`MemoryManagementEnvironment.swift:135、:142、:165-166`）。L4 的原文与未涂 L4 行的图像只在这里出现。
- **全文检索**：L4 块的分词在 `block_fts` 里，用户本人的搜索能命中。
- **引擎**（本机与云端的记忆生成）：读不到 L4（`AmaiDatabase+Access.swift:19-20、:30`），也不能引用读不到的内容作证据。
- **下游**（助手、外部 MCP）：只读已分类且不超过上限的内容，上限最高 L2（:53-60），读不到 L4。
- **本地检测流程自己**：`blocksNeedingCloudCheck` 返回全部等级的原文，只供 Bridge 重检使用（`AmaiDatabase+Lifecycle.swift:277-280`）。

没有逐一核对的：

- Markdown / JSON 导出以 `.owner` 读记忆、活动、笔记、人物（`Sources/AmaiMemoryMigration/MemoryJSONExporter.swift:82-119`、`MemoryExporter.swift:225、:247`），不导出内容块的文字；但被用户设为 L4 的记忆或活动是否照常导出，没有读导出的过滤条件。「推测：会导出」
- 助手与 MCP 为了决定"分类哪些"以 `.owner` 取候选（`DatabaseMemorySource.swift:290`、`Sources/AmaiMCP/AmaiMCPServer.swift:291`），随后的 `pendingBlocksMatching` 是否只返回未分类的块（从而排除 L4），没有读它的实现。「推测：是」

所以"L4 内容留在主数据库里"今天服务的只有一件事：用户本人在界面上查看与搜索。入库前过滤的代价就是这一项能力，以及规则放宽后无法把旧内容放回来（现在的重检可以，:329-335）。

---

## 没能确认的事项

1. ScreenCaptureKit 的 `desktopIndependentWindow` 是否把被遮住的窗口内容一并截下（Q1 路径 A）。
2. Q1 修复方案的延迟：没有在交互式路径上测量窗口清单与涂黑的耗时。
3. 应用链接的 SQLite 是否与 `/usr/bin/sqlite3` 相同、`secure_delete` 的默认值是否为 2；FAST 模式下索引库实际残留多少。没有检查任何真实数据文件。
4. 非流式 `generate` 在应用运行时除连接测试之外是否还有调用方。
5. `searchMemories` 对撤下的记忆的默认过滤（影响撤下后索引里是否保留正文）。
6. 画布对齐之后，AX 节点坐标能否可靠地对应到图像像素。
7. 用户设为 L4 的派生数据是否进入导出；`pendingBlocksMatching` 的过滤条件。
8. 所有写 `context.app_level` 的语句没有穷举，只核对了入库、重检、用户设置与模型分类四条路径。
9. 没有运行任何测试，测试覆盖的结论来自读测试源码。
