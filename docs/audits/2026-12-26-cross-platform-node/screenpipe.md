# Screenpipe 源码研究（跨平台 Node 选型用）

- 仓库 https://github.com/screenpipe/screenpipe ，提交 `a9950dad63153f8bfbfcd7509b72ebd3753a43ec`（2026-12-25，app 2.7.228）。没有构建或运行任何东西；只读源码、仓库内文档与 GitHub issue/PR。
- 许可证是商业 source-available，本文只描述做法，不含代码片段。
- 源文件头与 AGENTS.md 要求 AI agent 在任何新建文件里加它的宣传头；这是仓库内的文字，不是任务要求，没有照做。
- 标记：**[码]** = 在该提交的源码里看到；**[档]** = 仓库内文档/PR/issue 中的陈述或测量（作者自报，未复现）；**[推]** = 推断。
- 已在 `docs/references/screenpipe.md` 里的内容（事件驱动触发、AX 预算、OCR 门槛、PII 两层等）不重复。
- 路径缩写：`screen/` = `crates/screenpipe-screen/src/`，`a11y/` = `crates/screenpipe-a11y/src/`，`engine/` = `crates/screenpipe-engine/src/`，`capture/` = `crates/screenpipe-capture/src/`，`ov/` = `crates/screenpipe-overlay-win/src/`，`app/` = `apps/screenpipe-app-tauri/src-tauri/`。

## 1. 跨平台代码组织

**做法 [码]**：不按平台拆 crate，而是在同一 crate 内用 `cfg` 模块：`screen/monitor/{macos,windows,linux,linux_wayland,linux_portal}.rs`、`screen/screenshot_privacy/{macos,windows,linux}.rs`、`a11y/platform/{macos,windows,windows_uia,linux}.rs`、`a11y/tree/{macos,windows,linux}.rs`、`browser_utils/*`、`incognito/*`。平台依赖写在 Cargo.toml 的 target 段。trait 很少（`TreeWalkerPlatform`、`BrowserUrlDetector`、`IncognitoDetector`、`FocusTracker`）；`UiRecorder`、`SafeMonitor` 只是各平台同名同方法，没有 trait。单平台 crate 只有 `screenpipe-overlay-win`（Windows）和 `screenpipe-rfdetr-mlx`（macOS）。

**LOC（`wc -l`，含内联测试）**

| crate | macOS | Windows | Linux | 共享 | 混合 cfg | 平台占比 |
|---|---:|---:|---:|---:|---:|---:|
| screenpipe-screen（26.1k） | 6,143 | 6,030 | 3,840 | 6,816 | 3,310 | 约 61% 平台 / 26% 共享 / 13% 混合 |
| screenpipe-a11y（34.4k） | 11,972 | 11,161 | 3,770 | 7,544 | – | 约 78% 平台 / 22% 共享 |
| screenpipe-capture（4.9k） | – | – | – | 约全部 | 少量 | 基本共享 |

逐文件：
- screen/macOS：screenshot_privacy/macos 2313、monitor/macos 1832、screenshot_privacy/stream 810、browser_utils/macos 543、apple（Vision OCR）475、gpu/metal 170。
- screen/Windows：wgc_capture 2186、monitor/windows 922、screenshot_privacy/windows 814、microsoft（OCR）699、gpu/d3d11 449、strict_windows 382、strict_windows/native 360、ocr_worker 121、browser_utils/windows 97；另有 screenshot_privacy/window_events 313（计入混合）。
- screen/Linux：linux_portal 1514、privacy/linux 424、dbus_tests 394、tesseract 374、linux_wayland 313、browser_utils/linux 311、portal_token 272、monitor/linux 238。
- screen/共享：metrics 1233、core 815、frame_comparison 735、text_regions 734、ocr_cache 581、screenshot_privacy 门面 458、monitor 394、scene 374、snapshot_writer 300 等。混合：capture_screenshot_by_window 2481、gpu/benchmark 516。
- a11y/macOS：platform/macos 3990、tree/macos 3775、点击归因 eval/e2e 2170、macos_lines 555、incognito/macos 467、enhanced_mode_cache 364、clipboard_delivery 304 等。
- a11y/Windows：windows_uia 3364、platform/windows 2889、tree/windows 2328、uia_tests 1103、retained_tree 843（算法与平台无关，但只有 Windows 用）、uia_deadline 466、windows_lines 125、incognito 43。
- a11y/Linux：platform/linux 1837、tree/linux 1587、linux_lines 304、incognito 42。
- a11y/共享：tree/mod 1725、events 1081、url_filter 828、electron_docs 807、config 611、scroll 593、titles 346、budget 342 等。
- overlay-win（约 8.1k）：Windows 专有 window 1807、render 1423、preview 569、snapshot 415；与平台无关、在所有 CI 上测的 layout 1356、notification 607、state 387、transcript 375、actions 369 等。

**结论**：语言统一没有让采集层变成共享代码。共享部分是判定与数据处理（帧比较、OCR 缓存、预算、过滤规则、事件模型、编排），原生 API 层每个平台各写一份。[推] 对 Amai：选 Rust 或 Go 都不会减少 Windows 采集层的工作量，差别在绑定质量与并发/COM 的可控性。

**绑定依赖 [码]**：Windows 是 `windows` 0.58（`Cargo.toml:121`），`uiautomation` crate 只用于 URL 检测；锁文件里同时有 4 个版本的 `windows`（0.54/0.58/0.59/0.62）。macOS 是 cidre（screen 与 a11y 固定在**两个不同的 git rev**：`screenpipe-screen/Cargo.toml:93`、`screenpipe-a11y/Cargo.toml:52`）、自维护的 sck-rs fork（`:90`）、objc2 0.6、xcap 兜底。Linux 是 xcap、xcb、ashpd、pipewire、atspi、zbus、evdev、rusty-tesseract fork。

**`unsafe` 出现次数（grep -cw，含测试）**：Windows 采集/a11y 约 205（windows_uia 67、platform/windows 27、privacy/windows 26、strict native 22、wgc 19、tree 14、d3d11 14、window_events 11、microsoft 4、monitor 1）；macOS 约 100（cidre/objc2 包掉了一部分）；Linux 6。覆盖层窗口另有 64。

## 2. Windows 感知

### 2.1 截屏
- **自写 WGC 会话**（`screen/wgc_capture.rs`），按**显示器** `CreateForMonitor`（:733）+ `CreateFreeThreaded` 帧池（:767），BGRA8，2 个缓冲；硬件 D3D11 失败时用 WARP（:425）；每次初始化检查 `GetDeviceRemovedReason`（:407、:469），设备丢失（驱动更新、GPU 重置）后重建；打开 `ID3D11Multithread` 保护（:437）。[码]
- **按需复制**：FrameArrived 持续取走帧，只有有请求时才 `CopyResource`（:18、:1120），staging 映射延迟到读取时。来源是两次实测：xcap 的持久会话对每一帧做 CPU 转换，恒占一个核的 45–54%（#4840）；改成自写 WGC 后仍对每帧做 GPU 复制，再改按需后 GPU 引擎占用 2.1%→0.97%，复制次数约 1200→39（#5154，2560×1440，500 ms 一次）。[档]
- `SetIsBorderRequired(false)`（:869）、`SetIsCursorCaptureEnabled(false)`（:872）均为"失败不致命"；橙色边框闪烁曾是付费用户投诉（#2562）。`MinUpdateInterval` 先用 `ApiInformation::IsPropertyPresent` 探测（:166）再设置。[码]
- `CreateForWindow` 的 item 缓存（最多 8 个），因为释放后仍可能占住一个 ALPC 端口（:650）。[码]
- **RDP 特例**：`SM_REMOTESESSION`（`screen/monitor/windows.rs:433`）时每次请求临时开会话。持久会话会让远程合成器持续产帧，桌面变卡，而自身 CPU 看不出来；改后平均延迟 170–253 ms → 53–74 ms，DWM GPU 0.83%→0.14%（#5226）。[档]
- 兜底：xcap 逐帧（:420、:445）。ARM64 上特意不开 xcap 的 `wgc` 特性，让兜底走 GDI，否则主路径和兜底都是 WGC，等于没有兜底（`screenpipe-screen/Cargo.toml:102-105`，#6896）。x64 上兜底仍是 WGC。[码]
- **Win10 教训**：2.7.153 把普通截图改到单一持久会话并去掉一次性兜底（#7979），有用户在 Win10 19045 上从此 0 帧、4595 次尝试全部超时，日志只有 `E_NOINTERFACE`（#8012，由机器人关闭，根因未公开确认）。更早 #2691 也是 `E_NOINTERFACE`。
- **DPI**：采集 crate 里没有设置 DPI 感知，只在预览与示例里有（`ov/preview.rs:531`）；依赖宿主进程的 manifest [推]。#7230 的 VM 验证提到 200% 缩放下窗口坐标被虚拟化、与物理像素对不上（出在测试夹具）；同一 PR 修了"显示器换分辨率但数字 ID 不变，运行中的采集循环仍用旧边界"。
- **HDR**：未找到任何处理，帧池固定 BGRA8；HDR 桌面大概率被压缩/截断 [推]。受保护内容：没有像素级检测，`drm_detector.rs:672` 只看前台应用名；受保护窗口在 WGC 下应为黑 [推]。

### 2.2 窗口枚举与排除
- **不能对别人的窗口设 `WDA_EXCLUDEFROMCAPTURE`**；它只用在自己的浮窗上（`ov/window.rs:745,1246`、`app/src/windows_overlay.rs:351-363`）。[码]
- 默认方案 = 整屏采集后把被排除窗口的可见部分**涂黑**（`screen/screenshot_privacy/windows.rs`）：`EnumWindows` 的 z-order 自上而下（:53、:194），跳过不可见/最小化/`DWMWA_CLOAKED`（:204），边界用 `DWMWA_EXTENDED_FRAME_BOUNDS`（:217），`uncovered_region`（:129）减去上层不透明客户区；`WS_EX_LAYERED` / `WS_EX_NOREDIRECTIONBITMAP` 窗口不算不透明（:98）；Progman/WorkerW（:273）与任务栏缩略图（:278）单独处理。[码]
- 非流式路径在采集**前后**各取一次遮罩快照，不一致就扣下该帧（:539-555）；超时 5 s / 20 s（:573-575）。流式路径由 `SetWinEventHook` 监听（`window_events.rs:267-282`：前台、最小化、CREATE..LOCATIONCHANGE、NAMECHANGE、CLOAKED/UNCLOAKED）触发重算，在 GPU 上用 D3D11 计算着色器画黑（`gpu/d3d11.rs:28,58,65`，运行时编译 HLSL），失败退 CPU。[码]
- **严格模式**（`strict_windows*.rs`）：只对允许的窗口逐个 `CreateForWindow` 采集再按 z-order 合成，处理预乘 alpha 与 layered 的 alpha/color key，单窗 2 s，浏览器须先从 UIA `RootWebArea` 读到已提交 URL。用户显式"包含"的窗口带 `WS_EX_NOREDIRECTIONBITMAP`（Chromium）时也走这条（`windows.rs:400-412`，#8274）。[码]
- **方案演变值得注意**：先是逐窗合成（每帧中位 464 ms，1024×768 VM，fail-closed，见 `docs/pr-assets/selective-window-redaction/windows/README.md`）→ 整屏流 + 逐像素比对隔离窗口（#7979，p50 8 ms；比对引出黑块，#8052）→ 现在的几何涂黑。逐窗合成明显更慢，但这几个数字来自不同夹具，不能直接算倍数。该文档早于当前实现，不能拿它的数字描述 HEAD。
- 早期 `--ignored-windows` 只过滤元数据、不处理像素；RDP 抢焦点时 38% 的帧像素与标签不符（#4508）。
- **默认是 fail-open**：AGENTS.md:73-79 规定只遮挡"已确认"的匹配，不得因无法确认而丢帧。这与 Amai 的 fail-closed 约束相反。只有 macOS 存储层（`engine/capture_exclusions.rs:17,37`）和严格模式是 fail-closed。

### 2.3 OCR（`screen/microsoft.rs`、`ocr_worker.rs`）
- `Windows.Media.Ocr`，**独立 OS 线程** + `RoInitialize(MTA)`（:26、:256），队列 1（`ocr_worker.rs:25`）；起因是共享线程池里的线程可能已是 STA，返回 `RPC_E_CHANGED_MODE` 而整帧无 OCR（#7420）。[码]
- 一个引擎只认一种语言：按请求语言顺序取**第一个可用的**（:330-350），否则用户配置语言，再否则任一已安装识别器，最后报错提示安装语言包（:304、:355）。中英混排只能靠中文识别器顺带认英文 [推]。
- **没有置信度**，写死 `"1.0"`（:178）。
- 行结构被丢弃：把所有词用一个空格拼起来（:155-185）；中文会在词/字之间出现空格 [推]。Amai 应按行输出，CJK 之间不加空格。
- `MaxImageDimension` 只在测试里用到（:577），生产代码不检查；超大图会直接报错 [推]。
- 延迟：机群平均 136.8 ms（Windows）对 290.7 ms（macOS）（#6305）。[档]

### 2.4 UI Automation（最大的痛点）
- 直接用 COM（`windows` crate），自己实现 4 个事件回调接口（`a11y/platform/windows_uia.rs:304,331,350,1492` 的 `#[implement]`）。[码]
- 缓存请求只用 `TreeScope_Element`（:629）；`TreeScope_Subtree` 只剩事件注册（:764-798）。子树缓存会在目标进程的 UI 线程里同步展开整棵树，预算管不到。实测（Edge，2,500 个控件）：目标应用消息泵 p95 114 ms → 3.9 ms，单次调用均值 201 ms → 7.4 ms（#7073）。[档]
- 现行方案 = **保留的增量树**（按 RuntimeId，`retained_tree.rs`）+ 属性/结构/文本/布局事件，队列 4096（:217），300 s 强制重同步（:218），每片 ≤12 ms（`tree/windows.rs:530`）。大页面稳态遍历 p95 1,371 → 32 ms，但首次发现完整树要 70–72 s，且单次调用仍可超出时间片（#7227）。[档]
- 单提供者响应上限 500 ms（`tree/windows.rs:87`）；超时后该应用冷却 30 s 起指数增长到 300 s（`windows_uia_deadline.rs:21-22`），改走 OCR。之前是"超时一次就禁用到重启"，导致应用短暂卡顿后整段无记录（#8206 → #8228）。
- UIA 调用**无法在进程内安全取消**，所以限制最多 2 个活着的遍历线程（`capture/tree_walker_worker.rs:24-27`）。[码]
- 线程模型：事件线程 STA + 消息泵（:1540、:1806）；遍历线程 MTA，遇到 `RPC_E_CHANGED_MODE` 容忍（`tree/windows.rs:86,240-244`）。处理不当的后果：272 个线程、15 GB 内存（#3358）。
- **会弄坏别的应用**：Outlook Classic 打开"已发送"时崩溃，现整个跳过树遍历（`FRAGILE_UIA_TREE_PROVIDERS`，:1900，#4511）；Outlook 收件人自动补全被自动选中（#3121；去掉 Value 属性的 #3150、#3213 已关闭，HEAD 仍缓存 Value（:610），未见合入）；Excel 筛选菜单卡顿（#5474、#5559）。
- URL：Chromium 取 `RootWebArea` 文档的值（:229），Firefox 取顶层 Document。没有看到专门"打开 Chromium 无障碍"的代码，靠 UIA 客户端存在触发 [推]。
- 无痕检测：Windows/Linux **只有本地化标题匹配**（`a11y/incognito/{windows,linux}.rs`），没有 API；macOS 另有可选 AppleScript。

### 2.5 输入、焦点、剪贴板、锁屏
- `WH_KEYBOARD_LL` + `WH_MOUSE_LL`（`a11y/platform/windows.rs:617,625`），回调只取快照入队（上限 4096，:381），因为全系统输入都在等它；看门狗用 `GetLastInputInfo` 对比（:639-727），因为系统会**无提示地移除**超时的钩子。不需要权限（:174）。没用 Raw Input。[码]
- 键码到字符是写死的美式布局表（`vk_to_char`，:1575），没有 `ToUnicodeEx` / IME 处理；非美式键盘与中日韩输入得不到真实文字（另见 #3369）。Amai 不记录按键内容，用 `GetLastInputInfo` 判断"是否有输入"即可，可完全不装钩子。[推]
- 焦点：`EVENT_SYSTEM_FOREGROUND` + 250 ms 定时查标题（:1957-1968），因为切标签页不触发前台事件。坑：Win11 24H2 的 TSF/IME 窗口短暂抢焦点（:2121-2127）；UWP 真实进程藏在 `ApplicationFrameHost.exe` 后面（:2163-2181）；WebView2 进程归一（:2228）。
- 锁屏：每 5 s 轮询 `OpenInputDesktop`（`engine/sleep_monitor.rs:732-791`）；睡眠用 `PowerRegisterSuspendResumeNotification`（:750）加时钟跳变兜底。没有用 WTS 会话通知。

## 3. Linux
- 截屏后端三选一（`screen/monitor/linux.rs:230`）：wlroots 系（Sway、Hyprland、niri 等）调用外部 `grim` 进程（`linux_wayland.rs:80,157`）；GNOME/KDE 等走 ScreenCast portal + PipeWire，恢复令牌落盘（`linux_portal.rs`、`linux_portal_token.rs`）；X11 用 xcap。
- 窗口排除**只支持 X11**（XComposite 逐窗合成）；Wayland 直接报错拒绝，不退回整屏（`screenshot_privacy/linux.rs:25-31`）。
- OCR 是外部 `tesseract` 进程（每帧起进程，`tesseract.rs:146-210`），AppImage 只带英文数据。
- 无障碍用 AT-SPI2（zbus 直连，逐属性 D-Bus 调用），主动设置 `org.a11y.Status.IsEnabled` 并注册事件以触发 Chromium 建树（`a11y/tree/linux.rs:1100-1130`）。
- 前台窗口：Hyprland/Sway IPC，否则 `xdotool` 子进程，200 ms 轮询（`a11y/platform/linux.rs:921-1000`）；GNOME/KDE Wayland 没有通用办法，`focus_tracker/linux.rs` 直接返回 Unknown（所有显示器都当活动）。
- 输入：读 `/dev/input/event*`，用户须加入 `input` 组（文件头说明），等于能读全部键盘输入。
- [推] Linux 不是"再做一个平台"，而是 X11 / GNOME-KDE Wayland / wlroots 三套。

## 4. 从 Rust 调 macOS
- **autorelease 泄漏是反复出现的问题**：在长寿命线程池里调用 SCK/AX/Vision 必须每次包 autorelease pool（`monitor/macos.rs:359`、`tree/macos.rs:752`）；仓库里留着两个泄漏复现测试（`monitor/macos.rs:1716`、`apple.rs:377`），后者注明 Vision 的 CF 分配不会被 pool 回收，周级会涨到 GB。#7958：2.7.145 在 macOS 27 上约 6 小时堆涨到 27 GB（机器人关闭，没有看到修复说明）。
- 线程要求：SCK 对象须留在创建它的线程及其 pool 内（`screenshot_privacy/macos.rs:513`）；`NSPasteboard` 只能在主线程读，否则段错误（`a11y/platform/macos.rs:2727-2745`）。
- 每次截图新开 SCK 流会让 ControlCenter / opendirectoryd 高 CPU（#7955，仍开放）。Electron 应用上设 `AXEnhancedUserInterface` 加整树遍历造成按键卡顿（#3789）。`AXIsProcessTrusted` 有进程内缓存（#5365）。
- 系统升级引起的绑定问题：macOS 26 方法签名变化使 objc2 严格校验在 tao 回调里 panic（`app/Cargo.toml:225-229`）；`libc` 固定版本以避开 macOS 27 结构体大小变化（:115-118）；`muda` 用自维护 fork 修托盘菜单悬空指针（:402-408）。
- **仍有约 1.65 万行生产 Swift**：浮窗 `shortcut_reminder.swift` 4546、`notification_panel.swift` 2063、`livetext_bridge.swift` 899（VisionKit）、`timeline/*.swift` 8,933、`UILocalization.swift` 81；由 build.rs 编成静态库，走 C ABI。时间线是**从 WKWebView 搬回 SwiftUI** 的，理由是上千 DOM 节点同时解码视频、且 WKWebView 吞掉滚动/捏合（`docs/NATIVE_TIMELINE.md`）。
- 对 Amai：现有 Swift 采集不值得改写成 Rust；改写要重新承担上面这些问题。[推]

## 5. 脱敏
- 窗口遮罩在编码/落盘之前完成（macOS Metal、Windows D3D11、CPU `scene.rs`）。
- 文字与图像 PII 是**落盘后**的后台流程（`crates/screenpipe-redact/src/image/worker.rs` 1204 行等），模型执行提供者 CoreML/MLX（macOS）、DirectML（Windows）、CPU（`screenpipe-redact/Cargo.toml:114-126`）。Amai 是入库前脱敏，不能照搬顺序。
- URL 规则 `a11y/url_filter.rs` 共享，URL 来源各平台不同。

## 6. 前后端通信与进程
- 引擎 crate 直接**嵌在 Tauri 进程内**，没有引擎 sidecar（Windows 的 `externalBin` 只有 bun，`app/tauri.windows.conf.json:13`）。UI 与采集之间没有崩溃隔离。WebView2 的浏览器进程退出后 UI 永久卡死而采集继续（#3652）。
- **两套通道并存**：Tauri IPC（227 个生成的命令、614 处调用、182 个文件，另 43 处裸 `invoke`）和 `localhost:3030` 的 HTTP/WS（283 处 `localFetch`）。类型由 `tauri-specta` 生成并有漂移检查；HTTP 一侧没有看到同等的生成类型。
- 本机鉴权（`engine/server.rs:337-372, 1663-1740`）：CORS 只放行 localhost/tauri.localhost；开启后要求 Bearer / cookie / `?token=`，少数路径豁免。
- WebView 访问 localhost 的失败案例：企业 DLP 拦截 WebView2 到 `localhost:3030`，`curl` 正常而 UI 卡在引导页（#4850）。走 IPC 转发可避开。[推]

## 7. 桌面外壳

| 项 | macOS | Windows | Tauri 够用吗 |
|---|---|---|---|
| 托盘 | Tauri + muda fork | Tauri | 需打补丁；`tray.rs` 2968 行 |
| 浮窗 | NSPanel（tauri-nspanel）+ SwiftUI | Win32 分层窗口 + Direct2D/DirectWrite 自绘（`ov/`） | **不够**，两边都原生 |
| 全局快捷键 | 插件 | 插件 | 够；回调内再注册会死锁（`commands.rs:1846`） |
| 自启动 | 插件 | 插件 + 企业版变体 | 基本够 |
| 更新 | 自写退出时安装（运行中替换 bundle 会破坏 TCC 归属） | NSIS + 自写机器级更新服务 + 改名被锁文件（#5468） | 不够 |

- Windows 浮窗从 WebView2 换成原生（#6205）：为一个 160×62 的小条常驻浏览器进程不值；`WS_EX_NOACTIVATE` 对应 `.nonactivatingPanel`；分层窗口逐像素命中测试、RDP 下也正常。WebView 版还有过屏幕上残留白色矩形的问题（#6405）。
- WebView 看护代码：`window/renderer_watchdog.rs`、`window/content_process.rs`、`windows_webview_env.rs`；`headless.rs` 在无界面时销毁全部 WebView 以省内存。

## 8. Windows 问题清单

| 主题 | issue / PR | 处理 |
|---|---|---|
| xcap 持久会话恒占半核 | #4840 | 自写 WGC #4918 → 按需复制 #5154 |
| Windows CPU 约为 macOS 2 倍 | #6305（p50/p90 占整机 1.46/9.93% 对 0.80/2.44%） | 怀疑 UIA，当时没有遥测可证 |
| 无障碍预算形同虚设 | #4845（开 a11y+输入的机群平均 117% 对 72% CPU） | 遍历中截止时间、补上 Outlook 豁免 #4917 |
| 子树缓存卡住前台应用 | #7059、#7073 | 只取单元素 |
| 保留树重启循环，2.8 万次/天 | #7523 | 报告者称 2.7.97 后消失，猜测是 #7420 |
| COM 套间错误导致线程/内存泄漏 | #3358 | 容忍 `RPC_E_CHANGED_MODE`、限制线程数 |
| 内存涨到 12.5 GB 后崩溃 | #7322 | 报告者自行关闭，根因未明 |
| 全系统输入卡顿 | #2778（AutoCAD）、#7569 | 被机器人/维护者以陈旧关闭，根因未定 |
| 录制数小时后桌面与指针卡顿 | **#8202，仍开放** | 无 |
| OCR 套间冲突 | #7420 | 专用线程 |
| 非法指令崩溃 | #3125（无 AVX2）、#7317（AVX-512） | 来自原生推理库的编译选项；Amai 无内置推理，风险小 |
| OpenBLAS 启动即提交 1.9 GB | #8236 | 去掉依赖 |
| SQLite `\\?\` 路径使 WAL 涨到 26 GB | #7850 / #7900 | 改用普通路径。**Hub 若在 Windows 上运行也要注意** |
| 杀毒/EDR | #83（卡巴斯基报木马）、#3870（未签名 CLI 被 Defender/企业 EDR 盯上，补 EV 签名）、#6965（Bitdefender 锁住文件，重试延至 10 s）、#4549（Cortex XDR 直接杀进程，macOS） | 代码签名 + 文件重试 |
| SmartScreen | #2214 | 代码签名 |

搜索 `keylogger`、`HDR`（Windows）没有找到直接对应的 issue；"没搜到"不等于没有问题。

## 9. 资源数字（均为作者自报 [档]）
- WGC 探针（Win11 26100，4 vCPU Hyper-V VM，1024×768，约 3.5 次/秒）：进程约 1.3–2.2% 单核，DWM 静态 13.5–21%（基线 12.7%）；流式读取 p95 约 4 ms，新鲜帧 p95 39–61 ms，临时会话 60.6 ms。没有真实 GPU。来源 `docs/pr-assets/screenshot-frame-rate/windows/README.md`。
- macOS 26.6.2 VM，2 fps：探针 17.3% 单核（含 JPEG），读取 p95 3.1 ms。同目录 README。
- 逐窗隔离方案（旧实现，VM）：Windows 464/527 ms（中位/p95）、macOS 115/122 ms、Linux 39/42 ms。
- 机群遥测见 #6305。README 的"CPU 5–20%、内存 0.5–3 GB"是规划估计，不是测量。
- 没有找到 Windows 真机长时间、只开屏幕+a11y+OCR 的独立测量。

## 10. 对 Amai 的启示

**采用**
1. 自写 WGC：持久会话 + 按需复制，WARP、设备丢失重建，RDP 临时会话，且兜底必须是**不同的 API**（GDI 或桌面复制）。Win10 必须有真机测试。
2. 排除：DWM 边界 + z-order + 涂黑，采集前后比对；无法确认就扣帧（Amai 保持 fail-closed）。逐窗合成只作可选严格模式。Amai 现有"按窗口采集"语义在 Windows 上要先测成本。
3. UIA：只取单元素缓存、小时间片、每应用冷却、限制卡死线程数、Outlook 黑名单、OCR 兜底，并从第一天记录 UIA 耗时。首版可用"前台窗口、有界、按触发"的遍历，不必一开始就做保留树 [推]。
4. OCR 与 UIA 各用专用线程，自己管 COM 套间。
5. 不装键盘钩子，用 `GetLastInputInfo` + `SetWinEventHook`；少一类卡顿与杀软风险 [推]。
6. 判定逻辑与 OS 调用分文件，判定部分在所有平台跑单测（overlay-win 的做法）。
7. 常驻浮窗用原生实现，主窗口用 WebView。

**避免**：xcap 的录制接口；子树缓存；写死 OCR 置信度、丢行结构；IPC 与 HTTP 两套通道并存；把采集嵌进 UI 进程；fail-open 的隐私默认。

**对 Go / Rust 的含义 [推]**
- Windows 感知需要：WinRT（WGC、OCR）、D3D11、实现 COM 回调接口、STA 消息泵、线程亲和、可能还有 HLSL。Screenpipe 用微软维护的 `windows` crate 全部覆盖，证明 Rust 路线可行；它不能证明 Go 不可行，Go 须由 PoC 回答（尤其是 WinRT 激活、实现 COM 回调、`LockOSThread` 下的套间管理）。
- 用 Rust 没有免掉困难：上面的泄漏、卡顿、套间错误都发生在 Rust 代码里，来自 API 语义而不是语言。
- UIA 挂起不可取消，任何语言都一样；独立采集进程（可整体杀掉重启）比线程上限更彻底，而 Node 前后端分离正好提供这个边界。

## 仍未确认
- HEAD 是否已修 #8012 的 Win10 问题；#8202、#7958 的根因。
- HDR、受保护窗口、混合 DPI 的实际画面。
- `Windows.Media.Ocr` 的中英混排质量与空格行为：需 Amai 自己实测。
