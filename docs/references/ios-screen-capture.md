# iOS 屏幕感知：调研与 PoC

> 状态：调研与 PoC 已完成（2026-11-21；2026-11-22 对照 iOS 27.2 SDK 核对），**实机测量尚未进行**；模拟器里只验证了下游流程（第 4 节）。本文属于参考资料，不构成架构决策；测量完成后再写 ADR。
> PoC 工程：`Apps/AmaiIOSPoC/`，独立于 Swift Package，不影响 macOS 构建。

## 1. 两条公开途径

| | ReplayKit 广播上传扩展 | ScreenCaptureKit |
|---|---|---|
| 系统版本 | iOS 18–26 可用；iOS 27 SDK 中标为废弃但仍可运行 | iOS 27 起 |
| 运行位置 | 独立的扩展进程，内存上限约 50 MB | App 进程内 |
| 开始方式 | 用户在系统的广播选择器里确认 | 用户在系统的内容选择器（`SCContentSharingPicker`）里确认 |
| 跨 App | 是（整个屏幕） | 据资料是，需声明后台模式 `screen-capture`（待实测） |
| 按应用排除 | 不能 | 不能（iOS 上没有相关 API） |
| 与主 App 交换数据 | App Group 容器 | 不需要 |

两者都必须由用户每次手动开始，没有 macOS 那种"授权一次、后台定时截图"的方式。

## 2. 信息的可靠程度

**已对照 iOS 27.2 SDK 头文件核对**（2026-11-22，Xcode 27.2）

- iOS 27 可用：`SCStream`、`SCStreamConfiguration`、`SCContentFilter`、`SCContentSharingPicker`、`SCRecordingOutput`，以及帧状态 `SCFrameStatus`（complete / idle / blank / suspended / started / stopped）和画面方向 `SCStreamFrameInfo.videoOrientation`。
- iOS 上**没有** `SCShareableContent` 与 `SCScreenshotManager`：不能自己枚举或指定采集内容，也不能截单张图，只能由用户在系统选择器里选定后拿到一个流。
- `SCContentFilter` 的所有构造方法、选择器的 `excludedBundleIDs` 在 iOS 上都不可用：**无法在采集时按应用排除**，排除只能在拿到帧之后做。
- `SCStreamConfiguration` 在 iOS 上只剩宽高、音频与动态范围；`minimumFrameInterval`、`queueDepth`、`pixelFormat`、`sourceRect` 等都不可用，帧率由系统决定。
- 选择器在 iOS 上只有 `present()`、`present(using:)` 与只采集本 App 的 `presentPickerForCurrentApplication()`；没有"为已有的流重新弹出选择器"。
- 错误码：缺少后台模式 `SCStreamErrorMissingBackgroundMode = -3824`（仅 iOS / visionOS / tvOS），被系统停止 -3821，用户停止 -3817。
- ReplayKit 的 `RPBroadcastSampleHandler`、`RPSystemBroadcastPickerView` 等在 iOS 27 标为废弃（"Use ScreenCaptureKit SCContentSharingPicker instead"），仍可编译运行。
- 模拟器 SDK 里没有 ScreenCaptureKit。
- PoC 的两条路径在真机 SDK 下都编译通过；模拟器里 App 能启动，App Group 容器与日志读写正常。

**来自第三方资料，头文件里看不出来，需要实测**

- 后台采集需要 `UIBackgroundModes` 里的 `screen-capture`（字符串本身没有出现在头文件里，PoC 已按此声明）。
- 选择器停留 60 秒会超时；麦克风只能由用户在选择器里打开。
- 锁屏、来电、受保护内容、系统指示器、授权是否跨启动保留、CPU 与电量：没有任何资料给出数据。

**采集本身还没有在真机上运行过。**

来源：[LiveKit iOS 屏幕共享文档](https://github.com/livekit/client-sdk-swift/blob/main/Docs/ios-screen-sharing.md)、[LiveKit PR #1135](https://github.com/livekit/client-sdk-swift/pull/1135)、[AI-Notepad PR #163](https://github.com/senoldogann/AI-Notepad/pull/163)、[ios-ascii-screenshot PR #1](https://github.com/smolfroggo/ios-ascii-screenshot/pull/1)、[Forasoft 博客](https://www.forasoft.com/blog/article/how-to-implement-screen-sharing-in-ios-1193)；ReplayKit 的 50 MB 上限见 [Apple 开发者论坛](https://developer.apple.com/forums/thread/651367)。

## 3. PoC 做了什么

- `Broadcast/SampleHandler.swift`：广播扩展。收到视频帧后交给 `FrameSink`；记录开始、暂停、恢复、结束、锁屏 / 解锁，以及系统是否告知前台应用。音频只计数。
- `Shared/FrameSink.swift`：按间隔（1 / 5 / 10 / 30 秒）抽样，长边缩到 1280，dHash 去重，存 JPEG。两帧相隔超过 3 秒记一条 `frameGap`。
- `Shared/PoCStore.swift`：App Group 容器里的截图目录与测量日志（JSONL）。每 30 秒记录一次帧数、内存、电量、热状态，没有新帧时也记录。
- `App/`：开始广播的按钮、最近读数、最近截图、事件列表、导出日志、一键清除；模拟帧源与下游流程（`MockFrameSource`、`Downstream`、`MockRun`）。
- `App/SCKCapture.swift`：iOS 27 路径，用同一个 `FrameSink`；另外记录帧状态的变化（静止、黑屏、被系统暂停）与流停止时的错误码。只在真机上编译。

隐私：截图只在本机 App Group 容器，最多 300 张、24 小时；日志不含屏幕内容；不联网；不采集麦克风。
锁屏检测用的是系统的 Darwin 通知，不是公开 API，只用于 PoC 诊断。

测试机已升级到 iOS 27，因此 ReplayKit 一列测到的是废弃 API 在 iOS 27 上的表现；iOS 18–26 上的行为需要另一台未升级的设备确认。

## 4. 模拟器里的结果（iOS 27.2 模拟器，2026-11-22）

**真实的 ScreenCaptureKit 在模拟器里走不通，第一步就停了**

- 编译：模拟器 SDK 里没有 `ScreenCaptureKit.framework`，`import` 不成立，`SCKCapture.swift` 整个文件不参与模拟器构建。
- 运行时：App 启动后用 `dlopen` 加载 `/System/Library/Frameworks/ScreenCaptureKit.framework/ScreenCaptureKit` 失败，`SCContentSharingPicker` 与 `SCStream` 两个类都不存在（日志里的 `sckProbe`）。
- 因此选择器、流、帧三步在模拟器里都无法执行。ReplayKit 广播在模拟器里同样不可用。

**用模拟帧源验证的下游流程**

帧源抽象为 `FrameSource` 协议（`App/FrameSource.swift`）：`SCKCapture`（真实）与 `MockFrameSource`（模拟）各自实现，都把帧交给同一个 `FrameSink`，下游不知道帧的来源。模拟帧源按脚本生成 1206×2622 的合成画面，以 5 帧 / 秒送出：两个静止画面、4 秒没有帧的间隔、一个带合成密钥的画面、一个每秒滚动的画面。

下游用的是主工程的真实代码：`AmaiCore` 的数据契约与 `SecretRedactor`、macOS 同一份 `VisionTextRecognizer.swift`、`AmaiMemory` 的 `MemoryStore` 与 `MemoryLibrary`。为此 `Package.swift` 增加了 iOS 平台声明与这两个库的 product，`MemoryDirectory.defaultRootURL` 在 iOS 上改为 Application Support。

| 检查 | 结果 |
|---|---|
| 抽样与去重 | 通过：收到 65 帧，保存 7 张（预期 7），跳过重复 6 张 |
| 帧中断记录 | 通过：记录到脚本里那 1 次间隔 |
| OCR 中文 / 英文 | 通过；7 张共约 2.8 秒（模拟器，首次加载另计） |
| 密钥脱敏 | 通过 1 处（AWS 形状的密钥） |
| 密钥没有漏进观察 | **未通过**，见下 |
| 感知事件与观察 | 通过：7 个 `PerceptionEvent`、7 条 `Observation` |
| 记忆写入并读回 | 通过：4 个片段写入 `Application Support/Amai/memory/daily/` 并读回 |

没有验证的下游环节：抽取层的活动识别（`AmaiExtraction` 依赖本地模型）。PoC 用一条按 OCR 第一行分组的规则代替，只为了给记忆层一份形状正确的输入。

**过程中发现的两个问题（macOS 上同样存在，未修改）**

1. **OCR 误读会让脱敏失效**：画面里的 `sk-ant-…` 被识别成 `Sk-ant-…` 且末尾少了几个字符，`SecretRedactor` 的规则区分大小写，没有匹配上，密钥前半段进了观察与 daily。是否把规则改成不区分大小写、或在 OCR 之外另加一层保护，需要决定。
   - 2026-11-22：共用的 `SecretRedactor` 已容忍首字母大小写、横线被认成 en/em dash、`I`/`l`/`1` 等形近字符与末尾截断（见 `SecretRedactorTests`）。密钥被 OCR 拆成两行仍匹配不上。
2. **dHash 对"只换文字"的画面不敏感**：它只在画面上取 9×8 个点比较明暗。最初的模拟画面版式相同、只有文字不同，四个画面全被当成重复，只存下 1 张。手机上背景平坦、版式固定的页面（聊天、列表、阅读）很多，真机上要用真实截图确认这个去重阈值是否合适。这一点目前只是合成画面上的现象。
   - 2026-11-22：共用代码新增 `AmaiCore.ScreenFingerprint`（dHash + 128×128 灰度网格），macOS 采集已改用它；PoC 的 `FrameSink` 仍是自带的 dHash，尚未接入。阈值来自合成画面，真机仍需确认。

重新运行：`xcrun simctl launch <设备> com.amai.ios.poc --mock-run`，结果在 App Group 容器的 `poc/mock-result.json`；也可以在界面里点"运行模拟流程"。

## 5. 运行

1. `Apps/AmaiIOSPoC/Config/Local.xcconfig` 里填 `DEVELOPMENT_TEAM`（参考 `Local.xcconfig.example`）；bundle 前缀默认 `com.amai.ios`，与团队下已有的 id 冲突时改 `AMAI_BUNDLE_PREFIX`。
2. 用 Xcode 打开 `AmaiIOSPoC.xcodeproj`，选真机运行 `AmaiPoC`。首次签名时 Xcode 会注册 App Group。
   也可以用 scheme `AmaiPoCUITests` 跑 `UITests/DeviceRounds.swift` 里的脚本，由它点按钮、切换 App、锁屏；手机要保持解锁、关闭低电量模式。
3. ReplayKit：点界面里的广播按钮 → 选 "Amai PoC" → 开始直播。
4. ScreenCaptureKit：点"选择内容并开始"，在系统选择器里确认。

## 6. 实机测量清单

每项做完后导出日志，把结论填进下表。

| # | 项目 | 做法 | 看什么 | ReplayKit | SCK（iOS 27） |
|---|---|---|---|---|---|
| 1 | 跨 App 捕获 | 开始后切到主屏幕、Safari、微信、相机 | 截图里是否是那些 App 的画面；`applicationInfo` 是否出现及其内容 | 部分：切到"时钟"后帧继续；`applicationInfo` 出现一次，内容是前台 App 的 bundle id（`com.apple.mobiletimer`）；每次切换 App 都更新（时钟 → 设置 → 时钟 → 设置 → PoC），回主屏幕时不报 | 部分：切到"设置""时钟"后帧继续送达；流不提供前台应用的任何标识 |
| 2 | 主 App 在后台 | 开始后把 PoC 划到后台 10 分钟；再从多任务里划掉 PoC | `stats` 是否持续；`received` 是否增长；SCK 是否以 -3824 / -3821 停止 | 部分：主 App 在后台约 1 分钟帧持续；用 XCUITest 结束主 App 后扩展立即无声消失（没有 `broadcastFinished`），与用户划掉是否等价未确认 | 部分：主 App 在后台、不锁屏时连续约 5 分钟未被停止；划掉 App 未测 |
| 3 | 静止画面 | 停在一个不动的页面 2 分钟 | `frameGap` 的时长；系统是否只在画面变化时送帧；SCK 的 `sckFrameStatus` 是否变为 idle | 已测：静止时不送帧，间隔 3–6 秒 | 已测：静止时系统不送帧，间隔 3–23 秒；没有出现 idle 状态的帧 |
| 4 | 锁屏 | 锁屏 2 分钟再解锁；另测自动熄屏 | `deviceLocked` 之后是否 `broadcastFinished`，还是只停帧；解锁后是否自动恢复 | 已测：按下锁屏键后约 0.7 秒 `broadcastFinished`；解锁后不会自己恢复 | 已测：锁屏的同一瞬间流被停止，错误码 -3817（与用户手动停止相同）；自动熄屏同样。解锁后不会自己恢复；用上次的 filter 不经选择器再开流总是被拒绝（-3802）：解锁瞬间在后台试过，用户手动停止后在前台也试过。每次开始都必须重新走选择器 |
| 5 | 中断 | 来电、闹钟、开始系统录屏、打开相机 | 是否结束广播 | 待测 | 待测 |
| 6 | 受保护内容 | 播放有版权保护的视频、打开密码输入框、银行类 App | 截图是黑屏、被跳过还是照常 | 部分：系统密码框（`SecureField`）在截图里整块空白，连占位文字和圆点都没有；密码框获得焦点时键盘也不出现在截图里；旁边普通输入框的文字照常被录下。版权视频、银行类 App 待测 | 部分：系统密码框（`SecureField`）在截图里整块空白，连占位文字和圆点都没有；密码框获得焦点时键盘也不出现在截图里；旁边普通输入框的文字照常被录下。版权视频、银行类 App 待测 |
| 7 | 权限与指示 | 记录每次开始需要的操作步数、系统显示的指示（状态栏 / 灵动岛） | 重启 App、重启手机之后是否要重新确认 | 部分：每次开始要点两下（App 内广播按钮 + 面板里的 Start Sharing）；其余待测 | 部分：每次开始要点两下（App 内按钮 + 选择器里的 Share Entire Screen），约 2–3 秒出第一帧；灵动岛上有红色录制圆点；跨启动是否保留待测 |
| 8 | 内存 | 间隔 1 秒、横竖屏切换、连续 30 分钟 | `footprintMB` 峰值；是否无 `broadcastFinished` 就没了读数（被系统终止） | 部分：间隔 5 秒、竖屏、1 分钟内 8–33 MB；30 分钟与横竖屏切换待测 | 不适用 |
| 9 | 功耗 | 满电、不充电、亮度固定，间隔 10 秒正常使用 1 小时；同条件不开广播再测 1 小时 | 两次 `battery` 的降幅之差；`thermal` 是否升高 | 待测 | 待测 |
| 10 | 长时间 | 开着广播正常用半天 | 广播在什么情况下自己结束 | 待测 | 待测 |

| 11 | SCK 基本流程 | 点"选择内容并开始" | 选择器是否出现、给出哪些选项；`sckStarted` 之后 `received` 是否增长；帧的尺寸、方向与帧率 | 帧为 884×1920（系统已缩小） | 已测：系统选择器只有"仅本 App"（默认选中）和"整个屏幕"两项，不能按 App 挑选；帧为 1206×2622，画面在动时约 52 帧/秒；主 App 内存 45–73 MB |
| 12 | 真实画面上的去重 | 在聊天、列表、阅读类 App 里翻页 | 版式不变、文字变了的画面是否被当成重复（`duplicates` 偏高、截图缺页） | 部分：见下方说明 | 部分：见下方说明 |
| 13 | 真机上的 OCR | 开着采集正常使用，再运行一次模拟流程 | 真机上每张的 OCR 耗时；主 App 在后台时 OCR 能否进行 | 待测 | 部分：真机上跑模拟流程 8 项检查全部通过，7 张图 OCR 共 1.8 秒（约 0.26 秒/张），两个合成密钥都被脱敏；主 App 在后台时能否 OCR 待测 |
| 14 | 签名与 App Group | 首次安装 | 自动签名能否注册 App Group；扩展能否写入共享容器 | 已测：扩展能写入共享容器 | 已测：自动签名注册了 App Group，主 App 能写入共享容器 |

"已测 / 部分"来自 2026-11-23 在 iPhone 17（iOS 27.2.1）上的几轮短测试（每轮 1–5 分钟），由 `UITests/DeviceRounds.swift` 驱动；其余仍为待测。

- 锁屏的结论有对照：不防锁屏的两轮里，流在自动锁屏的时刻被停；每 10 秒划一下屏幕防止锁屏的一轮里，流在后台约 5 分钟没有停；主动按锁屏键的一轮里，`sckStopped`（-3817）比 `deviceLocked` 早 50 毫秒。
- 低电量模式会把自动锁定强制为 30 秒，等于把采集的最长连续时间压到 30 秒无操作。
- 去重在真实画面上漏掉了文字变化：在输入框里输入 `visible4821` 前后的两张截图，dHash 只差 1 位（阈值是 5），输入之后的画面全部被当成重复跳过。要看到这些画面，主 App 得以 `--no-dedupe` 启动。这与模拟画面上的现象一致，对聊天、表单这类页面影响最大。
- ReplayKit 的截图里带着灵动岛上的录制指示，ScreenCaptureKit 的截图里没有。
- 解锁后两条路都不会自己恢复：锁屏结束的广播在解锁后二十多分钟里没有再开始。
- 数据放在 App Group 容器的 `Library/Application Support/AmaiPoC/`：容器根目录下的文件夹用 `devicectl` 取不出来。

以上各项在模拟器里都无法验证。**模拟流程通过只说明下游代码在 iOS 上能运行，不说明真实的后台录屏可行。**

功耗更细的数据用 Xcode 的 Instruments（Energy Log）或"设置 → 电池"里按 App 的统计补充。

## 7. 测完要回答的问题

- 用户每次手动开始、且有常驻的录制指示，这种形态能不能算 Ambient？能接受的话每天要开始几次。
- 锁屏之后要不要用户重新开始。
- 能不能拿到前台应用的标识（决定 iOS 上的按应用排除与活动识别怎么做）。
- 50 MB 之内只做抽样和存图够不够；OCR 与抽取放回主 App 时主 App 什么时候有机会运行。
- 最低支持 iOS 18 的前提下，是 ReplayKit 与 ScreenCaptureKit 两套都做，还是只做一套。
