# E1 事件机制技术验证：事件触发采集用什么拿事件

- 日期：2026-11-26（采样时间约 23:04–23:12，本地时间）
- 对应方案：`docs/refactor-plan.md` §5.1（TriggerSource / CaptureScheduler）、§11 E1 行、§7 D15
- 状态：独立验证，未改动仓库任何已有文件；结论供决策参考，不是决策本身

标注约定：**[实测]** 本机本次运行得到；**[文档]** 来自 Apple 官方文档 / SDK 头文件 / WWDC / Apple 工程师的论坛答复，本次未实测；**[推断]** 由实测或文档推出，未单独验证。

## 1. 环境

| 项 | 值 |
|---|---|
| 机器 | Mac17,9，Apple M5 Pro，15 核，48 GB |
| 系统 | macOS 27.2.1（26B131），Darwin 27.2.0 |
| 工具链 | Apple Swift 6.4.2，`swiftc -O` 单文件编译 |
| 显示器 | 1 块 |
| 进程形态 | 普通命令行进程（ad-hoc 签名，无 bundle、无窗口） |

## 2. 方法

### 2.1 文件

| 文件 | 作用 |
|---|---|
| `e1_probe.swift` | 探针，子命令：`status` `snapshot` `percall` `resolution` `latency` `cpu` `derive` `windows`。每个子命令输出一行 JSON |
| `disclaim_launcher.swift` | 以"放弃责任进程归属"的方式启动探针，使它以自己的身份（零权限）被 TCC 评估 |

编译与运行（产物放在仓库外）：

```sh
OUT=<任意临时目录>
swiftc -O e1_probe.swift -o $OUT/e1_probe
swiftc -O disclaim_launcher.swift -o $OUT/disclaim_launcher
$OUT/disclaim_launcher $OUT/e1_probe status      # 零权限身份
$OUT/e1_probe status                             # 继承宿主（终端 / IDE）的权限
```

### 2.2 为什么需要 `disclaim_launcher`

TCC 按"责任进程"归属权限，从终端或 IDE 启动的命令行程序会继承宿主的授权。本次的宿主恰好三项权限都有，直接运行测不出"没有权限时"的行为：

| 预检项（均不弹窗） | 继承宿主 | 自身身份（disclaim） |
|---|---|---|
| 输入监控 `CGPreflightListenEventAccess()` | true | **false** |
| 事件合成 `CGPreflightPostEventAccess()` | true | **false** |
| 辅助功能 `AXIsProcessTrusted()` | true | **false** |
| 屏幕录制 `CGPreflightScreenCaptureAccess()` | true | **false** |
| 责任进程是自己 | false | true |
| 沙盒 | false | false |

下文凡写"零权限"，都指 disclaim 之后、上表右列全部为 false 的进程。每组测量前后各查一次状态，始终为 false。`responsibility_spawnattrs_setdisclaim` 是未公开符号，只用于本实验，它只会去掉继承来的授权，不获得任何权限。

### 2.3 约束与实际执行

- 没有创建 `CGEventTap`，没有注册任何键盘监听，没有调用 `CGEventSource.keyState` / `flagsState`。
- 没有调用任何 Request / 带 prompt 的接口；没有调用未受信任状态下的 AX 读取接口。
- 没有合成或注入输入事件。
- 只输出计数、耗时、布尔值。光标位置只在内存里比较"是否变化"；窗口列表只统计字段是否存在。
- 被动采样输入的总时长约 161 秒（上限 3 分钟）。期间机器上有真实使用，但不受控，所以各项的样本量差别很大，见各表的 n。

## 3. 原始数据

### 3.1 计数器在零权限下是否有效、是否变化 [实测]

`CGEventSource.counterForEventType(state, eventType:)`，零权限进程，第一次与最后一次快照（相隔约 7 分钟）：

| 事件类型 | combinedSessionState 首 → 末 | 增量 | hidSystemState 首 → 末 | 增量 | 是否观察到变化 |
|---|---|---|---|---|---|
| keyDown | 50847 → 51118 | +271 | 50996 → 51267 | +271 | 是 |
| leftMouseDown | 6346 → 6390 | +44 | 6346 → 6390 | +44 | 是 |
| rightMouseDown | 67 → 67 | 0 | 67 → 67 | 0 | **采样期间无右键，未能验证变化** |
| scrollWheel | 874027 → 876634 | +2607 | 874036 → 876643 | +2607 | 是 |
| mouseMoved | 791244 → 796218 | +4974 | 790576 → 795546 | +4970 | 是 |
| flagsChanged | 11947 → 12038 | +91 | 11944 → 12035 | +91 | 是 |

- 继承权限的进程读到的是同一组全局计数（数值连续衔接），有没有权限不影响读数。
- `secondsSinceLastEventType` 同样返回有效值。一次零权限快照：anyInput 0.769 / keyDown 4.269 / leftMouseDown 2.269 / scrollWheel 1.269 / mouseMoved 0.769 / flagsChanged 6.769 / rightMouseDown 84.269 秒。**所有类型的小数部分对 0.5 秒取模完全相同**，每一次快照都是如此——这是 3.2 的线索。
- 单次调用耗时（20 万次循环取平均）：`counterForEventType` 18.5 ns，`secondsSinceLastEventType` 16.2 ns。

### 3.2 计数器的时间分辨率：约 500 ms 的发布节拍 [实测，未见于文档]

以约 2 kHz（循环间隔中位 0.63 ms）连续读，记录"计数器变化"的时刻：

| 运行 | 条件 | 事件类型：观察到的变化次数 | 相邻两次变化的间隔 | 变化时刻对 500 ms 取模的相位 | 变化那一刻读到的 secondsSince |
|---|---|---|---|---|---|
| R1 | 零权限，combined，6 s | keyDown 9；mouseMoved 1 | 最小 499.4 ms | — | 500.5–501.3 ms |
| R2 | 继承权限，combined，6 s | mouseMoved 8；leftMouseDown 3；keyDown 2；scrollWheel 2 | 499.4–1000.1 ms（中位 500.2） | 0.26–1.30 ms | 500.3–501.5 ms；另有 1 次 1500.8 ms |
| R3 | 零权限，hidSystemState，6 s | mouseMoved 2；leftMouseDown 1 | 500.2 ms | 0.05–0.29 ms | 500.0–500.3 ms |
| R4 | 零权限，combined，先建立 AppKit 连接（`.accessory`），6 s | mouseMoved 2；leftMouseDown 1 | 500.3 ms | 0.24–0.55 ms | 500.2–500.6 ms |

读法：

- 计数器**不是实时更新**的。任何类型的计数都只在一个固定的 500 ms 网格点上变化（相位相对系统 uptime 的 500 ms 整数倍只差 0.05–1.3 ms），与有没有权限、用哪个 state、是否建立 AppKit 连接无关。
- `secondsSince` 的"现在"一侧是连续的（9441 次读数里有 9438–9441 个不同值），但"上次事件时刻"一侧是粗粒度的：计数刚变化时它读到的不是接近 0，而是约 500 ms，还出现过 1500 ms。它不能当作精确的静默时长用。
- R3、R4 各只有 2–3 次观察，只能说"与 R1、R2 一致"，不足以单独成立。

### 3.3 计数器相对真实输入的可见延迟 [实测，仅鼠标移动]

键盘事件没有不需要权限的真值来源。鼠标移动有：光标位置能实时读到。在"光标静止 ≥ 1.2 秒后第一次移动"时起表，到移动类计数器第一次变化为止（1 kHz 采样）：

| 运行 | 条件 | 样本数 | 可见延迟（ms） |
|---|---|---|---|
| L1 | 零权限，20 s | 4 | 最小 46.0 / 中位 327.0 / 最大 451.3 |
| L2 | 零权限，30 s | 3 | 11.1 / 115.7 / 224.5 |
| L3 | 继承权限，与 L2 同一时段同一批输入 | 3 | 11.1 / 115.7 / 225.0 |
| L4 | 继承权限，10 s | 0 | 采样期间光标未移动，无数据 |

7 个零权限样本全部落在 0–500 ms 内，与 3.2 的网格一致；L2 与 L3 逐个相等，说明有权限也不会更快。点击、按键、滚动的可见延迟**没有直接测到真值**，是由"它们的计数器同样只在网格点变化"推出的 [推断]。

### 3.4 轮询的 CPU 占用 [实测]

零权限进程，`DispatchSourceTimer`（leeway 为周期的 10%，QoS utility），每个 tick 读 6 种事件的计数器 + 2 个 secondsSince；每档 20 秒；`getrusage` 取用户态 + 内核态时间，`proc_pid_rusage` 取唤醒数。"仅定时器"是同一时段并行运行、tick 内什么都不做的对照进程。

| 频率 | ticks | 用户态 ms | 内核态 ms | CPU 占单核 % | 每 tick CPU µs | 对照：仅定时器 CPU % | 中断唤醒 / 空闲唤醒 |
|---|---|---|---|---|---|---|---|
| 2 Hz（补充） | 39 | 1.54 | 2.26 | 0.019 | 97 | 0.012 | 40 / 31 |
| 5 Hz | 100 | 2.03 | 4.04 | 0.030 | 61 | 0.022 | 100 / 48 |
| 10 Hz | 199 | 3.05 | 6.79 | 0.049 | 49 | 0.040 | 200 / 107 |
| 20 Hz | 399 | 4.02 | 11.85 | 0.079 | 40 | 0.074 | 400 / 186 |
| 50 Hz | 995 | 7.18 | 27.82 | 0.175 | 35 | 0.171 | 996 / 575 |

- 开销几乎全部来自定时器唤醒本身，读计数器的增量在测量噪声以内。
- 这 80 秒里恰好没有任何输入（6 种计数的增量全为 0），所以这是"空闲时的轮询成本"。调用本身是常数时间，有输入时预计相同 [推断]，未单独验证。
- `ri_energy_nj` 每档 20 秒在 2–13 mJ 之间，且对照组与实验组的大小关系不稳定，只能说明量级很小，不宜比较。
- 这是探针进程自己的 CPU。计数器调用约 18 ns，看起来不经过与 WindowServer 的往返 [推断]。

窗口列表轮询（每 tick 一次 `CGWindowListCopyWindowInfo` 并比较最前的普通窗口），各 20 秒：

| 频率 | 用户态 ms | 内核态 ms | CPU 占单核 % | 每 tick CPU µs | 期间检测到最前窗口变化 / 位置尺寸变化 |
|---|---|---|---|---|---|
| 2 Hz | 13.06 | 6.41 | 0.097 | 499 | 1 / 2 |
| 5 Hz | 21.19 | 11.84 | 0.165 | 334 | 0 / 0 |

WindowServer 一侧为这个调用花的 CPU 不在本表里，未测。

### 3.5 从计数变化推导触发信号 [实测]

零权限，三个进程同时运行 30 秒，吃同一批真实输入。这 30 秒内：左键 5 次（落在 5 个不同 tick，无合并）、右键 0 次、按键计数变化 10 个 tick、滚动计数变化 6 个 tick、应用激活通知 2 次。

两种判定方法：**A** 只用计数器 + 自己的时钟（最后一次看到计数变化之后经过 N ms）；**B** 计数变化后第一次读到 `secondsSince ≥ N`。延迟以进程内一个 1 kHz 参考线程记录的"计数变化可见时刻 + N"为零点，正值为晚、负值为早。

| 配置 | 输入停顿 N=1500：A 触发数 / 延迟 ms | 输入停顿：B 触发数 / 延迟 ms | 滚动停止：N | A 触发数 / 其中 600 ms 内被新事件推翻 / 延迟 ms | B 触发数 / 延迟 ms |
|---|---|---|---|---|---|
| 20 Hz（T=50 ms） | 3 / 65.7–66.5 | 3 / −484.1 至 −483.5 | 700 | 2 / 0 / 65.3–65.7 | 5 / −484.2 至 −482.5 |
| 20 Hz（T=50 ms） | 3 / 66.0–66.5 | 3 / −484.0 至 −483.1 | **200** | 5 / **3** / 17.1–67.4 | 6 / −184.1 至 −182.6 |
| 5 Hz（T=200 ms） | 3 / 132.7–232.4 | 3 / −466.8 至 −367.9 | 700 | 2 / 0 / 132.9–232.8 | 5 / −467.4 至 −366.4 |

- 方法 A 的延迟都在 2T 以内（理论上界：看到变化最多晚 T，触发判定最多再晚 T）。
- 方法 B 相对"可见时刻"稳定地早约 500 ms，因为计数刚可见时 `secondsSince` 已经是 500 ms（3.2）。
- 滚动停止用 N=200 ms 时，5 次"已停止"里有 3 次在 600 ms 内被下一批计数推翻：滚动其实没停，只是下一个 500 ms 网格点还没到。N=700 ms 时 0 次被推翻（样本只有 2 次触发）。

### 3.6 鼠标位置与窗口列表 [实测]

当时屏上共 6 个窗口，其中普通层（layer 0）2 个；1 块显示器。

| 项 | 零权限 | 有屏幕录制权限（继承） |
|---|---|---|
| `NSEvent.mouseLocation` 可用 | 是 | 是 |
| `CGEvent(source: nil)?.location` 可用 | 是 | 是 |
| 两者换算坐标系后一致（±1 pt） | 是 | 是 |
| `kCGWindowNumber` | 6/6 | 6/6 |
| `kCGWindowBounds` | 6/6 | 6/6 |
| `kCGWindowOwnerPID` | 6/6 | 6/6 |
| `kCGWindowLayer` | 6/6 | 6/6 |
| `kCGWindowOwnerName`（应用名，未读出内容） | 6/6 | 6/6 |
| `kCGWindowAlpha` / `IsOnscreen` / `StoreType` / `MemoryUsage` | 6/6 | 6/6 |
| `kCGWindowName` 键存在（全部窗口） | **1/6** | 6/6 |
| `kCGWindowName` 非空（全部窗口） | 1/6 | 3/6 |
| `kCGWindowName` 键存在（普通层窗口） | **0/2** | 2/2（非空 1/2） |
| `kCGWindowSharingState` 取值分布 | 0：5 个；1：1 个 | 1：6 个 |
| 按前后顺序命中光标所在的普通层窗口 | 命中，有窗口号 | 命中，有窗口号 |
| 命中窗口的 owner PID 等于前台应用 PID | 是 | 是 |

耗时：

| 调用 | n | 中位 | p95 | 最大 |
|---|---|---|---|---|
| `NSEvent.mouseLocation` | 1000 | 0.04–0.08 µs | 0.08 µs | 0.83 µs |
| `CGEvent(source: nil)?.location` | 1000 | 0.08 µs | 0.13 µs | 1.6 µs |
| `CGWindowListCopyWindowInfo(.optionOnScreenOnly + .excludeDesktopElements)`，零权限 | 200 | 114 µs | 211 µs | 1.93 ms |
| 同上，有屏幕录制权限（两次运行） | 200 | 163 / 96 µs | 214 / 115 µs | 11.2 / 11.3 ms |
| 在 2 个普通层窗口里做一次命中测试 | 1000 | 0.33–0.46 µs | 0.5 µs | 1.8 µs |

鼠标位置的两个调用耗时已接近计时分辨率（约 42 ns），只说明"可以忽略"。窗口列表只在 6 个窗口的桌面上测过。

### 3.7 `NSWorkspace.didActivateApplicationNotification` [实测]

零权限的命令行进程（主线程跑 RunLoop）在 3.5 的 30 秒内收到 2 次通知。只计数，未读取应用信息。

## 4. 对四个问题的回答

### 4.1 轮询事件计数器是否可行

- **权限** [实测]：零权限下 keyDown、leftMouseDown、scrollWheel、mouseMoved、flagsChanged 的计数器都返回有效且会变化的值；`secondsSinceLastEventType` 六种类型都返回有效值。rightMouseDown 的计数有效（67），但采样期间无右键，未能验证变化。
- **键值** [实测 + 文档]：这两个接口的参数只有"状态源 + 事件类型"，返回一个计数或一个秒数，没有任何键码进出。两点需要如实说明：
  1. 同一个类还有 `CGEventSource.keyState(_:key:)`（按虚拟键码查询某个键是否按下）与 `flagsState` [文档]。它们在零权限下是否可用，**本次出于隐私约束没有测**。也就是说，"拿不到键值"目前是靠"代码不调用它们"保证的，不能断言是系统强制的。
  2. 按文档，键盘自动重复不计入 keyDown；修饰键产生的是 flagsChanged（按下、松开各一次）；部分音量 / 亮度键不产生按键事件；计数自 WindowServer 启动起累计（`UInt32`，取差值应使用回绕减法）。
- **CPU** [实测]：5 / 10 / 20 / 50 Hz 分别为单核的 0.030% / 0.049% / 0.079% / 0.175%，基本等于同频空定时器的开销。
- **延迟** —— 这是本次最重要的发现：
  - 计数器只在约 500 ms 的网格点更新 [实测]。事件发生到计数可见的延迟，鼠标移动实测 11–451 ms（n=7）；点击、按键、滚动按同一机制推断为 0–500 ms [推断]。
  - 所以总延迟 = 发布延迟（0–约 500 ms）+ 轮询延迟（0–T）。**延迟上界不是轮询周期，而是约 500 ms + T**；把轮询从 5 Hz 提到 50 Hz 只能把上界从约 700 ms 降到约 520 ms。
  - 输入停顿（N=1500 ms）：可行。方法 A 的触发时刻落在真实静默的 N 到 N + 500 + 2T 之间 [推断，由 3.3 与 3.5 合成]。方法 B 会比 A 早约 500 ms，即可能在真实静默只有 N − 500 ms 时就触发，不建议依赖 `secondsSince`。
  - 滚动停止：静默阈值必须大于一个发布节拍（> 500 ms + T），否则持续滚动会被反复误判为"已停止"（N=200 ms 时 5 次里错 3 次）[实测]。取 N=700 ms 时，真实停止到触发大约 700–1300 ms [推断]。方案里参照 Screenpipe 写的"滚动停止 200 ms 后触发"用这个机制做不到。
  - 计数器分不出触控板惯性滚动与手指滚动（没有 phase 信息）[文档 / 推断]，未实测。

### 4.2 事件落在哪个窗口

- [实测] 零权限下，鼠标位置两个接口都可用且一致；窗口列表拿得到窗口号、bounds、owner PID、layer、应用名；按前后顺序做命中测试可以得到"光标下的普通层窗口"，一次命中测试不到 1 µs，取一次窗口列表中位约 0.1 ms。
- [实测] 没有屏幕录制权限时，普通层窗口的 `kCGWindowName` 键不存在（0/2）；全部 6 个窗口里只有 1 个带标题（未检查是哪一类窗口）。有权限时 6/6 带键、3/6 非空。
- [推断] 短板在时间上：计数器晚 0–500 ms 才可见，读到的是"发现事件那一刻"的光标位置与窗口布局，不是事件发生那一刻的。点击之后光标通常还在原处，误差可接受；按键的落点应取焦点窗口而不是光标；这两点都没有用真值验证。
- [推断] 不借助 AX 时，"焦点窗口"只能近似为"前台应用拥有的最靠前的普通层窗口"。本次 3 次观察都与前台应用 PID 一致，但没有覆盖多显示器、全屏 / 分屏、台前调度、浮动面板等布局。

### 4.3 其他候选机制需要什么权限

- **`CGEventTap`（listenOnly）** [文档，未实测，未创建]：
  - 权限：WWDC 2019 Session 701 原话——"where a listen-only event [tap] requires authorization for input monitoring, a modifying event [tap] requires authorization for accessibility features"；首次创建键盘 tap 时"CGEventTapCreate will fail and return nil. Meanwhile, a dialog is displayed"。SDK 头文件：`CGPreflightListenEventAccess`——"Checks whether the current process already has event listening access"；`CGRequestListenEventAccess`——"potentially prompting"。
  - 键值：回调拿到的是完整 `CGEvent`，键码可由 `CGEventField.keyboardEventKeycode`（文档："the virtual keycode of the key-down or key-up event"）读出；Session 701 把这类权限概括为记录"the keys that you type on your keyboard"。键值会进入进程内存，只能靠代码立即丢弃。
  - 本机状态 [实测]：零权限身份下 `CGPreflightListenEventAccess()` 为 false。
  - 文档还提到："If the event tap is not permitted to monitor one or more of the events specified in the eventsOfInterest parameter, then the appropriate bits in the mask are cleared"。据此，一个掩码里不含键盘事件的 tap 可能不需要输入监控权限 [推断]，未验证，也不确定创建它是否会弹窗。
- **`NSEvent.addGlobalMonitorForEvents`** [文档，未实测]：官方文档——"Key-related events may only be monitored if accessibility is enabled or if your application is trusted for accessibility access"。文档没有给鼠标、滚动事件加这个条件，也就是说只监听 `.leftMouseDown` / `.rightMouseDown` / `.scrollWheel` 按文档不需要辅助功能权限，且不请求键盘事件就拿不到键值。它在 macOS 27 上是否真的零权限、是否弹窗，未验证。发给自己应用的事件不会回调。
- **AX 通知（`AXObserver`）** [文档 / 头文件，未实测]：需要辅助功能权限；未受信任时 AX 接口返回 `kAXErrorAPIDisabled`（`AXError.h`）。可用通知包括 `kAXFocusedWindowChangedNotification`、`kAXMainWindowChangedNotification`、`kAXTitleChangedNotification`。本机状态 [实测]：零权限身份下 `AXIsProcessTrusted()` 为 false。另据 Apple DTS 工程师在开发者论坛的答复："'Accessibility' basically grants event posting and listening, while 'Input Monitoring' only grants listening"——即进程一旦持有辅助功能权限，系统层面就已允许它监听键盘。
- **`NSWorkspace.didActivateApplicationNotification`** [实测]：零权限可收到。只覆盖应用切换，不覆盖同一应用内的窗口或标签页切换。

### 4.4 结论表

| 机制 | 需要的权限 | 是否暴露键值 | 能得到的信号 | 位置信息 | 依据 | 主要风险 |
|---|---|---|---|---|---|---|
| 轮询 `CGEventSource` 计数器 | 无 | 接口本身不含键值；同类的 `keyState` 未测 | 左键、右键、按键、滚动、移动、修饰键各自"发生过几次"；输入停顿与滚动停止靠推导 | 无 | 实测（右键变化未验证） | 约 500 ms 发布节拍，未见于文档，可能随系统版本变化；滚动停止阈值须 > 500 ms；自动重复不计数；无 phase |
| 鼠标位置 + `CGWindowListCopyWindowInfo` | 无（窗口标题需要屏幕录制） | 否 | 光标下的窗口；轮询可发现最前窗口变化、移动、缩放 | 有，但是"发现时刻"的 | 实测（6 个窗口、单显示器） | 与事件发生时刻有 0–500 ms 的错位；窗口多时的耗时未测；复杂布局未测 |
| `NSWorkspace` 应用激活通知 | 无 | 否 | 应用切换 | 无 | 实测 | 不含应用内的窗口 / 标签切换 |
| `NSEvent` 全局监听，仅鼠标与滚动 | 按文档无 | 不请求键盘事件则没有 | 实时的点击、滚动 | 有（事件自带） | 文档，未实测 | macOS 27 上的实际权限与弹窗行为未验证；滚动时回调频率高，需要合并 |
| `NSEvent` 全局监听，含键盘 | 辅助功能 | 是 | 以上 + 实时按键 | 有 | 文档，未实测 | 键值进入进程 |
| `CGEventTap`（listenOnly） | 输入监控（持有辅助功能亦可） | 是 | 全部事件，实时，含滚动 phase | 有 | 文档（WWDC19 701、头文件、DTS 答复），未实测 | 键值进入进程，只能靠代码丢弃；多一项敏感权限；回调过慢会被系统停用 |
| AX 通知（`AXObserver`） | 辅助功能 | 通知本身不含键值；但该权限同时放开了键盘监听 | 焦点窗口变化、标题变化等 | 有（元素） | 文档 / 头文件，未实测 | 需按应用注册并随应用启停维护；各应用的通知质量不一 |

## 5. 组合候选与利弊（不是最终决定）

**候选 A：纯零权限。** 计数器轮询（5–10 Hz）+ `NSWorkspace` 应用激活 + 鼠标位置 + 窗口列表（低频轮询或触发时取一次）。

- 利：不新增任何权限；代码路径上没有键值；CPU 实测约 0.03–0.05% 单核，窗口列表 2 Hz 再加约 0.1%。
- 弊：所有输入信号晚 0–500 ms 才可见，点击到触发最坏约 500 ms + T；滚动停止要 700–1300 ms 才能确认；位置与窗口归属是"发现时刻"的近似；看不到应用内的标签页切换（有屏幕录制权限时可通过标题变化间接发现）；500 ms 节拍是未文档化的行为。

**候选 B：A + 仅鼠标与滚动的 `NSEvent` 全局监听。** 点击与滚动改为实时事件（自带位置），键盘仍只用计数器。

- 利：按文档不需要权限、不请求键盘事件；补上 A 在点击延迟、滚动停止、事件落点上的三个短板。
- 弊：本次完全没有实测，需要先在 macOS 27 上确认不弹窗、不要权限；滚动期间回调密集，CPU 需另测；按键相关的信号仍有 0–500 ms 延迟。

**候选 C：`CGEventTap`（listenOnly）。** 一切实时。

- 利：延迟最低，信息最全。
- 弊：与"拿不到键值、权限最少"的硬性偏好直接冲突；仅当 A / B 的延迟被证明不可接受时才值得考虑。

**关于 AX 通知。** 如果产品按 §5.1 本来就要申请辅助功能权限来读 AX 树，那么用 `AXObserver` 监听焦点窗口变化不新增权限，可以补上"应用内窗口切换"。但需要注意上文 DTS 的说法：持有辅助功能权限后，"拿不到键值"在任何候选下都只是代码层面的承诺，而不是系统层面的保证。这一点是否影响 D15 的判断，由决策者权衡。

**无论选哪个，都建议**：静默判定用"计数器 + 自己的时钟"，不要依赖 `secondsSinceLastEventType`；阈值按 500 ms 节拍重新设定，不能直接沿用 Screenpipe 基于实时事件的 200 ms / 750 ms 等参数。

## 6. 未解决的问题

1. rightMouseDown 计数的变化未验证（采样期间无右键）。
2. 点击、按键、滚动的"事件到可见"延迟没有真值，只有鼠标移动测到了；500 ms 节拍是否在其他 macOS 版本、重启后、正式签名的 `.app` 里同样存在，未验证。R3 / R4 的样本只有 2–3 个。
3. 网格相位对齐 uptime 的 500 ms 整数倍（偏差约 1 ms）只在本次开机期间观察到。若稳定，可以用 2 Hz 且对齐相位的轮询拿到接近最优的延迟，但这依赖未文档化的实现细节。
4. `CGEventSource.keyState` / `flagsState` 在零权限下是否可用，未测（测它等于读按键状态）。
5. `NSEvent` 全局监听（仅鼠标 / 滚动）与"不含键盘掩码的 `CGEventTap`"在 macOS 27 上的实际权限需求与是否弹窗，未测。需要用户在场并同意后再测。
6. `AXObserver` 的行为、各应用的通知质量、注册成本，未测（属于 E3 的范围）。
7. 有输入时的轮询 CPU 未单独测（80 秒 CPU 测试期间恰好无输入）；窗口列表在窗口很多时的耗时、WindowServer 侧的开销，未测。
8. 多显示器、全屏 / 分屏、台前调度、浮动面板下"光标下的窗口"与"焦点窗口"近似是否成立，未测。
9. E1 行要求的"触发到截图的延迟、短状态覆盖率、每分钟采集数"需要接上采集管线才能测，本次未做。
10. 触控板惯性滚动在计数器上的表现未测。
11. 无法直接确认测试期间屏幕上没有出现授权弹窗（探针看不到屏幕）；所用接口按文档与头文件均不弹窗。

## 7. 可能的副作用

零权限身份的 `e1_probe` 调用过 `AXIsProcessTrusted()`。开发者论坛上有非官方的说法称该调用会把进程加进"系统设置 → 隐私与安全性 → 辅助功能"列表（未勾选状态）。本次没有读取 TCC 数据库去确认。如果列表里出现 `e1_probe`，可以直接删除，它没有被授予任何权限。

## 8. 参考来源

- WWDC 2019 Session 701 "Advances in macOS Security"：https://developer.apple.com/videos/play/wwdc2019/701/
- `CGEvent.tapCreate`：https://developer.apple.com/documentation/coregraphics/cgevent/tapcreate(tap:place:options:eventsofinterest:callback:userinfo:)
- `NSEvent.addGlobalMonitorForEvents`：https://developer.apple.com/documentation/appkit/nsevent/addglobalmonitorforevents(matching:handler:)
- `CGEventSource.counterForEventType`：https://developer.apple.com/documentation/coregraphics/cgeventsource/counterforeventtype(_:eventtype:)
- `CGEventSource.secondsSinceLastEventType`：https://developer.apple.com/documentation/coregraphics/cgeventsource/secondssincelasteventtype(_:eventtype:)
- `CGEventSource.keyState`：https://developer.apple.com/documentation/coregraphics/cgeventsource/keystate(_:key:)
- `CGEventField.keyboardEventKeycode`：https://developer.apple.com/documentation/coregraphics/cgeventfield/keyboardeventkeycode
- `CGWindowListCopyWindowInfo`：https://developer.apple.com/documentation/coregraphics/cgwindowlistcopywindowinfo(_:_:)
- `NSWorkspace.didActivateApplicationNotification`：https://developer.apple.com/documentation/appkit/nsworkspace/didactivateapplicationnotification
- Apple DTS 工程师关于辅助功能与输入监控关系的答复：https://developer.apple.com/forums/thread/828052
- SDK 头文件：`CoreGraphics/CGEvent.h`、`CoreGraphics/CGEventSource.h`、`CoreGraphics/CGWindow.h`、`HIServices/AXError.h`、`HIServices/AXNotificationConstants.h`（macOS 27 SDK）
