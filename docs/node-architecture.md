# 跨平台 Node 的架构

> 状态：开发中（分支 `research/cross-platform-node`）。决策见 [ADR-0029](decisions/0029-cross-platform-node.md)，
> 与现有 Swift 版的对齐情况和开发进度见 [node-parity.md](node-parity.md)，替换的步骤见 [node-migration.md](node-migration.md)。
> 现有 macOS Node（`src/node/macos`）在 `main` 上照常维护，直到这里能完整替代它。

## 1. 组成

一台设备上只有一个 Node 进程（一体形态下另有它管理的 `amai-hub`）。像素不跨进程；网页视图只在窗口打开时存在。

```text
src/node/
├── contract/   amai-contract        契约的 Rust 类型（由提交的描述符集生成）
├── core/       amai-node-core       共享核心：平台无关的全部逻辑，不调用系统 API
├── platform/   amai-node-platform   适配层：macos（objc2）、windows（windows crate）
├── app/        amai-node-app        外壳：Tauri v2，窗口、托盘、快捷键、助手面板、登录启动、升级
├── mcp/        amai-mcp             外部 Agent 以 stdio 启动的只读入口：换成同一个目录里的 `amai-hub mcp`，自己不处理内容
├── probe/      amai-node-probe      开发工具，不随应用分发：合成桌面上的完整 Node、端到端验证、评测的被测程序
├── ui/                              共享界面：React + TypeScript + Vite + Tailwind + shadcn/ui
├── macos/                           现有的 Swift Node（冻结在 main 的节奏上，不在这里改）
└── ios-poc/                         iOS 验证，与这里无关
```

依赖方向：`app`、`mcp`、`probe` → `platform` → `core` → `contract`。`core` 不认识具体平台，也不依赖 Tauri；`ui` 只经契约与 Node 说话。

`amai_node_platform::platform()` 给出这个平台的一组适配器，`core::node::Node` 是唯一的组合根。应用、`probe serve` 与核心的集成测试
用的是同一份装配，差别只在交进去的适配器：真的系统、合成的桌面、假的系统。

## 2. 数据的三段

| 段 | 模块 | 性质 |
|---|---|---|
| 采集 | `core::capture` | **未脱敏**。只在内存里，画面另在短期的原始缓冲里。类型不实现 `Serialize`，`Debug` 只给数量 |
| 封装 | `core::sealed` | 已脱敏、做过 L4 判定、图像已永久遮挡。可以落盘、可以离开进程 |
| 契约 | `amai_contract::hub` | 上传用的线格式 |

采集 → 封装只有 `core::seal` 一个入口；图像只能经 `EncodedImage::already_redacted` 进入第二段。

## 3. 核心的模块

| 模块 | 职责 | Swift 版的对应 |
|---|---|---|
| `capture` `sealed` `geometry` `image` | 数据类型 | AmaiCore |
| `platform` | 适配接口（注入） | 散在 AmaiPerception |
| `rules` | 凭据脱敏、L4 规则。规格是三种实现（Go、Swift、Rust）共用的一致性向量：`src/proto/conformance/textrules/`；配对的证明在 `src/proto/conformance/pairing/`，上传的线格式在 `src/hub/testdata/spec`。识别出的文字另外认出读错的凭据，以及同一个窗口的控件树里有完整一份、画面上只露出一截的凭据（`rules::redact_recognized`，只在设备上做，不在共用的规格里；效果见 [benchmark.md](benchmark.md) §7.13） | AmaiCore 的规则、AmaiSealing；后一项 Swift 没有 |
| `seal` | 批次 → 已封装批次；图像遮挡、缩放、编码；助手取屏的出口检查；事后识别 | AmaiSealing、AmaiCore.EgressGate |
| `perception` | 触发与调度、采集档位、窗口清单与排除、变化检测、裁剪、控件树预算、提取队列、原始缓冲、实时上下文；`coordinator` 管开始、暂停与停止 | AmaiPerception |
| `outbox` | 发件箱（SQLite）、上传、缺口与墓碑、换下来的发件箱 | AmaiHubIngest |
| `hub` | 端点与指纹固定、登录、配对、连接监视、本机 Hub 的监管、就绪之后的同步、MCP 令牌 | AmaiHubClient、AmaiHubSupervisor、AmaiHubReadPath |
| `config` `preferences` `instance` | 配置文件、设备偏好；各个变体的目录与标识 | ConfigStore、UserDefaults、AmaiInstance |
| `agent` | 与 Amai Agent 的连接（ADR-0030）：常驻的 WebSocket、对话、配对、装在这台设备上的那一份、执行层的登录 | AmaiAgentClient、Amai/Agent |
| `control` | 设备操控的设备一侧（§3.9）：本机的开关、到 Hub 的 `Attach`、执行时的规则；读屏的出口检查与助手的是同一个 | AmaiDeviceControl、HubDeviceControl |
| `export` `update` | 导出成文件；查有没有新版本（安装由外壳做） | HubMarkdownExport、UpdateChecker |
| `node` | 组合根：启停、暂停、删除的顺序，状态与问题列表；助手（面板、对话、用哪一个 Agent、它的个人记忆授权）与等用户批准的操作 | AppModel、AgentModel、AgentAccessModel、ChatViewModel |
| `service` | `amai.node.v1` 的实现、到 Hub 的转发、图像；一个进程内的 `tower::Service` | AppModel、HubEnvironments |

### 3.1 约定

- **适配层只取数据，不做决定**；读不到就报错，不返回看上去正常的空结果（`platform.rs` 的约定）。
- **fail-closed**：判断不了是不是该排除、有没有密码框、脱敏成没成功时，一律按"不保存"处理。不变式清单见审计 §F，每一条都要有测试。
- 坐标：全局坐标以主显示器左上角为原点、y 向下（macOS 是点，Windows 是物理像素）；块与控件的坐标是相对所在面的 `UnitRect`。
- `app_id`：macOS 是 bundle id；Windows 是可执行文件名（小写比较，如 `chrome.exe`），打包应用是 AUMID。比较一律不分大小写。
- 队列、缓存、缓冲都有上限；阻塞的系统调用按用途排成几条通道（`core::blocking`），每条同时只执行一个，带总时限，迟到的结果丢弃。
- `std::sync` 的锁不跨 `await`；需要串行的状态放在一个任务里，用消息驱动，不用大锁。
- 日志（`tracing`）与错误只有类别、数量、耗时。窗口标题、文字、路径里的用户内容、令牌、密钥一律不写。
- 注释用中文，解释原因；标识符与提交信息用英文。不写对"旧代码""这次改动"的描述。
- `core` 禁止 `unsafe`；`platform` 里的 `unsafe` 逐处说明成立的条件。

### 3.2 线程

采集协调、提取、封装、上传各是一个 tokio 任务，之间用有界通道。识别文字、读控件树、编解码在 `spawn_blocking` 或专用线程上（Windows 的 UIA 与 COM 对象固定在自己的 MTA 线程）。界面线程只归外壳。

macOS 的系统通知要由主线程的 run loop 送达：应用里就是 Tauri 的主循环，没有界面的程序要用 `macos::main_loop::block_on`。收不到这些通知时，锁屏、睡眠的判断是"不知道"，按不许采集处理。

### 3.3 停止

`Node::stop` 有固定的次序：先停采集（已经截到的在至多 2 秒内交给下游），再停上传，最后请自己监管的 Hub 退出；整个收尾由外壳限时。没有做完的由下次启动接着做：没有上传的在发件箱里，没有识别的在原始缓冲里，没有删完的时间段在发件箱的待办里。

### 3.4 到 Hub 的连接

本机的 Hub 由 `hub::supervisor` 看着进程，另一台设备上的由 `hub::monitor` 每 30 秒确认一次。连着的时候，任何一次调用没有得到结论、或 Hub 不再接受这台设备，监视者都马上重看：上传先发现断了，界面不必等到下一次确认。换了一次进程、重新连上一次，都要重新做一遍"就绪之后的同步"（`hub::ready_sync`）。

握手里带着 Hub 的 L4 规则版本。它比本机的旧时，Hub 复检不了这台设备的记录：记录留在发件箱里（删除照常送达），界面写明要更新那台设备上的 Amai，更新之后自动补传。所以总是**先升级 Hub，再升级 Node**。

### 3.5 浏览器的无痕窗口

系统给出的窗口标题不可靠：Chrome 在三种界面语言下都不在那里注明，只写在窗口的辅助功能名字里（Edge 与 Firefox 两处都写）。所以对名单里的浏览器，每个窗口第一次出现时都要问一次它自己的名字：
认出来的一直算无痕，直到窗口消失；还没有问到的先排除，至多 60 秒。再往后多半是这个应用答不了，只看系统给出的标题，否则这个浏览器就再也不会被记录。macOS 没有授予辅助功能权限时问不了，也只看系统的标题，这时与 Swift 版相同。

菜单、地址栏的建议、全屏时的工具栏是另外的窗口，没有标题，单独看认不出来。它们紧挨在所属窗口的前面，所以在清单里往后找同一个进程第一个有标题的普通窗口：那一个按标题排除了（无痕，或者命中用户的标题规则），它们也一起排除。

### 3.6 Windows 上读控件树的代价

浏览器与 Electron 的网页控件树平时不存在，第一次被问到时才建立，之后一直维护到窗口关闭。因此只读到过前台的应用，并且对 Chromium 从不问文字模式（TextPattern），那会让它维护更多的东西。
在台式机（i9-14900KF）上量到：

| 应用 | 首次读取 | 之后每次 |
|---|---|---|
| Chrome / Edge | 128 / 158 ms | 49–71 / 54–61 ms |
| Electron（VS Code 一类） | 75 ms | 20–27 ms |
| Firefox | 172–252 ms | 38–91 ms |
| WPF、WinForms | 230–267 ms | 相同 |
| 经典记事本 / 资源管理器 | 13–16 / 56 ms | 相同 |

对目标应用：一个 5,100 个元素的网页多占 30–40 MB，最长的一帧由 20 变成 89 ms，大量改动网页时它自己的 CPU 约为原来的 3 倍。卡住的窗口约 0.2 秒后放弃。
无痕窗口的名字不走这条路：经 MSAA 只问窗口本身，1–11 ms，不需要它到过前台，也不会建立网页的控件树。

### 3.7 macOS 上的识别模型与大块内存

- **识别失灵之后自己恢复**：系统把 Vision 编译好的模型放在 `~/Library/Caches` 里应用自己的目录下。运行中那里被清空（清理工具，或系统腾出磁盘空间）之后，
  这个进程的每一次识别都失败，直到重新启动。`VisionTextRecognizer` 遇到失败时换一份没有用过的配置请求一次，系统会重新编译（约 12–17 秒），原来的配置随之恢复；
  期间的窗口照常走"识别没有回应"的那条路，留给事后识别。两次之间至少隔一分钟，没有用时逐次加倍。真机测试 `mac_vision_reload` 真的把模型删掉再识别。
- **大块内存用完就还**：1 MB 以上的内存直接向系统映射（`LargeBlocks`，主程序设为全局分配器）。系统的 malloc 会留着释放掉的大块，
  而解码、裁剪、缩小出来的画面大小各不相同，留下的很少能再用上。评测里采集时平均少占 35 MB、峰值少 24 MB，代价是 CPU 时间多约 8%（[benchmark.md](benchmark.md) §7.13）。
  Windows 的堆本来就把这么大的内存直接还给系统，不需要这一层。

### 3.8 助手

助手由 Amai Agent 执行（[ADR-0030](decisions/0030-assistant-runs-on-amai-agent.md)），它是另一个程序：装在这台设备上时由系统的后台服务运行，不是应用的子进程；在另一台机器上时经 TLS 与配对连接。Node 直接连它，不经过 Hub。对话、正在执行的一轮都属于 Agent，断线、收起面板、退出应用都不影响它们。

- **随问题带上什么在 Node 里决定**：实时上下文与截图经过与封装同样的规则（凭据、L4、排除名单），界面只说要不要带上屏幕，拿不到内容，也跳不过检查。
- **两种批准在同一处合并**：Agent 要在它那台机器上做的事，与经 Hub 对某台设备的操作（ADR-0031）。前者也可能发生在另一台设备上（ADR-0033），所以它自己带着设备的名字。没有答复、没有送到、显示不了全部内容时都按拒绝处理。
- **Agent 读取记忆走 Hub**，与别的外部 Agent 一样按授权（`external:mcp:amai-agent`）；Node 只告诉它怎样连过去。
- Amai Agent 目前不能在 Windows 上运行：Windows 的 Node 只能连接别的机器上的，`AgentState.platform_supported` 为假时界面不提供安装。

### 3.9 设备操控的设备一侧

授权在 Hub，批准在 Hub 或 Agent（[ADR-0031](decisions/0031-device-control.md)、[ADR-0033](decisions/0033-device-permission-level.md)）。用户在这台设备上打开开关（偏好 `amai.deviceControl`，缺省关）之后，`control::link` 才连接 Hub，
收到操作就执行并交回结果；连接断开时中止还在执行的，不重做，也不重交。`probe` 与应用的自检用 `control::inert()`：画面是合成的，不能引来真的点击。

规则都在 `core::control`，适配层（`platform::ControlSources` 的四个接口）只负责做。点击、滚动与输入之前依次核对，任何一条不满足或判断不了都拒绝：

1. 没有锁屏，没有系统的授权提示，没有密码框在等输入，用户没有按着修饰键；
2. 画面和 Agent 看到的那张截图还一样，目标不是被排除的或受保护的应用，要输入文字时也不是能运行命令的；
3. Amai 自己的窗口让鼠标穿过（`Shell::set_mouse_transparent`），做不到就不点；
4. 发出之前由适配层再问一次系统那一点上是谁的窗口。属于本进程或查不到时不点（`InputError::OwnWindow`）：批准的按钮就在自己的窗口里，不能只靠上一条。

| | macOS | Windows |
|---|---|---|
| 落点的窗口 | `NSWindow.windowNumberAtPoint` | `WindowFromPoint`，连同最外层的与它的主人（网页视图属于另一个进程） |
| 权限更高的窗口 | 没有这个问题 | 系统不出声地丢掉合成的输入，所以先比较完整性级别，拒绝 |
| 文字 | 键盘事件带着字符，输入法换成英文、之后换回 | `KEYEVENTF_UNICODE`，输入法关掉、之后恢复 |
| 命令 | `zsh`，自己的进程组 | Windows PowerShell 5.1，不带配置脚本；作业对象保证整个进程树一起结束 |
| 应用 | 系统认可的几个文件夹，加上正在运行的 | 开始菜单，加上正在运行的 |
| 不打开的文件 | 系统的类型（UTType）加补充的名单 | `AssocIsDangerous` 加名单（`PATHEXT`、Outlook 拦截的类型等）；网络路径也不打开 |

已知限制：Windows 上命令经由系统服务启动的程序（商店应用、计划任务）不在作业里，中止命令时不会结束；后台进程打开的应用不一定能来到最前面。

## 4. 界面与 Node

### 4.1 传输

界面用 Connect-ES 的客户端，编码一律二进制。`fetch` 换成自己的实现：

| 环境 | 实现 |
|---|---|
| 应用内 | `invoke("node_call", 请求体)`，路径与请求头放在 invoke 的头里。单次调用返回一帧 `[u32 头长][JSON 头：状态、响应头][响应体]`；流式调用（`application/connect+proto`）经 `Channel` 逐块返回。取消用 `invoke("node_cancel", {id})`。窗口关闭、重新加载或页面进程崩溃时只取消流式调用：已经发出的写入照常做完 |
| 开发与端到端测试 | `amai-node-probe serve` 在回环地址上的 HTTP 服务（要令牌、核对 Origin）。**不编译进应用** |
| 只看界面 | 浏览器里的模拟数据（`createRouterTransport`），全部是合成的内容 |

三者对页面是同一个 `Transport`，页面代码不区分环境。

### 4.2 转发

`core::service` 是进程内的 `tower::Service`，按路径分三类：

1. `/amai.node.v1.*`：本机实现。
2. `/amai.v1.*` 白名单里的方法：加上令牌与协议版本后转发给 Hub。请求与响应不解码。单次调用的时限由界面给出（`connect-timeout-ms`），没有给出时 30 秒。
3. 白名单里要本机先做一部分的：`ObservationService/EraseRange`（先删原始缓冲与发件箱）、`PrivacyService/SetGrant` 与 `RemoveGrant`（MCP 令牌文件）、`StatusService/WatchChanges`（到 Hub 只保持一条流，分发给各个窗口与 Node 自己）。界面照常调用，绕不开本机的那部分。

契约里的每个方法都在 `core::service::routes` 里归类，漏了的一律拒绝，测试也会失败。

其余路径一律拒绝：上报、登录、配对的设备一侧、`DeviceControlService` 里设备一侧的两个方法（`Attach`、`Complete`），以及 Hub 上已经停用的 `AssistantService/Ask` 与 `PrepareTurn`。

每个窗口能调用的方法另有名单（`app/src/bridge.rs` 的 `Page::may_call`）。助手面板的那一页要显示 Agent 给出的文字，所以能做的最少：对话、批准、重试与重新启用，不能改授权、设备操控的开关与 Agent 的设置。

Hub 对每台设备限制同时进行的请求数，转发在 Node 里排队：流式调用与界面的读写优先，图像靠后。

图像走单独的通路：地址是 `/<感知数据标识>?max_height=<像素>`，应用内挂在自定义协议 `amai-image` 上，开发时挂在回环服务的 `/images` 下。WebView2 不能显示 HEIC，在 Windows 上由 Hub 转成 JPEG 返回。

助手对话里的图片走同一条路，由 Node 向 Amai Agent 要：`agent/<对话>?file=<文件>` 是用户发送的，`agent/<对话>?path=<路径>` 是回答里写出的。反方向，用户要发送的文件由页面按 1 MiB 一段经 `PrepareFile` 交给 Node，留在内存里，随接着的一个问题上传给 Agent。

### 4.3 不进入页面的内容

访问令牌、设备私钥、MCP 令牌的取值、已存的 API Key、未经检查的屏幕内容、原始缓冲的路径。页面自己写到磁盘上的只有四项界面状态（localStorage）：上次的设置页、打开着的对话的编号、引导的进度、检查器的宽度。页面只加载随应用打包的资源（CSP 禁止外部来源），链接一律交给系统浏览器。

### 4.4 文字

译文的唯一来源仍是 `src/node/macos/Resources/Localizable.xcstrings`（共存期间）。脚本导出每种语言一份 JSON 给网页，另导出一份给外壳（菜单、系统通知、权限说明）。契约里只有状态与取值，没有写好的句子。

日期、时刻与数字用界面的语言，按系统的地区与 12/24 小时制写：Node 读出系统的设置，拼成一个 BCP 47 标签（`Preferences.format_locale`，例如 `en-GB-u-ca-gregory-hc-h23`），页面交给 `Intl`。

## 5. 外壳

两个平台都用 Tauri v2。系统交互按平台原生实现：

| | macOS | Windows |
|---|---|---|
| 常驻 | 菜单栏图标，无 Dock 图标 | 托盘图标 |
| 助手面板 | 非激活的 `NSPanel`，不打断之前的应用 | 置顶的窗口，打开时成为前台（否则收不到按键），收起时还给原来的应用 |
| 等用户批准时 | 面板自己出现，不拿键盘 | 同左（`SWP_NOACTIVATE`） |
| Agent 操作这台设备时 | 键盘先还给用户的应用；点击穿过自己的窗口（`ignoresMouseEvents`），截图里也没有它们 | 同左（`WS_EX_TRANSPARENT`） |
| 权限 | 屏幕录制、辅助功能 | 不需要 |
| 登录启动 | `SMAppService` | 当前用户的 `Run` 项；用户在系统设置里关掉的，以系统的为准 |
| 凭据 | 钥匙串 | Credential Manager |
| 到本机 Hub 的通道 | 数据目录里的 Unix socket | 命名管道，连接后核对对方属于同一个用户 |
| 安装与升级 | Homebrew cask，沿用现有的升级流程 | 按用户安装的安装包；应用内下载，用编译进来的公钥核对后安装 |

助手面板的网页可以随时销毁：对话的状态在核心里，收起几分钟后页面就不在了，再打开时从头取一次。因为要批准而自己出现的面板不拿键盘、不读用户的焦点，全部答复之后自己收起；有批准在等时，失去键盘也不收起。

暂停、退出与意外情况的次序：

- **暂停与继续都先存下这个选择，再照做。** 暂停时没存下也照样停下采集，外壳说明下次打开会恢复记录；继续记录没存下时不开始，并说明原因。停下要等正在进行的那一次采集，界面在那之前就显示已暂停：先存，用户这时关掉窗口或退出也不会丢。
- **菜单里的操作失败时弹出说明**（`app/src/dialogs.rs` 的 `report`，不等用户关掉）。窗口与面板建不出来时同样如此。
- **重新打开引导只是显示窗口**，不改变是否在记录，也不影响菜单与快捷键。
- **收尾只做一次，至多 30 秒。** Windows 上退出、注销与关机都走同一段；已经收尾的立即返回。
- **接管旧数据的进程随应用一起结束**（`kill_on_drop`）；接管在任何一点被中断都安全，下次打开时重新开始。
- **升级记录在收尾之前写下**，收尾途中被结束时，下次打开仍知道有一次没有完成的升级。

macOS 版沿用现有的包标识符、数据目录、钥匙串条目与偏好键（`AmaiInstance`），在原来的位置直接接管 Swift 版的数据；开发与测试用自己的标识与目录。

## 6. 测试

| 层 | 内容 | 位置 |
|---|---|---|
| 向量 | 脱敏、L4、配对证明、规范化：与 Swift、Go 读同一份文件 | `core/tests` |
| 单元 | 假的平台与假的时钟；AmaiPerceptionTests 等逐条移植 | 各模块 |
| 集成 | 真实的 `amai-hub`（隔离的数据目录）：上传、重放、重启、换 Hub、吊销、删除；整个 Node 在假的桌面上 | `core/tests`、`core/src/node/tests.rs`、`probe` |
| 界面 | 组件测试（Vitest）；浏览器里的测试（Playwright，Chromium 与 WebKit）用模拟数据 | `ui/src`、`ui/e2e` |
| 助手 | 假的 Agent（`core::agent::testing`）；给出真的 `amai-agent` 与它的模拟执行层时换成真的，不调用模型。打好的应用从头走一遍：`scripts/node/verify-agent.mjs` | `core/tests`、`scripts/node` |
| 端到端 | 真的界面、真的 Node 与真的 Hub，屏幕是合成的 | `ui/e2e-node`，被测的是 `probe serve` |
| 真机 | 只截测试自己创建的合成窗口；Windows 在交互式桌面会话里运行 | `platform/tests`、`platform/examples`、`app/src/demo` |
| 与 Swift 版的对照 | 同一组场景逐步驱动两个版本，同一个 Hub、同一套评分 | `probe bench-node`、`amai-bench`（`docs/benchmark.md` §7.13） |

命令：`scripts/test.sh rust [cargo test 的参数]`、`scripts/test.sh ui`；浏览器里的与端到端的测试见 `src/node/ui/README.md`。

`amai-node-probe serve` 用合成的桌面（四个应用轮流出现在前台，其中一行是假的凭据，被排除的密码管理器一直露着一角），其余都是正式代码：
文字识别、脱敏、编码、发件箱、监管 Hub、到界面的服务。在没有解锁的桌面、没有授权的机器上也能走完整个流程，不会碰到用户屏幕上的内容。
设备操控会移动鼠标、发出按键，单独运行，运行时不要用那台电脑，只操作自己打开的窗口：macOS 是
`cargo run -p amai-node-platform --example mac_control_stage`（`--look` 只查状态，不发出输入），Windows 是
`cargo test -p amai-node-platform --test win_control_desktop -- --ignored --test-threads 1`（在已登录的桌面会话里）。

`amai-node-probe` 加上 `--real secure-input,system`，"密码框有没有焦点"与"锁没锁屏"改问真正的系统，画面仍是合成的：不看用户的屏幕，就能在真机上核对整个 Node 在这两种时候什么都不留下。

## 7. 构建、运行与打包

见 [`src/node/README.md`](../src/node/README.md)。
