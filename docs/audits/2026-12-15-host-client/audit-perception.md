# 感知层代码审计（只读）

- 审计日期：2026-12-15；仓库 HEAD `46af608`（main），工作区另有 `Apps/AmaiIOSPoC` 未提交改动。
- 范围：`Sources/AmaiPerception/` 全部 35 个文件、`Sources/AmaiCore/` 全部、`Apps/AmaiIOSPoC/` 全部、`docs/references/ios-screen-capture.md`、`docs/architecture.md` §1 / §2.1 / §2.5–§2.7 / §3–§5，以及调用方 `Sources/Amai/AppModel.swift`、`Sources/AmaiBridge/`（`ObservationBridge` 前 170 行、`WindowImageStorage`、`DeferredRecognizer` 全文）。
- 标注：**[已验证]** = 读过对应代码；**[推测]** = 由代码推断、没有直接证据；**[未核实]** = 没有读到。
- 没有运行任何构建、测试或应用；没有修改仓库文件。
- 路径省略前缀：`P/` = `Sources/AmaiPerception/`，`C/` = `Sources/AmaiCore/`，`B/` = `Sources/AmaiBridge/`。

---

## 0. 结论先行

1. 感知层对下游的**数据面**已经是协议注入（`CaptureBatchSink`、`TextRecognizer`、`PerceptionReading`、`LiveContextReading`），但**不是可序列化的协议**：`CaptureBatch` 及大部分子类型只有 `Sendable, Equatable`，没有 `Codable`；坐标、标识全部是 macOS 语义。
2. 未脱敏数据的终点在 Bridge（`B/ObservationBridge.swift:11`）。按现在的模块划分，如果 Client = 感知、Host = Bridge + Store，未脱敏的文字、AX 树与窗口 JPEG 会跨网络传输。
3. 感知层与下游之间有三条**不经过批次**的耦合，拆进程 / 拆设备时都会断：
   - 事后识别靠本机文件路径（`rawRef = "分段#帧号"`）读 RawSpool；
   - "能否做重活"是 App 注入的同步闭包，里面读 `InferenceGate.shared` 与电源档位；
   - 助手直接持有具体类型 `LiveContextReader`（共享 actor，内含最新帧缓存）。
4. 没有任何设备 / 来源标识；单调钟是开机以来的运行时间；`windowId` / `displayId` / `pid` 只在单机单次开机内有意义。
5. 批次交付**不重试、不缓存**（`C/CaptureBatch.swift:57-62`）：Host 不可达时这一批直接丢失。

---

## 1. 模块清单

### 1.1 入口与采集主循环

| 文件 / 类型 | 职责 | 输入 → 输出 | 并发模型 | 队列与上限 |
|---|---|---|---|---|
| `P/PerceptionCoordinator.swift:47` `actor PerceptionCoordinator` | 装配全部采集器，统一启停、暂停、改配置、删除时间段、状态快照 | `AmaiPaths` + `PerceptionConfiguration` → 持有 `spool`、`live`（均 `nonisolated let`，对外公开） | actor | `purgeTask` 每 3600 秒清一次 RawSpool（:217-222）；暂停占位任务按截图间隔循环（:285-294） |
| `P/ScreenCapturer.swift:60` `actor ScreenCapturer` | 一次 tick 的全部工作：策略判定、窗口清单、截图、涂黑、逐窗口裁剪与 AX 读取、写旧缓冲、把批次交给提取队列 | `CaptureTrigger` + `[PointerEvent]` → `CaptureTickOutcome`；副作用：`FrameStore.append`、`RawSpool.append`、`observer.didCapture`、`assembler.submit` | actor；tick 内多处 `await`，靠 `controlGeneration`（:116）识别中途被暂停 / 改规则 | 失败退避 60/120/300/600 秒（:106）；`lastFrames` 每块显示器一条（:130） |
| `P/Windows/WindowBatchCapture.swift:181` `actor CaptureBatchAssembler`（internal） | 提取队列：串行地对每批的窗口做 OCR 规划 → JPEG 编码 → 识别 → 组装 `CaptureBatch` → `sink.receive` | `Pending{batch, windows[CGImage], epoch}` → `CaptureBatch` | actor；单个 `worker` Task 串行 `drain()`（:273） | `maxQueuedBatches = 16`（硬上限，超过整批丢弃）；`maxPendingRecognitionBatches = 3`（持有画面的批次数，超过后新批次不留画面，记 `deferred(backlog)`）；`maxWindowsPerBatch = 24`（:41-45） |
| `P/Windows/WindowBatchCapture.swift:166` `final class CaptureEpoch` | 采集器与提取队列共用的控制代数（`OSAllocatedUnfairLock<Int>`） | — | 锁 | — |

### 1.2 触发（`Trigger/`）

| 文件 / 类型 | 职责 | 并发 | 参数 |
|---|---|---|---|
| `P/Trigger/EventCounterSource.swift:44` `SystemEventCounterSource` | 读 `CGEventSource.counterForEventType(.combinedSessionState, …)`（keyDown、三种鼠标按下、scrollWheel）与 `CGEvent(source:nil)?.location` | 同步、无状态 | 计数器节拍 0.5 秒（:46，实测值） |
| `P/Trigger/TriggerDetector.swift:40` `struct TriggerDetector` | 纯逻辑：相邻两次计数采样 → click / typingPause / scrollStop；pid 变化 → appSwitch；同进程焦点窗口变化 → windowFocus | 值类型，由 loop actor 持有 | `typingPause 1.5s`、`typingSustained 10s`、`scrollStop 0.7s`、`scrollSustained 5s`（:52-54） |
| `P/Trigger/CaptureScheduler.swift:56` `struct CaptureScheduler` | 纯逻辑：合并信号、稳定等待、最小间隔、每分钟上限、定时兜底、电源档位 | 值类型 | `minInterval 0.2s`、`softMinInterval 1.5s`、`switchSettleDelay 0.75s`、`clickSettleDelay 0.3s`、`maxSettleWait 2s`、`maxPerMinute 30`、`maxPointerEvents 8`、`fallbackInterval = screen.interval`（:76-80）。任意时刻最多一个等待窗口 |
| `P/Trigger/CaptureTriggerLoop.swift:101` `actor CaptureTriggerLoop` | 运行循环：`step()` = 判定模式 → 读计数 → detector → scheduler → `onRequest`；上一次采集没返回时不发下一个请求（:246-253） | actor；一个 loop Task + 一个 captureTask + 链式 modeTask | `pollInterval 0.2s`、`idleCheckInterval 2s`（:15-17）；采集 30 秒不返回记一次 stall（:125） |
| `P/Trigger/AppActivationObserver.swift:9` | `NSWorkspace.didActivateApplicationNotification` → pid | `@MainActor` | — |

### 1.3 截图、窗口、图像

| 文件 / 类型 | 职责 | 并发 |
|---|---|---|
| `P/ScreenFrameSource.swift:38` `protocol ScreenFrameSource`；`:47` `ScreenCaptureKitSource` | `captureAll(excludingBundleIds:targetHeight:frontmostPid:)`：`SCShareableContent` 枚举 → 每块显示器一次 `SCScreenshotManager.captureImage` → `ScreenCapture{[CapturedFrame(CGImage, displayId)], focusDisplayId}` | 无状态 struct；`screenInfo()` 在 `@MainActor`（:129） |
| `P/LiveContextReader.swift:16` `protocol WindowFrameSource`；`:21` 扩展 | `captureFrontWindow(pid:maxHeight:)`：`SCContentFilter(desktopIndependentWindow:)` 截单个窗口（仅交互式读取用） | 无状态 |
| `P/Windows/WindowInventory.swift:57` `protocol WindowListSource`；`:236` `SystemWindowListSource` | `CGWindowListCopyWindowInfo` + `NSRunningApplication(processIdentifier:)` + `CGGetActiveDisplayList` / `CGDisplayBounds` → `WindowListSnapshot` | 同步 |
| `P/Windows/WindowInventory.swift:132` `struct WindowInventory`（`build` :170） | 纯计算：过滤（层 0、尺寸 ≥120×80、alpha ≥0.5、可见比例 ≥5%，:62-83）、遮挡减法得可见区域、隐私判定、焦点窗口近似 | 值类型 |
| `P/Windows/WindowGeometry.swift:9` | 矩形集合的减法 / 交 / 命中 / 外接框 / 按显示器裁剪 | 纯函数 |
| `P/Windows/WindowImage.swift:12` `DisplayImageMapping`；`:62` `WindowImageCropper`；`:142` `WindowRedaction` | 全局坐标 ↔ 截图像素；按可见区域裁窗口图（多块时其余涂黑）；把被排除窗口涂纯黑 | 纯函数（CoreGraphics） |
| `P/Windows/WindowImage.swift:112` `WindowTextAssigner` | 把整屏 OCR 行按几何分给窗口 | **产品代码没有调用方，只有测试**（见 §11） |
| `P/Windows/WindowChangeDetector.swift:150` | 记每个窗口上一次的指纹与 OCR / AX 结果，按规则表给出重做 / 沿用 / 预算跳过 | 值类型；采集器持有一份（只用 AX 一半），提取队列持有另一份（只用 OCR 一半） |
| `P/Windows/AccessibilityBudget.swift:11` | 按应用最近 8 次读取耗时的中位数分档决定最短读取间隔 | 值类型 |
| `P/Windows/AccessibilitySnapshotter.swift:54` | 整树只读遍历（显式栈、先序）；密码框只记位置；可见区域过滤 | 泛型 struct；经 `BlockingCall.snapshotQueue` 执行 |
| `P/Windows/AccessibilityTreeSource.swift:69` 协议；`:94` `SystemAccessibilityTree` | `AXUIElement` 的 I/O 边界（`AXUIElementCopyMultipleAttributeValues`，单条消息 200ms 超时） | 阻塞调用 |
| `P/ImageHashing.swift:9` `ImageHashing`；`:35` `JPEGEncoder` | `ScreenFingerprint` 的薄封装；ImageIO JPEG 编码 | 纯函数 |
| `P/VisionTextRecognizer.swift:6` | `VNRecognizeTextRequest`（`.accurate`、语言纠正；zh-Hans / zh-Hant / en-US / ja-JP）→ `OCRResult` | `Task.detached(priority: .utility)` |

### 1.4 原始缓冲

| 文件 / 类型 | 职责 | 并发 | 上限 |
|---|---|---|---|
| `P/FrameStore.swift:15` `actor FrameStore` | 每块显示器一个 HEVC/MP4 写入器（`AVAssetWriter`），第 N 帧在第 N 秒；`.part` → `.mp4`；启动恢复；静态 `image(segmentURL:frameIndex:)` 读帧 | actor | 每段 600 帧 / 600 秒 / 尺寸变化轮换；关键帧间隔 30；分片间隔 30（:28-30） |
| `P/RawSpool.swift:20` `actor RawSpool` | `raw/YYYY-MM-DD/events.jsonl`（`PerceptionEvent` JSONL）+ 分段文件；TTL / 容量清理；按时间段删除 | actor | 默认 2 GB / 72 小时（`P/PerceptionConfiguration.swift:117-120`）；下限 64 MB / 600 秒 |
| `P/SpoolReader.swift:6` `struct SpoolReader: PerceptionReading` | 读 `events.jsonl`；按 `payloadRef + frameIndex` 解码一帧并转 JPEG（质量 0.85） | 无状态（内部 `await spool`） | `.part` 超过 15 分钟未更新视为残留（:13） |

### 1.5 交互式读取

| 文件 / 类型 | 职责 | 并发 | 上限 |
|---|---|---|---|
| `P/LiveContextReader.swift:105` `actor LiveContextReader: LiveContextReading, ScreenCaptureObserver` | 焦点、即时截图、屏幕文字、最近状态；持有后台最新一帧 | actor | 最新帧 1 张（焦点屏）；`recentTextLimit 1200`、`screenTextLimit 6000`、焦点读取 1200ms、OCR 复用 90 秒且 dHash 距离 ≤3（:153-164） |
| `P/LiveContextReader.swift:59` `final class TargetAppTracker` | 记住最近一个不是本进程的前台应用 | 锁 + `@MainActor` 观察者 | — |
| `P/RecentContextBuffer.swift:10` | 最近状态（JPEG + 指纹 + 惰性 OCR 文本） | 值类型，由 live actor 持有 | 5 个 / 300 秒 / 新状态 dHash 距离 ≥12（:25-29） |
| `P/AccessibilityReader.swift:73` | 窗口标题与选区的只读读取；`prepare()` 会**写** `AXManualAccessibility`（:110） | 阻塞；经 `BlockingCall.queue` | 单条消息 250ms、整次 800ms（:75-77） |
| `P/SelectionCopier.swift:57` `SystemSelectionCopier` | 菜单"拷贝"回退 + 剪贴板快照恢复 | `@MainActor` 静态方法；`ClipboardLock`（:45） | 复制落地 300ms，迟到观察 1 秒 |
| `P/BlockingCall.swift:12` | 两条全局串行 DispatchQueue + 超时兜底 | 静态队列 | — |

### 1.6 系统状态与配置

| 文件 / 类型 | 职责 | 并发 |
|---|---|---|
| `P/PowerProfile.swift:7` `enum PowerProfile`；`:89` `PowerMonitor` | IOKit 电源 + `ProcessInfo` 热状态 / 低电量 → 四档；每 30 秒轮询 | `final class` + 锁；`Task.detached` |
| `P/SystemStateMonitor.swift:17` | 睡眠 / 锁屏 / 屏保 → `isCaptureBlocked`；解除后延迟 5 秒 | `@MainActor` 类，标志放在锁里 |
| `P/SystemSources.swift` | `SystemIdleTimeSource`（:22）、`SystemSecureInputDetector`（:49）、`SystemFrontmostAppSource`（:75） | 无状态 |
| `P/InteractionMonitor.swift:10` | 应用激活 → `PerceptionEvent(source: .interaction, kind: .focusChange)` 写入 RawSpool | `@MainActor` + 三把锁 |
| `P/PrivacyPolicy.swift`、`P/Windows/WindowPrivacy.swift` | 整次采集与逐窗口的隐私判定（§6） | 值类型 |
| `P/PerceptionConfiguration.swift`、`P/ScreenCaptureConfiguration.swift` | 配置（`Codable`，缺字段补默认值）与校验 | 值类型 |
| `P/ScreenRecordingPermission.swift` | `CGPreflightScreenCaptureAccess` / `CGRequestScreenCaptureAccess` | — |

---

## 2. 数据流（全部 [已验证]）

### 2.1 事件模式（默认 `screen.trigger = .events`）

```
SystemEventCounterSource.sample()                    P/Trigger/EventCounterSource.swift:50
  └─ CaptureTriggerLoop.step()                       P/Trigger/CaptureTriggerLoop.swift:233
       ├─ refreshMode()  → inactive / suspended / timerOnly / events      :281
       ├─ TriggerDetector.ingest(sample, at:)        P/Trigger/TriggerDetector.swift:110
       ├─ CaptureScheduler.submit(signal, profile:)  P/Trigger/CaptureScheduler.swift:202
       └─ CaptureScheduler.poll(at:profile:)         :238  → CaptureRequest{trigger, monoTime, pointerEvents}
            └─ onRequest（PerceptionCoordinator.swift:131-133）
                 └─ ScreenCapturer.performTick(trigger:pointerEvents:)    P/ScreenCapturer.swift:259
应用切换：AppActivationObserver → triggers.appActivated(pid:)             PerceptionCoordinator.swift:211
进入 suspended：onModeChange → capturer.suspend()                         PerceptionCoordinator.swift:135
```

定时模式（`.timer`）下没有 `CaptureTriggerLoop`，`ScreenCapturer.start()` 自己循环（`P/ScreenCapturer.swift:149-164`）。

### 2.2 一次 tick（`performTick`，`P/ScreenCapturer.swift:259-465`）

| 步骤 | 位置 | 说明 |
|---|---|---|
| 1 系统阻止 | :262-268 | `blocker.isCaptureBlocked` → 收尾分段、清去重状态、`observer.didNotCapture()`，返回 `.blocked(.systemState)` |
| 2 电源档位 | :269-274 | `paused` 档 → `.blocked(.powerProfile)` |
| 3 退避 | :275-278 | **`now = clock.now()` 在这里取**（墙钟） |
| 4 上下文 | :280-288 | 前台应用（`NSWorkspace`）、安全输入、空闲秒数、键盘空闲秒数 |
| 5 整次策略 | :290-292 | `policy.decision(for:)` 为 skip → `skipTick`（:475） |
| 6 窗口清单（截图前） | :295-307 | `windows.list.snapshot()` 抛错 → `skipTick(.policyUnavailable)` |
| 7 截图 | :309-322 | `source.captureAll(excludingBundleIds: 策略 ∪ 自己, targetHeight: captureHeight, …)`；`captureHeight = max(targetHeight, recognitionHeight)`（:470） |
| 8 窗口清单（截图后）+ 涂黑 | :327-344 → `prepare`（:511-547） | 两次清单的排除区域都涂黑（`WindowRedaction.blackout`）；涂不了就丢这张图；再缩到 `targetHeight` 作为 legacy 帧 |
| 9 逐窗口 | :348-354 → `captureWindows`（:566-662） | 取前 24 个窗口 → `WindowImageCropper.crop` → `ImageHashing.fingerprint` → 焦点窗口优先读 AX（`AccessibilityBudget.allows`、`WindowChangeDetector.planAX`、`reader.capture(of:)`）→ `focusUnchanged` 一致性检查，变了则全部记 `skipped("unpaired")` |
| 10 写旧缓冲 | :366-430 | **`monoTime = clock.monotonicNanoseconds()` 在这里取**（:366）；每块显示器：指纹 → `PerceptionMetadata` → `FrameStore.append` → `PerceptionEvent` → `RawSpool.append(event, payload: nil)`；同时生成 display 级 `CapturedSurface`（`text: .skipped("windows")`、`rawRef = "分段#帧号"`，:424-428） |
| 11 通知观察者 | :446 | `observer.didCapture(capture, fingerprints:, frontmost:, at:)`（观察者是 `LiveContextReader`） |
| 12 入提取队列并返回 | :447-463 | `assembler.submit(Pending{batch, windows, epoch})`；批次 id = `CaptureBatch.makeId(at: now)` |

OCR 不在 tick 内。提取队列（`CaptureBatchAssembler.process`，`P/Windows/WindowBatchCapture.swift:289-407`）：

1. 代数不符 → 丢弃（:290-293）。
2. 每个窗口 `detector.planOCR`（:307）：
   - `.reuse` → `TextExtraction.reused(上次结果)`，`imageState = .unchanged`；
   - `.redo` 且画面没保留 → `deferral(reason: "backlog")`；`shouldRecognize()` 为 false → `deferral(reason: "deferred")`；
   - 否则 `JPEGEncoder.encode(image, quality: 0.9)` → `recognizer.recognize(jpeg:)`（:327-328）→ 坐标从裁剪图换到窗口完整范围（:334-339）→ `.fresh`；`attachesImages` 时附 `CapturedImage{jpeg, displayPixelHeight}`（:341-344）。
3. 组装 `CaptureBatch` → `extraction.sink.receive(complete)`（:391）；抛错只计数，不重试（:399-406）。

下游（应用里）：`WindowBatchIngest.receive`（`B/WindowImageStorage.swift:162`）→ `ObservationBridge.ingest`（`B/ObservationBridge.swift:60`，脱敏 → L4 检测 → 去重 → 一个事务写入）→ 带画面的面入图像队列（8 张 / 48 MB）→ `WindowImageStorage.store` 永久脱敏后存 HEIC。

### 2.3 RawSpool / FrameStore / 事后识别取帧

- 写：`FrameStore.append(image, displayId:, at:)`（`P/FrameStore.swift:99`）返回 `FrameRef{segment: "YYYY-MM-DD/<yyyyMMdd_HHmmssSSS>_d<displayId>.mp4", frameIndex}`；`RawSpool.append` 把 `PerceptionEvent` 追加到当天 `events.jsonl`（`P/RawSpool.swift:73`）。
- 推迟：`CaptureBatchAssembler.deferral`（`P/Windows/WindowBatchCapture.swift:413-444`）用同批 display 面的 `rawRef` 构造 `DeferredRecognition.locate(...)`（`C/CaptureBatch.swift:275`）；同窗口同指纹的后续面用 `sameAs` 指向第一个。
- 入库：`ocr_state = "deferred"` + `DeferredOCRWrite`（`B/ObservationBridge.swift:113-120`）。
- 补做：`DeferredRecognizer.runOnce`（`B/DeferredRecognizer.swift:162`）→ `store.pendingDeferredRecognitions` → `parse(rawRef:)`（:414）→ `reader.frame(payloadRef:frameIndex:maxHeight: 4320)`（:226；`reader` 是 `SpoolReader`，`AppModel.swift:231,266`）→ `SpoolReader.frame`（`P/SpoolReader.swift:40`）→ `FrameStore.image(segmentURL:frameIndex:)`（`P/FrameStore.swift:210`，`AVAssetImageGenerator`）→ `Self.crop`（:430）→ OCR → `bridge.completeDeferred`。
- 每轮 20 次识别、间隔 30 秒、占空比 0.3、单次超时 30 秒、失败 3 次放弃（:57-75）。
- 事后识别用的是 `targetHeight`（默认 1080）的帧，低于实时识别的 2160（`B/DeferredRecognizer.swift:14-15` 注释如实写了）。

### 2.4 交互式读取（`LiveContextReader`）

| 入口 | 位置 | 路径 |
|---|---|---|
| `focus()` / `focusForChatOpening()` | `P/LiveContextReader.swift:252,258` → `readFocus`（:262） | `target.frontmostApp()` → `checkPolicy`（:373）→ `BlockingCall.value(within: 1200ms)` 里读 `windowTitle` 与 `readSelection` →（仅 chat opening）`CopyFallback.applies` → `copier.copySelection` |
| `screen(scope,maxAge,maxHeight)` | :292 → `capturedScreen`（:296） | `checkPolicy` → `.focusedWindow` 时 `windows.captureFrontWindow`；否则 2 秒内且前台 bundleId 相同就复用 `latest`（:315），不然 `captureDisplays`（:383）现截 → JPEG 质量 0.8 |
| `screenText(scope,maxAge)` | :333 | `capturedScreen(maxHeight: 1440)` → 指纹与 `lastRecognition` 比较（90 秒内、距离 ≤3）→ `recognize`（:390：置信度 ≥0.3 的行 → `SecretRedactor.redact` → 截到 6000 字） |
| `recentStates()` | :347 | 对没有文字的状态逐个 OCR 并缓存 → `distinctStates`（Jaccard ≥0.8 的旧状态去掉） |
| 后台衔接 | `didCapture`（:205）/ `didNotCapture`（:213）/ `appDidActivate`（:218） | 采集器每次 tick 后推最新帧；应用切换 1.5 秒后自己截一次 |

调用方：`AmaiAssistant/AssistantSession.swift:337,345,370`、`AmaiAssistant/ScreenLook.swift:21`（经协议 `LiveContextReading`）；`Amai/Assistant/AssistantController.swift:161,253` 与 `ChatViewModel.swift:90,99`（经具体类型）。

---

## 3. `CaptureBatch` 及子类型

### 3.1 字段全表（`C/CaptureBatch.swift`）

**`CaptureBatch`（:8，`Sendable, Equatable`，非 Codable）**

| 字段 | 类型 | 平台语义 |
|---|---|---|
| `id` | `UUID`（UUIDv7，:43-54） | 无关 |
| `wallTime` | `Date` | 无关 |
| `monoTime` | `UInt64` 纳秒 | 值本身无关；含义是**本机开机以来的运行时间**（§10） |
| `trigger` | `CaptureTrigger{kind, detail: String?}` | kind 枚举偏桌面（click / scrollStop / windowFocus…） |
| `idleSeconds` | `Double?` | 无关（来源是 macOS HID 状态） |
| `keyIdleSeconds` | `Double?` | 注释里写的是"这台 Mac 上有没有键盘输入"（:14-16） |
| `skipReason` | `String?`（`SkipReason` 原始值） | 无关 |
| `surfaces` | `[CapturedSurface]` | 见下 |
| `displays` | `[CapturedDisplay]` | macOS |
| `excludedWindowCount` | `Int` | 无关 |

**`CapturedDisplay`（:65）**：`displayId: UInt32`（`CGDirectDisplayID`）、`bounds: CGRect`（Quartz 全局坐标，点）、`pixelWidth`、`pixelHeight`。

**`CaptureTrigger`（:81）**：`Kind: String` = timer / appSwitch / windowFocus / click / typingPause / scrollStop / clipboard / visualChange / manual；`detail` 形如 `"sustained +click +typingPause"`（`P/Trigger/CaptureScheduler.swift:345-357`）。`Kind` 是 `String, Sendable, CaseIterable`，**没有声明 Codable**。

**`CapturedSurface`（:95）**

| 字段 | 类型 | 平台语义 |
|---|---|---|
| `id` | `UUID`（v4；display 面沿用 `PerceptionEvent.id`，window 面是 `UUID()`） | 无关 |
| `scope` | `display` / `window` / `app` | 感知层不产生 `app`；唯一生产方是旧缓冲供数 `B/LegacySpoolFeeder.swift:198`（把 `focusChange` 事件转成 app 面）[已验证 grep] |
| `displayId` | `UInt32?` | macOS |
| `windowId` | `UInt32?`（`CGWindowID`） | macOS；只在本次登录会话内稳定 |
| `appName` | `String?` | 无关 |
| `bundleId` | `String?` | Apple 平台 |
| `windowTitle` | `String?` | 无关（未脱敏） |
| `isFocused` | `Bool` | 无关 |
| `text` | `TextExtraction` | 见下 |
| `rawRef` | `String?` | **本机 RawSpool 相对路径 + 帧号**，只对采集设备有意义 |
| `window` | `WindowSurface?` | macOS |
| `accessibility` | `AccessibilityExtraction` | macOS AX |
| `image` | `CapturedImage?` | 无关（JPEG） |
| `secureFieldFrames`（计算属性，:149） | `[CGRect]?` | nil = 不知道，空数组 = 确认没有 |

**`WindowSurface`（:156）**：`pid: Int32`、`frame: CGRect`、`layer: Int`（`kCGWindowLayer`）、`zOrder`、`visibleRegion: [CGRect]`、`visibleFraction: Double`、`imageState: changed|unchanged`、`imageCoverage: CGRect?`。全部是全局坐标（点）。

**`CapturedImage`（:195）**：`jpeg: Data`、`displayPixelHeight: Int`。

**`TextExtraction`（:226）**：`.fresh(OCRResult)` / `.reused(OCRResult)` / `.skipped(String)` / `.failed` / `.deferred(DeferredRecognition)`。

**`DeferredRecognition`（:250）**：`reason`（"deferred" | "backlog"）、`rawRef`、`region: OCRBox`、`visibleParts: [OCRBox]`、`coverage: CGRect`、`sameAs: UUID?`。

**`AccessibilityExtraction`（:207）**：`.fresh(AXSnapshot)` / `.reused(AXSnapshot)` / `.skipped("budget"|"unpaired"|"none")` / `.unavailable(AXUnavailableReason.rawValue)`。

**`OCRResult` / `OCRLine` / `OCRBox`（`C/TextRecognition.swift`）**：`OCRBox{x,y,width,height: Double}`（0–1，原点左上）；`OCRLine{text, confidence: Float, box: OCRBox?}`；`OCRResult{lines}`。`OCRBox`、`OCRLine` 是 Codable，**`OCRResult` 不是**（:33）。

**`AXSnapshot`（`C/AccessibilitySnapshot.swift:57`，非 Codable）**：`nodes: [AXNode]`、`secureFieldFrames: [CGRect]`、`hasUnlocatedSecureField`、`visibleOnly`、`truncated`、`truncations: [Truncation]`、`visitedCount`、`elapsedMs`。

**`AXNode`（:8，Codable）**：`role`、`subrole`、`title`、`value`、`description`、`frame: CGRect?`、`depth`、`childCount`、`isFocused`。`role` 是 macOS AX 角色字符串；`editableRoles`（:41）写死了 `AXTextField` 等四个。

### 3.2 Codable / Sendable 一览

| 类型 | Sendable | Codable |
|---|---|---|
| `CaptureBatch`、`CapturedSurface`、`CapturedDisplay`、`WindowSurface`、`CapturedImage`、`CaptureTrigger`、`TextExtraction`、`AccessibilityExtraction`、`DeferredRecognition`、`OCRResult`、`AXSnapshot`、`ScreenFingerprint`、`FocusSnapshot`、`ScreenImage`、`RecentTextState` | 是 | **否** |
| `OCRBox`、`OCRLine`、`AXNode`、`AXSnapshot.Truncation`、`PerceptionEvent` 及其元数据、`ScreenScope`、`PrivacyLevel`、`SkipReason`、`PowerProfile`、`PerceptionConfiguration` 全家、`WindowPrivacyRule` | 是 | 是 |

`CaptureBatchSink`（:60）是 `Sendable` 协议，`receive` 为 `async throws`。

### 3.3 图像的形态

- 采集器内部：`CGImage`（`CapturedFrame`、`WindowImage`、`CaptureBatchAssembler.Window.image`，都是 `@unchecked Sendable`）。
- 批次里：`CapturedImage.jpeg: Data`（质量 0.9，就是送去 OCR 的那一份），只有窗口级、且这一批 `.fresh` 时才带，并且要 `attachesImages = true`（应用里等于 `config.observations.storesImages`，`AppModel.swift:346,360`）。
- display 级的面不带图，只带 `rawRef`。
- 交互式读取：`ScreenImage.jpeg`（质量 0.8）。

### 3.4 批次大小的线索

- 一批最多 24 个窗口面 + 每块显示器一个 display 面（[已验证] `maxWindowsPerBatch`）。
- **沿用的结果按值整份带上**：`.reused(OCRResult)`、`.reused(AXSnapshot)` 每一批都重新携带全文（`C/CaptureBatch.swift:210,229` 的设计说明），没有增量 / 引用形式。
- 单个窗口的 AX 上限：5000 节点、单段 10,000 字符、总量 300,000 字符（`P/Windows/AccessibilitySnapshotter.swift:27-28`）；Bridge 入库时再截到 128 KB / 2000 块（`B/ObservationBridge.swift:36-37`）。
- 频率：事件触发上限 30 次 / 分钟，另加定时兜底（默认 10 秒）。
- JPEG 字节数没有实测值写在代码里。**[推测]** 质量 0.9、显示器按 2160 高取图时，单个大窗口在数百 KB 到 1–2 MB；下游图像队列的预算是 8 张 / 48 MB（`B/WindowImageStorage.swift:113-117`），可以反推单张预期不超过约 6 MB。
- 采集侧注释：原始分辨率下每块显示器的截图"二十多 MB"（`P/Windows/WindowBatchCapture.swift:26`，指解码后的位图）。

---

## 4. macOS API 依赖清单

### 4.1 平台相关（换平台必须重写）

| 框架 / API | 文件:行 | 符号 | 用途 |
|---|---|---|---|
| ScreenCaptureKit：`SCShareableContent`、`SCContentFilter(display:excludingApplications:)`、`SCStreamConfiguration`、`SCScreenshotManager.captureImage` | `P/ScreenFrameSource.swift:59,91,96,104` | `ScreenCaptureKitSource.captureAll` | 整屏单帧截图、按应用抠除 |
| 同上，`SCContentFilter(desktopIndependentWindow:)` | `P/LiveContextReader.swift:26,37,48` | `captureFrontWindow` | 交互式的单窗口截图 |
| CoreGraphics 权限：`CGPreflightScreenCaptureAccess` / `CGRequestScreenCaptureAccess` | `P/ScreenFrameSource.swift:51`、`P/LiveContextReader.swift:23`、`P/ScreenRecordingPermission.swift:9,15` | — | 屏幕录制权限 |
| CoreGraphics 窗口服务：`CGWindowListCopyWindowInfo`、`kCGWindow*`、`CGGetActiveDisplayList`、`CGDisplayBounds` | `P/Windows/WindowInventory.swift:241-285` | `SystemWindowListSource` | 窗口清单、显示器范围 |
| CoreGraphics 事件：`CGEventSource.counterForEventType`、`secondsSinceLastEventType`、`CGEvent(source:nil).location` | `P/Trigger/EventCounterSource.swift:57,62`、`P/SystemSources.swift:31,38` | `SystemEventCounterSource`、`SystemIdleTimeSource` | 零权限的输入计数与空闲时长 |
| AppKit：`NSWorkspace.frontmostApplication`、`didActivateApplicationNotification`、`willSleep` / `didWake`、`NSRunningApplication`、`NSScreen`、`NSEvent.mouseLocation`、`NSPasteboard`、`NSApp.keyWindow` | `P/SystemSources.swift:80`、`P/Trigger/AppActivationObserver.swift:17`、`P/InteractionMonitor.swift:40`、`P/LiveContextReader.swift:70-83`、`P/SystemStateMonitor.swift:49-54`、`P/Windows/WindowInventory.swift:261`、`P/ScreenFrameSource.swift:133-137`、`P/SelectionCopier.swift:83,115-127` | 多处 | 前台应用、应用切换、睡眠、缩放比例、剪贴板 |
| `DistributedNotificationCenter`（`com.apple.screenIsLocked` 等四个通知名） | `P/SystemStateMonitor.swift:56-66` | `SystemStateMonitor.start` | 锁屏、屏保（非公开约定的通知名） |
| Carbon：`IsSecureEventInputEnabled` | `P/SystemSources.swift:53`、`P/AccessibilityReader.swift:134`、`P/SelectionCopier.swift:117,127` | `SystemSecureInputDetector` | 安全输入 |
| ApplicationServices AX：`AXIsProcessTrusted`、`AXUIElementCreateApplication`、`AXUIElementCopyAttributeValue`、`…CopyMultipleAttributeValues`、`…CopyParameterizedAttributeValue`、`…SetMessagingTimeout`、`…SetAttributeValue`、`…PerformAction`、`AXTextMarkerRange*` | `P/Windows/AccessibilityTreeSource.swift:102-246`、`P/AccessibilityReader.swift:81-436`、`P/SelectionCopier.swift:161-213` | `SystemAccessibilityTree`、`AccessibilityReader`、`AXRead`、`EditMenu` | 整树快照、选区、菜单拷贝 |
| IOKit.ps：`IOPSCopyPowerSourcesInfo`、`IOPSCopyPowerSourcesList`、`IOPSGetProvidingPowerSourceType`、`IOPSGetPowerSourceDescription` | `P/PowerProfile.swift:148-163`（文件内行号） | `PowerMonitor.readSnapshot` | 电源、电量 |
| AVFoundation / CoreVideo / CoreMedia：`AVAssetWriter`、`AVAssetWriterInputPixelBufferAdaptor`、`AVVideoCodecType.hevc`、`AVAssetImageGenerator`、`CVPixelBuffer*`、`CMTime` | `P/FrameStore.swift:99-134,210-219,241-306` | `FrameStore` | HEVC 分段读写。**没有直接使用 VideoToolbox**（[已验证] grep 无 `import VideoToolbox`） |
| Vision：`VNRecognizeTextRequest`、`VNImageRequestHandler` | `P/VisionTextRecognizer.swift:16-24` | `VisionTextRecognizer` | OCR（iOS 可用，PoC 直接复用同一个源文件） |
| ImageIO / UniformTypeIdentifiers：`CGImageDestination*` | `P/ImageHashing.swift:38-46` | `JPEGEncoder` | JPEG 编码（iOS 可用） |
| Darwin：`clock_gettime_nsec_np`、`DispatchTime.uptimeNanoseconds`、`OSAllocatedUnfairLock`、`os.Logger` | `C/AmaiClock.swift:16,26-27`、多处 | — | 时钟、锁、日志 |

### 4.2 平台无关的纯逻辑（可复用；语言换成 Go 时需要重写）

| 逻辑 | 位置 | 备注 |
|---|---|---|
| 触发检测 | `P/Trigger/TriggerDetector.swift` | 只依赖 `CGPoint` |
| 调度 | `P/Trigger/CaptureScheduler.swift` | 只依赖 `PowerProfile` |
| 电源档位决议 | `PowerProfile.resolve(_:)`（`P/PowerProfile.swift:52`） | 输入是 `PowerSnapshot` |
| 窗口几何 | `P/Windows/WindowGeometry.swift`、`WindowInventory.build`（`P/Windows/WindowInventory.swift:170`） | 输入是 `WindowListSnapshot` |
| 变化检测规则 | `P/Windows/WindowChangeDetector.swift` | — |
| AX 预算 | `P/Windows/AccessibilityBudget.swift` | — |
| AX 遍历与窗口匹配 | `AccessibilitySnapshotter.read`、`AXWindowMatcher`（`P/Windows/AccessibilitySnapshotter.swift:79,220`） | 遍历对 `AccessibilityTreeSource` 泛型；角色名是 macOS 的 |
| 隐私判定 | `P/PrivacyPolicy.swift`、`P/Windows/WindowPrivacy.swift` | bundle id 清单是 macOS 的 |
| 最近状态 | `P/RecentContextBuffer.swift` | — |
| 指纹比较 | `ScreenFingerprint.layoutDistance` / `changedDetailCells` / `isSameScreen`、`ScreenTextSimilarity`（`C/ScreenFingerprint.swift:35-62,109-132`） | **计算**指纹的部分在 `#if canImport(CoreGraphics)` 里（:65-104） |
| 脱敏与 L4 规则 | `C/SecretRedactor.swift`、`C/RuleCloudProhibitionDetector.swift`、`C/EgressGate.swift` | 依赖 `NSRegularExpression`（ICU 语法：占有量词、lookbehind）；Go 的 `regexp`（RE2）不支持这些语法 |
| 坐标换算 | `C/SurfaceGeometry.swift`、`DeferredRecognition.locate`（`C/CaptureBatch.swift:275`） | 依赖 `CGRect` |
| RawSpool 的索引、清理、删除 | `P/RawSpool.swift` | 纯 Foundation |

`C/` 里除了 `AmaiLog.swift`（`import os`）与 `ScreenFingerprint` 的计算部分，其余只依赖 Foundation + CoreGraphics 的几何类型。`Package.swift:47` 的注释"AmaiCore 无平台依赖"不准确：`CaptureBatch.swift:1`、`AccessibilitySnapshot.swift:1`、`SurfaceGeometry.swift:1` 无条件 `import CoreGraphics`，只能在 Apple 平台编译。

---

## 5. 去重、过滤、预处理、压缩

| 环节 | 位置 | 参数 |
|---|---|---|
| dHash | `C/ScreenFingerprint.swift:71-83` | 9×8 灰度（插值 `.low`）→ 64 位；汉明距离 ≤5 视为版式相同（:22） |
| 灰度网格 | `C/ScreenFingerprint.swift:86-88` | 128×128（插值 `.medium`）；单格亮度差 >8 算变化；变化格数 ≤6 视为同一屏（:24-28） |
| 文字相似度 | `C/ScreenFingerprint.swift:109-132` | 行集合 Jaccard ≥0.9；单字符行不计 |
| 显示器级去重 | `P/ScreenCapturer.swift:382-388` | 只写元数据 `duplicateOf` / `changeDistance`；**帧照样编码进视频** |
| 窗口级变化检测（OCR） | `WindowChangeDetector.planOCR`（`P/Windows/WindowChangeDetector.swift:224`） | 与"得出现有结果时的那张画面"比指纹；连续沿用 30 次且已过 30 秒、或满 300 秒强制重做；最多跟踪 128 个窗口（:162-170） |
| 窗口级变化检测（AX） | `planAX`（:241）+ `WindowChangeRules.ax`（:76） | 图像变 / 事件落在窗口 / 标题、frame、焦点变化 / 强制刷新 → 重做；受预算约束 |
| AX 预算 | `P/Windows/AccessibilityBudget.swift:46-55` | 中位耗时 ≤40ms：0 秒；≤120ms：3 秒；≤240ms：15 秒；更慢：60 秒；焦点窗口最长 3 秒（中位数 >250ms 时除外）；8 个样本；最多 64 个应用 |
| 每批 AX 配额 | `P/Windows/WindowBatchCapture.swift:43` | 非焦点、无事件的读取每批 2 次；时间预算 0.4 秒，用到 0.8 秒后这一批不再读 |
| AX 整树上限 | `P/Windows/AccessibilitySnapshotter.swift:27-29` | 250ms、5000 节点、访问 15000、深度 64、单段 10,000 字符、总 300,000 字符、只留可见、按滚动区域裁剪 |
| 窗口过滤 | `P/Windows/WindowInventory.swift:72-77` | 层 0、≥120×80 点、alpha ≥0.5、可见比例 ≥0.05 |
| 窗口裁剪 | `WindowImageCropper.crop`（`P/Windows/WindowImage.swift:68`） | 可见区域外接矩形；多块时其余涂黑；最小边 16 像素 |
| 识别用截图高度 | `P/ScreenCaptureConfiguration.swift:28` | `recognitionHeight` 默认 2160（允许 720–4320） |
| 旧缓冲帧缩放 | `ScreenCapturer.scaled`（`P/ScreenCapturer.swift:550`） | `targetHeight` 默认 1080（允许 720 / 1080），宽高取偶数，插值 `.high` |
| HEVC 分段 | `P/FrameStore.swift:28-30,272-289` | 质量 0.55（`encodeQuality`）；关键帧间隔 30；1 fps 名义时基；不重排帧；质量模式不可用时回退 2 Mbps；每段 600 帧 / 600 秒 |
| 窗口 JPEG | `P/Windows/WindowBatchCapture.swift:44` | 质量 0.9 |
| 最近状态 JPEG | `P/LiveContextReader.swift:245` | 缩到 1080 高、质量 0.7 |
| 交互式截图 JPEG | `P/LiveContextReader.swift:405` | 质量 0.8 |
| 取帧 JPEG | `P/SpoolReader.swift:53` | 质量 0.85 |
| OCR 行过滤（仅交互式） | `P/LiveContextReader.swift:392` | 置信度 ≥0.3 |
| 触发合并 | `P/Trigger/CaptureScheduler.swift` | 见 §1.2 |

感知层**不做**文字脱敏与按内容去重（那是 Bridge）；唯一的例外是交互式读取的 `recognize`（`P/LiveContextReader.swift:394`）调用了 `SecretRedactor.redact`。

---

## 6. 隐私

### 6.1 判定点

| 机制 | 位置 | 行为 |
|---|---|---|
| 整次采集的策略 | `ExclusionListPolicy.decision`（`P/PrivacyPolicy.swift:69-79`） | 顺序：用户暂停 → 安全输入 → 前台 bundle id 在排除列表 → 前台应用名在排除列表 |
| 默认排除 | `P/PrivacyPolicy.swift:51-59` | 1Password（两个）、Bitwarden、钥匙串访问、Apple 密码、KeePassXC |
| 安全输入 | `SystemSecureInputDetector`（`P/SystemSources.swift:49-54`） | `IsSecureEventInputEnabled()` |
| 系统层抠除 | `P/ScreenFrameSource.swift:70,91` | `SCContentFilter(excludingApplications:)`：排除列表 ∪ 自己的 bundle id |
| 窗口级判定 | `WindowPrivacyPolicy.decision`（`P/Windows/WindowPrivacy.swift:91-112`） | 应用排除、标题规则、无痕窗口 |
| 无痕窗口 | `PrivateBrowsing`（:127-153） | 只对浏览器名单按标题字样识别；代码注释明确写了"尽力而为，会漏判" |
| 涂黑 | `WindowRedaction.blackout`（`P/Windows/WindowImage.swift:152`） | 纯黑，外扩 1 像素；在 OCR 与写旧缓冲之前 |
| AX 密码框 | `P/Windows/AccessibilitySnapshotter.swift:143-155` | `AXSecureTextField` 不读文字、不进子树，只记位置；没位置则 `hasUnlocatedSecureField = true` |
| 交互式读取 | `LiveContextReader.checkPolicy`（`P/LiveContextReader.swift:373-381`） | 只用 `PrivacyPolicy`（应用级 + 安全输入） |
| 选区读取 | `P/AccessibilityReader.swift:134,140` | 安全输入或焦点是密码框时拒绝 |
| 跳过时的占位 | `skipTick`（`P/ScreenCapturer.swift:475-502`） | 只有空闲秒数与原因，不含应用名 |
| 焦点事件 | `InteractionMonitor.makeEvent`（`P/InteractionMonitor.swift:59-73`） | 被排除应用只写占位 |

### 6.2 fail-closed 的具体位置

| 条件 | 位置 | 结果 |
|---|---|---|
| 有窗口却枚举不到任何应用，且排除列表非空 | `P/ScreenFrameSource.swift:67-69` | 抛错，丢这一帧 |
| 窗口列表读不到（截图前） | `P/ScreenCapturer.swift:302-306` | `skipTick(.policyUnavailable)` |
| 窗口列表读不到（截图后） | `P/ScreenCapturer.swift:330-333` | 同上 |
| 窗口列表条目缺关键字段 | `P/Windows/WindowInventory.swift:253-256` | 抛 `unavailable` |
| 窗口归属解析不出来 | `P/Windows/WindowPrivacy.swift:94` | `.excluded(.undetermined)` |
| 有规则要看标题而标题读不到 | `P/Windows/WindowPrivacy.swift:107` | `.excluded(.undetermined)` |
| 涂黑失败 | `P/ScreenCapturer.swift:522-528` | 丢这张图 |
| 清单里没有这块显示器而有排除区域 | `P/ScreenCapturer.swift:530-534` | 丢这张图 |
| AX 读取期间焦点变了 | `P/ScreenCapturer.swift:638-646` | `skipped("unpaired")` |
| 密码框位置不知道 | `C/CaptureBatch.swift:149-152` | `secureFieldFrames == nil` |
| 两条规则条件都为空 | `P/Windows/WindowPrivacy.swift:5` | 匹配所有窗口 |

### 6.3 未脱敏数据停在哪里（[已验证]）

**内存**

| 位置 | 内容 | 上限 |
|---|---|---|
| tick 内的 `RecognitionFrame` | 每块显示器一张识别分辨率的 `CGImage`（已涂黑排除窗口） | tick 结束释放 |
| `CaptureBatchAssembler.queue` | 窗口 `CGImage` + AX 快照 + 显示器面 | 持图批次 ≤3，总 ≤16 |
| `ScreenCapturer.axDetector` 与 `CaptureBatchAssembler.detector` | 每个窗口上一次的 `AXCapture` / `OCRResult`（原文） | 各 ≤128 个窗口；窗口离屏或控制操作后清掉 |
| `LiveContextReader.latest` | 焦点屏最新一帧 `CGImage`（`targetHeight`） | 1 张；`didNotCapture` / `forget` 清掉 |
| `RecentContextBuffer` | JPEG（未脱敏）+ 惰性 OCR 文本（已过 `SecretRedactor`） | 5 个 / 300 秒 |
| `LiveContextReader.lastRecognition` | 文字（已过 `SecretRedactor`） | 1 份 |
| Bridge：`WindowBatchIngest.queue` | 窗口 JPEG | 8 张 / 48 MB |

**磁盘**

| 位置 | 内容 | 保留 |
|---|---|---|
| `raw/YYYY-MM-DD/*.mp4`（及 `.part`） | 整屏画面，1080 高 HEVC。被排除窗口已涂黑，**凭据、密码框未遮** | 72 小时 / 2 GB |
| `raw/YYYY-MM-DD/events.jsonl` | 应用名、bundle id、显示器、空闲秒数、指纹、触发原因。**不含窗口标题**（`ScreenCapturer` 没有设置 `metadata.windowTitle`，`P/ScreenCapturer.swift:373-381`） | 同上 |

- TTL 按整天目录删：只有目录名早于 `(now − maxAge)` 所在日才删（`P/RawSpool.swift:141-146`），所以实际保留时间在 72–96 小时之间。
- 容量清理跳过 `.part` 与 `events.jsonl`（:236）。
- 用户删除时间段：`PerceptionCoordinator.erase`（:298-303）→ 先收尾分段、`live.forget()`、`spool.erase`；与时间段重叠的分段整段删除（`P/RawSpool.swift:168-203`）。

### 6.4 与文档不一致的一处隐私行为

交互式读取**没有**窗口级排除：

- `LiveContextReader.Dependencies`（`P/LiveContextReader.swift:106-119`）只有 `policy: any PrivacyPolicy`，没有 `WindowPrivacyPolicy`；
- `captureDisplays`（:383-388）与 `captureFrontWindow`（:22-53）现截的画面不经过 `WindowRedaction.blackout`；
- 只有复用后台最新帧时（:315-316）拿到的才是涂黑后的画面（`observer.didCapture` 收到的是 `prepared.legacy`，`P/ScreenCapturer.swift:340,446`）。

后果：前台应用不在排除列表时，屏幕上的无痕窗口、命中标题规则的窗口会进入交互式截图与 OCR 文字。`docs/architecture.md:169` 写的是"经过与后台采集相同的隐私策略"。下游 `EgressImageScreening` 是否补上这一层 **[未核实]**。

---

## 7. PowerProfile / SystemStateMonitor / "能否做重活"

### 7.1 生产

- `PowerMonitor`（`P/PowerProfile.swift:89`）：`init` 时读一次；`start()` 之后每 30 秒 `refresh()`；`currentProfile` 是锁里的同步读。
- 规则 `PowerProfile.resolve`（:52-66）：热 critical → paused；接电 → performance；电量 ≤10% → paused，≤40% → saver，其余 balanced；热 serious 或系统低电量模式 → 至少 saver。
- `SystemStateMonitor.isCaptureBlocked`（`P/SystemStateMonitor.swift:36`）：睡眠 / 锁屏 / 屏保任一为真，或解除后 5 秒内。

### 7.2 下发方式：**拉取，不是广播**

没有任何订阅 / 通知机制。消费者各自同步读：

| 消费者 | 位置 | 读什么 |
|---|---|---|
| `ScreenCapturer.performTick` | `P/ScreenCapturer.swift:262,269-270` | `blocker.isCaptureBlocked`、`profile.capturesScreen` |
| `ScreenCapturer.effectiveInterval` | :241-243 | `intervalMultiplier`（saver ×3） |
| `CaptureTriggerLoop.refreshMode` | `P/Trigger/CaptureTriggerLoop.swift:281-292` | 两者 → 四种模式 |
| `CaptureScheduler.submit / poll` | `P/Trigger/CaptureScheduler.swift:208,240,247,336` | `allowsEventTriggers`（只有 performance / balanced）、`capturesScreen`、`intervalMultiplier` |
| `PerceptionCoordinator.currentPowerProfile` | `P/PerceptionCoordinator.swift:143`（`nonisolated`） | 给 App |
| `PerceptionCoordinator.status()` | :325-326 | UI |

### 7.3 "能否做重活"

判定**不在感知层**，在 `AppModel.init`（`Sources/Amai/AppModel.swift:236-243`）：

```swift
let heavyWorkAllowed: @Sendable () -> Bool = { [perception] in
    if verificationOverride { return true }
    if InferenceGate.shared.interactiveRecentlyActive() { return false }
    switch perception.currentPowerProfile {
    case .performance, .balanced: return true
    case .saver, .paused: return false
    }
}
```

同一个闭包的四个消费者：

| 消费者 | 位置 |
|---|---|
| 实时 OCR：`coordinator.setBatchSink(..., shouldRecognize:)` → `WindowCapture.Extraction.shouldRecognize` → `CaptureBatchAssembler.process` | `AppModel.swift:349,360`；`P/Windows/WindowBatchCapture.swift:320` |
| `DeferredRecognizer.shouldRun` | `AppModel.swift:270` |
| `LegacySpoolFeeder.shouldRun` | `AppModel.swift:510` |
| `MemoryGenerationRunner.shouldRun` | `AppModel.swift:410` |

AX 读取不受它影响（`P/Windows/WindowBatchCapture.swift:86`）。

### 7.4 发现的问题

**电源档位在采集停止时不刷新。** `power.start()` 只在 `PerceptionCoordinator.start()` 里调用（`P/PerceptionCoordinator.swift:207`），`stop()` 里 `power.stop()`（:239）。用户没开始采集或停止采集后，`currentProfile` 停在上一次的读数，而 `heavyWorkAllowed` 仍被事后识别与记忆生成使用。[已验证] `PowerMonitor.refresh` 的唯一调用方是它自己的轮询任务（`P/PowerProfile.swift:116`）。用户暂停（`pause()`）不受影响，那时轮询还在。

---

## 8. 与下游的耦合；全局状态

### 8.1 注入点

| 边界 | 形式 | 位置 |
|---|---|---|
| 批次下游 | 协议 `CaptureBatchSink` | `C/CaptureBatch.swift:60`；装配 `P/PerceptionCoordinator.swift:154` |
| OCR | 协议 `TextRecognizer` | `C/TextRecognition.swift:49` |
| 能否识别 | 闭包 `@Sendable () -> Bool` | `P/Windows/WindowBatchCapture.swift:87` |
| 取帧 | 协议 `PerceptionReading` | `C/PerceptionReading.swift:5` |
| 交互式读取 | 协议 `LiveContextReading` | `C/LiveContext.swift:93` |
| 采集内部 I/O | `ScreenFrameSource`、`WindowListSource`、`AccessibilityTreeSource`、`EventCounterSource`、`IdleTimeSource`、`SecureInputDetector`、`FrontmostAppSource`、`PowerProfileSource`、`CaptureBlocker`、`AmaiClock` | 均有测试替身 |

包依赖方向在 `Package.swift` 里强制：`AmaiBridge` 只依赖 `AmaiCore` + `AmaiStore`，不依赖 `AmaiPerception`。

### 8.2 会阻碍拆到独立进程 / 设备的进程内耦合

| # | 耦合 | 位置 | 说明 |
|---|---|---|---|
| 1 | 未脱敏批次直接作为函数参数传递 | `P/Windows/WindowBatchCapture.swift:391` | 类型不可序列化；脱敏在下游 |
| 2 | 交付失败即丢 | `C/CaptureBatch.swift:57-62`；`WindowBatchCapture.swift:399-406` | 没有重试、没有发件箱；"未脱敏不得落盘"的约束与离线缓冲冲突 |
| 3 | `rawRef` 是本机文件路径 | `P/ScreenCapturer.swift:427`；`B/DeferredRecognizer.swift:221-226` | 事后识别方必须能读采集设备的 `raw/` |
| 4 | `PerceptionCoordinator.spool` 公开，App 直接构造 `SpoolReader(spool:)` | `P/PerceptionCoordinator.swift:48`；`AppModel.swift:231` | 共享 actor + 共享文件系统 |
| 5 | `shouldRecognize` 同步闭包跨层 | `AppModel.swift:236-243` | 读 `InferenceGate.shared`（推理侧单例）与电源档位；跨进程后变成需要同步的状态 |
| 6 | `LiveContextReader` 同时是采集器的观察者与助手的读取入口 | `P/PerceptionCoordinator.swift:119`；`AppModel.swift:371` | 最新帧缓存是进程内共享状态 |
| 7 | 助手持有具体类型 | `Amai/Assistant/AssistantController.swift:26,85,253` | `focusForChatOpening()` 不在 `LiveContextReading` 协议里 |
| 8 | `ownBundleIds = Bundle.main.bundleIdentifier` | `P/PerceptionCoordinator.swift:89`；`AppModel.swift:261-263` | 感知搬进独立进程后，`Bundle.main` 不再是界面进程，Amai 的聊天面板不会被排除 |
| 9 | 本进程 pid / 窗口判断 | `P/LiveContextReader.swift:63`（`ownPid`）；`P/AccessibilityReader.swift:131`；`P/SelectionCopier.swift:116,127`（`NSApp?.keyWindow`） | 同上：假设感知与界面在同一进程 |
| 10 | `CaptureEpoch` | `P/Windows/WindowBatchCapture.swift:166` | 采集器与提取队列共享的锁对象（两者都在感知侧，拆分时一起走即可） |
| 11 | 事后识别的排除规则在 App 启动时固化 | `AppModel.swift:261-275` | 与感知侧的 `apply(configuration)` 不同步（注释写了"改后重启生效"） |
| 12 | 采集意图存在 `UserDefaults` | `AppModel.swift:529`（`amai.captureIntent`） | 单机状态 |

### 8.3 static / 单例 / 全局状态清单

**可变的全局状态**

| 位置 | 符号 | 内容 |
|---|---|---|
| `P/AccessibilityReader.swift:455` | `WebEngine.cache` | `OSAllocatedUnfairLock<[String: WebEngine]>`，按应用路径缓存，无上限 |
| `P/SelectionCopier.swift:46` | `ClipboardLock.held` | `@MainActor static var` |
| `P/BlockingCall.swift:13,15` | `BlockingCall.queue`、`snapshotQueue` | 两条进程级串行队列 |

**系统单例**

`NSWorkspace.shared`、`NSPasteboard.general`、`DistributedNotificationCenter.default()`、`NSApp`、`Bundle.main`、`ProcessInfo.processInfo`、`FileManager.default`；iOS PoC 里 `SCContentSharingPicker.shared`、`UIDevice.current`。

**不可变的静态常量（不阻碍拆分）**

`AmaiLog.subsystem`（`C/AmaiLog.swift:8`）、`EgressGate.standard`（`C/EgressGate.swift:48`）、`SecretRedactor.rules` 等（`C/SecretRedactor.swift:38,80,155`）、`RuleCloudProhibitionDetector.localOnlyApps / credentialPattern`（`C/RuleCloudProhibitionDetector.swift:29,35`）、`ExclusionListPolicy.defaultExcludedBundleIds`、`PrivateBrowsing.browserBundleIds / markers`、`WebEngine.browsers`、`ScreenCapturer.failureBackoff`、`ScreenFingerprint` 的四个阈值、各 `Configuration.default`、`textRoles` / `webAttributes` / `axClippingRoles`（文件级 `let`）。

**感知层之外、但被感知路径读到的单例**：`InferenceGate.shared`（`AppModel.swift:238`）。

感知层内部**没有**自己的单例类型；所有长生命周期对象都由 `PerceptionCoordinator.init` 创建。注意 `ScreenCaptureKitSource()` 被实例化了三次（`P/PerceptionCoordinator.swift:95,96,109`），无状态，无影响。

---

## 9. iOS PoC

### 9.1 验证了什么（代码）

| 路径 | 文件 | 内容 |
|---|---|---|
| ReplayKit 广播上传扩展 | `Apps/AmaiIOSPoC/Broadcast/SampleHandler.swift:8` | `RPBroadcastSampleHandler`：视频帧 → `FrameSink.consume`；记录开始 / 暂停 / 恢复 / 结束 / `broadcastAnnotated(withApplicationInfo:)`（前台 bundle id）；音频只计数 |
| ScreenCaptureKit（iOS 27） | `Apps/AmaiIOSPoC/App/SCKCapture.swift:11` | `SCContentSharingPicker` → `SCStream`；记录帧状态与停止错误码；整个文件在 `#if canImport(ScreenCaptureKit)` 内 |
| 共用的帧处理 | `Apps/AmaiIOSPoC/Shared/FrameSink.swift:21` | 按间隔抽样（1/5/10/30 秒）、长边缩到 1280、自带 dHash 去重（阈值 5）、JPEG 质量 0.6 落盘到 App Group 容器；>3 秒无帧记 `frameGap` |
| 存储与日志 | `Apps/AmaiIOSPoC/Shared/PoCStore.swift` | 截图 ≤300 张 / 24 小时；`events-<进程>.jsonl` 只含数字与状态码；`DeviceStats`（内存、电量、热状态）；`LockStateObserver` 用 Darwin 通知 `com.apple.springboard.lockstate`（非公开，注释标明只用于诊断） |
| 模拟帧源与下游 | `App/MockFrameSource.swift`、`App/Downstream.swift`、`App/MockRun.swift` | 合成画面 → `FrameSink` → `VisionTextRecognizer` → `SecretRedactor` → `PerceptionEvent` / `Observation` → 规则生成 `ActivitySegment` → `MemoryStore.writeDailyTimeline` → 读回核对 8 项 |
| 真机操作脚本 | `UITests/DeviceRounds.swift` | 10 个 XCUITest 轮次（选择器、切 App、锁屏、密码框、真机跑模拟流程）；不是断言式测试 |

### 9.2 与 AmaiCore / AmaiMemory 的关系

- 独立 Xcode 工程，经 `XCLocalSwiftPackageReference "../.."` 链接 `AmaiCore` 与 `AmaiMemory` 两个 product（`project.pbxproj:12-13,484-497`）。
- `VisionTextRecognizer.swift` 是**按文件路径直接编进 App**的（`project.pbxproj:55`：`path = ../../Sources/AmaiPerception/VisionTextRecognizer.swift`），不是链接 `AmaiPerception`。
- 广播扩展与 `Shared/` 不依赖主工程任何模块（`FrameSink.swift:11` 注释）。
- 下游走的是**旧管线的数据类型**：`PerceptionEvent` → `Observation` → `ActivitySegment` → `AmaiMemory.MemoryStore`（Markdown）。没有用 `CaptureBatch`、`AmaiBridge`、`AmaiStore`。也就是说 PoC 验证的下游已经不是 v0.3.0 应用运行的那条管线。
- `Package.swift:12` 为它声明了 `.iOS(.v18)`，注释写"iOS 目前只有 AmaiCore 与 AmaiMemory 可用"。

### 9.3 结论与限制（来自 `docs/references/ios-screen-capture.md`，实测数据我没有复核）

- 两条途径都必须由用户每次手动开始；iOS 上没有 `SCShareableContent` / `SCScreenshotManager`，不能按应用排除（文档 :17,24-25）。
- 真机短测（iPhone 17 / iOS 27.2.1，每轮 1–5 分钟，文档 :121）：
  - 锁屏即停止，解锁后不自动恢复；用上次的 filter 免选择器重开被拒绝（-3802）（:108）；
  - 画面静止时系统不送帧（:107）；
  - ReplayKit 能拿到前台应用 bundle id，SCK 拿不到任何前台应用标识（:105）；
  - 系统密码框在截图里整块空白（:110）；
  - dHash 在真实画面上漏掉文字变化（:125）。
- 仍为"待测"：中断（来电等）、30 分钟内存、功耗、半天长跑（:109,112-114）。
- 文档自己的定性：参考资料，不构成架构决策；"模拟流程通过只说明下游代码在 iOS 上能运行，不说明真实的后台录屏可行"（:3,130）。

### 9.4 工作区未提交状态（[已验证] `git status` / `git diff --stat` / `git ls-files`）

- 最近两次相关提交：`dbbb059`（加入调研与 PoC）、`9d404fa`。
- **已修改未提交**（6 个文件，+281 / −14）：
  - `project.pbxproj`（+127）：加入 UITests target、本地包引用、`VisionTextRecognizer.swift`、新文件；
  - `App/SCKCapture.swift`：实现 `FrameSource`、可注入 `sink`、记住 `lastFilter`、解锁后与前台"免选择器重开"实验；
  - `Shared/FrameSink.swift`：`KeptFrame`、`onKept` 回调、固定间隔、`dedupeEnabled` 开关；
  - `Shared/PoCStore.swift`：数据搬到 `Library/Application Support/AmaiPoC`、`dedupeEnabled`、`LockStateObserver.onChange`；
  - `App/AmaiPoCApp.swift`：`--no-dedupe`；`App/ContentView.swift`（+71）。
- **未跟踪**：`App/Downstream.swift`、`App/FrameSource.swift`、`App/MockFrameSource.swift`、`App/MockRun.swift`、`UITests/DeviceRounds.swift`、`xcshareddata/`、`project.xcworkspace/`。文件修改时间是 2026-11-22 至 11-23。
- 已提交的 `docs/references/ios-screen-capture.md`（工作区无改动）第 3、4、6 节描述的模拟帧源、下游流程、`DeviceRounds` 与真机结果，**对应的代码都不在仓库历史里**：按 HEAD 检出的工程没有这些文件，pbxproj 也不引用它们。
- 工作区版本能否编译 **[未核实]**（没有构建）。

---

## 10. 时间戳、标识、ID

### 10.1 时钟

- 抽象：`AmaiClock`（`C/AmaiClock.swift:4`）：`now() -> Date` 与 `monotonicNanoseconds() -> UInt64`。
- `SystemClock.monotonicNanoseconds` = `DispatchTime.now().uptimeNanoseconds`（:16）。**[推测]** 这是 `mach_absolute_time` 语义：开机归零、系统睡眠期间不走。因此 `monoTime` 不能跨设备比较，也不能跨重启比较；同一文件里的 `SystemSleepTime`（:24-30）正是利用了两种单调钟的这个差别。
- 一批之内墙钟与单调钟**不是同一时刻取的**：`now` 在 `P/ScreenCapturer.swift:275`（截图之前），`monoTime` 在 :366（截图、涂黑、AX 读取之后）。两者相差一次截图加最多约 0.8 秒的 AX 预算。同一 tick 的所有显示器共用这一对值。
- `PerceptionEvent`（`C/PerceptionEvent.swift:7-10`）与 `CaptureBatch`（:10-11）都同时带 `wallTime` + `monoTime`；主数据库 `capture` 表存了 `wall_time REAL` 与 `mono_time INTEGER`（`Sources/AmaiStore/AmaiDatabase.swift:147-148`）。
- 没有经过注入时钟的地方：`SystemStateMonitor`（`P/SystemStateMonitor.swift:39,85` 用 `Date()`）、`SpoolReader.frame`（`P/SpoolReader.swift:48`）、`AXRead`（`ContinuousClock`）。
- RawSpool 的日目录与分段文件名用**本地时区**格式化（`P/RawSpool.swift:35,207-214`；`P/FrameStore.swift:81,308-324`）；`events.jsonl` 里的时间是 ISO 8601（:43）。

### 10.2 设备 / 来源标识

**不存在。**[已验证] 在 `C/` 与 `P/` 里 grep `deviceId|device_id|hostName|machineId|installationId` 无命中。

- `CaptureBatch`、`CapturedSurface`、`PerceptionEvent` 都没有设备字段。
- 最接近的概念是 Bridge 构造时的 `origin: String`（`B/ObservationBridge.swift:39,44`），取值是 `"batch"` 或 `"legacy-spool"`（`B/LegacySpoolFeeder.swift:77`），写进 `capture.origin`。它表示"哪条入库路径"，不是哪台设备。
- `PerceptionSource`（screen / audio / interaction / system）是模态，不是设备。
- `displayId`（`CGDirectDisplayID`）、`windowId`（`CGWindowID`）、`pid` 都是单机标识；`AccessibilityBudget.key` 用 `bundleId ?? "pid:<pid>"`。
- 坐标是单机的 Quartz 全局坐标（主显示器左上为原点）。

### 10.3 ID 生成

| 对象 | 生成 | 位置 |
|---|---|---|
| 批次 | UUIDv7：前 48 位毫秒墙钟，其余随机 | `C/CaptureBatch.swift:43-54` |
| `PerceptionEvent` | `UUID()`（v4） | `C/PerceptionEvent.swift:19` |
| display 面 | 复用该帧的 `PerceptionEvent.id` | `P/ScreenCapturer.swift:425` |
| window 面 | `UUID()`（v4），在 tick 内生成 | `P/ScreenCapturer.swift:657` |
| 分段文件 | `<yyyyMMdd_HHmmssSSS>_d<displayId>.mp4` | `P/FrameStore.swift:235-236` |
| 帧引用 | `"<日目录>/<分段名>#<帧号>"` | `P/ScreenCapturer.swift:427` |

UUID 全局唯一，多设备合并时不会撞；但分段文件名、`rawRef` 在两台设备上可以相同。

---

## 11. 文档与代码不一致、死代码、遗留路径

### 11.1 文档与代码不一致

| # | 文档 | 代码 | 证据 |
|---|---|---|---|
| 1 | `architecture.md:273`：PowerProfile"以广播方式下发给采集" | 轮询 + 同步拉取，没有广播 | §7.2 |
| 2 | `architecture.md:61`：采集参数"由 PowerProfile 与'能否做重活'的判断统一下发" | "能否做重活"在 App 层拼装后注入 | `AppModel.swift:236-243` |
| 3 | `architecture.md:169`：交互式读取"经过与后台采集相同的隐私策略" | 交互式读取没有窗口级排除与涂黑 | §6.4 |
| 4 | `architecture.md:53`：InteractionCapture 输出 `kind: .interaction`，职责含"空闲时长、应用 / 窗口切换" | 只写 `kind: .focusChange`，只有**应用**切换；空闲时长由 `ScreenCapturer` 读 | `P/InteractionMonitor.swift:64-69` |
| 5 | `P/Trigger/CaptureTriggerLoop.swift:222` 注释："由窗口清单在 (windowId, pid) 变化时调用" | 产品里没有人调用 `focusedWindowChanged`；唯一调用方是评测 `Sources/AmaiBenchmark/Common/PerceptionHarness.swift:487` | grep；因此 `windowFocus` 触发在产品里不会出现 |
| 6 | `C/ScreenFingerprint.swift:6`："macOS 采集与 iOS 共用同一份实现" | iOS PoC 的 `FrameSink` 用自带的 dHash（`FrameSink.swift:139-160`），且位序与 AmaiCore 的相反（`hash <<= 1` 对 `1 << bit`），两边的哈希值不可比 | `ios-screen-capture.md:87` 也承认"尚未接入" |
| 7 | `ios-screen-capture.md` §3–§6 | 所述代码未提交 | §9.4 |
| 8 | `P/SpoolReader.swift:12`："每 60 秒写一个片段" | `FrameStore.fragmentInterval = 30`（帧） | `P/FrameStore.swift:26` |
| 9 | `P/ScreenCapturer.swift:40`："定时截图采集器" | 默认是事件触发 | `P/ScreenCaptureConfiguration.swift:37` |
| 10 | `P/ScreenCaptureConfiguration.swift:3`："实际采集器在 M1 实现" | 早已实现 | — |
| 11 | `Package.swift:47`：AmaiCore"无平台依赖" | 无条件 `import CoreGraphics`、`import os` | §4.2 |
| 12 | `Sources/AmaiBenchmark/Legacy/PerceptionSuite.swift:241` 注释"H.264" | 编码是 HEVC | `P/FrameStore.swift:284` |
| 13 | `C/PerceptionReading.swift:3`："抽取层读取感知数据的接口" | 应用里的使用方是 `DeferredRecognizer` 与 `LegacySpoolFeeder` | `AppModel.swift:266,505` |

### 11.2 死代码 / 没有生产调用方

| 符号 | 位置 | 状态 |
|---|---|---|
| `WindowTextAssigner` / `WindowTextAssignment` | `P/Windows/WindowImage.swift:105-138` | 只有测试调用（`Tests/AmaiPerceptionTests/WindowImageTests.swift`） |
| `WindowChangeDetector.plan(for:axBudget:at:)` | `P/Windows/WindowChangeDetector.swift:215` | 只有测试调用 |
| `CaptureTriggerLoop.focusedWindowChanged` | `P/Trigger/CaptureTriggerLoop.swift:223` | 只有评测调用 |
| `CaptureTrigger.Kind.clipboard / visualChange / manual` | `C/CaptureBatch.swift:83` | 没有信号来源（`P/Trigger/CaptureScheduler.swift:284` 注释承认） |
| `CapturedSurface.Scope.app` | `C/CaptureBatch.swift:99` | 实时采集不产生；只有 `B/LegacySpoolFeeder.swift:198` 产生（升级后读旧缓冲的一次性路径）。因此新采集的数据里没有"应用切换"这类面 |
| `PerceptionKind.audioChunk / interaction / permissionChange`、`PerceptionSource.audio / system` | `C/PerceptionEvent.swift:39-52` | 没有生产方（唯一引用是 `B/LegacySpoolFeeder.swift:202` 的 switch） |
| `PerceptionMetadata.windowTitle / durationMs` | `C/PerceptionEvent.swift:65,70` | 感知层从不写 |
| `RawSpool.append` 的 `payload != nil` 分支、`payloadURL(for:)` | `P/RawSpool.swift:78-93,130` | 产品里所有调用都传 `payload: nil`；只有测试用 |
| `RecentTextState.Source.accessibility` | `C/LiveContext.swift:65` | `distinctStates` 恒写 `.ocr`（`P/RecentContextBuffer.swift:102`） |
| `ScreenFingerprint.isSameScreen(as:text:otherText:)` | `C/ScreenFingerprint.swift:58` | 只有测试与旧评测调用 |
| `FrameStore.activeSegmentPaths / activeFrameCount`、`TriggerDetector.nextDeadline`、`WindowInventory.window(id:) / windows(on:)` | — | 只有测试调用 |
| `ScreenCapturer.start()` 的自循环 | `P/ScreenCapturer.swift:149-164` | 只在 `screen.trigger = .timer` 时使用（非默认） |
| `C/RuleCloudProhibitionDetector.swift:1` `import AmaiCore` | — | 文件就在 AmaiCore 里，导入自身（无害） |

### 11.3 遗留路径的真实使用范围

**`PerceptionEvent` + `events.jsonl`**

- 仍然**每帧都写**（`P/ScreenCapturer.swift:403-412`）、每次跳过都写（:480-489）、每次应用切换都写（`P/InteractionMonitor.swift:83`）、暂停期间按间隔写占位（`P/PerceptionCoordinator.swift:285-294`）。
- 读取方：`RawSpool.erase`（按 `wallTime` 找要删的分段，`P/RawSpool.swift:176-198`）；`LegacySpoolFeeder`（只读到升级后第一次启动的时刻为止，读完即释放，`AppModel.swift:503-518`）；开发工具（`AmaiExtraction`、评测）。
- **[推测]** 全新安装或旧缓冲读完之后，`events.jsonl` 在产品里的唯一用途是给 `erase` 提供"时间 → 分段"的映射；`focusChange` 事件与 `duplicateOf` / `imageHash` / `changeDistance` 元数据没有任何产品内的读取方。

**RawSpool / FrameStore**

- 仍是主路径的一部分，不是纯遗留：每次 tick 都写（1080 高 HEVC），是 `TextExtraction.deferred` 能补做的前提（`rawRef`），`CapturedSurface.rawRef` 的注释自称"过渡期"（`C/CaptureBatch.swift:113`）。
- 产品内的读取方只有 `DeferredRecognizer`（经 `SpoolReader.frame`）和一次性的 `LegacySpoolFeeder`。
- 实时 OCR 一直成功时，这些视频不会被任何流程读取，但仍然占用编码开销与最多 2 GB 的未脱敏磁盘数据。

**暂停占位**（`startPausedPlaceholders`，`P/PerceptionCoordinator.swift:283-294`）：注释说是为"旧抽取管线"保留。实际它同时经 `skipTick` 把 `skipReason = userPaused` 的空批次送给下游（`P/ScreenCapturer.swift:494-500`），所以对新管线也有可见效果（`capture` 表里的跳过行）。

**`Observation` / `ActivitySegment` / `Evidence`**（`C/Observation.swift`、`C/ActivitySegment.swift`）：旧抽取层的输出类型；感知层不产生。iOS PoC 的 `Downstream.swift` 仍在用。

---

## 12. 没能确认的事项

1. iOS PoC 工作区版本能否编译、文档里的真机数据是否可复现（没有构建、没有设备）。
2. `DispatchTime.uptimeNanoseconds` 在睡眠期间是否停走：按 Darwin 语义推断，没有在本机验证。
3. 窗口 JPEG 与单个批次的实际字节数：代码里没有实测值，§3.4 的量级是推测。
4. 交互式截图在外发前是否由 `EgressImageScreening` / `GatedChatModel.imageFilter` 补做窗口级遮挡：`B/EgressImageScreening.swift` 没有读。
5. `ObservationBridge.ingest` 第 170 行之后、`LegacySpoolFeeder`、`ObservationSourceHandoff`、`AmaiStore` 的写入事务只看了入口与表结构，没有通读。
6. `SystemIdleTimeSource.secondsSinceLastKeyDown` 对合成按键（远程控制、通用控制）是否计入：代码注释自己写了"没有实测"（`P/SystemSources.swift:36`）。跨设备后"这台设备上有没有人打字"的归属判断依赖它。
7. `AmaiCore` 的其余文件（`ChatModel`、`SearchTerms`、`AppUpdate`、`PrivacyTopicExamples`）只看了声明，与感知层无关，未逐行审。
8. `Tests/AmaiPerceptionTests/`（23 个文件）只看了文件名与少量 grep 命中，没有评估覆盖度。
