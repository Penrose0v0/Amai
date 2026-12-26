# 跨平台 Node 的架构

> 状态：开发中（分支 `research/cross-platform-node`）。决策见 [ADR-0029](decisions/0029-cross-platform-node.md)，
> 与现有 Swift 版的对齐情况和开发进度见 [node-parity.md](node-parity.md)。
> 现有 macOS Node（`src/node/macos`）在 `main` 上照常维护，直到这里能完整替代它。

## 1. 组成

一台设备上只有一个 Node 进程（一体形态下另有它管理的 `amai-hub`）。像素不跨进程；网页视图只在窗口打开时存在。

```text
src/node/
├── contract/   amai-contract        契约的 Rust 类型（由提交的描述符集生成）
├── core/       amai-node-core       共享核心：平台无关的全部逻辑，不调用系统 API
├── platform/   amai-node-platform   适配层：macos（objc2）、windows（windows crate）
├── probe/      amai-node-probe      没有界面的 Node：端到端验证、真机检查、界面开发用的本机服务
├── app/        amai-node-app        外壳：Tauri v2，窗口、托盘、快捷键、助手面板、登录启动、升级
├── ui/                              共享界面：React + TypeScript + Vite + Tailwind + shadcn/ui
├── macos/                           现有的 Swift Node（冻结在 main 的节奏上，不在这里改）
└── ios-poc/                         iOS 验证，与这里无关
```

依赖方向：`app`、`probe` → `platform` → `core` → `contract`。`core` 不认识具体平台，也不依赖 Tauri；`ui` 只经契约与 Node 说话。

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
| `rules` | 凭据脱敏、L4 规则。规格是 `src/hub/internal/textrules/testdata` 与 `src/node/macos/Tests` 里的一致性向量 | AmaiCore 的规则、AmaiSealing |
| `seal` | 批次 → 已封装批次；图像遮挡、缩放、编码；助手取屏的出口检查；事后识别 | AmaiSealing、AmaiCore.EgressGate |
| `perception` | 触发与调度、电源档位、窗口清单与排除、变化检测、裁剪、控件树预算、提取队列、原始缓冲、实时上下文 | AmaiPerception |
| `outbox` | 发件箱（SQLite）、上传、缺口与墓碑、换下来的发件箱 | AmaiHubIngest |
| `hub` | 端点与指纹固定、登录、配对、连接监视、本机 Hub 的监管、就绪之后的同步、令牌、导出 | AmaiHubClient、AmaiHubSupervisor、AmaiHubReadPath |
| `config` `preferences` | 配置文件与设备偏好 | ConfigStore、UserDefaults |
| `node` | 组合根：启停、暂停、删除的顺序，状态与问题列表 | AppModel |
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

## 4. 界面与 Node

### 4.1 传输

界面用 Connect-ES 的客户端，编码一律二进制。`fetch` 换成自己的实现：

| 环境 | 实现 |
|---|---|
| 应用内 | `invoke("node_call", 请求体)`，路径与请求头放在 invoke 的头里。单次调用返回一帧 `[u32 头长][JSON 头：状态、响应头][响应体]`；流式调用（`application/connect+proto`）经 `Channel` 逐块返回。取消用 `invoke("node_cancel", {id})` |
| 开发与端到端测试 | `amai-node-probe serve` 在回环地址上的 HTTP 服务（要令牌、核对 Origin）。**不编译进应用** |
| 只看界面 | 浏览器里的模拟数据（`createRouterTransport`），全部是合成的内容 |

三者对页面是同一个 `Transport`，页面代码不区分环境。

### 4.2 转发

`core::service` 是进程内的 `tower::Service`，按路径分三类：

1. `/amai.node.v1.*`：本机实现。
2. `/amai.v1.*` 白名单里的方法：加上令牌与协议版本后转发给 Hub。请求与响应不解码。
3. 白名单里要本机先做一部分的：`ObservationService/EraseRange`（先删原始缓冲与发件箱）、`PrivacyService/SetGrant` 与 `RemoveGrant`（MCP 令牌文件）、`StatusService/WatchChanges`（到 Hub 只保持一条流，分发给各个窗口与 Node 自己）。界面照常调用，绕不开本机的那部分。

契约里的每个方法都在 `core::service::routes` 里归类，漏了的一律拒绝，测试也会失败。

其余路径一律拒绝：上报、登录、配对的设备一侧、`AssistantService/Ask` 与 `PrepareTurn`（界面必须用 `amai.node.v1.AssistantService`，由 Node 读屏并检查）。

Hub 对每台设备限制同时进行的请求数，转发在 Node 里排队：流式调用与界面的读写优先，图像靠后。

图像走单独的通路：地址是 `/<感知数据标识>?max_height=<像素>`，应用内挂在自定义协议 `amai-image` 上，开发时挂在回环服务的 `/images` 下。WebView2 不能显示 HEIC，在 Windows 上由 Hub 转成 JPEG 返回。

### 4.3 不进入页面的内容

访问令牌、设备私钥、MCP 令牌的取值、已存的 API Key、未经检查的屏幕内容、原始缓冲的路径。页面只加载随应用打包的资源（CSP 禁止外部来源），链接一律交给系统浏览器。

### 4.4 文字

译文的唯一来源仍是 `src/node/macos/Resources/Localizable.xcstrings`（共存期间）。脚本导出每种语言一份 JSON 给网页，另导出一份给外壳（菜单、系统通知、权限说明）。契约里只有状态与取值，没有写好的句子。

## 5. 外壳

两个平台都用 Tauri v2。系统交互按平台原生实现：

| | macOS | Windows |
|---|---|---|
| 常驻 | 菜单栏图标，无 Dock 图标 | 托盘图标 |
| 助手面板 | 非激活的 `NSPanel`，不打断之前的应用 | 不抢前台的置顶窗口，收起时把焦点还回去 |
| 权限 | 屏幕录制、辅助功能 | 不需要 |
| 登录启动 | `SMAppService` | 启动任务或 `Run` 项 |
| 凭据 | 钥匙串 | Credential Manager |
| 安装与升级 | Homebrew cask，沿用现有的升级流程 | 按用户安装的安装包，应用内升级 |

macOS 版沿用现有的包标识符、数据目录、钥匙串条目与偏好键（`AmaiInstance`），在原来的位置直接接管 Swift 版的数据；开发与测试用自己的标识与目录。

## 6. 测试

| 层 | 内容 | 位置 |
|---|---|---|
| 向量 | 脱敏、L4、配对证明、规范化：与 Swift、Go 读同一份文件 | `core/tests` |
| 单元 | 假的平台与假的时钟；AmaiPerceptionTests 等逐条移植 | 各模块 |
| 集成 | 真实的 `amai-hub`（隔离的数据目录）：上传、重放、重启、换 Hub、吊销、删除 | `core/tests`、`probe` |
| 界面 | 组件测试（Vitest）；Playwright（Chromium 与 WebKit）对模拟数据与 `probe serve` | `ui` |
| 真机 | 只截测试自己创建的合成窗口；Windows 在交互式桌面会话里运行 | `probe` |

命令：`scripts/test.sh rust [cargo test 的参数]`、`scripts/test.sh ui`。

## 7. 构建

- Rust 1.90 以上，Go（构建 Hub）、Node 22 以上（构建界面）。macOS 另要 Xcode 命令行工具；Windows 要 MSVC 生成工具。
- 契约变了之后运行 `scripts/generate-node-protos.sh`，提交结果。
