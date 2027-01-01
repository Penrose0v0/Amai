# macOS Node 后端审计（跨平台 Node，Phase 0）

> 范围：`src/node/macos/Sources` 里除界面以外的 Node 后端，对照 `src/hub`（Go）与 `src/proto`。工作树 `research/cross-platform-node`，基于 `acf83a1`。
> 只读审计：没有改仓库文件，没有跑测试与 App。唯一的构建是 Hub 的交叉编译与一次 `go vet`。
>
> 标注：**[事实]** 从本仓库代码、文档或实际构建得到；**[判断]** 工程判断；**[待验证]** 需要 PoC 或在 Windows 上实测。各表的"职责 / Apple API / 位置"是事实，"Windows 对应与差距"多半来自平台知识，没有在 Windows 上运行过，"成本"是判断。

## 0. 结论

| 项 | LOC | 占比 | 含义 |
|---|---|---|---|
| **A 纯逻辑，可共享** | ≈ 9,960 | 54.5% | 没有 Apple 专有语义，可以照搬规则 |
| **B 逻辑可共享，但要先拆类型 / 框架** | ≈ 4,940 | 27.0% | 多半是签名里的 `CGImage`、`CGRect`、`Process`、`UserDefaults` |
| **C 固有平台代码** | ≈ 3,370 | 18.5% | 每个平台各写一份 |
| 合计（不含 `AppModel.swift`、不含生成代码） | 18,272 | 100% | `AppModel` 1,546 行另计，其中约 450 行是后端装配（B） |

LOC 是文件总行数（含注释，注释约占 25–40%）。A 里有约 1,900 行不需要移植：手写 protobuf 编解码约 700（用生成代码代替）、`SearchTerms`/`PrivacyTopicExamples`/`ChatModel` 等约 580（Node 后端用不到）、手写 HTTP 客户端约 615（两种语言都有现成的库）。**真正要重写的语言中立逻辑约 1 万行 Swift [判断]**。

最影响决策的几条：

1. **Hub 已经用 Go 实现了 Node 最敏感的一段逻辑**，而且与 Swift 有逐条向量对照：凭据脱敏、L4 规则、图像遮挡、HEIC/JPEG/PNG 解码、配对证明、TLS 指纹固定、系统凭据存储。Rust 每一样都能重写、都有向量可验，但要多写约 1–1.5 千行，并让同一套隐私规则变成三份实现（Swift、Go、Rust）。见 §A。
2. Go 的 `internal/` 只能从 `src/hub/` 之内导入。**Go Node 核心要么放进 Hub 的模块树，要么先把共享包移出 `internal/`。** 这是一次性的机械改动，但会碰到 Hub 的导入路径。
3. **平台代码的难点与核心语言无关**：截屏排除、OCR、UIA、输入计数、原始缓冲的视频编码。§1 里标 L 的都在这里。
4. **契约基本中立，但 Hub 的 Go 代码里有两处只认 macOS**：L4 应用名单（bundle id）与可编辑角色名（`AXTextField` 等）。Windows 的数据不会被拒绝，但会悄悄降级。另有两处格式校验会让整批数据被永久拒绝：时区名与角色 / 原因的字符集。见 §B。
5. **Hub 能为 Windows 编译，但不能直接用**：在 Windows 上连第一台设备都配对不了。Windows Node 连接 Mac 上的 Hub 则不需要改 Hub。见 §C。
6. **Windows 上没有"截整屏时由系统排除某个应用"的能力**。macOS 的两道排除防线在 Windows 上只剩涂黑一道。见 §1.2 与 §F。

## 1. AmaiPerception（采集层）

路径前缀 `P/` = `src/node/macos/Sources/AmaiPerception/`。LOC 是文件总行数（含注释，注释约占 25–40%）。
成本：S ≤ 1 天，M = 数天，L = 一周以上且需要实测标定。类别：**A** 纯逻辑可移植；**B** 逻辑可移植但类型/框架耦合要拆；**C** 固有平台代码。

### 1.1 触发与调度（最干净的一块）

| 文件 | LOC | 类 | 职责 | 实际用到的 Apple API | 可进共享核心的部分 | 隐性耦合 | Windows 对应与语义差距 | 成本 |
|---|---|---|---|---|---|---|---|---|
| `P/Trigger/CaptureScheduler.swift` | 361 | A | 合并信号、稳定等待、最小间隔、每分钟上限、定时兜底 | 仅 `CGPoint`（:11,:15） | 全部。值类型、时间由参数传入（`poll(at:profile:)` :239），不持有时钟 | `UInt64` 纳秒的环绕加（`&+`）；`Set/Dictionary` 无序但输出先按 `priority` 排序（:346），结果确定 | 无 | S |
| `P/Trigger/TriggerDetector.swift` | 220 | A | 计数采样序列 → click / typingPause / scrollStop / appSwitch / windowFocus | 仅 `CGPoint` | 全部 | 规则是"计数变了没有"（:118-123），不看差值；阈值与 macOS 500 ms 计数器节拍绑定（见下行） | Windows 有真实事件流，可做一个"计数器适配器"把事件累加成同样的 `EventCounterSample`，规则不改 | S |
| `P/Trigger/CaptureTriggerLoop.swift` | 353 | A/B | 运行循环、四种模式（inactive / suspended / timerOnly / events）、同一时刻最多一次采集 | `Task.sleep(tolerance:)`（:323）、os.Logger | `step()`（:233）、`refreshMode`（:281）、`nextDelay`（:340） | actor 语义：`onModeChange` 用链式 Task 保证顺序（:305-311）；`validate()` 要求静默阈值 > `SystemEventCounterSource.counterUpdateInterval`=0.5 s（:51-55），这是 macOS 常量，要改成由平台注入 | `focusedWindowChanged`（:223）在正式 App 里**没有调用方**（只有 benchmark 与测试调用），所以 macOS 现在没有 windowFocus 触发；Windows 用 `EVENT_SYSTEM_FOREGROUND` 天然能给出 | S |
| `P/Trigger/EventCounterSource.swift` | 64 | C | 读累计计数与鼠标位置 | `CGEventSource.counterForEventType(.combinedSessionState, …)`（:62）、`CGEvent(source: nil)?.location`（:57） | `EventCounterSample` 结构 | 零权限、只有次数没有键值，这是隐私卖点（:40-41） | **没有对等的零权限累计计数器。** 候选：① `GetLastInputInfo` 只有"任意输入"的时间，分不出键盘/点击/滚动；② `RegisterRawInputDevices(RIDEV_INPUTSINK)`，需要消息窗口，会收到 VKey，必须在适配器里立刻丢掉键值只加计数；③ `SetWindowsHookEx(WH_KEYBOARD_LL/WH_MOUSE_LL)`，有 `LowLevelHooksTimeout` 且容易被杀软标记。前台是高完整性窗口时 LL hook 受 UIPI 限制（需实测） | M |
| `P/Trigger/AppActivationObserver.swift` | 31 | C | 前台应用切换 → pid | `NSWorkspace.didActivateApplicationNotification`，`@MainActor` | 无 | 主线程 | `SetWinEventHook(EVENT_SYSTEM_FOREGROUND, WINEVENT_OUTOFCONTEXT)` + `GetWindowThreadProcessId`；需要消息循环线程。UWP 要从 `ApplicationFrameHost.exe` 解析到真正的进程 | S |

### 1.2 屏幕帧、窗口清单、排除

| 文件 | LOC | 类 | 职责 | Apple API | 可共享 | 隐性耦合 | Windows 对应与差距 | 成本 |
|---|---|---|---|---|---|---|---|---|
| `P/ScreenFrameSource.swift` | 154 | C | 每块显示器截一张 | `CGPreflightScreenCaptureAccess`、`SCShareableContent.excludingDesktopWindows`、`SCContentFilter(display:excludingApplications:exceptingWindows:)`、`SCStreamConfiguration`、`SCScreenshotManager.captureImage`、`NSScreen.backingScaleFactor`、`NSEvent.mouseLocation`（`@MainActor` :129） | `ScreenFrameSource` 协议、焦点屏规则（:113）、偶数取整（:142） | 协议签名带 `CGImage`、`pid_t`；**排除由系统合成器完成**（被排除应用的窗口从画面里消失、露出下面的内容）；缩放由 SCK 完成（`scalesToFit`） | `Windows.Graphics.Capture`（`IGraphicsCaptureItemInterop::CreateForMonitor`）或 DXGI Desktop Duplication。**两者都没有"截整屏但排除某进程窗口"**（`SetWindowDisplayAffinity` 只能对自己进程的窗口用）。所以第一层排除在 Windows 上不存在，只剩"取清单→截图→再取清单→涂黑"。WGC 有黄色边框（`IsBorderRequired=false` 需要较新版本与能力声明）；DXGI 在锁屏/安全桌面返回 `ACCESS_LOST`；受 DRM 保护的窗口是黑的 | L |
| `P/ScreenRecordingPermission.swift` | 23 | C | 权限查询与引导 | `CGPreflight/RequestScreenCaptureAccess`、`x-apple.systempreferences:` | 无 | — | Win32 没有对应的权限；状态机里 `permissionMissing` 恒为假 | S |
| `P/Windows/WindowInventory.swift` | 295 | B | 清单、z 序、遮挡、可见区域、焦点窗口、被排除区域 | `CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements])`（:250）、`NSRunningApplication(processIdentifier:)`（:270）、`CGGetActiveDisplayList`/`CGDisplayBounds`（:290-293） | `WindowInventory.build`（:174-229）是**纯函数**，约 240 行；系统实现只有 :243-295 | 类型是 `CGRect/CGPoint/CGSize/pid_t`；`windowId: UInt32`；`layers: 0...0`、`alpha` 是窗口服务器概念（:62-82） | `EnumWindows`（z 序从前到后）+ `DwmGetWindowAttribute(DWMWA_EXTENDED_FRAME_BOUNDS)`、`DWMWA_CLOAKED`（虚拟桌面/挂起的 UWP 必须过滤）、`IsIconic`、`GetLayeredWindowAttributes`（alpha，只能读到用这个 API 设的）。HWND 是指针宽度，但有效值保证在 32 位内，可放进 proto 的 `uint32 window_id`。"层"→ `WS_EX_TOPMOST/TOOLWINDOW` + class 名（`Shell_TrayWnd` 等）。`GetWindowText` 不需要权限，对自己线程的窗口会死锁，用 `InternalGetWindowText` | M |
| `P/Windows/WindowPrivacy.swift` | 154 | B | 逐窗口排除：应用、标题规则、无痕、判定不了 | 无框架，仅 Foundation 的 `folding(options:[.caseInsensitive,.widthInsensitive])`（:117）、`caseInsensitiveCompare`（:20,:95） | 判定顺序与 fail-closed 语义（:91-112）全部 | ICU 折叠：全半角折叠要等价实现（Go: `x/text/width` + `cases.Fold`；Rust: `unicode-normalization`/`icu_casemap`），Hub 里没有这段；浏览器名单是 bundle id（:128-134） | 应用标识换成 exe 名/AUMID；**无痕标题标记需要逐浏览器在 Windows 上重新核对**（Windows Chrome 的无痕窗口标题与 macOS 不同，Edge 写 "[InPrivate]"，Firefox 写 "Private Browsing"）；UIA 可以另外给证据 | M |
| `P/PrivacyPolicy.swift` | 80 | A/B | 整次采集做不做 | 无 | `ExclusionListPolicy.decision`（:69-79） | 默认名单是 bundle id（:51-59）；`excludedBundleIds.contains` **区分大小写**（:72），与 `WindowPrivacy` 不区分大小写不一致——Windows 的 exe 名大小写不稳定，会漏 | 名单换成 `1Password.exe`、`Bitwarden.exe`、`KeePassXC.exe`…；AUMID | S |
| `P/Windows/WindowExclusionPass.swift` | 76 | B | 取清单→截图→再取清单→涂黑，后台与交互共用 | 仅 `CGImage` | 全部流程（:38-75） | 图像类型 | **Windows 上它从第二道防线变成唯一一道**，所以截图前后两次清单之间的竞态窗口更要紧 | S |
| `P/Windows/WindowGeometry.swift` | 71 | A | 矩形集合减法、命中、裁剪 | `CGRect` | 全部 | `CGRect.isNull/.intersection/.integral` 的语义要照抄（空交集是 null，`standardized`） | 坐标：Quartz 是点、左上原点；Windows 用物理像素（进程必须 Per-Monitor-V2 DPI aware），虚拟桌面坐标可为负，概念相同 | S |
| `P/Windows/WindowImage.swift` | 176 | B | 显示器图 ↔ 全局坐标换算、裁窗口、涂黑 | `CGImage.cropping`、`CGContext.clip(to:)/draw/fill`、`CGRect.integral` | `DisplayImageMapping`（:12-46）、`WindowTextAssigner`（:118-138，正式路径没用到）；像素操作是逐像素拷贝与填黑（插值 `.none` :173），在任意 BGRA 缓冲上都能精确重写 | `CGImage` 不透明；多涂 1 像素（:155）；左下/左上原点翻转 | 直接操作 BGRA 缓冲，比 macOS 简单 | S |
| `P/Windows/WindowChangeDetector.swift` | 311 | A | 每窗口要不要重做 OCR / AX | 仅 `CGRect` | 全部 | 判定依赖 `ScreenFingerprint.isSameScreen` 的数值 | 无 | S |
| `P/Windows/WindowBatchCapture.swift` | 445 | B | 有界提取队列、预热、事后识别锚点、组批 | `CGContext`（预热空图 :234）、`CGImage`、`OSAllocatedUnfairLock` | `CaptureBatchAssembler` 的队列/代数/锚点逻辑（:181-445） | 送识别前先编 JPEG（:327），识别器接口吃 JPEG `Data`；epoch 与采集 actor 共享；actor 串行 | Windows OCR 可直接吃 `SoftwareBitmap`，但接口若改成像素要连带改 `CapturedImage` | M |
| `P/ScreenCapturer.swift` | 687 | B | 一次 tick 的全流程：阻止→档位→退避→策略→清单→截图→涂黑→AX→写分段→交队列 | `CGImage/CGContext`（:533-546）；其余全经协议注入 | 顺序、代数、退避 `[60,120,300,600]`（:106）、AX 预算编排（:548-645）、"读完树核对焦点没变"（:647） | **actor 重入**：`await` 期间暂停/改规则可插入，靠 `controlGeneration` 比对丢弃（:114-122, :323, :351, :389, :429）。Go 要用 mutex+generation，Rust 要用单任务 actor，两者都能等价，但这是最容易移错的地方 | 无 | M |

### 1.3 识别、指纹、原始缓冲

| 文件 | LOC | 类 | 职责 | Apple API | 可共享 | 隐性耦合 | Windows 对应与差距 | 成本 |
|---|---|---|---|---|---|---|---|---|
| `P/VisionTextRecognizer.swift` | 44 | C | OCR | `VNRecognizeTextRequest`：`.accurate`、`usesLanguageCorrection=true`、语言 `["zh-Hans","zh-Hant","en-US","ja-JP"]` 与 `supportedRecognitionLanguages()` 取交集、`topCandidates(1)`；`VNImageRequestHandler(data:)`；坐标左下→左上（:38） | 行排序规则（:25-31） | 一次请求同时识别多语言；每行一个置信度，下游用 `>= 0.3` 过滤（`LiveContextReader:521`）、入库为百分数 | `Windows.Media.Ocr.OcrEngine`：**每个引擎只有一种语言**、需要用户已安装语言包、**没有置信度**、只给单词框（行框要自己并）、图像有 `MaxImageDimension` 上限；中文/日文字间会插空格。proto 的 `confidence` 是 optional，可以不填。替代：Windows App SDK `TextRecognizer`（只在 Copilot+ PC）、ONNX 的 PaddleOCR/RapidOCR。质量需要 PoC | L |
| `P/ImageHashing.swift` | 48 | B | 指纹薄封装 + JPEG 编码 | `CGImageDestination` + `UTType.jpeg` | 距离比较 | JPEG 编码器不同 → OCR 输入字节不同，不影响契约 | WIC / 语言自带 JPEG | S |
| `P/FrameStore.swift` | 325 | C/B | 未脱敏整屏画面写进 1 fps HEVC 分段；事后识别按帧号取回 | `AVAssetWriter`（`movieFragmentInterval` :243）、`AVVideoCodecType.hevc` + `AVVideoQualityKey`（:273-289）、`CVPixelBufferPool`、`AVAssetImageGenerator`（:212） | 轮换规则（:223）、`.part` 恢复（:176） | 按"第 N 帧在第 N 秒"精确寻帧；分片写入保证崩溃可恢复 | Media Foundation `IMFSinkWriter`：HEVC 编码 MFT 只在有硬件编码器时有，**没有系统自带的软件 HEVC 编码器**；H.264 软件编码器总是有。分片：`MFTranscodeContainerType_FMPEG4`。这是设备私有格式，**不进契约**，Windows 可以换成 H.264 或逐帧 JPEG/WebP（事后识别只要求"按引用取回一帧"） | L（照搬）/ M（换简单格式） |
| `P/RawSpool.swift` | 259 | A/B | 原始缓冲的目录、索引、TTL/容量清理、按时间段删除 | Foundation 文件 API、`DateFormatter`（en_US_POSIX、iso8601） | 全部 | 目录名按本地时区；`JSONEncoder(.iso8601)` 丢掉毫秒，事件时间精度是秒（:43）；`PerceptionEvent` JSON 是设备私有格式 | 打开中的文件不能删（Windows 共享模式），`erase` 前必须先关分段——现有顺序已经如此（`PerceptionCoordinator.erase:321-326`） | S |
| `P/SpoolReader.swift` | 73 | B | 按引用取帧、缩放、JPEG | `CGContext` 缩放 | 查找/过期规则 | 同上 | 同上 | S |

### 1.4 辅助功能

| 文件 | LOC | 类 | 职责 | Apple API | 可共享 | 隐性耦合 | Windows 对应与差距 | 成本 |
|---|---|---|---|---|---|---|---|---|
| `P/Windows/AccessibilityTreeSource.swift` | 247 | C | 读树的 I/O 边界 | `AXUIElementCreateApplication`、`AXUIElementCopyMultipleAttributeValues`（一次往返取 7 个属性 :126-146）、`AXUIElementSetMessagingTimeout`（200 ms）、`kAXVisibleRows`、`kAXVisibleCharacterRange` + `AXStringForRange`（:163-191）、`AXIsProcessTrusted` | 协议 `AccessibilityTreeSource`（:69-77）是好的抽象：**先结构、后文字** | 只读承诺：不设 `AXManualAccessibility`，不读应用元素的 `AXRole`（:86-92） | UI Automation：`IUIAutomation::ElementFromHandle(hwnd)`（不需要按标题+位置匹配窗口）、`IUIAutomationCacheRequest` 批量取属性、`TextPattern.GetVisibleRanges` ↔ 可见字符范围、`IsOffscreen`、`IsPassword`。差距：① 没有逐条消息超时，只有 `IUIAutomation2::ConnectionTimeout/TransactionTimeout`；② **只要有 UIA 客户端，Chromium 就可能打开辅助功能**，"没有副作用"的承诺要重新验证；③ 管理员权限的窗口读不到（UIPI），要 `uiAccess` 签名；④ 提供方质量差异大 | L |
| `P/Windows/AccessibilitySnapshotter.swift` | 244 | A/B | 带预算的先序遍历、密码框不读、可见区域裁剪、窗口匹配 | 只有 `CGRect` 与两个角色字符串 | 遍历（:79-202）、`AXWindowMatcher`（:220-244） | 角色名写死：`AXSecureTextField`（:206）、`AXScrollArea/AXWebArea`（:211）；`text.count` 是**字素簇**计数（:108,:110,:175） | 角色换成谓词（`isSecure`、`isClipping`）；UIA 用 `CurrentIsPassword`；窗口匹配器在 Windows 上不需要 | M |
| `P/Windows/AccessibilityBudget.swift` | 139 | A | 按应用分档的读取间隔 | `pid_t` | 全部 | 分档毫秒数按 AX 标定（:47-54） | UIA 耗时分布不同，需要重新标定 | S |
| `P/BlockingCall.swift` | 37 | A/B | 阻塞调用的总时限 | GCD 队列 | 语义：超时先返回 fallback，迟到的结果丢弃 | 两条专用串行队列 | UIA 需要 MTA COM 线程；用专用线程 | S |
| `P/AccessibilityReader.swift` | 478 | C | 交互式：标题与选区 | `AXSelectedText`、`AXSelectedTextMarkerRange`、`AXStringForTextMarkerRange`、`IsSecureEventInputEnabled`、`AXManualAccessibility`（:105-117） | `SelectionRead` 的四种结果（:49-62）、`hasContent`（:167） | 几乎每一行都是 AX/WebKit/Chromium 的特例 | UIA `TextPattern.GetSelection`，比 macOS 简单 | L（重写） |
| `P/SelectionCopier.swift` | 239 | C | 经菜单"拷贝"兜底读选区 | `AXPress` 菜单项、`NSPasteboard.changeCount` 与快照 | `CopyFallback` 规则（:16-41） | 菜单项可用 = 有选区的证据，且不发按键 | Windows 没有统一的菜单栏；只能 `WM_COPY` 或 `SendInput` Ctrl+C，**证据语义不成立**，建议首版不做 | M（或不做） |
| `P/LiveContextReader.swift` | 557 | B/C | 交互式读屏：复用最新帧、单窗口截图、最近状态 | `SCContentFilter(desktopIndependentWindow:)`、`NSWorkspace` 通知、CGContext | fail-closed 出口（:433-517）、复用规则（:384-396） | actor 重入 + `policyGeneration` | WGC `CreateForWindow` 直接对应 | M |
| `P/RecentContextBuffer.swift` | 106 | A | 内存里最近几个画面状态 | 无 | 全部 | 依赖指纹 | — | S |

### 1.5 系统状态、电源、装配

| 文件 | LOC | 类 | Apple API | 可共享 | Windows 对应与差距 | 成本 |
|---|---|---|---|---|---|---|
| `P/SystemSources.swift` | 88 | C | `CGEventSource.secondsSinceLastEventType(.hidSystemState)`、`IsSecureEventInputEnabled()`（:53）、`NSWorkspace.frontmostApplication`（MainActor） | 三个协议 | 空闲：`GetLastInputInfo`；距上次按键：要靠自己的事件流。**安全输入：Windows 没有全局标志**，替代是 UIA 焦点元素 `IsPassword`，加上安全桌面检测（`OpenInputDesktop` 失败）。读不到焦点元素时按什么处理是需要拍板的隐私决定（见 F） | M |
| `P/SystemStateMonitor.swift` | 93 | C/A | `NSWorkspace.willSleep/didWake`、`DistributedNotificationCenter` 的 `com.apple.screenIsLocked/…screensaver…` | 状态合并 + 恢复延迟 5 s（:36-42,:78-92） | `WTSRegisterSessionNotification`（LOCK/UNLOCK、RDP 断开）、`WM_POWERBROADCAST`、`SPI_GETSCREENSAVERRUNNING`（只能轮询） | S |
| `P/PowerProfile.swift` | 181 | A/C | `IOPSCopyPowerSourcesInfo` 等、`ProcessInfo.thermalState/isLowPowerModeEnabled` | `resolve`（:52-66）与档位（约 80 行） | `GetSystemPowerStatus`（`ACLineStatus`、`BatteryLifePercent`、`SystemStatusFlag`=省电模式）。**没有公开的热状态**等价物，`thermal` 恒为 nominal | S |
| `P/HeavyWorkPolicy.swift` | 38 | A | 无 | 全部 | — | S |
| `P/InteractionMonitor.swift` | 89 | C | `NSWorkspace.didActivateApplicationNotification` | `makeEvent`（:59-73） | 只写进本机原始缓冲；这里只按 bundle id 排除，不看 `excludedAppNames`（:60） | S |
| `P/ScreenCaptureConfiguration.swift` / `P/PerceptionConfiguration.swift` | 86 / 147 | A | 无 | 全部（JSON 兼容规则：缺字段补默认、认不出的取值按默认） | 字段名 `bundleIds` 是 macOS 词汇，Windows 需要自己的字段或解释 | S |
| `P/PerceptionCoordinator.swift` | 356 | B | 经上面各项间接 | 启停/暂停/`disable()`（:209）/删除顺序（:321） | 装配根，按平台重写适配器注入部分 | M |

## 2. AmaiCore（契约与确定性规则）

路径前缀 `C/` = `src/node/macos/Sources/AmaiCore/`。

| 文件 | LOC | 类 | 职责 | 隐性耦合 | 移植说明 | 成本 |
|---|---|---|---|---|---|---|
| `C/CaptureBatch.swift` | 309 | A | 采集 → 封装的契约（未脱敏，只在内存） | 面里带 `CGImage` 包装；UUIDv7；`secureFieldFrames` 为 nil 表示"不知道"，`[]` 表示"确认没有"（:146-153） | nil 与空必须分开表达：Go 的 nil slice 容易混淆，要用显式的标志；Rust 用 `Option<Vec<_>>` | S |
| `C/SealedBatch.swift` | 381 | A | 已封装批次的值类型 | 线上空字符串等于 nil；`EncodedImage` 只能经 `alreadyRedacted` 构造；`timeZone`/`utcOffsetSeconds`/`bootId` 目前 macOS 从不填 | 直接用生成的消息类型，另保留"只有封装才能产生"的类型约束 | S |
| `C/SecretRedactor.swift` | 243 | A | 凭据规则、`redact`、`linesToMask` | ICU 正则：lookbehind（:27）、lookahead、占有量词（:48）；`linesToMask`（:187-229）用 UTF-16 偏移 | Go `regexp` 与 Rust `regex` 都没有环视。**Go 已有逐条一致的 `redact`**，缺 `linesToMask`。Rust 要照同样的"守卫"办法重写，或用 `fancy-regex`（会回溯，要重测线性耗时） | Go：S；Rust：M |
| `C/RuleCloudProhibitionDetector.swift` | 60 | A | L4 规则：应用名单 + 凭据词 | 名单是 bundle id（:29-32） | Go 已有；Windows 名单是规则变化，要升版本（§B2） | S |
| `C/ScreenFingerprint.swift` | 132 | B | dHash + 128×128 灰度网格，判断同屏 | 用 `CGContext` 插值缩小（:93-98）；阈值按这个插值标定（:22-28） | 指纹只在本机内比较，不进契约，**不需要逐位相同，但要重新标定阈值** | S + 标定 |
| `C/ImageCodec.swift` | 109 | B | HEIC 编码（质量 0.5，:26）、缩小、`pixelHash` | ImageIO；sRGB 色彩管理；插值 | `pixelHash` 只用于同设备同窗口去重，Hub 当不透明字节处理。Windows 可直接上传 JPEG（§B5） | S（JPEG）/ M（HEIC） |
| `C/ImageMasking.swift` | 39 | B | 按归一化框涂黑，外扩 0.004（:9） | `CGContext` 填充 | Go 有步骤相同的实现（`internal/blob/mask.go`，71 行）。在 BGRA 缓冲上直接填即可 | S |
| `C/AccessibilitySnapshot.swift` | 124 | A | AX 节点契约 | `editableRoles`（:41）是 AX 角色名；另认 `subrole == "AXSearchField"`（:43） | 见 §B3 | S |
| `C/EgressGate.swift` | 178 | A | 助手取屏幕内容前的出口检查 | `Range<String.Index>` | 交互功能，首版可不做 | S |
| `C/Deadline.swift` | 139 | C | 绕开 Swift 并发计时器泄漏的总时限 | Swift 运行时特有（内存审计 §2.2） | Go 用 `context`，Rust 用 `tokio::time::timeout`，不移植 | — |
| `C/AmaiInstance.swift`、`AmaiPaths.swift`、`AmaiLog.swift`、`AppUpdate.swift` | 168+38+13+96 | C | 实例名、目录、日志、Homebrew 更新 | bundle id、`~/Library`、os.Logger、`brew` | 每个平台各写；"日志不写内容"的规则要保留（`AmaiLog.swift:3-6`） | S |
| `C/SearchTerms.swift`、`PrivacyTopicExamples.swift`、`ChatModel.swift`、`MemoryLanguage.swift`、`ActivityCategory.swift` | 578 | A | 分词、隐私示例、模型类型 | ICU 字符分类 | **Node 后端用不到**，在 Hub 或界面里 | — |
| 其余（时钟、事件、几何、置信、`AppendOnlyFile`、`RecognitionCompletionSink`、`PrivacyLevel`、`LiveContext`…） | 710 | A | 小的值类型与协议 | 几处 `CGRect`、`String.count`（字素簇） | 长度上限按字素簇还是按字节，要在共享核心里统一；Hub 侧按字节校验 | S |

## 3. AmaiSealing（脱敏与封装，隐私核心）

路径前缀 `S/` = `src/node/macos/Sources/AmaiSealing/`。

| 文件 | LOC | 类 | 职责 | 隐性耦合 | 移植说明 | 成本 |
|---|---|---|---|---|---|---|
| `S/Sealer.swift` | 300 | A | 标题、OCR、AX 的脱敏、L4 判定、截断 | 上限 512 KB 文字 / 128 KB AX / 2000 块（:15-19），Hub 用同样的上限；整段脱敏后重新分行，行数变了就丢坐标（:185-214）；AX 做逐节点与整段两遍（:239-271） | 规则照搬；截断的位置要落在字符边界 | M |
| `S/SealedBatch+Protobuf.swift` | 502 | A | 线格式编解码 | **`let macOSPlatform = "macos"` 写死**（:14，写入 :211）；AX 只发 `platform_role`，中立的 `role` 留空（:359）；图像类型只认 heic/jpeg/png（:415） | 用生成代码代替；要另写的只有字段映射 | S |
| `S/ProtobufWire.swift` | 199 | A | 手写 varint / 长度前缀 | 无 | 不移植 | — |
| `S/ImageSealing.swift` | 159 | B | 窗口图对齐画布、涂黑、编码 | `CGImage`/`CGContext`；密码框位置不明时不保存 | 像素操作换成缓冲；决策照搬 | M |
| `S/PermanentRedaction.swift` | 66 | B | 用 OCR 行定位凭据并永久遮挡 | 依赖 `linesToMask`；有秘密但没有坐标 → 不保存 | 照搬 | S |
| `S/DeferredRecognizer.swift` | 515 | B | 事后识别：30 秒一轮、每轮 20 条、占用上限 0.3、单次 30 秒、3 次放弃 | actor + `Deadline`；从原始缓冲取帧；识别器接口吃 JPEG | 调度照搬；补识别前再按现行规则查一次排除（装配在 `AppModel.swift:228-245`） | M |
| `S/EgressImageScreening.swift` | 62 | B | 助手截图的出口检查 | OCR + 遮挡 | 交互功能，可后做 | S |

## 4. AmaiHubIngest（发件箱与上传）

路径前缀 `I/` = `src/node/macos/Sources/AmaiHubIngest/`。这个模块整体是 A 类，移植时最大的工作量是**语义**，不是 API。

| 文件 | LOC | 职责 | 隐性耦合 | 移植说明 | 成本 |
|---|---|---|---|---|---|
| `I/Outbox.swift` | 1,097 | 持久化发件流：连续序号、缺口声明、删除时间段、死信、待识别队列、图像文件 | GRDB（SQLite，WAL，`synchronous=FULL` :198）；约 60 行 POSIX 文件操作（:1070-1089）；上限 5 万条 / 2 GiB / 30 天，超出裁到 0.9（:33-39）；流标识前缀 `"mac-"`（:150，只是名字） | Go：`modernc.org/sqlite`（Hub 已用，无 cgo）；Rust：`rusqlite`。Windows 没有目录 `fsync`，权限靠 ACL；**内容已脱敏但没有加密，macOS 依赖 FileVault，Windows 不保证开了 BitLocker** | M |
| `I/OutboxUploader.swift` | 403 | 先执行待删除、再传图像、再 Submit、按逐条结果推进、执行墓碑 | 每批 100 条 / 4 MiB（:27）；退避 1–300 秒；空闲轮询 60 秒（:32）；被拒 300 秒（:36）；删除与上传互斥 | 协议语义集中在这里，是移植时最要紧的对照对象 | M |
| `I/OutboxBatchIngest.swift` | 173 | 采集批次 → 封装 → 入箱，图像走有界队列 | 8 张 / 48 MB，满了丢图保文字；停止或删除时 `forget()` 丢弃未脱敏图像 | 照搬 | S |
| `I/HubIngestPipeline.swift`、`IngestTransport.swift`、`OutboxRecognitionSink.swift` | 84+82+69 | 装配、删除范围（本机 / 全部设备，从不自动切换）、识别补写 | — | 照搬 | S |
| `I/SetAsideOutboxes.swift` | 209 | 换 Hub 时旧发件箱另存与回收 | 目录名用指纹前 16 位 | 首版可只支持一个 Hub | S |

## 5. AmaiHubClient（连接、认证、配对）

路径前缀 `H/` = `src/node/macos/Sources/AmaiHubClient/`。

| 文件 | LOC | 类 | 职责 | Apple API / 耦合 | Windows 与移植 | 成本 |
|---|---|---|---|---|---|---|
| `H/HTTPConnection.swift`、`ConnectionPool.swift` | 227+61 | C/A | 手写 HTTP/1.1 | Network.framework；因为 URLSession 不支持 Unix socket | Go、Rust 的 HTTP 库都支持，不移植 | — |
| `H/HubEndpoint.swift` | 92 | B | TLS 1.3 + 指纹固定，关闭会话恢复（:65-68） | `sec_protocol_*` | Go 有现成写法：`internal/mcpserver/forward.go:212` | S |
| `H/HubClient.swift` | 327 | A | RPC 调用、超时、错误归类 | 手写 Connect 单次调用 | Go：生成的 connect 客户端直接可用；Rust：要自选或自写 Connect/gRPC 客户端 | Go：S；Rust：M |
| `H/HubAuthentication.swift` | 280 | A | 本地令牌、挑战登录、令牌缓存 | CryptoKit P-256；签名 DER；公钥 X9.63；`platform = "macos"` 缺省（:116） | 标准密码学；平台名由适配器给 | S |
| `H/RemotePairing.swift`、`PairingProof.swift` | 164+77 | B/A | ADR-0027 的配对 | 平台写死（`RemotePairing.swift:66`）；PBKDF2 20 万次 | Go 的设备侧计算已经写好：`internal/auth/pairing_requests.go:308` | Go：S；Rust：S–M |
| `H/KeychainDeviceKeyStore.swift` | 54 | C | 设备私钥 | `SecItem*`，`AfterFirstUnlockThisDeviceOnly`（:39） | Credential Manager / DPAPI，或 CNG 的不可导出密钥。Hub 的 `internal/secrets` 已经处理了 Credential Manager 的 2560 字节上限 | S |
| `H/HubConnectionMonitor.swift` | 147 | B | 连接状态与重试 | `NWPathMonitor` | `NotifyNetworkConnectivityHintChange`；重试规则照搬 | S |
| `H/HubConnectionSettings.swift`、`RemoteHub.swift`、`ManagedHubLayout.swift` | 101+52+100 | B | 连接设置、本机 Hub 的目录布局 | `UserDefaults`；socket 路径 103 字节上限与 `/tmp` 后备 | 换成配置文件；Windows 换 named pipe | S |
| `H/HubDevices.swift`、`HubErrors.swift`、`HubHello.swift` | 128+143+21 | A | 设备管理、错误、握手 | `HubHello.swift:12` 写死 `"macos"` | 照搬 | S |

## 6. Supervisor、MCP、NodeProbe、App 装配

| 文件 | LOC | 类 | 职责 | 耦合 | Windows 与移植 | 成本 |
|---|---|---|---|---|---|---|
| `AmaiHubSupervisor/HubSupervisor.swift` | 643 | B | 启动、监管、升级本机 Hub | `Process`；SIGTERM → 25 秒 → SIGKILL（:160,:460-474）；`flock`（:442）；`proc_pidpath`（:523）；数据接管（只与 macOS 旧版本有关） | 只有"Windows 设备自己当 Hub"时才需要。Job Object、`LockFileEx`、管理端点关停。**首版只连远程 Hub 就不用做** | L（可推迟） |
| `AmaiHubSupervisor/HubReadySync.swift` | 138 | A | Hub 就绪后的一次性同步 | — | 照搬 | S |
| `AmaiMCP/HubForwarding.swift` + `AmaiMCPServer/main.swift` | 139+28 | B | `amai-mcp` 变成 `amai-hub mcp` | `execv`（`HubForwarding.swift:136`） | Windows 没有进程替换；让 MCP 客户端直接调用 `amai-hub.exe mcp` | S |
| `AmaiNodeProbe/*` | 406 | A | 无界面 Node：配对、上传、删除、核对 | 用正式的封装与上传，采集换成合成数据 | **共享核心的第一个里程碑可以直接对标它**（§E） | S |
| `Amai/ConfigStore.swift` | 133 | A | 配置读写，保留不认识的键 | 损坏时退回缺省值 → 见 §F 弱点 1 | 照搬时改进 | S |
| `Amai/ObservationConfiguration.swift` | 96 | A | 保存画面、占用比例等 | — | 照搬 | S |
| `Amai/HubReadPathSetting.swift`、`HubImagePolicy.swift` | 51+28 | B | 连哪个 Hub；是否保存画面 | `UserDefaults`；缺省不保存 | 照搬 | S |
| `Amai/KeychainStore.swift` | 24 | C | 旧版凭据迁移 | `SecItem*` | 不需要 | — |
| `Amai/AppModel.swift` | 1,546（约 450 是装配） | B | 装配与顺序 | `@MainActor`；启动顺序 :175-378；停止顺序；删除顺序"本机原始缓冲 → 发件箱 → Hub"（:1215-1224） | **装配与界面状态混在一个类里**。共享核心需要一个独立的 `Node` 根对象，把这些顺序搬进去 | M |


## 7. 汇总

| 模块 | A | B | C | 合计 |
|---|---|---|---|---|
| AmaiPerception | 2,452 | 2,310 | 2,613 | 7,375 |
| AmaiCore | 2,583 | 280 | 454 | 3,317 |
| AmaiSealing | 1,001 | 802 | 0 | 1,803 |
| AmaiHubIngest | 2,117 | 0 | 0 | 2,117 |
| AmaiHubClient | 1,037 | 656 | 281 | 1,974 |
| AmaiHubSupervisor | 138 | 643 | 0 | 781 |
| AmaiMCP + Server | 0 | 167 | 0 | 167 |
| AmaiNodeProbe | 406 | 0 | 0 | 406 |
| App 装配（5 个文件，不含 AppModel） | 229 | 79 | 24 | 332 |
| **合计** | **9,963** | **4,937** | **3,372** | **18,272** |

分类按文件（少数文件按主要成分归一类），边界有约 ±5% 的主观性。生成的 `AmaiProtocol` 约 2.1 万行不计。

**天然的适配边界已经存在 [事实]。** 感知层的系统依赖都经小协议注入：`ScreenFrameSource`、`WindowListSource`、`AccessibilityTreeSource`、`TextRecognizer`、`EventCounterSource`、`IdleTimeSource`、`SecureInputDetector`、`FrontmostAppSource`、`CaptureBlocker`、`PowerProfileSource`，输出是 `CaptureBatchSink`、`RecognitionCompletionSink`。测试与 Benchmark 已经用假实现替换过它们。

**主要的耦合是像素 [判断]。** 一张整屏截图 ≥ 20 MB。`CGImage` 从截图一路传到涂黑、指纹、裁剪、识别、编码。共享核心应当只收指纹、窗口清单、识别结果与已编码的图像，或者在同一进程里借用一块 BGRA 缓冲。**不要让原始帧跨进程，也不要反复跨 FFI 复制。**

## A. Hub（Go）里已有的 Node 逻辑

路径前缀 `src/hub/`。"Rust 要做的"是另写的量，都有向量或测试可以核对。

| 逻辑 | Go 位置 | LOC | Go Node 核心 | Rust 要做的 |
|---|---|---|---|---|
| 契约类型与 Connect 客户端 | `gen/amai/v1`、`amaiv1connect` | 27.5k（生成） | 公开包，直接用 | prost 生成；Connect 协议没有同等成熟的官方实现，可走 gRPC（Hub 三种协议都支持）或手写单次调用，约 300 行 |
| 凭据脱敏 | `internal/textrules/redact.go`、`digits.go` | 309 | 直接用；**缺 `linesToMask`**，要补约 60 行（向量里已有 `mask` 字段，Go 的测试目前不读它） | 约 350 行，用同样的守卫写法 |
| L4 规则 | `internal/textrules/l4.go` | 39 | 直接用 | 约 40 行 |
| 图像遮挡 | `internal/blob/mask.go` | 71 | 直接用（像素层面的步骤与 Swift 一致） | 约 60 行 |
| 图像解码、识别类型、缩小、JPEG 编码 | `internal/blob/codec.go` | 401 | 直接用；**没有 HEIC 编码** | 用 `image` 等库 |
| 安全写文件、内容寻址目录 | `internal/blob/directory*.go` | 721 | 部分可用（按 Hub 的 blob 布局写的） | 约 150 行 |
| 配对证明（设备一侧） | `internal/auth/pairing_requests.go:282-315` | 约 40 | `DevicePairingProofs` 已经写好，注释写明"将来的无界面 Node 用" | 约 80 行，向量 `proofs.json` |
| TLS 1.3 指纹固定 | `internal/mcpserver/forward.go:212-238` | 约 27 | 直接照搬 | rustls 自定义校验器，约 60 行 |
| 系统凭据存储 | `internal/secrets` | 416 | macOS / Windows Credential Manager / Secret Service，已处理 2560 字节上限 | `keyring` crate，另处理分块 |
| 合成已封装批次 | `internal/ingest/ingesttest` | 284 | 测试直接用 | 可以把它的输出存成跨语言的夹具 |
| 数据目录锁、磁盘空间 | `internal/dirlock`、`internal/diskspace` | 71 | Unix 可用，Windows 都是占位 | 自写 |

- **可见性 [事实]：** 上表除 `gen/` 外都在 `internal/` 下。Go 只允许 `src/hub/` 目录树内的包导入它们，所以 `src/node/core` 不能直接用。两种办法：Node 核心放在 Hub 模块树内（例如 `src/hub/node/...`，与"Hub 与 Node 独立"的目录约定相悖）；或者把 `textrules`、`mask`、配对证明、`secrets` 移到公共包。后者更干净，主要是改导入路径 **[判断]**。
- **没有现成 Go 实现、两种语言都要新写的：** 触发与调度、变化检测、窗口清单规则、排除判定、AX 遍历、批次组装、`Sealer` 的组合逻辑、`Outbox`、`Uploader`、事后识别调度。这约 8 千行 Swift 是工作量的主体，**Go 与 Rust 在这里没有差别**。
- **Go 的复用优势 [判断]：** 约 1–1.5 千行手写逻辑加生成的客户端。量不大，但正好是最不能出错的隐私逻辑，而且与 Hub 复检用的是同一份代码。

## B. 契约里的 macOS 假设（在 Go 代码里核对过）

### B1. `AppIdentity.platform` 没有人读
Hub 只取 `app_id`，存进 `Context.BundleID`（`internal/ingest/convert.go:285-293`），上限 1024 字节。`AppIdentity.platform` 除生成代码外没有引用（`GetPlatform()` 只在配对时读设备的平台），感知数据表里也没有平台一列，要经设备表才能知道平台。对外 MCP 返回的键名是 `bundle_id`（`internal/mcpserver/calls.go:172,203`）。
**后果：** Windows 数据照常入库，只是 `bundle_id` 里放的是 AUMID 或 exe 名。名字不妥，行为正确。

### B2. L4 应用名单只有 macOS 的 bundle id
`internal/textrules/l4.go:12-15`：`com.1password.` … `com.apple.Passwords`，按前缀匹配。Windows 的 `1Password.exe` 或 AUMID 永远不会命中，助手的出口检查（`internal/llm/egress.go:69`）同样不会命中。
- **Node 自己标的 `l4 = true` 会被保留**：`sealVerdict` 只收紧、不放开（`internal/store/ingest.go:77-86`）。
- **但只保留到规则升级之前**：Hub 升级规则后，会用自己的名单重新检测版本不同的内容，判断不是 L4 的会被放开（`internal/store/privacy.go:383-440`、`:233`）。如果 Windows 名单只加在 Node 上、没有加进 Hub，下一次 Hub 升级规则时这些内容就会失去 L4。
- **Node 的规则版本不能比 Hub 新**：否则返回 `RETRY_LATER host_upgrade_required`（`internal/ingest/service.go:466-473`），数据留在发件箱里。

**结论：** Windows 名单应作为 `rules-3` 同时进 Go、Swift 与向量，**先升级 Hub，再升级 Node**。密码管理器本来就在缺省排除名单里、不会被采集，所以这是第二层保护，不是唯一的一层。

### B3. 可编辑角色只认 AX 名称
`internal/overview/elements.go:31` 与 `internal/store/models.go:318`：
`editableRoles = {"AXTextField","AXTextArea","AXComboBox","AXSearchField"}`。Hub 优先取 `platform_role`，没有时取 `role`（`convertAXBlocks`）。proto 有中立的 `role` 字段（"平台无关的角色类别"），但从来没有定义过取值，macOS 也不填（`SealedBatch+Protobuf.swift:359`）。
**后果：** UIA 的 `Edit`、`Document` 都不算可编辑，"输入框草稿"与"谁写的"标注（`memorygen/tools_read_attribution.go:65-118`、`overview/elements.go:43-88`、`query/convert.go:131,161`）**悄悄失效**，用户没发出的草稿会被当成屏幕上的内容。不报错，只会让记忆质量下降。
**两种修法：** ① Windows Node 把 UIA 类型映射成 AX 名称再填进 `platform_role`：不改 Hub，但契约里留下错误的语义；② 定义中立的 `role` 取值，Hub 优先看它：约 20 行 Go，旧数据不受影响。**建议 ② [判断]。**

### B4. 会让整批数据被永久拒绝的格式校验
被拒绝的记录进死信，不会重试：
- `time_zone` 必须匹配 `^[A-Za-z0-9._+/-]{0,64}$`（`convert.go:106,187`）。Windows 的时区名含空格（`China Standard Time`）→ `time_zone_format`。要换成 IANA 名，或像 macOS 现在这样留空。
- 角色、焦点角色、跳过原因、触发类型、不保存原因、缺口原因必须匹配 `^[A-Za-z0-9._:-]{1,64}$`（`:105,169,196,211,384,582,604,699`）。UIA 的 `LocalizedControlType`（"编辑"）会被拒绝，必须用稳定的英文标识。
- `redaction_version` ≥ 2，`l4_rules_version` 必须是 `rules-N`（`service.go:459-476`）。

### B5. 图像：JPEG 不用改 Hub 就能收
Hub 接受 HEIC、**JPEG**、PNG（`internal/blob/codec.go:59-70`）。proto 注释里列了 `image/webp`，但代码会拒绝（`transport/http.go:165` 返回 415）。
Windows 编码 HEIC 需要 HEVC 编码器，很多机器没有 **[待验证]**。直接上传 JPEG 0.7，体积约是 HEIC 0.5 的 2.9 倍（E4：同一去重率下 27.8 对 9.6 MB / 小时；JPEG 0.5 为 18.4 MB，约 1.9 倍）。能不能接受要按 Windows 的实际数据定 **[判断：首版可以]**。

### B6. 其他（不构成障碍）
- `ReportRuntimeHints` 与本地令牌都要求同机同用户（`transport/session.go:73`、`auth/service.go:611`）。远程 Node 本来就不用；同机的 Windows 见 §C。
- `window_id`、`display_id`、窗口几何、层级：Hub 只做范围检查，不解释含义。
- 本机设备登记为 `runtime.GOOS`（"darwin"），Swift 发 "macos"：仅显示。
- **没有发现其他写死的 macOS 应用名、浏览器名或系统角色**（全仓检索 `com.`、`AX`、`Safari`、`Chrome`、`Finder`）。

## C. Hub 能不能在 Windows 上构建和运行

**构建：能 [事实]。** `CGO_ENABLED=0`，每个约 5–7 秒：

| 目标 | 大小 |
|---|---|
| `amai-hub-windows-amd64.exe` | 37.9 MB |
| `amai-hub-windows-arm64.exe` | 35.1 MB |
| `amai-hub-linux-amd64` / `arm64` | 38.1 / 35.7 MB |

都没有运行过。`GOOS=windows go vet ./cmd/amai-hub` 失败，只因为一个测试文件用了 `syscall.Kill`（`cmd/amai-hub/parent_test.go:97`）。

**运行：现在不能当 Hub 用。** 读代码得到（没有在 Windows 上运行过）：

| 问题 | 位置 | 后果 |
|---|---|---|
| 取不到对端用户 | `internal/auth/peer_other.go`；`os.Getuid()` 在 Windows 是 -1（`peer.go:18`） | 本地令牌一律被拒（按设计 fail-closed）→ `pair`、`status`、`mcp-token` 都不能用 → **第一台设备无法配对** |
| 没有数据目录锁 | `internal/dirlock/lock_other.go` | 两个 Hub 可以同时打开同一个主数据库 |
| 同机监听没有访问控制 | `internal/transport/listen_other.go` | 注释里的正式做法是 named pipe + 安全描述符 |
| 没有时区数据 | 没有导入 `time/tzdata`；Go 在 Windows 上没有系统来源（`zoneinfo_windows.go:13`）；exe 里搜不到 `Asia/Tokyo` | 设置主时区会被拒绝（`query/settings.go:155`），助手用 UTC（`app/services.go:338-350`）。**修法是加一行导入** |
| 不能优雅停止 | Go 在 Windows 上只能 `Kill` 子进程 | 需要经管理端点关停 |
| `--exit-with-parent` 可能无效 | `cmd/amai-hub/parent.go:14-33` 靠父进程号变化判断，Windows 的父进程号不变 | 父进程崩溃后 Hub 残留 **[待验证]** |
| 只结束 Claude Code 的直接子进程；找不到它的常见路径 | `internal/claudecode/proc_windows.go`、`cli.go:33-35` | 需要 Job Object 与 Windows 路径 |
| 磁盘空间总是返回充足；密钥文件不检查权限；按需启动无效 | `internal/diskspace/diskspace_other.go`、`internal/auth/identity.go:74`、`cmd/amai-hub/ondemand_other.go` | 保护减弱 |

**现在就可用的：** 纯 Go 的 SQLite 与 HEIC 解码、Credential Manager、图像目录、默认数据目录 `%LocalAppData%\Amai-Host`（`config.go:100-104`）、远程 TLS 与配对服务。

**结论：Windows Node 连接 Mac 上的 Hub，不需要改 Hub 的运行时代码**（要改的只有 §B2、§B3 两处规则）。让 Windows 自己当 Hub 是另一项工作，约 1–2 周 **[判断]**，可以放在 Node 之后。


## D. 性能关键路径与不能退步的数字

机器都是 M5 Pro / 48 GB / macOS 27。Windows 需要自己的基线，这些是量级参照。**macOS 如果换用共享核心，下面的数字就是硬性对照。**

| 路径 | 数字 | 出处 |
|---|---|---|
| 目标 | 采集 CPU 平均 < 5% 单核；常驻 < 300 MB | `docs/product.md:113-114` |
| 触发轮询 | 5 / 10 Hz 占单核 0.030% / 0.049% | `eval/experiments/E1-event-trigger/README.md:117-118` |
| 采集（截图 + HEVC + 触发，不含识别） | 单核 0.8% | `docs/refactor-plan.md:933` |
| 加逐窗口实时识别 | 单核 41.4%，峰值 footprint 398 MB | `docs/refactor-plan.md:1745` |
| 改为事后识别 | 单核 0.9%，峰值 238 MB | 同上 |
| 当前基线：感知 + 封装 + 入库 | 107.6 CPU 秒 / 屏幕小时（约 3% 单核），其中 Hub 1.23 秒；峰值 264 MB（12 月 13 日） | `eval/benchmark/results/20261225-202005-baseline-hub-mcp-r3/report.md:488,506`；`docs/benchmark.md:1026` |
| 截图 | 一屏 66–186 ms；单窗口 35–47 ms | E2 README `:47-60` |
| 窗口清单 | p50 0.55 ms，p95 3.8 ms | E2 README `:41` |
| OCR | 115–565 ms / 窗口（随文字量）；基线 P50 约 100 ms | E2 README `:62`；`docs/benchmark.md:1026` |
| 读 AX 树 | p50 约 50 ms，最大 978 个节点，时限 250 ms | `docs/refactor-plan.md:1040` |
| 封装含上传入库 | 1.2–1.3 ms（进程内）→ 3.1–3.4 ms（Hub） | `docs/benchmark.md:558` |
| 图像 | 基线 5.4–5.75 MB / 小时（含图像 1.3 MB）；E4 真实数据 HEIC 9.6–17 MB / 小时 | `docs/benchmark.md:959,1026`；`docs/refactor-plan.md:1113` |
| 原始缓冲 | 6.75 MB / 小时（两屏），上限 2 GB / 72 小时 | E4 README `:112` |
| 采集延迟 | 均值 4.8 秒；远程真实采集到达 Hub 中位 0.4 秒 | `docs/benchmark.md:1026`；E26 README `:7` |
| 覆盖率 | 识别字符错误率 1.2%；泄漏 0/24；禁止采集违规 0 | `docs/benchmark.md` §1015 起；基线 report `:449-450` |

最大的风险在 **OCR**：它占了实时采集 CPU 的绝大部分，Windows 上的引擎不同，中日文质量与耗时都是未知数。"缺省事后识别、画面没变就沿用"的策略必须照搬。

## E. 可以用来验收新核心的测试与向量

**语言中立，直接可用：**

| 对照物 | 规模 | 覆盖 |
|---|---|---|
| `src/proto/conformance/textrules/redaction.jsonl` | 20,153 条 | 脱敏文字、次数、L4、`mask` 行号 |
| `src/proto/conformance/pairing/proofs.json` | — | 配对证明 |
| `src/proto/conformance/textrules/searchterms.jsonl` | 20,831 条 | 分词（Node 不需要） |
| `src/hub/testdata/spec/hashes/dedup.jsonl` | — | `content_hash`（沿用时要发） |
| 真实的 `amai-hub`（子进程） | — | `internal/app/swift_interop_test.go` 是现成的模板：TLS 固定 → 配对 → 登录 → 提交 → 读回 |
| `src/hub/e2e`（1,134 行）、`internal/ingest/ingesttest` | — | Go 客户端扮演 Node |
| `AmaiSealingTests/Fixtures/*.binpb` | 2 个 | 参照的线格式字节 |

**行为规格，要改写成新语言（Swift Testing）：**

| 目标 | 行数 / 测试数 | 价值 |
|---|---|---|
| `AmaiPerceptionTests` | 5,442 / 229 | 触发、调度、变化检测、排除、暂停竞态（`PauseRaceTests`）、AX 遍历。大多用假实现驱动，**改写成表驱动的 JSON 向量最值得** |
| `AmaiHubIngestTests` | 2,142 / 35 | 发件箱缺口、崩溃写一半、删除与上传竞争、Hub 不可达时的删除、图像去重。可以对着真实 Hub 跑 |
| `AmaiSealingTests` | 628 / 19 | 金丝雀扫描 |
| `AmaiHubClientTests` | 760 / 22 | 认证、超时、证明 |
| `AmaiHubSupervisorTests` | 584 / 26 | 只在 Windows 当 Hub 时需要 |

**端到端：** `AmaiNodeProbe` + E23（两个 Node 的断线、重启、删除、撤销，39/39）只看结果，不看实现。新核心写一个同样命令行的 probe，就能直接复用 `eval/experiments/E23-remote-node/run.py` **[判断]**。`AmaiBenchmark` 的 `PerceptionHarness`（663 行）能衡量覆盖率与归属，但它是 Swift 进程内的。

**建议：** 先把触发、变化检测、排除、`Sealer` 这四块的 Swift 行为导出成 JSON 向量放进 `src/proto/conformance`。这既是新核心的验收标准，也保证 macOS 行为不漂移。

## F. 隐私 fail-closed 不变式

前缀：`P/` = AmaiPerception，`S/` = AmaiSealing，`I/` = AmaiHubIngest，`H/` = AmaiHubClient。

| # | 不变式 | 位置 |
|---|---|---|
| 1 | 不知道窗口属于哪个应用 → 排除 | `P/Windows/WindowPrivacy.swift:94` |
| 2 | 规则需要看标题而标题读不到 → 排除 | 同上 `:107` |
| 3 | 窗口清单为空或条目缺字段 → 报错，整次跳过（`policyUnavailable`） | `P/Windows/WindowInventory.swift:250-265`；`P/ScreenCapturer.swift:305` |
| 4 | 可共享内容不完整 → 不截图 | `P/ScreenFrameSource.swift:65-69` |
| 5 | 截图前后各取一次清单，两次的排除区域都涂黑 | `P/Windows/WindowExclusionPass.swift:38-54` |
| 6 | 涂黑失败、或有排除窗口却找不到显示器 → 丢弃整张，不用原图 | 同上 `:55-72` |
| 7 | 等待期间暂停或改了规则 → 丢弃正在处理的结果 | `P/ScreenCapturer.swift:116-122,323,351,389,429` |
| 8 | 用户暂停、安全输入、前台是排除应用 → 整次跳过，占位不带应用与标题 | `P/PrivacyPolicy.swift:69-79`；`P/ScreenCapturer.swift:472-500` |
| 9 | 密码框不读文字，只记位置；位置未知单独标记 | `P/Windows/AccessibilitySnapshotter.swift:143-155` |
| 10 | "不知道有没有密码框"不等于"没有" | `C/CaptureBatch.swift:146-153`；`S/Sealer.swift:290-299` |
| 11 | 密码框或凭据没有坐标、涂黑失败、解码失败 → 不保存图像 | `S/ImageSealing.swift:80-82`；`S/PermanentRedaction.swift:36,50,53`；`C/ImageMasking.swift:24,33` |
| 12 | 脱敏出错 → 该段文字为空或 `failed`；标题脱敏失败 → 丢标题 | `S/Sealer.swift:56-64,185-214,239-271` |
| 13 | 没有做 L4 检测 → 不带规则版本 → Hub 全部按 L4 保存 | `S/Sealer.swift:22-24`；`src/hub/internal/store/ingest.go:77-80` |
| 14 | 事后识别前按现行规则重查排除 | `Amai/AppModel.swift:228-245` |
| 15 | 从没连上过 Hub 时不保存图像 | `Amai/HubImagePolicy.swift` |
| 16 | 落盘与外发的只有已封装内容；未脱敏图像在停止或删除时丢弃 | `I/OutboxBatchIngest.swift`；`I/Outbox.swift` |
| 17 | 待执行的删除先于任何上传；删过的时间段拒绝晚到的写入；删除范围从不自动改变 | `I/OutboxUploader.swift`；`I/Outbox.swift`；`I/IngestTransport.swift` |
| 18 | 证书指纹不符就断开，不首次信任；先验证 Hub 的证明再保存 | `H/HubEndpoint.swift:45-68`；`H/RemotePairing.swift` |
| 19 | 助手截图：不退回整屏；任何失败都不给图像 | `P/LiveContextReader.swift:433-517`；`S/EgressImageScreening.swift:30-45` |
| 20 | 日志不写内容 | `C/AmaiLog.swift:3-6` |
| 21 | 采集意愿由用户开启，重启后只在用户选过时恢复 | `Amai/AppModel.swift`（恢复采集） |

**现有的弱点（移植时不要照抄）[事实]：**
1. **配置损坏时退回缺省值**（`Amai/ConfigStore.swift:73-92`）：用户自己加的排除规则丢失，采集却可能按之前的意愿恢复。应改为：配置读不出来时不恢复采集。
2. `ExclusionListPolicy` 比较 bundle id **区分大小写**（`P/PrivacyPolicy.swift:72`），与窗口级规则不一致。Windows 的 exe 名大小写不稳定，会漏。
3. `InteractionMonitor` 只按 bundle id 排除，不看应用名名单（`P/InteractionMonitor.swift:59-73`），事件只留在本机。
4. 规则式图像脱敏有结构性上限：E5 合成画面上，完整可见的凭据有 26% 因识别读错而漏掉。换 OCR 引擎后必须重测。

**Windows 需要用户拍板的隐私决定：**
- 截屏里没有系统级排除，涂黑是唯一一层，两次清单之间的竞态更要紧。
- 没有全局的"安全输入"标志。替代是看焦点控件的 `IsPassword` 与安全桌面；**焦点读不到时是跳过还是继续？** 建议跳过文字与图像。
- 输入事件：Raw Input 与低级键盘钩子都会收到键值，macOS 的方案拿不到。适配器必须只计数、立刻丢弃，并写进隐私说明。
- 无痕窗口的标题要逐个浏览器在 Windows 上核对。
- 发件箱没有加密，Windows 不保证开了 BitLocker。

## G. 已验证、判断与待验证

**已验证 [事实]：** §B 的字段行为（读 Go 代码）、§C 的四个构建与一次 `go vet`、LOC、测试数、文档里的数字。

**判断：** A / B / C 分类、移植成本、1 万行的重写量、Hub 上 Windows 约 1–2 周。

**待验证（建议的 PoC，按价值排序）：**
1. Windows OCR 的中日文质量、耗时、坐标精度（影响脱敏与记忆质量）。
2. WGC 截多屏 + 窗口清单 + 涂黑的时序，包括虚拟桌面、UWP 与高 DPI。
3. 输入计数的方案、UIPI 与杀毒软件误报。
4. UIA 读一个浏览器窗口的耗时，以及它会不会打开 Chromium 的辅助功能模式。
5. 共享核心与平台层之间传像素的开销（同进程 FFI 对比独立进程）。
6. 真的在 Windows 上启动 `amai-hub.exe`，连接、配对、上传。
