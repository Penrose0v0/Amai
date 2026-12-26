# Amai 跨设备架构重构：代码审计、技术调研与架构设计报告

> **2026-12-21 补记**：本文是 Host–Client 重构的记录，保留当时的名称、路径与状态，不再随实现更新。之后的变化：
> Host / Client 改称 Hub / Node（ADR-0022）；仓库整理为 `src/{hub,node,agent,proto}`（`host/` → `src/hub`，根目录的 Swift 包 → `src/node/macos`，
> `spec/` 拆到 `src/hub/testdata/spec` 与 `src/proto/conformance`），二进制 `amai-host` → `amai-hub`，Swift target `AmaiHost*` → `AmaiHub*`；
> 内置推理（`amai-inference`、MLX，文中 §8 的"本地推理服务"）与 Swift 后端（文中的进程内路径、开关 `hostReadPath`）已删除（ADR-0023、
> [project-structure-plan.md](project-structure-plan.md)）。现状以 [architecture.md](architecture.md) 为准。
> 日常实例 2026-12-19 切换到 `c486d87` 的 Hub 模式，见 [switch-to-host.md](switch-to-host.md)。

> 状态：**阶段 0–5 已在分支 `refactor/host-client` 上完成，等待最终验收**（2026-12-16）。日常实例的正式切换、合并 `main` 与发布在验收之后进行，尚未执行。验收报告见 [audits/2026-12-16-host-client-acceptance.md](audits/2026-12-16-host-client-acceptance.md)。
> 架构方向已由用户确认并记入 ADR-0019、0020、0021；§0 列出已确认的决定与仍待确认的事项，**§0 与正文不一致时以 §0 与 ADR 为准**。§1–§7 是阶段 0 的审计与设计（写于 2026-12-15），实际实现以 §8.3 各阶段的进度段、§8.7、§8.8 为准。
> 审计基于 `main` 分支 `46af608`（v0.3.0 之后的 Benchmark 重构）。本次工作只读：没有修改业务代码、数据库、Benchmark 基线与评价标准，没有构建、运行、提交或部署。
>
> **结论的四种标注**
> - 【已验证】读过对应代码或文档原文，附文件与行号。
> - 【推测】由代码推出，但没有运行验证，或依赖第三方默认行为。
> - 【建议】本报告提出的设计，需要你确认。
> - 【待确认】需要你决定，或需要原型验证后才能定。
>
> **取证方式与可信度**：约 9.5 万行 Swift 源码由五个并行的只读审计分块读完（感知层、主数据库与 Bridge、记忆生成与模型、App / 助手 / MCP、Benchmark 与历史），我抽查了其中对结论影响最大的几条（标 ✔ 的条目）。各分块自己声明没有逐行读完的文件列在附录 B。技术调研的版本号为 2026-12-15 联网查得。

---

## 0. 阶段 0 的结论：已确认的决定与仍待确认的事项

**现状（2026-12-16）**：阶段 0–5 在分支 `refactor/host-client` 上完成，等待最终验收；正式切换（日常实例由 Go Host 持有主数据库）、合并 `main`、发布都在验收之后进行。
代码里的开关 `hostReadPath` 缺省关闭：关闭时应用仍是 v0.3.x 的单进程实现；打开时 App 启动并监管 `amai-host` 与 `amai-inference`，界面、助手、采集、对外 MCP 都经 Host。
各阶段的实际完成情况与验收结果见 §8.3；没有做的事项与需要决定的事项见验收报告与 §10.3。

本节其余部分写于 2026-12-15 阶段 0 结束时。它与后面各章不一致时，以本节与 ADR 为准。

### 0.1 已确认的架构决定

| # | 决定 | 记录 |
|---|---|---|
| 1 | 1 Host + N Clients；Host 用 Go；名称保留为 Host 与 Client | ADR-0019 |
| 2 | Client 负责设备感知、凭据脱敏、L4 的本地规则判定、必要的本地缓冲、界面 | ADR-0019、0020 |
| 3 | 维持现有的 L4 语义。L4 的规则判定在 Client 完成；L4 内容可以上传到可信的自托管 Host，由 Host 复检、存储并执行访问控制（2026-12-15 修订，取代当天早些时候"L4 在 Client 过滤、不上传"的决定） | ADR-0020 |
| 4 | Host 负责 Bridge 的其余职责、摄入、去重、存储、记忆生成、检索、人物、隐私分类、访问控制 | ADR-0019 |
| 5 | Host 是中心权威数据源；暂不支持 Client 离线编辑记忆；不引入 CRDT、消息中间件 | ADR-0019 |
| 6 | 本地模型推理是独立服务，可以与 Host 同机或跨设备部署；尽可能保留现有 MLX 实现的行为 | ADR-0019 |
| 7 | 离线数据必须能补传；晚到的数据必须参与记忆生成；乱序、确认水位、缺口、重试、幂等、墓碑的语义 | ADR-0021 |
| 8 | macOS Client 继续用现有的 Swift 实现；其他平台的技术栈与顺序暂不决定 | ADR-0019 |
| 9 | Monorepo | ADR-0019 |
| 10 | 保留现有的记忆算法、提示词、工具定义、隐私等级体系与核心业务行为，不借重构做算法优化 | ADR-0019 |
| 11 | 未来的 Agent 系统是独立系统，本次重构不考虑它 | ADR-0019 |

### 0.2 作为优先验证对象、尚未成为决定的技术选型

| 选型 | 优先验证对象 | 阶段 0 的实际结果 |
|---|---|---|
| SQLite 驱动 | `modernc.org/sqlite` | **验证通过**（V1、V2）。读写 GRDB 数据库的验证只覆盖了合成数据里有数据的表 |
| 脱敏与 L4 规则的跨语言表达 | 不依赖环视的规则集 | **验证通过**（V3）：41 万条输入零差异 |
| 检索分词 | Go 移植 | **验证通过，有已知例外**（V4）：索引词只在 39 个 Apple 私用区码点上不同 |
| 图像格式 | 保留 HEIC，Host 纯 Go 解码 | **验证通过，样本有限**（V5） |
| Claude 订阅的接法 | HTTP MCP 端点加一次性令牌 | **验证通过**（V6）；并发工具调用没有观察到 |
| 通信协议 | Protobuf + Connect RPC | **已验证并确定**（E19）。Host 用 connect-go；Swift 端用系统框架即可说这套协议（一元调用是 HTTP POST，服务端流是带信封的消息序列）。macOS Client 的传输自己实现一层薄封装：远程用 URLSession，同机用 `NWConnection` |
| 设备认证 | 每设备密钥加指纹固定 | **已验证并确定**（E19）。每设备一把 P-256 密钥，配对时登记公钥，之后对 Host 的一次性 nonce 签名换取短期令牌（CryptoKit 的签名被 Go 正确校验）；Host 是自签证书，Client 按证书指纹固定；不使用客户端证书 |
| 同机传输 | Unix socket | **已验证并确定**（E19）。权限 0600、校验对端用户、加本地令牌；Swift 端经 `NWConnection`，往返约 0.3 ms。约束：路径不能超过 104 字节。Claude Code CLI 的回调例外，用回环 TCP 加一次性令牌 |
| 本地推理服务 | 现有 MLX 运行时加服务接口 | **已验证并确定**（E20）。独立进程 `amai-inference`，接口以现有的 `ChatModel` 契约为准。五次运行里每轮的输入、缓存命中、输出 token 数与输出文字、工具调用都与进程内逐字相同；流式逐个到达；交互式优先与取消行为一致。未测：内存压力卸载、26B 模型、真实调用方接入 |
| 凭据存储 | `zalando/go-keyring` | **部分验证**（V9）：终端进程里读写成功；它经 `/usr/bin/security` 命令行访问钥匙串；登录项方式运行时未验证 |

详细数据与复现方法见 [E18](../eval/experiments/E18-host-client-phase0/README.md) 与 [E19](../eval/experiments/E19-protocol-auth-transport/README.md)。正式契约在仓库根目录的 `proto/amai/v1/`，跨语言的一致性向量在 `spec/`。

**阶段 1–5 的实施结果（2026-12-16）**：上表的选型都按原样实现，没有更换。实施中查出、留待决定的差异：`modernc.org/sqlite` 上同一句检索 SQL 约是 C 的 SQLite 的 1.85 倍，
有索引的 REAL 列里的整数值按 8 字节浮点存（`docs/benchmark.md` §7.6）；HEIC 在硬件编码器建不起会话时退回软件编码，字节不同、遮挡完整（§8.3 阶段 1 的 1.5）。
Swift 一侧改用 swift-protobuf 的生成代码（`proto/README.md`）。凭据存储（V9）在 App 子进程形态下用钥匙串的情形没有验证：演练与测试都用 `AMAI_HOST_SECRETS=file` 或替身。

### 0.3 被否决的选型

| 被否决的 | 原因 | 替代 |
|---|---|---|
| Host 脱敏、未脱敏数据上传 | 未脱敏数据会进入离线缓冲并经过网络 | Client 封装，Host 复检（ADR-0020） |
| L4 内容在 Client 过滤、不上传（ADR-0020 的第一版） | 改变 L4 的语义与现有体验，并且需要在每台设备上另设 L4 的保存处 | 维持现有语义：L4 上传到可信的自托管 Host，由 Host 复检并执行访问控制（ADR-0020 修订） |
| 晚到的数据只入库不参与记忆生成（原 D10 的选项 c） | 你的要求 | 待补做集合加补做运行（ADR-0021） |
| 用回溯正则引擎在 Go 里逐字照搬规则（V3 的方式 A） | 不区分大小写时与 Swift 的大小写折叠不同，含 İ、ſ、K 的输入出现 3,337 处 L4 判定差异 | 标准库正则加前后守卫（方式 B，零差异） |
| gRPC、WebSocket+JSON、Twirp、Cap'n Proto、MQTT 作为协议 | §6.1 | Connect RPC 仍是待验证的优先对象 |
| CRDT、cr-sqlite、ElectricSQL、PowerSync | 不是协同编辑问题；后三者的现状不适用 | 发件流加幂等键加确认水位 |
| Postgres 等外部数据库 | 单用户、单写者，现有 schema 是手写 SQL | SQLite |
| 自建 CA、PAKE、Noise | §6.2 | 指纹固定仍是待验证的优先对象 |
| Host 内嵌推理；`mlx_lm.server` | §6.8 | 独立的本地推理服务 |
| cgo + libheif | 破坏纯 Go 交叉编译，引入 LGPL 动态库 | 纯 Go 解码（已验证） |
| 整体替换；并行重写后一次切换 | §8.1 | 协议先行的渐进迁移 |

### 0.4 尚未解决、会阻塞后续阶段的问题

| # | 问题 | 阻塞 | 说明 |
|---|---|---|---|
| B1–B3 | ~~L4 内容在 Client 上的保留方式；接管时已有的 L4 数据；重检或手动标为 L4 时是否移出 Host~~ | 已解决 | ADR-0020 修订后不再存在：L4 语义与存放方式都与今天相同，由 Host 保存并执行访问控制 |
| B4 | ~~V7：MLX 运行时作为独立服务的验证~~ | 已解决 | E20 通过。遗留三点要在阶段 3 接入时处理：Host 需要从服务读到"最近有交互式请求"以保持后台工作的推迟行为；多个调用方共用一个模型时缓存会互相顶掉（与进程内相同，但更频繁）；服务进程的启动、重启与令牌交接 |
| B5 | ~~V11：macOS Client 与同机 Host 之间的传输~~ | 已解决 | E19；正式实现在 `AmaiHostClient`（§8.7） |
| B6 | ~~全量基线重录的时机~~ | 已完成 | 2026-12-16 03:49–05:05 在暂停日常实例的空闲机器上重录（`docs/audits/2026-12-16-host-client-benchmark/`），旧基线保留 |
| B7 | 备份里保留已删除内容的时长 | 阶段 2 设计备份时 | **已决定（2026-12-16）**：删除后不作废旧备份；恢复时必须重放删除记录；旧备份按保留期限轮换清理（§11.4） |
| B8 | iOS 原型的未提交改动的去留 | 不阻塞 | §13 |

**2026-12-15 的补充决定之后**：B4（V7）已批准使用本机 GPU；B6（基线重录）已批准；通信协议、设备认证、同机传输要用原型实测后确定；Q1、Q2、Q4 要修复。阶段 1–5 作为一次连续的工程推进，各阶段保留验收条件与独立提交，不在阶段之间暂停。

不影响当前阶段、因此没有展开设计的事项：其他平台的 Client、远程访问与配对、补做算法、概览的设备维度、"一天"的时区定义、发件箱的容量数值、助手对话记录是否跨设备。它们在 §10.3 保留为待确认事项。

---

## 1. Executive Summary

**现状。** Amai 是一个单进程的 macOS 应用：感知、脱敏入库、主数据库、记忆生成、助手、界面都在同一个进程里，靠进程内的函数调用、共享对象和同一个 SQLite 文件协作。2026-11 的重构已经把"感知数据的保存不依赖模型"和"SQLite 是唯一真相"做实，层与层之间的数据面也已经是协议注入。但这些协议是进程内的 Swift 协议，不是可以跨进程、跨语言、跨设备的契约。

**能否拆。** 能，而且边界比预想的清楚。存储层的 SQL 是手写的，没有用到 GRDB 特有的能力；Agent 运行时与记忆生成的写入校验是纯逻辑；全文检索的分词在应用层。这三块占 Host 的大部分，可以用 Go 按行为契约重写。真正绑定 macOS 的只有采集、文字识别、辅助功能读取、图像编解码与本地模型。

**最重要的五个发现。**

1. **感知层与记忆层的分界线不是 Host–Client 的分界线。** 批次契约 `CaptureBatch` 里的文字和窗口画面是未脱敏的，现在由下游的 Bridge 脱敏（`Sources/AmaiCore/CaptureBatch.swift:5` ✔）。如果按"感知归 Client、Bridge 之后归 Host"切，未脱敏数据会跨网络，并且会落进 Client 的离线缓冲。Bridge 必须拆成两半：脱敏封装留在设备上，去重与入库去 Host。
2. **已经存在一个"共享数据库"式的跨进程耦合。** 对外的 `amai-mcp` 是独立进程，它直接打开主数据库文件读写，在自己的进程里调用云端模型做隐私分类并写回，客户端身份由启动参数自报（`Sources/AmaiMCP/AmaiMCPServer.swift:328-345` ✔）。访问主体是调用方传入的枚举值，存储层信任它。Host 化之后，主体必须由鉴权得出。
3. **数据模型没有设备的概念。** 没有任何设备或来源标识列；记忆生成的游标是全局单值；入库水位直接返回当前时间（`Sources/Amai/AppModel.swift:411-416` ✔）；"一天"取进程的本地时区。多设备数据晚到、跨时区时，这些假设都不成立。
4. **有四处业务协调藏在装配根与进程内单例里。** "能否做重活"的判断读本机电源档位与推理闸门单例，被实时识别、事后识别、记忆生成共用（`AppModel.swift:236-243` ✔）；保留清理、Markdown 导出、时间段删除的跨存储编排都写在 `AppModel` 里，而文档称它"不含业务逻辑"。
5. **Benchmark 能做回归验证，但现在调不到 Go 代码。** 它是进程内的白盒 harness，直接构造 Swift 类型。好在评分与取数是分开的，结果格式是纯 JSON。需要先把取数层改成可以经协议驱动，再开始重写 Host；否则迁移期间没有任何质量护栏。

**建议的目标架构。**

- Client 负责三件事：设备上的感知、**封装**（凭据脱敏、L4 的规则判定、图像永久脱敏）、界面与交互式读屏。L4 内容带着判定结果上传到可信的自托管 Host。
- Host 负责其余全部：摄入与去重、主数据库、访问控制、上下文构建、记忆生成、人物、检索、助手的检索与模型编排、对外 MCP、定时任务、导出。
- 双方之间是一份 Protobuf 契约，经 Connect RPC 传输；图像按内容哈希走独立的 HTTP 端点。
- 存储继续用 SQLite。不引入消息队列、同步引擎或 CRDT：感知数据是只增不改的上报，用发件箱加幂等键加每设备高水位就够了。
- 模型推理不进 Host 进程：Host 持有 Agent 循环与提示词，经统一接口调用云端 API、Claude Code CLI 或本地推理服务；macOS 上把现有的 MLX 运行时保留为独立的本地服务。

**建议的迁移方式：协议先行的渐进迁移，影子双写后按读路径切换。** 不建议整体替换，也不建议并行重写完再一次切换。上一轮重构最贵的教训正是"切换前只做了编译检查的装配，切换后才发现多个读取方仍读旧数据源"。七个阶段见 §8，第一阶段不写一行 Go：先定契约、把脱敏边界在 Swift 里挪到位、把 Benchmark 的取数层抽象出来并证明改造前后数字不变。

**已确认与待确认。** 会改变架构形状的几项已经确认（§0）：凭据脱敏与 L4 判定在 Client 完成，L4 语义不变、内容可上传到可信的自托管 Host；本地模型推理是独立服务；晚到的数据必须参与记忆生成。仍待确认的事项列在 §10.3。

**主要风险。** 记忆质量在换语言、换推理接口的过程中悄悄退化而单元测试全部通过；多实现的脱敏规则出现分歧；Benchmark 样本量小（25 个事实、13 道题），只能发现大的退化。应对措施在 §9 与 §10.1。

---
## 2. 当前架构与代码审计结果

### 2.1 模块清单与真实职责

单个 Swift 包，29 个 target，约 9.5 万行源码、3.9 万行测试（1582 个测试用例，没有 CI）。依赖方向由 `Package.swift` 在包层面强制。

| 模块 | 行数 | 真实职责【已验证】 | App 是否链接 |
|---|---|---|---|
| `AmaiCore` | 2562 | 数据契约（`CaptureBatch`、`ChatModel`、`PrivacyLevel`、`AccessPrincipal`）、凭据脱敏规则、L4 规则检测、外发闸门、检索分词、屏幕指纹 | 是 |
| `AmaiPerception` | 7117 | 事件触发与调度、截图、窗口清单与排除、变化检测、逐窗口文字识别、辅助功能整树读取、原始缓冲（未脱敏的 HEVC 分段）、电源档位、交互式读屏 | 是 |
| `AmaiBridge` | 1884 | 批次的脱敏与 L4 检测、入库、图像永久脱敏、事后识别、外发截图的遮挡 | 是 |
| `AmaiStore` | 11251 | 主数据库：30 张表、4 张全文索引表；按访问主体过滤的读取；等级继承；保留与删除；概览（上下文构建）；人物 | 是 |
| `AmaiAgent` | 2226 | Agent 运行时：工具目录与参数校验、预算、访问主体、结果封装、原生循环、脚本化执行器 | 是 |
| `AmaiMemoryAgent` | 5165 | 记忆生成：21 个工具、`MemoryWriter`（全部写入校验）、任务、计划器、调度器、无模型时的占位时间线 | 是 |
| `AmaiAgentMCP` / `AmaiAgentRelay` | 741 | Claude Code 作为执行器时的内部 MCP 入口与字节转发进程 | 是 / 独立可执行文件 |
| `AmaiPrivacy` | 1490 | L0–L3 的按需分类：标准与提示词、分类服务 | 是 |
| `AmaiInference` | 1950 | 本地 MLX 运行时：权重共享、交互式优先的闸门、前缀缓存、向量模型 | 是 |
| `AmaiCloud` | 2675 | Anthropic、OpenAI 兼容、ChatGPT 订阅、Claude Code 的客户端；钥匙串 | 是 |
| `AmaiAssistant` | 1797 | 助手逻辑：会话、记忆检索、上下文组装、对话记录 | 是 |
| `AmaiMCP` / `AmaiMCPServer` | 842 | 对外只读 MCP（`amai-mcp`，独立进程） | 独立可执行文件 |
| `AmaiMemory` | 4820 | Markdown 格式类型与读写；助手检索索引（`MemoryIndex`）。其中旧整理（`Consolidator`、`MemorySync`）只留给开发工具 | 是（部分） |
| `AmaiMemoryMigration` | 3796 | Markdown 与主数据库之间的导入、导出、往返校验 | 是 |
| `AmaiUpgrade` | 1581 | 安装状态判定、v0.2.x 的应用内迁移、回滚 | 是 |
| `AmaiMemoryUI` | 11117 | 主窗口三个页面与隐私设置页；经约 70 个注入的闭包访问数据 | 是 |
| `Amai`（App） | 11947 | 装配根、菜单栏、设置、引导、助手面板。**实际承担了多项业务逻辑**（§3.1 P9） | — |
| `AmaiExtraction`、`AmaiMemoryEval`、`AmaiQAEval`、`AmaiPrivacyEval`、`AmaiBenchmark` 与五个 CLI | 约 2.3 万 | 旧抽取层、评测、开发用命令行 | 否 |
| `Apps/AmaiIOSPoC` | 1702 | iOS 屏幕采集原型（ReplayKit 与 ScreenCaptureKit 两条路）。下游走的是旧管线，没有用 `CaptureBatch`；工作区有未提交的改动 | — |

### 2.2 当前系统架构图

```mermaid
flowchart TB
  subgraph EXT["外部进程"]
    AGENT["外部 Agent<br/>(Claude Desktop 等)"]
    CLAUDE["claude CLI<br/>(Claude 订阅)"]
    CLOUD["云端模型 API"]
  end

  subgraph APP["Amai.app（单进程）"]
    direction TB
    subgraph PER["AmaiPerception"]
      TRIG["事件触发 / 调度"]
      CAP["ScreenCapturer<br/>窗口清单·排除·变化检测"]
      EXT1["文字识别 (Vision)<br/>辅助功能读取 (AX)"]
      LIVE["LiveContextReader<br/>交互式读屏"]
      POWER["PowerMonitor"]
    end
    subgraph BR["AmaiBridge"]
      OB["ObservationBridge<br/>凭据脱敏·L4 检测"]
      IMG["永久脱敏 → HEIC"]
      DEF["DeferredRecognizer<br/>事后识别"]
    end
    subgraph ST["AmaiStore"]
      DBAPI["AmaiDatabase<br/>访问主体过滤·等级继承<br/>概览·检索·生命周期"]
    end
    subgraph MG["记忆生成"]
      SCHED["MemoryGenerationScheduler"]
      HOST["AgentRunHost + 执行器"]
      WRITER["MemoryWriter"]
      PRIV["PrivacyClassificationService"]
    end
    subgraph INF["模型"]
      MLX["AmaiInference<br/>本地 MLX"]
      CL["AmaiCloud 客户端"]
      GATE["InferenceGate.shared"]
    end
    ASSIST["AmaiAssistant<br/>检索·上下文·会话"]
    UI["主窗口 / 设置 / 助手面板"]
    MODEL["AppModel<br/>装配 + 定时任务 + 删除编排<br/>+ 能否做重活"]
    IMCP["InternalMCPEndpoint<br/>(Unix socket)"]
  end

  subgraph DISK["本机磁盘"]
    RAW[("raw/<br/>未脱敏 HEVC<br/>72h / 2GB")]
    DB[("store/amai.sqlite<br/>+ blobs/")]
    IDX[("index/<br/>检索索引·对话记录")]
    CFG["config.json<br/>钥匙串"]
    MD["记忆目录<br/>Markdown 导出"]
  end

  MCP["amai-mcp<br/>(独立进程, stdio)"]
  RELAY["amai-agent-relay"]

  TRIG --> CAP --> EXT1 -->|"CaptureBatch<br/>(未脱敏, 仅内存)"| OB --> DBAPI
  CAP --> RAW
  OB --> IMG --> DBAPI
  RAW --> DEF --> OB
  DBAPI <--> DB
  SCHED --> HOST --> WRITER --> DBAPI
  HOST --> MLX
  HOST --> CL --> CLOUD
  HOST -->|"子进程"| CLAUDE --> RELAY --> IMCP --> HOST
  PRIV --> DBAPI
  PRIV --> CL
  ASSIST --> DBAPI
  ASSIST --> LIVE
  ASSIST --> MLX
  ASSIST --> IDX
  UI --> DBAPI
  UI --> ASSIST
  MODEL -.->|"读电源档位"| POWER
  MODEL -.->|"读"| GATE
  MODEL -.->|"heavyWorkAllowed"| EXT1
  MODEL -.-> DEF
  MODEL -.-> SCHED
  MODEL -->|"每 10 分钟"| MD
  AGENT -->|"stdio"| MCP
  MCP ==>|"直接读写同一个库文件"| DB
  MCP -.->|"读"| CFG
  MCP -->|"自己调用云端模型"| CLOUD
```

粗箭头是今天已经存在的跨进程共享数据库；虚线是不经过数据契约的进程内耦合。

### 2.3 核心数据流

**感知到入库**【已验证】

```mermaid
sequenceDiagram
  participant T as CaptureTriggerLoop
  participant C as ScreenCapturer.performTick
  participant A as CaptureBatchAssembler
  participant S as RawSpool
  participant B as ObservationBridge.ingest
  participant W as WindowImageStorage
  participant D as AmaiDatabase.write

  T->>C: 触发（点击/输入停顿/滚动停止/切换/定时）
  C->>C: 隐私策略 → 窗口清单 → 截图 → 涂黑被排除窗口
  C->>C: 逐窗口裁剪、变化检测、读 AX 树
  C->>S: 整屏画面写 HEVC 分段（未脱敏）
  C->>A: 窗口画面 + AX 快照（内存队列，≤16 批）
  A->>A: 串行文字识别；不能做重活时标记为待事后识别
  A->>B: CaptureBatch（未脱敏文字 + 窗口 JPEG）
  B->>B: 标题、识别文字、AX 文字逐段脱敏；逐块 L4 检测
  B->>D: 一个事务：墓碑检查 → 按 capture.id 幂等 → 上下文/内容块去重 → 写入
  B->>W: 窗口 JPEG（内存队列，≤8 张 / 48 MB）
  W->>W: 按未脱敏原文定位凭据行与密码框 → 涂黑 → HEIC
  W->>D: attachImage（同屏去重后落盘）
```

要点：

- 批次交付失败时感知侧只计数，不重试、不缓存（`CaptureBatch.swift:57-62` ✔）。Host 不可达时这一批直接丢失。
- 沿用的识别结果按值整份重带：`.reused(OCRResult)` 每一批都带全文，没有引用形式。一批最多 24 个窗口，事件触发上限每分钟 30 批。
- 图像的永久脱敏要用**未脱敏**的识别原文来定位该遮的行（`Sources/AmaiBridge/PermanentRedaction+Storage.swift:28-35`）。所以图像脱敏只能在同时持有原文与画面的地方做。
- 事后识别靠本机文件路径读原始缓冲：`rawRef` 是"分段#帧号"（`Sources/AmaiBridge/DeferredRecognizer.swift:221-226`）。
- 未脱敏数据在磁盘上的唯一位置是原始缓冲：1080 高的整屏 HEVC，被排除窗口已涂黑，凭据未遮，默认 72 小时或 2 GB。

**记忆生成**【已验证】

```mermaid
sequenceDiagram
  participant S as MemoryGenerationScheduler
  participant P as GenerationPlanner
  participant K as MemoryGenerationTask
  participant H as AgentRunHost
  participant E as 执行器
  participant W as MemoryWriter
  participant D as AmaiDatabase

  loop 空闲时每 120 秒
    S->>S: shouldRun?（电源档位、助手是否在用、系统是否睡过）
    S->>D: 读游标、入库水位、最早的待事后识别
    S->>P: nextRun（增量 20 分钟一段，日终优先）
    P-->>S: 时间范围与模式
    S->>K: run
    K->>D: perceptionOverview（上下文构建，不调用模型）
    K->>H: 工具目录 + 预算 + 访问主体
    H->>E: NativeLoop(本地/API/ChatGPT) 或 ClaudeCode(子进程 + 内部 MCP)
    E->>H: 工具调用（串行）
    H->>W: 写入类工具
    W->>W: 约 40 种拒绝规则（证据、分区、去重、用户保护、人物）
    W->>D: 单个写事务；记审计
    K->>D: 对本次读到的感知数据做隐私分类并写回
    S->>D: 成功后才前移游标
  end
```

要点：

- `AgentRunHost` 是工具调用的唯一入口（`Sources/AmaiAgent/AgentRunHost.swift:31`），预算、访问主体、参数校验、结果封装、审计只有这一份。`AmaiAgent` 只依赖 `AmaiCore`，是纯逻辑。
- 四个游标是主数据库 `cursor` 表里的固定字符串键，全局单值。
- 提示词是 Swift 源码里的中文字符串字面量，只有"输出语言"一行与小节名随中英日变化。运行记录里有 `promptDigest` 与 `toolsDigest`，可以直接用来验收另一种实现是否逐字一致。
- Claude 订阅路径不经过 `GatedChatModel`：它经内部 MCP 入口读数据，由存储层按访问主体过滤 L4。
- `MemoryWriter` 的"先查重再写入"靠进程内串行保证，不是数据库约束。

**读取方**【已验证】

| 读取方 | 进程 | 主体 | 路径 |
|---|---|---|---|
| 主窗口与设置 | App | `.owner`（读）/ `.user`（写） | 约 70 个闭包（`MemoryManagementEnvironment` 等）直接绑定 `AmaiDatabase`。全部是请求 / 响应式，没有实时订阅；刷新靠写后重读 |
| 内置助手 | App | `.assistant` | 自建检索索引 `index/assistant-recall.sqlite`：每次检索前全量读主数据库做差量同步（20 秒节流），混合检索（全文 0.3 + 向量 0.7），命中后逐条回主数据库按主体重读 |
| 对外 MCP | `amai-mcp` | `.external("mcp:<自报名称>")` | 直接打开主数据库文件 |
| 记忆生成 | App | `.onDevice` 或 `.cloudEngine` | 经工具，由 `AgentRunHost` 固定主体 |
| 开发 CLI | 各自进程 | `.owner` | 直接打开；`amai-store` 的默认命令会执行迁移，尽管注释写"只读工具"（2026-12-16 起不带 `--store` 时拒绝，正式库要显式 `--default-store`） |

### 2.4 数据所有权与数据库读写路径

**谁打开主数据库**【已验证】

| 进程 | 方式 | 证据 |
|---|---|---|
| Amai.app | 读写、建库、迁移 | `Sources/Amai/AppModel.swift:190,224` |
| `amai-mcp` | 每次调用开一个只读连接；需要分类时再开一个**可写**连接并长期持有 | `Sources/AmaiMCP/AmaiMCPServer.swift:368-375`、`:328-345` ✔ |
| `amai-store`、`amai-agent`、`amai-bench` | 读写 | `Sources/AmaiStoreCLI/main.swift:79-87` 等 |
| `amai-agent-relay` | 不打开数据库 | target 不依赖 `AmaiStore` |

**其他持久状态**

| 位置 | 内容 | 可否重建 |
|---|---|---|
| `store/amai.sqlite` + `store/blobs/` | 感知数据、活动、记忆、笔记、人物、来源关联、等级、授权、运行审计、迁移台账 | 否 |
| `raw/` | 未脱敏的整屏画面与事件索引 | 短期缓冲 |
| `index/assistant-recall.sqlite` | 助手的检索索引，存正文与向量 | 是 |
| `index/assistant.sqlite` | 对话记录 | **否**（`architecture.md` §4 把整个 `index/` 称为可重建，与此不符） |
| `config.json` | 设备侧与 Host 侧的配置混放；整文件读写，无锁 | — |
| 钥匙串 | API Key、ChatGPT 令牌；App 与 `amai-mcp` 共用条目 | — |
| `UserDefaults` | 采集意图、引导是否完成、界面语言、面板位置 | 设备状态 |

**授权的"真相"有三种规则落在同一张表**：外部 Agent 的授权只在 `access_grant` 表里；助手的授权以 `config.json` 为源、启动时同步进表；云端引擎的授权同样由配置同步。

### 2.5 存储层的行为契约

存储层强制的不变式共 52 条，是 Go 重写必须保持的行为。完整清单与实现位置见附录 A，这里列出类别与代表：

| 类别 | 条数 | 代表 |
|---|---|---|
| 写入与去重 | 8 | 批次按 `capture.id` 幂等且整批一个事务；落在墓碑里的批次丢弃；没有声明经过 L4 检测的块按 L4 保存 |
| 隐私等级 | 10 | 模型给的等级只能首次分类或升级；感知数据的等级变化在同一事务里传播到派生数据；来源失效时失去的证据等级并入下限 |
| 访问 | 9 | 非 owner 每次读取先判授权，无授权抛错而不是返回空；下游上限在读取时再钳制一次；"不存在"与"不可见"对调用方不可区分 |
| 图像 | 6 | 只接受经过永久脱敏的图像；遮挡失败不退回原图；没有引用的图像不保留 |
| 派生数据 | 11 | 用户改过的内容非用户不能改写；同分区逐字节相同的记忆不重复创建；每次修改前留历史版本 |
| 生命周期 | 5 | 用户删除后必须压实全文索引并截断 WAL，做不到要报错 |
| 人物 | 3 | 合并只有用户能做并且可撤销；用户删除过的名称非用户不能重建 |

访问过滤的实现分两半：检索与派生数据在 SQL 的 WHERE 里过滤；单条读取、摘录、人物、证据在取出行之后用同一规则的内存版本过滤。两处都要保持。

### 2.6 模型调用、任务调度、隐私控制的实现位置

| 能力 | 位置【已验证】 |
|---|---|
| 对话接口 | `AmaiCore.ChatModel`：请求无状态、消息只追加。本地实现在 `AmaiInference`，云端实现在 `AmaiCloud` |
| 本地模型 | `LocalModelRuntime` / `LocalModelHost`：每个模型标签进程内只有一份权重，记忆生成与助手共用；`InferenceGate.shared` 让交互式请求先于后台请求 |
| 外发闸门 | `AmaiCore.EgressGate` 与 `GatedChatModel`：凭据替换加数据段逐行 L4 检测，失败即不发。接在助手与原生循环上 |
| 隐私分类 | `PrivacyClassificationService`：**没有后台循环**，纯按需，三处触发（记忆生成读到时、助手检索命中时、MCP 调用时），三处各有一个独立实例并发写同一个库 |
| 定时任务 | 全部在 App 进程；存储层自己没有任何后台任务（清单见下表） |

| 定时任务 | 驱动方 | 间隔 |
|---|---|---|
| 记忆生成调度 | `MemoryGenerationScheduler` | 120 秒；失败退避 30 分钟（只在内存里，重启清零） |
| 事后识别 | `DeferredRecognizer` | 30 秒 |
| Markdown 导出 | `AppModel.swift:1247` | 600 秒 |
| 文本保留清理、图像保留清理 | `AppModel.swift:1439`、`:1417` | 各 3600 秒 |
| 完整性检查、L4 规则重检、孤儿图像清扫 | `AppModel.swift:1386` | 启动时一次 |
| 原始缓冲清理、电源档位刷新 | `PerceptionCoordinator` | 3600 秒、30 秒（只在采集启动后） |
| 助手检索索引同步、向量补算 | 助手会话 | 按需 |
| 更新检查 | `UpdateController` | 6 小时 |
| 界面状态轮询 | `AppModel.swift:1462` | 2 秒 |

### 2.7 平台依赖划分

| 类别 | 内容 | 位置 |
|---|---|---|
| **只能在 macOS 上** | ScreenCaptureKit 截图、CoreGraphics 窗口清单与事件计数、AX 整树读取与选区、安全输入检测、IOKit 电源、AVFoundation 写 HEVC、Carbon 热键、剪贴板 | `AmaiPerception`、`Amai/Assistant` |
| **Apple 平台通用** | Vision 文字识别、ImageIO 编解码（HEIC）、Keychain、MLX | `VisionTextRecognizer`、`AmaiStore/ImageCodec.swift`、`AmaiCloud/KeychainStore.swift`、`AmaiInference` |
| **平台无关的纯逻辑，现在在感知层** | 触发检测、调度、窗口几何、变化检测规则、AX 预算、电源档位决议、隐私判定 | `AmaiPerception/Trigger/`、`Windows/` 的规则部分 |
| **平台无关的纯逻辑，属于 Host 候选** | 存储层 26 个文件（只依赖 Foundation 与 GRDB）、概览构建（纯函数，约 2040 行）、Agent 运行时、`MemoryWriter`、计划器与调度器、提示词、隐私标准、外发闸门、检索分词、助手的检索与上下文组装、Markdown 导出 | `AmaiStore`、`AmaiAgent`、`AmaiMemoryAgent`、`AmaiPrivacy`、`AmaiAssistant`、`AmaiMemoryMigration` |
| **看似无关、实际有平台细节** | 脱敏与 L4 正则用了 ICU 的 lookbehind（Go 的 `regexp` 不支持）；长度上限按 Swift 的字形簇计数；检索分词依赖 Swift 的 Unicode 字符分类表；图像同屏去重哈希依赖 CoreGraphics 的色彩管理 | `AmaiCore/SecretRedactor.swift:27,80` ✔、`RuleCloudProhibitionDetector.swift:38` ✔、`SearchTerms.swift`、`AmaiStore/ImageCodec.swift:93-115` |

`Package.swift:47` 的注释称 `AmaiCore` "无平台依赖"不准确：`CaptureBatch.swift` 等三个文件无条件 `import CoreGraphics`，只能在 Apple 平台编译。

### 2.8 上一轮重构解决了什么

2026-11 的底层重构（阶段记录在 `docs/refactor-plan.md` §13；git 历史里阶段不可分辨，同一天有 38 个提交）解决的问题：

| 问题 | 决策 |
|---|---|
| 文字能否留下取决于模型抽取是否成功 | ADR-0013：主干不含模型 |
| 定时轮询、没有窗口级信息、不读辅助功能 | 事件触发、窗口级采集、AX 读取 |
| Markdown 是真相，条目没有稳定标识，溯源只到日期 | ADR-0014：SQLite 为主存储，`link` 表与稳定 ID |
| 脱敏分散四处 | `EgressGate` 统一外发；Bridge 统一入库前脱敏 |
| 隐私只有分区开关 | ADR-0015 / 0018：L0–L4，存储层按访问主体强制 |
| 没有工具调用循环 | `AgentExecutor`、原生循环、Claude Code 适配 |
| 两套管线并存 | ADR-0017：单一架构加应用内迁移 |
| 没有回归手段 | `amai-bench` v2（2026-12-13） |

这些成果对本次重构是直接资产：数据面已经是协议注入；存储层是唯一写入点；每条派生数据有证据；有访问主体的概念。

**没有解决、且与本次重构直接相关的**（详见 §3）：进程拆分与跨设备从未有过 ADR，文档里只有"独立采集 daemon 作为后续方向"与"跨设备同步 MVP 不做"；ADR-0002 否决过"Rust 核心 + Swift 壳"，理由是双语言边界与当时不需要跨平台，Go Host 与它方向相反，需要一份新 ADR 明确取代。

---
## 3. 当前架构存在的问题

只列与 Host–Client 拆分有关的问题，以及审计中顺带发现、迁移时应一并处理的缺陷。全部【已验证】，除非另注。

### 3.1 阻碍 Host–Client 解耦的问题

| # | 问题 | 证据 | 后果 |
|---|---|---|---|
| P1 | **脱敏边界在下游。** 批次带未脱敏的文字、AX 树与窗口 JPEG，由 Bridge 脱敏 | `AmaiCore/CaptureBatch.swift:5,119-121` ✔；`AmaiBridge/ObservationBridge.swift:60-185` | 按现有模块边界切，未脱敏数据会跨网络并进入离线缓冲 |
| P2 | **批次契约不可序列化，且带 macOS 语义。** `CaptureBatch`、`CapturedSurface`、`OCRResult`、`AXSnapshot` 没有 `Codable`；字段含 `displayId`、`windowId`、`pid`、Quartz 全局坐标、AX 角色名 | `AmaiCore/CaptureBatch.swift` | 不能直接当线上格式；其他平台的 Client 无法填这些字段 |
| P3 | **交付失败即丢。** 没有重试，没有发件箱 | `CaptureBatch.swift:57-62` ✔ | Host 不可达时数据丢失；"未脱敏不得落盘"与离线缓冲直接冲突 |
| P4 | **共享数据库与自报身份。** `amai-mcp` 直接读写主库、自己调用云端模型、身份由 `--client` 自报；访问主体是调用方传入的枚举 | `AmaiMCP/AmaiMCPServer.swift:328-345` ✔；`AmaiMCPServer/main.swift:39` | 任何能打开文件的进程都能自称 owner；schema 与二进制版本锁死；用户删除后的 WAL 截断会被它的读事务挡住 |
| P5 | **没有设备的概念。** 没有设备列；`display_id`、`window_id`、`raw_ref`、`mono_time` 只在本机有意义；图像同屏去重的键是 `(scope, display_id, window_id)` | `AmaiStore/AmaiDatabase.swift:143-318`；`+Images.swift:169-178` | 两台设备的主屏会被当作同一个面比较 |
| P6 | **调度假设单设备、实时入库。** 游标全局单值；入库水位返回 `Date()`；访问主体没有设备维度 | `Amai/AppModel.swift:411-416` ✔；`MemoryGenerationScheduler.swift:107-110` | 离线设备的数据晚到时，对应时间段已经生成过记忆 |
| P7 | **时间与"一天"假设单时区、单时钟。** 墓碑、保留期按墙钟比较；`activity.day` 是不带时区的本地日，取进程的 `TimeZone.current`；同一批的墙钟与单调钟不在同一时刻取 | `AmaiStore/+Lifecycle.swift`；`AmaiPerception/ScreenCapturer.swift:275,366` | 设备时钟偏差影响墓碑是否命中；Host 与 Client 不同时区时"哪一天"不一致 |
| P8 | **"能否做重活"是跨层的进程内闭包。** 读本机电源档位与 `InferenceGate.shared`，被实时识别、事后识别、旧缓冲读取、记忆生成四处共用；电源档位只在采集启动后才刷新 | `Amai/AppModel.swift:236-243` ✔；`AmaiPerception/PerceptionCoordinator.swift:207` | 拆开后这是两台机器各自的状态；今天"记忆生成能否运行"已经隐含依赖"本机采集器启动过" |
| P9 | **装配根承担业务逻辑。** `AppModel`（1631 行）自己实现了保留清理循环、导出循环、时间段删除的跨存储编排、启动维护、引擎授权同步 | `Amai/AppModel.swift:1179-1202,1247-1267,1386-1458,837-861` | 这些逻辑没有归属模块，迁移时容易漏；`architecture.md` §2.4 称 App"不含业务逻辑"，与此不符 |
| P10 | **事后识别依赖采集设备的本机文件。** `rawRef` 是本机路径；App 直接用感知层公开的 `spool` 构造读取器 | `AmaiBridge/DeferredRecognizer.swift:221-226`；`AppModel.swift:231` | 事后识别只能在采集设备上做 |
| P11 | **助手与感知共享进程内对象。** 助手持有具体类型 `LiveContextReader`（`focusForChatOpening` 不在协议里）；感知层用 `Bundle.main` 与本进程 pid 排除 Amai 自己的窗口 | `Amai/Assistant/AssistantController.swift:26,85,253`；`AmaiPerception/PerceptionCoordinator.swift:89` | 感知搬进独立进程后，Amai 自己的面板不再被排除 |
| P12 | **助手与 MCP 在自己的进程里以 owner 读候选。** 为了按需分类 | `AmaiAssistant/DatabaseMemorySource.swift:93-101,115-117` | 信任边界靠"同进程且可信"，不是靠存储层 |
| P13 | **图像以进程内对象交付，绑定 Apple 框架。** UI 拿到的是 `CGImage`；编码只有 HEIC；去重哈希依赖 CoreGraphics | `AmaiStore/ImageModels.swift:87`；`ImageCodec.swift` | Host 需要新的图像编解码路径 |
| P14 | **本机进程拓扑。** Claude 订阅依赖 App 包内的转接程序、`$TMPDIR` 下的 Unix socket、本机已登录的 CLI；ChatGPT 令牌轮换只能有一个持有进程；本地模型权重在进程内共享 | `AmaiAgentMCP/InternalMCPEndpoint.swift:30-51` ✔；`AmaiPrivacy/MemoryEngineClassifier.swift:11` | 模型来源的可用性取决于 Host 部署在哪台机器 |
| P15 | **存储层的"每次读取都带访问主体"不完全成立。** 一批 `package` 级接口返回全等级原文，而 `package` 的可见范围是整个仓库 | `AmaiStore/AmaiDatabase.swift:36-37`；`+OnDemandPrivacy.swift` | Go 重写时这些内部接口要收进存储包内部 |
| P16 | **跨存储的删除没有事务。** 时间段删除依次操作原始缓冲、内存里的识别结果、图像队列、主数据库、调度器，顺序有正确性含义 | `Amai/AppModel.swift:1179-1202` | 拆开后是跨设备操作；离线设备上的原始缓冲与发件箱要靠墓碑兜底 |

### 3.2 顺带发现的缺陷

这些不是重构的目标，但会影响重构：有的要在迁移中修掉，有的会让 Go 实现"照搬"出错。Q1、Q2、Q4 在阶段 0 做了独立复核，修复方案在 §12，与架构迁移分开进行。

| # | 缺陷 | 证据 | 备注 |
|---|---|---|---|
| Q1 | **已复核，成立，且比原说法更宽。** 交互式读屏唯一的隐私检查只看前台应用与安全输入；现截前台窗口时不读标题、不做窗口级判定，无痕窗口与命中标题规则的窗口会被完整截下；被复用的"最新帧"也可能未涂黑；下游没有补窗口级排除；没有测试覆盖 | `AmaiPerception/LiveContextReader.swift:22-53,106-143,229-238,327,373-381`；`AmaiAssistant/AssistantSession.swift:337` | 独立修复方案见 §12.1 |
| Q2 | **已复核，部分成立。** 非流式调用会重试（2 次）；流式的对话接口不重试：流式错误被包成 `CloudError.network`，而原生循环的默认判定只认 `URLError`。记忆生成遇到网络错误、429、5xx、流中断直接进入 30 分钟退避；全仓没有读取 `Retry-After`。现有测试测的是非流式路径或注入了自定义判定，掩盖了问题 | `AmaiCloud/CloudTextClient.swift:121-141`；`CloudChat.swift:46-53`；`AmaiAgent/NativeLoopExecutor.swift:67-76`；`AmaiMemoryAgent/MemoryGenerationScheduler.swift:337-347` | 独立修复方案见 §12.2 |
| Q3 | Claude Code 路径没有单次模型调用超时 | 同上 | — |
| Q4 | **已复核，成立。** 助手检索索引存记忆与活动的正文、分词和向量（不含屏幕文字）；未分类候选以本人身份读出后原样写入，没有标记；时间段删除不碰 `index/`；索引库没有 `secure_delete`、不压实全文索引、不截断 WAL，而主数据库三样都做。对话记录不随删除清理是 `memory.md` 写明的行为，与 `product.md` 的删除承诺有出入 | `AmaiMemory/MemoryIndexDatabase.swift:62-95`；`AmaiAssistant/DatabaseMemorySource.swift:94-101,115-117`；`Amai/AppModel.swift:1179-1202` | 独立修复方案见 §12.3 |
| Q5 | App 主连接没有 busy timeout，而 `amai-mcp` 有可写连接 | `AmaiStore/AmaiDatabase.swift:45`；GRDB 默认值 | 【推测】`amai-mcp` 持写锁时 App 入库可能直接报忙；没有实测 |
| Q6 | 孤儿图像清扫只在 App 启动时跑一次；图像规则升级的回扫接口没有生产调用方 | `AppModel.swift:1404`；`AmaiStore/+ImageLifecycle.swift:191-313` | 长期运行的 Host 需要周期清扫 |
| Q7 | `amai-mcp` 的记忆来源在启动时定死，长连接的客户端在用户迁移后仍读 Markdown | `AmaiMCPServer/main.swift:42` | Host 化后消失 |
| Q8 | 永久脱敏只涂凭据行与密码框，L4 内容的像素留在图像文件里，只在读取时遮挡 | `AmaiBridge/PermanentRedaction+Storage.swift` | 不是缺陷：这是现有的 L4 语义，ADR-0020 决定保持（Host 是可信的自托管实例） |
| Q9 | 约 3500 行预览与检查工具编译进了正式 App | `Amai/PreviewDatabaseSeed.swift` 等 | — |
| Q10 | 多处文档与代码不一致 | 附录 C | 迁移以代码为准 |

---
## 4. Host–Client 模块归属矩阵

### 4.1 划分依据

按下面五条依次判断，前一条能定的不看后一条：

1. **是否必须接触设备的操作系统。** 截图、窗口清单、辅助功能、热键、剪贴板只能在设备上。
2. **是否接触未脱敏的数据。** 未脱敏的文字与画面不离开采集设备，也不进入持久化的发件箱。接触它的处理必须在设备上。
3. **是否需要跨设备的全局视图。** 去重、等级、授权、时间线合并、记忆生成只有在唯一的真相旁边才做得对。
4. **离线时是否必须可用。** 采集、暂停、交互式读屏在 Host 不可达时也要工作。
5. **计算成本与电量。** 重计算放在更可能插电的一侧，但不能为此违反前四条。

归属的五种取值：**Host**（迁到 Go）、**Client**（留在设备）、**拆分**（两侧各一部分）、**契约**（抽成双方共享的协议或规范）、**独立**（保留为单独的进程或服务）。

迁移难度：低 = 可按现有测试直接移植；中 = 有逐位一致或并发语义要对齐；高 = 需要新设计或依赖原型验证。

### 4.2 感知与预处理

| 功能 | 当前实现 | 归属 | 依据 | 难度 | 风险 |
|---|---|---|---|---|---|
| 事件触发与采集调度 | `AmaiPerception/Trigger/`（纯逻辑 + 事件计数源） | Client | 判据 1、4 | — | 其他平台需要各自的事件源；调度规则可以写成规范供各平台对照 |
| 屏幕截图、窗口清单、窗口级排除、涂黑 | `ScreenCapturer`、`Windows/WindowInventory`、`WindowPrivacy` | Client | 判据 1、2。排除必须在画面离开采集器之前生效，现状已是 fail-closed | — | 各平台能力差异大：iOS 只能经用户每次手动开始的广播采集，没有窗口清单 |
| 变化检测（窗口没变不重复识别） | `WindowChangeDetector`、`ScreenFingerprint` | Client | 这是为了省掉本机的识别计算，属于采集端的优化 | — | — |
| 文字识别（OCR） | `VisionTextRecognizer`，契约 `TextRecognizer` | Client | 判据 2：输入是未脱敏画面。另外各平台都有系统级 OCR，放 Host 需要传原图 | — | 非 Apple 平台的识别质量不同，要按平台单独测 |
| 辅助功能读取 | `AccessibilitySnapshotter`、`AccessibilityTreeSource`、`AccessibilityBudget` | Client | 判据 1 | — | Windows（UI Automation）、Linux（AT-SPI）的树结构与角色名不同；契约里的角色要改成平台无关的枚举加原始值 |
| 原始缓冲 | `RawSpool`、`FrameStore`（未脱敏 HEVC，72 小时 / 2 GB） | Client | 判据 2。它只为事后识别供帧 | — | 是否继续保留整屏录屏是既有的待确认事项（`architecture.md` §9），与本次重构独立 |
| 事后识别 | `AmaiBridge/DeferredRecognizer`（现在在 Bridge，读采集设备的原始缓冲） | Client | 判据 2、P10：它需要未脱敏的帧与 OCR | 中 | 从 Bridge 搬到设备侧；"待识别"的状态与补写成为协议里的一条后续消息 |
| 电源档位与"能否识别" | `PowerMonitor`；判断在 `AppModel` 的闭包里 | 拆分 | 设备自己的电源决定设备上的识别；Host 自己的负载决定记忆生成。两者不再共用一个闭包 | 中 | 同机部署在笔记本上时，Host 也应避让电池与助手的交互式推理（§5.7） |
| 音频（未实现） | — | Client（采集与转写前的处理） | 判据 1、2 | — | 语音转写的模型放哪一侧是后续的独立决定；契约应预留模态字段 |
| 键鼠交互信号 | `InteractionMonitor`、事件计数源 | Client | 判据 1。只上报空闲秒数与焦点变化 | — | — |

### 4.3 封装、去重与持久化

| 功能 | 当前实现 | 归属 | 依据 | 难度 | 风险 |
|---|---|---|---|---|---|
| 凭据脱敏（文字） | `AmaiCore/SecretRedactor`，由 `ObservationBridge.ingest` 调用 | **拆分**：Client 执行，Host 复检；规则是**契约** | 判据 2。Host 复检是为了在某个 Client 实现有缺陷时仍然 fail-closed | 高 | 每种 Client 语言都要实现同一套规则；现有正则用了 Go 不支持的语法（V3）。用带版本的规则数据文件加一致性测试向量约束各实现 |
| L4 的规则判定 | `AmaiCore/RuleCloudProhibitionDetector`，逐块；L4 的块照常入库，标等级 | **拆分**：Client 判定，Host 复检；规则是**契约**（ADR-0020） | 已确认：L4 语义不变，内容上传到可信的自托管 Host。Host 复检命中而 Client 未标的按 L4 保存；存量重检沿用现有行为 | 中 | 规则在两种语言里的实现要保持一致（阶段 0 已验证可行） |
| 图像永久脱敏 | `AmaiBridge/PermanentRedaction`、`WindowImageStorage` | Client | 判据 2：要用未脱敏的识别原文定位该遮的行，只有采集端同时持有原文与画面 | 中 | 存储层"只接受经过永久脱敏的图像"这条不变式，变成协议里由 Client 声明的脱敏版本号加 Host 的校验 |
| 图像编码与缩放 | `AmaiStore/ImageCodec`（HEIC）、`WindowImageStorage.canvas` | Client（编码）；Host（遮挡后的再编码） | 采集端有硬件编码；Host 只在按主体遮挡时解码 | 高 | 规范格式待定（§6.7、V5） |
| 批次内的重复内容（沿用结果按值重带） | `.reused(OCRResult)` 每批带全文 | **契约**：改为按内容哈希引用 | 过网络时不能每批重传全文 | 中 | Host 不认识某个引用时要能让 Client 重发；Client 要保留最近内容的缓存 |
| 发件箱与上传 | 不存在（交付失败即丢） | Client（新增） | 判据 4 | 高 | 每个 Client 平台都要实现；容量与丢弃策略待定（D9） |
| 摄入：校验、幂等、墓碑检查 | `AmaiDatabase.write` 的事务前半段 | Host | 判据 3 | 低 | 已有测试覆盖 |
| 内容去重（上下文 / 内容块 / 一次提取） | `AmaiDatabase+Observations.swift:175-201`，SHA-256 截断 | Host | 判据 3。去重以"应用 + 窗口标题"为界，天然跨设备：两台设备上同一应用同一标题下的相同文字是同一个块，只分类一次 | 低 | 哈希输入是脱敏后的 UTF-8 字节，Go 可以原样复现 |
| 图像同屏去重 | 像素哈希，只与同一个面上最近的一张比较 | **拆分**：哈希由 Client 计算并作为不透明摘要上报；比较在 Host，键加上设备 | 像素哈希依赖平台的色彩管理，跨平台无法逐位一致，但只在同一设备的同一个面内比较，不需要一致 | 中 | — |
| 感知数据持久化 | `AmaiStore` 的 `capture`、`observation`、`context`、`content`、`block`、`blob` | Host | 判据 3 | 低 | schema 加设备维度（§5.6） |
| 保留、过期、用户删除、来源失效、孤儿清扫 | `AmaiStore/+Lifecycle`、`+DerivedLifecycle`、`+ImageLifecycle`；定时器在 `AppModel` | **拆分**：Host 执行并持有墓碑；Client 清自己的原始缓冲与发件箱 | 判据 3；设备上的未脱敏副本只有设备自己能删 | 中 | 离线设备上的数据靠 Host 的墓碑兜底：它补传时落在墓碑里的批次被丢弃（现有不变式） |

### 4.4 上下文构建与记忆

| 功能 | 当前实现 | 归属 | 依据 | 难度 | 风险 |
|---|---|---|---|---|---|
| 概览（上下文构建） | `AmaiStore/PerceptionOverviewBuilder` 等约 2040 行，纯函数 | Host | 判据 3：它要看全部设备的时间线 | 高 | 存储层里移植成本最高的单块：输出要与现有实现一致需要对齐 Unicode 计数、指纹、稳定排序。还要加入设备维度，这是新的设计（D10、§5.6） |
| 活动记录生成 | 记忆生成的增量运行；无模型时 `FallbackTimeline` | Host | 判据 3 | 中 | 多设备同时活动时如何切分活动，是记忆算法的一部分，按 AGENTS.md 不应由 Coding Agent 定稿 |
| 长期记忆的生成、更新、整理 | `MemoryGenerationTask`、`MemoryWriter`（约 40 种拒绝规则）、`MemoryPolicy` | Host | 判据 3 | 中 | 写入规则要逐条移植；长度上限按字形簇计数、个别正则含负向前瞻，要逐位对齐。提示词逐字保留，用 `promptDigest` 验收 |
| 计划与调度 | `GenerationPlanner`、`MemoryGenerationScheduler` | Host | 判据 3 | 高 | 入库水位、系统睡眠、"一天"的定义都要重新设计（P6、P7） |
| Agent 运行时 | `AmaiAgent`（预算、校验、结果封装、原生循环） | Host | 纯逻辑，只依赖契约 | 低 | 这是 Amai 内部的记忆引擎，不是未来独立的 AI Agent 调度与执行系统（§5.9） |
| 人物 | `AmaiStore/+People`、`+PersonMerge`；人物工具 | Host | 判据 3 | 低 | 已有 31 个测试可作规格 |
| 笔记 | `AmaiStore/+Notes` | Host | 判据 3 | 低 | — |
| Markdown / JSON 导出 | `AmaiMemoryMigration/MemoryExporter`；定时器在 `AppModel` | **拆分**：Host 渲染；落盘位置可以在 Host 或 Client | 输入全在 Host；输出是用户想在哪台机器上看到的目录 | 中 | 冲突检测的台账现在假设只有一个导出目标，要按目标分开记 |
| 旧 Markdown 导入与 v0.2.x 升级 | `AmaiUpgrade`、`MemoryImporter` | 不迁移 | 只服务于 v0.2.x 的升级，由最后一个 Swift 版本完成 | — | 需要规定：升级到新架构之前必须先经过 v0.3.x（§8.4） |

### 4.5 隐私与访问控制

| 功能 | 当前实现 | 归属 | 依据 | 难度 | 风险 |
|---|---|---|---|---|---|
| 采集时的排除与跳过 | `PrivacyPolicy`、`WindowPrivacy`、安全输入检测 | Client | 判据 1、2、4 | — | 排除名单用户可能希望跨设备一致：由 Host 下发配置，设备执行（§5.7） |
| 隐私等级的存储、继承、传播 | `AmaiStore/+DerivedPrivacy`、`+Lifecycle` | Host | 判据 3 | 低 | 17 个测试可作规格 |
| L0–L3 按需分类 | `AmaiPrivacy/PrivacyClassificationService`，三个进程内实例 | Host（单一实例） | 判据 3；顺带消除三处并发写与旁路进程调用云端模型 | 中 | 分类标准与提示词逐字保留 |
| 访问主体与授权 | `AccessPrincipal`（调用方传入）；`access_grant` 表 | Host；主体由鉴权得出 | P4 | 中 | 新增"设备"这一层身份；授权的真相统一到数据库 |
| 读取时的过滤与图像遮挡 | `AmaiStore/+Access`、`ImageMasking` | Host | 现有原则：访问权限由后端执行 | 中 | SQL 版与内存版两处过滤都要保持 |
| 外发闸门（发给云端模型之前） | `AmaiCore/EgressGate`、`GatedChatModel` | Host | 闸门要紧贴模型调用的位置 | 中 | 规则与脱敏共用，同样受正则方言影响 |
| 助手外发截图的检查 | `AmaiBridge/EgressImageScreening`（先识别文字再涂黑） | Client | 判据 2：输入是未脱敏的实时截图 | — | — |

### 4.6 模型

| 功能 | 当前实现 | 归属 | 依据 | 难度 | 风险 |
|---|---|---|---|---|---|
| 模型编排（循环、提示词、工具、预算） | `AmaiAgent`、`AmaiMemoryAgent`、`AssistantSession` | Host | 判据 3 | 中 | — |
| 云端模型客户端 | `AmaiCloud`（Anthropic、OpenAI 兼容） | Host | 调用方在 Host | 低 | 重试逻辑不要照搬现有缺陷（Q2） |
| Claude 订阅（CLI 子进程） | `ClaudeCodeExecutor` + 内部 MCP 入口 + 转接进程 | Host | 调用方在 Host | 中 | CLI 必须装在 Host 所在的机器并已登录（D7、V6） |
| ChatGPT 订阅 | `ChatGPTSession`、SIWC、回环登录 | Host 持有令牌；登录界面在 Client | 令牌只能有一个持有者 | 中 | 条款是否允许常驻服务持有（V10） |
| 本地模型推理 | `AmaiInference`（MLX，进程内） | **独立**：本地推理服务 | Go 无法内嵌 MLX；推理与 Host 生命周期解耦 | 高 | 前缀缓存与交互式优先原来靠进程内单例，要在服务接口上重新表达（V7，未验证） |
| 向量模型 | `MLXTextEmbedder` | **独立**：同上，经 embeddings 接口 | 查询向量与库内向量必须同一模型 | 中 | 换实现时重建向量并打版本标记 |
| 模型下载与管理 | `LocalModelDownloader`、`LocalModelCatalog` | 跟随推理服务 | — | 中 | — |
| 凭据存放 | `KeychainStore` | Host | 调用方在 Host | 中 | Go 的钥匙串库在 macOS 上保护强度低于现状（V9） |

### 4.7 检索、助手、对外接口

| 功能 | 当前实现 | 归属 | 依据 | 难度 | 风险 |
|---|---|---|---|---|---|
| 感知数据、活动、记忆、人物的全文检索 | `AmaiStore` 的四张 FTS5 表 + `SearchTerms` 应用层分词 | Host；分词是**契约** | 判据 3 | 中 | 分词要与旧索引一致，或迁移时重建四张索引表（它们可重建） |
| 助手的记忆检索 | `MemoryRecall`、`DatabaseMemorySource`、`MemoryIndex`（设备侧索引，全量同步） | Host | 数据与授权都在 Host；顺带解决 P12 与 Q4 | 中 | 检索参数（权重、MMR、时间衰减）原样保留，用问答评价项验收 |
| 助手的会话与提示词组装 | `AssistantSession`、`ContextBuilder` | Host | 模型调用与记忆块都在 Host | 中 | 本地模型的缓存预填充（面板唤出时预热）要有对应的接口 |
| 交互式读屏、选区、热键、聊天面板 | `LiveContextReader`、`AccessibilityReader`、`SelectionCopier`、`HotKeyManager`、聊天界面 | Client | 判据 1、4 | — | 屏幕上下文作为请求的一部分发给 Host，先在设备上脱敏 |
| 对话记录 | `ChatSessionStore`（`index/assistant.sqlite`） | Host【建议】 | 换设备后能看到历史；时间段删除能一并处理 | 低 | 是否跨设备由你决定（D12） |
| 对外 MCP | `amai-mcp` 直接开库 | Host 提供；stdio 入口是薄转发 | P4 | 中 | 规范版本在一年内变过一次（有状态改无状态），要同时接受新旧客户端 |
| 界面的数据访问 | 约 70 个闭包绑定 `AmaiDatabase` | **契约**：Host 的查询与管理 API | — | 中 | 界面现在直接使用存储层的类型，要换成协议生成的类型 |
| 主窗口、设置、引导、菜单栏 | `AmaiMemoryUI`、`Amai` | Client | 判据 1 | 中 | 界面技术栈未定，本报告不预设 |

### 4.8 定时任务与后台任务

| 任务 | 当前位置 | 归属 |
|---|---|---|
| 采集触发、原始缓冲清理、电源档位刷新、事后识别 | 感知层 / Bridge | Client |
| 发件箱上传、与 Host 的心跳和配置同步 | 不存在 | Client（新增） |
| 记忆生成调度 | `MemoryGenerationScheduler` | Host |
| 文本与图像的保留清理、孤儿图像清扫、完整性检查、L4 规则重检 | `AppModel` | Host（清扫改为周期执行） |
| Markdown 导出 | `AppModel` | Host |
| 检索索引同步与向量补算 | 助手会话按需触发 | Host（后台任务） |
| 数据库备份 | 不存在（只有升级时的快照） | Host（新增） |
| 应用更新检查 | `UpdateController` | Client 与 Host 各自检查自己 |
| 界面状态轮询（2 秒） | `AppModel` | Client 订阅 Host 的状态流 |

### 4.9 归属总览

```text
Client（每台设备）                         契约（双方共享）                    Host（唯一）
─────────────────────────────           ─────────────────────────         ─────────────────────────────
采集：触发 · 截图 · 窗口 · AX · OCR        Protobuf 消息与服务定义             摄入：校验 · 幂等 · 墓碑 · 高水位
原始缓冲（未脱敏，短期）                    已封装批次的格式                    去重与感知数据持久化
事后识别                                  脱敏规则集（带版本的数据文件）        等级 · 授权 · 按主体过滤 · 图像遮挡
封装：凭据脱敏 · L4 检测 · 图像永久脱敏     L4 规则集                          概览（上下文构建）
发件箱与上传                              检索分词规范                        记忆生成：调度 · Agent · 写入校验
采集控制（暂停、排除）                      一致性测试向量                      人物 · 笔记 · 来源关联
交互式读屏 · 选区 · 热键                    协议版本与能力握手                  按需隐私分类
外发截图的本机检查                                                           检索 · 助手会话与模型编排
界面                                                                        对外 MCP · 导出 · 备份 · 定时任务
                                                                            模型编排 → 云端 API / CLI / 本地推理服务
独立服务：本地推理（macOS 上是现有的 MLX 运行时；其他平台是 llama-server 或 Ollama）
```

---
## 5. 目标架构及数据流

本章全部是【建议】。技术选型的对比依据在 §6。

### 5.1 目标架构图

```mermaid
flowchart LR
  subgraph C1["Client（macOS，现有 Swift 代码）"]
    direction TB
    P1["感知<br/>触发·截图·窗口·AX·OCR"]
    R1[("原始缓冲<br/>未脱敏·短期")]
    S1["封装 Sealer<br/>凭据脱敏·L4 检测<br/>图像永久脱敏"]
    O1[("发件箱<br/>只存已封装的批次")]
    U1["上传器"]
    L1["交互式读屏<br/>选区·热键"]
    UI1["界面"]
    P1 --> R1
    P1 --> S1 --> O1 --> U1
    R1 -->|"事后识别"| S1
  end

  subgraph C2["Client（其他设备）"]
    direction TB
    P2["感知（平台实现）"] --> S2["封装"] --> O2[("发件箱")] --> U2["上传器"]
    UI2["界面"]
  end

  subgraph H["Host（Go，单进程）"]
    direction TB
    TR["传输层<br/>鉴权 → 访问主体<br/>版本握手"]
    IN["摄入<br/>复检·幂等·墓碑·高水位"]
    STO["存储<br/>去重·等级·授权·过滤<br/>生命周期·概览·检索"]
    MEM["记忆生成<br/>调度·Agent·写入校验"]
    PRV["按需隐私分类"]
    AST["助手<br/>检索·上下文·会话"]
    API["查询与管理 API<br/>变更流"]
    XMCP["对外 MCP"]
    JOB["定时任务<br/>保留·清扫·导出·备份"]
    LLM["模型接口<br/>外发闸门"]
    TR --> IN --> STO
    TR --> API --> STO
    TR --> AST --> STO
    MEM --> STO
    PRV --> STO
    JOB --> STO
    XMCP --> STO
    MEM --> LLM
    PRV --> LLM
    AST --> LLM
  end

  DB[("amai.sqlite<br/>+ blobs/")]
  INF["本地推理服务<br/>(macOS: MLX sidecar<br/>其他: llama-server / Ollama)"]
  CLOUD["云端模型 API"]
  CLI["claude CLI"]
  AG["外部 Agent"]
  SHIM["amai-host mcp<br/>(stdio 薄转发)"]

  U1 -->|"SubmitBatch / PUT blob"| TR
  U2 --> TR
  UI1 <-->|"查询·管理·变更流"| TR
  UI2 <--> TR
  L1 -->|"屏幕上下文（已脱敏）"| TR
  STO <--> DB
  LLM --> INF
  LLM --> CLOUD
  LLM -->|"子进程"| CLI
  CLI -->|"内部 MCP 端点 + 一次性令牌"| MEM
  AG -->|"stdio"| SHIM -->|"令牌"| XMCP
  AG -->|"Streamable HTTP + 令牌"| XMCP
```

一句话概括边界：**未脱敏的数据不离开采集设备；唯一的真相只在 Host；两者之间只有契约。**

### 5.2 设计原则

1. **延续"主干不含模型"。** 设备上的采集、封装、上传，Host 上的摄入、存储、检索，都不依赖任何模型。模型不可用时感知数据照常保存并可检索。
2. **未脱敏数据到设备为止**（ADR-0020）。取代现在的"到 Bridge 为止"。原始缓冲仍是设备上唯一的未脱敏落盘位置；发件箱只存封装后的批次。L4 的语义不变：L4 内容带着判定结果上传到可信的自托管 Host，由 Host 复检、存储并执行访问控制。
3. **Host 是唯一写者。** 没有任何其他进程打开数据库文件。对外 MCP、命令行工具、评测都经 Host 的接口。
4. **访问主体由鉴权得出。** 请求体里不携带"我是谁"。
5. **上报路径幂等且无状态。** 任何批次可以安全重发；Client 可以在任何时刻崩溃。
6. **Host 与 Client 独立升级。** 契约有版本，握手协商能力；Host 向后兼容旧 Client。
7. **同机部署是默认形态，不是特例。** 现有 macOS 用户的体验不应变差：一次安装，自动配对，Host 随登录启动。

### 5.3 契约：服务划分

Protobuf 包 `amai.v1`，按职责分成几个服务。下面是职责划分，不是最终的接口定义；字段级设计在阶段一完成（§8）。

| 服务 | 调用方 | 主要方法 | 说明 |
|---|---|---|---|
| `SessionService` | 所有 Client | `Hello`、`Heartbeat` | 版本握手、能力协商、时钟偏移估计；心跳的响应里带配置版本号与待执行的指令 |
| `PairingService` | 新设备、owner 界面 | `CreatePairingCode`、`Pair`、`ListDevices`、`RevokeDevice` | §6.2 的流程 |
| `IngestService` | 采集端 | `SubmitBatch`、`CompleteRecognition`、`ReportGap`、`GetSyncState` | 全部是 Unary；图像另走 `PUT /v1/blobs/{sha256}` |
| `ObservationService` | owner 界面 | 检索、详情、调整等级、预览删除、删除时间段 | 对应现在的 `ObservationBrowserEnvironment` |
| `ActivityService`、`MemoryService`、`NoteService`、`PeopleService` | owner 界面 | 现有约 60 个读写方法 | 对应 `MemoryManagementEnvironment` 与 `PeopleEnvironment` |
| `PrivacyService` | owner 界面 | 授权的读写、统计、保留期限 | 对应 `PrivacySettingsEnvironment` |
| `AssistantService` | 带助手的 Client | `PrepareTurn`、`Ask`（服务端流）、会话列表与删除 | 屏幕上下文随请求上传 |
| `SettingsService` | owner 界面 | Host 侧配置、模型来源、设备侧配置的下发 | 配置带版本号 |
| `StatusService` | owner 界面 | `GetStatus`、`ListChanges`、`WatchChanges`（服务端流） | 取代 2 秒轮询 |
| `ExportService` | owner 界面 | 渲染 Markdown / JSON 并以流返回 | Client 自己落盘 |
| 图像 | — | `GET /v1/observations/{id}/image` | 按主体遮挡后返回 |
| 对外 MCP | 外部 Agent | 现有 6 个只读工具 | 独立的端点与令牌体系 |
| 内部 MCP | Claude Code CLI | 记忆生成的工具目录 | 每次运行一个一次性令牌，只在本机 |

**已封装批次（`SealedBatch`）相对 `CaptureBatch` 的变化**：

| 方面 | `CaptureBatch`（现状） | `SealedBatch`（建议） |
|---|---|---|
| 文字 | 未脱敏；L4 的块照常带上 | 已脱敏，带规则集版本；每个块与标题带 L4 的判定结果与检测规则版本（L4 的块照常包含在内） |
| 图像 | 未脱敏 JPEG 内联 | 已永久脱敏（凭据行与密码框，与现状相同；L4 的行由 Host 在读取时按主体遮挡）；只带内容哈希、格式、尺寸、脱敏版本、像素摘要 |
| 沿用的识别结果 | 按值整份重带 | 按内容哈希引用；Host 回"不认识"时 Client 重发 |
| 设备 | 无 | 设备标识由连接身份决定，不放在消息体里；消息体带设备序号 |
| 时间 | 墙钟 + 本机单调钟 | 墙钟、时区、单调钟、开机标识（单调钟只在同一次开机内可比） |
| 平台字段 | `displayId`、`windowId`、`pid`、`bundleId`、Quartz 坐标 | 抽象为"面"的不透明本机标识加归一化坐标；应用标识分为平台与标识两部分；AX 角色为平台无关的枚举加原始值 |
| 待事后识别 | 带本机原始缓冲的路径与裁剪范围 | 只带状态；补做所需的信息留在设备上 |
| 被跳过的时段 | 有（只有原因） | 保留 |
| 模态 | 只有屏幕 | 预留模态字段（音频、移动端的应用使用记录等） |

### 5.4 设备注册与配对

原则（ADR-0026）：Hub 是账户与授权中心，Node 只代表用户发起管理请求；每台设备、每个 Agent 独立授权、独立吊销，没有连带吊销，也没有授权继承。

- **同机**：Host 在数据目录里放一个只有当前用户可读的引导令牌。同机的 Client 经 Unix socket 连接，Host 校验对端是同一用户并核对令牌，然后自动登记为一台设备。用户不需要做任何事。
- **其他设备**：App 之间由新设备发起、已配对的 owner 设备确认、在新设备上输入验证码（ADR-0027）；没有界面的 Node 用配对字符串（`amai-hub pair`），流程见 §6.2。两种都要有 owner 权限的一方同意。
- **角色**：`sensor`（只能上报、读自己的同步状态、删除自己上报的数据——ADR-0025）、`owner`（界面，可读写全部，对应现在的 `.owner` 与 `.user`）。一台设备可以同时有两种角色。手表一类的设备可以只有受限的查询角色，具体到做手表时再定。
  正常的 Amai App 默认同时有 `sensor` 与 `owner`，不区分本机与远程，也不要用户选择（ADR-0026）；只有一种角色的设备是没有界面的采集端、受限的设备与测试。
- **重新配对**：得到新的设备身份，角色由这次的配对码决定。旧发件箱保留，用户确认之后才恢复没有上传的数据（ADR-0026 第 4 条，[remote-app-plan.md](remote-app-plan.md) §2）。
- **吊销**：在设备表里标为已吊销，立即生效。吊销不删除该设备已上报的数据；是否一并删除由用户在界面上另行选择。
  入口是任何一台 owner 设备的「设备」页（`PairingService.RevokeDevice`），以及 Hub 本机的命令 `amai-hub devices list | revoke <标识>`：
  - 令牌、挑战与之后的登录一律被拒；正在处理的请求与开着的流中止，以 `unauthenticated` 结束；它签发而没有用掉的配对码作废。
  - 记在主数据库里，Hub 重启后仍然有效；从备份恢复时沿用恢复之前的吊销（恢复前的数据库读不出来时无从得知，命令会提示核对）。
  - 不连带吊销由它发起配对的设备与签发的 MCP 令牌（ADR-0026 第 2 条）；Hub 不记录这层关系，吊销有 owner 角色的设备时命令会提示逐个检查。
  - `local`（Hub 所在的机器）不能吊销。同机的 App 用设备密钥登录，被吊销后会经本地令牌自动重新登记：同一台机器、同一个用户本来就在信任边界之内。

### 5.5 上报、离线缓冲与重新同步

```mermaid
sequenceDiagram
  participant P as 感知
  participant S as 封装
  participant O as 发件箱 (SQLite)
  participant U as 上传器
  participant H as Host.Ingest
  participant D as 主数据库

  P->>S: CaptureBatch（未脱敏，仅内存）
  S->>S: 文字脱敏 · L4 检测 · 图像涂黑并编码
  S->>O: SealedBatch + 图像文件（device_seq 递增）
  Note over O: 到这里才允许落盘。<br/>封装失败的内容不进发件箱。
  loop 按 device_seq 顺序
    U->>H: PUT /v1/blobs/{sha256}（Host 已有则直接成功）
    U->>H: SubmitBatch(batch_id, device_seq, …)
    H->>H: 规则集复检（凭据、L4）
    H->>D: 一个事务：batch_id 幂等 → 墓碑检查 → 去重写入 → 推进高水位
    H-->>U: 结果 + 高水位 + 配置版本 + 待执行指令
    U->>O: 删除已确认的行
  end
  Note over U,H: Host 不可达：指数退避，持续重试。<br/>采集与封装不受影响。
```

**各种故障下的行为**：

| 故障 | 行为 |
|---|---|
| Host 不可达、网络中断 | 采集、封装照常；批次积在发件箱；界面显示"未同步到 Host"与积压量 |
| 发件箱达到上限 | 按策略丢弃并记录缺口，缺口作为一条缺口声明上报（D9：先丢图像保留文字，再丢最旧的整批；默认上限见阶段 5 的进度） |
| Client 崩溃 | 内存里尚未封装的批次丢失（与现状相同：未脱敏批次只在内存队列里）；已进发件箱的不丢；重启后从发件箱继续 |
| 上传成功但没收到确认 | 重发；Host 按 `batch_id` 去重，返回"已有" |
| Host 崩溃 | 事务保证批次要么完整写入要么没有；重启后先收尾中断的 Agent 运行记录（现有行为），游标不动 |
| Host 从备份恢复，高水位回退 | Client 的 `GetSyncState` 发现 Host 的高水位低于自己已删除的序号：这段数据已不可恢复，Host 记为缺口。备份频率因此是数据安全的一部分 |
| 批次被 Host 拒绝（校验失败、版本太旧） | 不可重试的错误进死信区并上报计数，不堵住队列 |
| 批次落在用户已删除的时间段 | Host 丢弃并在响应里说明；Client 同时清掉本机这段时间的原始缓冲 |
| Client 被吊销 | 上传被拒；Client 停止上传并提示，本机数据由用户决定去留 |
| Client 重新配对 | 旧发件箱保留；用户确认后以新的身份恢复，已送到的不重复、已删除的不重现（ADR-0026） |
| 协议版本不兼容 | Client 继续采集与缓冲，暂停上传，提示升级 |

**乱序与缺口**：去重以 `batch_id` 为准，`device_seq` 只用于发现缺口与排序。不强制按序到达，否则一个坏批次会卡住整台设备。

**事后识别**：批次先以"待识别"状态上报（AX 文字与元数据立即可用，与现状一致）；设备补做识别后发一条 `CompleteRecognition`。原始帧过期仍未补做的，设备上报失败。Host 另设超时，避免一台再也不上线的设备永远挡住记忆生成。

### 5.6 多设备时间线

**数据模型的变化**（在现有 schema 上追加，不改变已有列的含义）：

- 新增 `device` 表：标识、公钥指纹、名称、平台、角色、时钟偏移估计、高水位、最近活跃。
- `capture` 增加设备、设备序号、时区、开机标识、Host 接收时间。`observation` 经 `capture` 得到设备。
- 图像同屏去重的键加上设备。
- `context`（应用 + 窗口标题）与 `block`（内容块）**保持与设备无关**。

最后一条是有意的设计：同一段文字在两台设备的同一应用同一标题下出现时，是同一个内容块，只存一份、只分类一次、等级一致；而两条 `observation` 各自保留，如实记录两台设备都看到了它。跨平台时应用标识不同，自然是不同的上下文。

**多设备同时感知相同内容**：存储层按上面的规则去重。记忆生成层面，概览要能表达"这两台设备在同一时段各自在做什么"，并且让模型看得出哪些内容是重复出现的。概览加入设备维度是新的算法设计，不是移植；按 AGENTS.md 的约定，它的最终形态需要你参与确定，并用新增的多设备场景评测（§9.3）。

**数据晚到**（需求已确认，ADR-0021 第 7 条；补做算法暂不定稿）：一台离线两天的设备补传时，它的数据落在记忆生成游标之前。已确认的约束是晚到的数据必须参与记忆生成，不能永久停留在只入库的状态。

- 数据模型：Host 把受影响的时间范围记入待补做的集合；范围只在一次覆盖它的运行成功之后移除。
- 调度：记忆生成不无限等待离线设备。是否为正常的上传延迟留一个短的宽限期，在阶段 6 与补做算法一起确定。
- 补做运行如何结合已有的活动与记忆，是记忆算法的扩展，需要你参与确定并用 Benchmark 的一致性评价项验收。在它实现之前，待补做的范围持续累积并在界面上可见；阶段 6 的完成条件包含补做运行上线。

**"一天"的定义**【待确认，D11】：现在取进程的本地时区。建议每个批次带设备时区，Host 配置一个主时区用于日终运行与活动的归日，默认跟随最近有交互的设备。

**时钟偏移**：握手与心跳时估计每台设备的偏移。偏移超过阈值时在界面提示，并在墓碑与保留期的比较里使用校正后的时间。

### 5.7 配置与控制的下发

| 配置 | 真相在哪 | 说明 |
|---|---|---|
| 采集参数、原始缓冲上限、快捷键、界面语言、采集意图 | Client | 设备本机状态，离线可改 |
| 排除名单、窗口规则 | Host 下发，Client 执行；Client 可以有本机追加项 | 用户会希望跨设备一致；离线时用上次下发的版本 |
| 记忆模型、记忆语言、保留期限、授权、记忆生成开关 | Host | 界面经 `SettingsService` 修改 |
| 助手的访问授权 | Host 数据库 | 不再以配置文件为源 |

Host 的配置带版本号。Client 在每次上报的响应或心跳里看到版本变化就重新拉取。不需要同步引擎。

**暂停采集**是设备本机的控制，必须离线可用。"暂停所有设备"是 Host 下发的指令，离线设备在下次联系时才收到；界面要如实显示哪些设备尚未确认。

**时间段删除**：Host 写墓碑并删除自己的数据（现有流程）；同时向每台设备下发删除指令，设备清自己的原始缓冲与发件箱。离线设备未收到指令期间补传的数据由墓碑拦下。只有 `sensor` 的设备也可以删除一个时间段，范围限于它自己上报的数据，墓碑只对它生效（ADR-0025）。

**同机时的资源避让**：现在"能否做重活"同时看电源与助手是否在用（P8）。拆开后，Client 自己决定本机的识别是否推迟；同机的 Client 向 Host 上报运行时提示（电源档位、用户是否正在与助手交互），Host 据此推迟记忆生成。Host 部署在独立机器上时不需要这些提示。Host 自己负责检测本机是否睡眠过（现有的"系统睡过则不启动运行"逻辑）。

### 5.8 助手的数据流

```mermaid
sequenceDiagram
  participant U as 用户
  participant C as Client（面板·读屏）
  participant H as Host.Assistant
  participant S as 存储
  participant M as 模型

  U->>C: 快捷键
  C->>C: 读焦点、选区、前台窗口截图并识别（本机隐私策略）
  C->>C: 屏幕文字脱敏
  C->>H: PrepareTurn（屏幕上下文）
  H->>S: 同步检索索引、预热
  H->>M: 预填充缓存（本地模型时）
  U->>C: 提问
  C->>H: Ask（问题；屏幕没变则引用已准备的上下文）
  H->>S: 按助手主体检索记忆；命中未分类内容时按需分类
  H->>H: 组装提示词 → 外发闸门
  H->>M: 流式生成
  M-->>H: 增量
  H-->>C: 服务端流（增量 + 来源）
  Note over C,H: 取消流即取消生成。<br/>"带上屏幕"的截图在 Client 完成涂黑后上传。
```

延迟预算的变化：现在助手与存储、模型同进程。拆开后每轮多一次往返；同机经 Unix socket 可以忽略，局域网内是毫秒级。面板唤出时的预热（读屏、预填充）保留，用户打字的时间仍然用来做准备。

Host 不可达时助手不可用。是否提供"只用当前屏幕、不带记忆"的降级，取决于本地推理服务的具体形态，留到 V7 验证之后。

### 5.9 Amai Host 与 AI Agent 系统的边界

未来的 Agent 系统是独立的系统，部署位置不必与 Host 或 Client 一致。**本次重构不考虑它的架构、接口、事件订阅或主动式能力**（ADR-0019 第 11 条）。

需要说明的只有一点，避免名称混淆：Host 里的 `agent` 模块是记忆生成专用的运行时（固定的工具目录、固定的任务、宿主强制的预算与访问主体），它是现有 `AmaiAgent` 的对应物，不是 Agent 系统的一部分。

### 5.10 部署形态

| 形态 | Host 在哪 | 典型用户 | 说明 |
|---|---|---|---|
| 一体（默认） | 与桌面 Client 同机，随 Client 安装 | 现有 macOS 用户 | 安装包内带 Host 二进制，登记为用户级的登录启动项；经 Unix socket 通信 |
| 家用主机 | 一台常开的 Mac、PC 或小主机 | 多设备用户 | 独立安装 Host；其他设备经局域网或覆盖网络连接 |
| 仅 Client | 手机、手表 | — | 必须有一台 Host |

Host 以当前用户身份运行，不装成系统级服务：数据在用户目录里，钥匙串与 Claude Code 的登录态也是用户级的。Syncthing 的文档对桌面用户给出的是同样的建议。

各平台的系统能力差异不在 Host 里处理。契约的 `Hello` 握手里 Client 声明自己的能力（有无窗口级信息、有无辅助功能文字、能否后台采集、有无图像），Host 与界面据此展示与评估，而不是假设每台设备都像 macOS。

---
## 6. 关键技术选型及备选方案对比

本章的版本号、维护状态均为 2026-12-15 联网查得，标注为【调研】；凡调研未能从一手来源确认的，标为【未查证】。推荐结论是【建议】，需要你确认后才成为决策。本机没有 Go 工具链，本章所有结论都没有经过实测，需要实测的项集中列在 §6.10。

### 6.1 Host–Client 通信协议

| 方案 | 多语言代码生成 | 流式 | Apple 平台（含 watchOS、后台上传） | 调试 | 主要问题 |
|---|---|---|---|---|---|
| **Protobuf + Connect RPC** | Go / TS / Swift / Dart 稳定；Kotlin 为 Beta（0.x）；Rust pre-1.0；C# 走 gRPC | 服务端流、客户端流、双向流 | Unary 是普通 HTTP POST，可走 URLSession，HTTP/1.1 可用 | `curl` + JSON 可直接调用 | Kotlin、Rust 实现未到 1.0；connect-swift 半年发一版 |
| gRPC（grpc-go） | 官方覆盖最广 | 四种 | grpc-swift-2 只有 SwiftNIO 传输，不走 URLSession，watchOS 与后台上传基本不可用 | 需专用工具 | Apple 平台受限；穿反向代理配置多 |
| REST + OpenAPI | 各语言都有，质量参差 | 只能另行约定 SSE / NDJSON | 处处可用，后台上传天然契合 | 最好 | 流式与二进制没有统一契约；兼容性检查弱于 `buf breaking` |
| WebSocket + JSON / JSON-RPC | 无标准代码生成 | 双向 | watchOS 上通常不可用 | 中 | 关联、重连、背压、版本化全部自建 |
| Twirp | 仅 Go 官方 | 无 | 可用 | 好 | 2022 年后无发版 |
| Cap'n Proto | Go 仍为 alpha | 有 | 差 | 差 | 语言覆盖不足 |
| MQTT | 无契约 | 发布订阅 | 可用 | 中 | 需要 broker，属于不必要的中间件 |

【调研】connect-go v2.2.0、connect-es v2.4.1、connect-swift 1.2.3（支持 watchOS 6 起）、connect-kotlin v0.10.0（Beta）、connect-rust v0.10.0；来源：<https://connectrpc.com/docs/introduction>、各仓库 releases。

**【建议】Protobuf 作为唯一契约，Host 用 connect-go 提供 RPC，图像走独立的 HTTP 端点。**

- connect-go 的同一个 handler 同时提供 Connect、gRPC、gRPC-Web 三种协议。某个语言的 Connect 客户端停更时，那个 Client 可以退到 gRPC，Host 不需要改。这一点直接对应"Client 技术栈尚未决定"的现状：协议不会反过来限制 Client 的语言选择。
- 上报路径只用 Unary RPC。手表、后台会话、HTTP/1.1 代理都能用，重试语义也最简单。
- 流式只用服务端流（订阅变更、模型的流式输出），并且只作为加速通道：断开后靠游标重新拉取，不依赖流的可靠性。
- 这与 OpenTelemetry 的 OTLP 是同一个形状（一份 protobuf、gRPC 与 HTTP 两种传输、带重试的上报端），是"设备端采集器向中心上报"最成熟的先例。

次选是 REST + OpenAPI：任何语言零依赖即可调用，但流式与二进制要另立约定，schema 兼容性也没有机器检查。

**图像传输**：单张图像只有几十到几百 KB，不需要 tus 或分块上传。用内容寻址的 `PUT /v1/blobs/{sha256}`，Host 已有则直接成功（Immich 用校验和判重是同一做法）。批次里只放哈希。先传图像再传批次，Host 上就不会出现引用了不存在图像的批次。

**同机通信**：Unix domain socket（macOS / Linux）或 named pipe（Windows），用文件权限与对端凭据限制为同一用户。回环 TCP 作为备选，必须带令牌（本机其他进程都能连回环端口）。

### 6.2 设备配对、身份认证与授权

| 方案 | 防中间人 | 吊销 | 实现复杂度 | 结论 |
|---|---|---|---|---|
| **每设备长期密钥 + TLS 双向指纹固定 + 二维码带外配对** | 是（指纹经带外通道传递） | 删设备表项 | 中 | 推荐 |
| 自建 CA 签发设备证书（mTLS） | 是 | 需 CRL 或短期证书 | 高 | 验证方只有一个 Host，CA 只增加续签与吊销的复杂度 |
| PAKE 短码配对（SPAKE2 等） | 是 | — | 高（每种 Client 语言都要有可靠实现） | 只在无摄像头、只能手输短码时才值得做，列为后续可选 |
| Noise 协议 | 是 | — | 高 | 脱离 HTTP 栈，与 §6.1 冲突 |
| OAuth 设备授权（RFC 8628） | 不解决局域网内如何信任 Host | — | 中 | 交互形式可借鉴（Host 侧确认新设备） |
| 纯 bearer token | 否（通道不可信时） | 删令牌 | 低 | 只在通道已可信时使用（同机 socket、MCP 本地令牌） |

**【建议】流程**：

1. Host 首次启动生成密钥与自签证书，Host ID 是证书公钥的 SHA-256。
2. 已配对的 Client 界面（或 Host 的命令行）显示二维码，内容是 Host 地址候选、Host 指纹、一次性配对令牌（高熵、几分钟过期、单次使用）。
3. 新 Client 扫码后生成自己的密钥对，用固定了 Host 指纹的 TLS 连接提交令牌与自己的公钥。
4. Host 把设备写入设备表（指纹、名称、平台、角色、创建与最近活跃时间）。此后每个请求由 Host 的拦截器从设备身份得出访问主体。
5. 给做不了客户端证书的环境留一条路：用设备私钥签名换取短期访问令牌。

**授权模型的变化**（现状见 §3.2 问题 P4）：今天访问主体是调用方自己传入的枚举值，存储层信任它。Host 化之后主体必须由鉴权结果得出，不再由请求体声明。设备角色至少分三种：只上报（sensor）、可查询与管理（owner 界面）、外部 Agent（经 MCP 令牌，对应现有的 `external:<name>` 主体与授权表）。授权由 Hub 保存与执行，彼此独立，App 默认同时有前两种（ADR-0026）。

【未查证】自签证书指纹固定在 iOS 后台会话与 watchOS 上是否可行，调研没能读到 Apple 官方页面正文，是整个方案里最需要先做原型的一点。设备密钥若要放进硬件安全模块，应选 P-256 而不是 Ed25519（这条来自调研方的既有知识，未重新查证）。

### 6.3 连接拓扑

| 场景 | 做法 |
|---|---|
| 同机 | Unix socket / named pipe，自动配对（见 §5.4） |
| 局域网 | Client 保存 Host 的有序地址列表，逐个尝试，一律用 Host 指纹校验。mDNS / DNS-SD 只当作地址提示，不作为信任依据 |
| 远程 | 不自建中继与打洞。推荐用户使用 Tailscale / WireGuard 一类的覆盖网络，Host 地址就是覆盖网络里的地址 |

【调研】Immich、Home Assistant、Jellyfin 的官方文档都把 VPN / 覆盖网络列为远程访问的安全路线，都不建议直接暴露端口。Go 的 mDNS 库：grandcat/zeroconf 已停止维护（最近提交 2023-01）；hashicorp/mdns v1.0.7 有维护但功能简单；brutella/dnssd 功能最合适但只有单一维护者。Apple 与 Android 的 Client 用各自的原生发现 API。

### 6.4 离线缓冲与重新同步

这是"追加型遥测上报"问题，不是"协同编辑"问题：感知数据只增不改，Host 是唯一真相，Client 只需要把自己产生的批次可靠送达。

**【建议】设计**（细节见 §5.5）：

- Client 侧用本地 SQLite 做发件箱（outbox）。每行一个已封装的批次：`batch_id`（UUIDv7，幂等键）、`device_seq`（每设备单调递增）、序列化后的 protobuf、引用的图像哈希。
- Host 侧每设备记录高水位。`SubmitBatch` 在一个事务里按 `batch_id` 去重、写入、推进高水位。现有存储层已经按 `capture.id` 幂等（`Sources/AmaiStore/AmaiDatabase+Observations.swift:21-23`），这条不变式直接成为协议语义。
- 至少一次投递加 Host 去重。重试分类沿用 OTLP（网络错误与 408 / 429 / 502 / 503 / 504 可重试，其余 4xx 进死信区并上报）。不沿用 OTel 默认的 300 秒放弃：离线几天是正常状态，只因容量或保留期放弃。
- 发件箱必须有容量上限。丢弃时记录缺口并上报，让时间线显示"此处有缺口"。

| 备选 | 现状【调研】 | 结论 |
|---|---|---|
| CRDT（Automerge、Yjs） | 活跃 | 不需要：没有多方并发编辑同一份数据 |
| cr-sqlite | 2024-01 之后无发版 | 不采用 |
| ElectricSQL | 现为 Postgres 的只读路径同步 | 不适用 |
| PowerSync | 需要 Postgres / MongoDB 等后端 | 不适用 |
| Litestream | 活跃 | 可用于 Host 数据库的备份，与同步无关 |

只有在"Client 离线时也要编辑记忆"或"出现多个 Host"时才需要重新考虑同步引擎。离线编辑已确认暂不支持（ADR-0019）。

**时钟**：不引入混合逻辑时钟。每个批次记录设备墙钟时间、设备时区、设备单调钟读数；Host 记录接收时间并估计每台设备的时钟偏移。现状里墓碑与保留期都按墙钟比较（§3.2 问题 P7），多设备下偏移估计要参与这两处判断。

### 6.5 协议版本管理

- 包名带主版本（`amai.v1`）。CI 跑 `buf breaking`（至少 WIRE_JSON 档），破坏兼容的修改在合并前被拦下。
- 连接建立时做一次 `Hello` 握手：单调递增的协议版本整数（Tailscale 的 CapabilityVersion 是同一做法）、能力列表、双方各自的最低支持版本。
- 兼容策略：Host 先升级，并向后兼容旧 Client（Kubernetes 的版本偏差策略是同一形状）。被要求升级的 Client 仍然继续本地采集与缓冲，只是暂停上传。
- 这替代了现状里的隐式版本锁：`amai-mcp` 要求数据库已应用的迁移集合与自己的二进制完全相等，否则整个不可用（`Sources/AmaiStore/AmaiDatabase.swift:66-67`）。

### 6.6 数据库与存储

**【建议】保留 SQLite，不换数据库。** 依据：

- 单用户、单 Host、单写者，数据量是每天数万到数十万行文本块，SQLite 的 WAL 完全够用。
- 现有 schema 的 30 张表、52 条存储层不变式（§2.5）都是用手写 SQL 实现的，没有用 GRDB 的查询 DSL、`ValueObservation`、自定义函数或自定义 tokenizer。SQL 语句基本可以原样搬到 Go。
- 全文检索的中日文分词在应用层完成（`Sources/AmaiCore/SearchTerms.swift`），FTS5 用的是内置 `unicode61`，对驱动没有特殊要求。
- 换成 Postgres 会给每个用户增加一个要运维的数据库服务，与"不引入不必要的基础设施"相悖，也得不到任何当前需要的能力。

**Go 的 SQLite 驱动**：

| 驱动 | 实现 | 现状【调研】 | 评价 |
|---|---|---|---|
| **modernc.org/sqlite** | C 源码转译为 Go，无 cgo | v1.64.1（2026-12-02），SQLite 3.54.1，近三个月 9 个版本 | 推荐为默认：纯 Go，三平台交叉编译无负担；PocketBase 在用 |
| mattn/go-sqlite3 | cgo | v1.14.55，SQLite 3.55.0，FTS5 需 build tag | 最成熟；作为 build tag 可切换的后路 |
| ncruces/go-sqlite3 | Wasm 构建再翻译成 Go | v0.39.0，仍是 0.x | 可用 Go 写 FTS5 tokenizer；VFS 是 Go 重写的，成熟度低一些 |
| zombiezen、crawshaw | — | 2025-05 之后无发布 / 停在 2020 | 不采用 |

Syncthing 2.x 从 LevelDB 迁到 SQLite 后正是"cgo 构建用 mattn、非 cgo 构建用 modernc"的结构，是这条路线的直接先例。

【未查证】modernc 的文档没有明说 FTS5 默认启用，也没有确认 `contentless_delete=1`（需要 SQLite ≥ 3.43，捆绑版本满足）。这是第一批原型验证项。

**数据访问层**：`database/sql` + sqlc 生成类型安全的查询；FTS 与动态拼接的 SQL 手写；迁移自写版本表。不用 ORM：这套 schema 的价值在精确的事务边界与 SQL 层的访问过滤，ORM 会把它们藏起来。

**静态加密**：现在不做（ADR-0014 的既有结论）。驱动层的加密 VFS 都太新（modernc 的 `vfs/xts` 2026-12-01 才加入；ncruces 的同类功能 2026-11 刚修过 WAL 下的数据损坏）。Host 部署在用户自己的机器上时继续依赖系统的全盘加密。

### 6.7 图像格式

现状：主数据库只存 HEIC（质量 0.5），由 ImageIO 编码；读取时按访问主体解码、涂黑、再交付（`Sources/AmaiStore/ImageCodec.swift`、`ImageMasking.swift`）。

Go 生态的 HEIC 现状【调研】：`gen2brain/heic` 等三个仓库在 2026-11-26 被作者归档；替代的纯 Go 实现 `gen2brain/h265` 只有 38 个 star、没有发布版本，README 声明不授予 HEVC 专利权利；cgo + libheif 可用但引入 LGPL 动态库并破坏纯 Go 交叉编译。

| 选项 | 说明 | 代价 |
|---|---|---|
| A. 保留 HEIC，Host 用纯 Go 解码 | Apple 设备硬件编码最省电、体积最小 | 依赖一个很年轻的单人维护库；必须先通过解码正确性、性能与抗畸形输入的验证 |
| B. 规范格式改为 JPEG | 标准库即可编解码，零风险 | 体积估计是 HEIC 的 1.5–2.5 倍（未测）；图像默认只保留 30 天，增量有上限 |
| C. 遮挡在 Client 封装时一次做完，Host 永不解码 | Host 不需要任何图像编解码 | 按访问主体的动态遮挡做不了（不同主体看到的遮挡范围不同），与现有访问模型冲突 |

**【建议】**协议里图像格式是每张图的属性，不是全局假设；Host 入库不转码，遮挡后的输出统一用标准库编码 JPEG。规范格式在选项 A 与 B 之间由原型验证决定：A 的验证不通过就用 B。旧库里已有的 HEIC 无论选哪条都要能读，验证不通过时由迁移工具在 macOS 上用现有 Swift 代码批量转码一次。

与格式无关的一点已由 ADR-0020 决定：图像沿用现有做法，设备上永久涂掉凭据行与密码框，L4 的行留在图像里并由 Host 在读取时按主体遮挡。Host 因此必须能解码图像。

阶段 0 的验证结果（E18 V5）：纯 Go 解码 ImageIO 产出的 HEIC 在 5 个样本上全部成功，选项 A 保留为优先方案。

### 6.8 模型调用机制

Host 不内嵌推理。Go 没有成熟的 MLX 绑定；内嵌 llama.cpp 需要 cgo 与每个平台的 GPU 后端，抵消了选 Go 的理由。

**【建议】Host 持有"模型编排"（Agent 循环、提示词、工具、预算、外发闸门），经一个 Provider 接口调用模型。** 四种既有来源的落点：

| 来源 | 现状 | Host 化之后 |
|---|---|---|
| API Key（Anthropic、OpenAI 兼容） | App 进程内的 HTTP 客户端 | Host 直接调用。官方 `anthropic-sdk-go`、`openai-go` 都是周更且有破坏性改动，包在自己的接口后面 |
| Claude 订阅（Claude Code CLI） | App 起 `claude -p` 子进程，CLI 再起 `amai-agent-relay`，经 Unix socket 连回 App 里的内部 MCP 入口 | Host 起 CLI 子进程，MCP 配置指向 Host 的内部端点并带一次性令牌。**CLI 必须安装并登录在 Host 所在的机器上** |
| ChatGPT 订阅 | 令牌轮换，只能有一个持有进程 | Host 是唯一持有者（顺带解决现状里旁路进程刷新令牌使 App 令牌失效的问题）。登录流程需要浏览器，由 Client 界面发起、Host 完成 |
| 本地模型（MLX） | 进程内，记忆生成与助手共享一份权重，交互式优先 | 作为独立的本地推理服务，Host 经 OpenAI 兼容的 HTTP 接口调用 |

本地推理服务的候选【调研】：

| 候选 | 现状 | 评价 |
|---|---|---|
| **现有 Swift MLX 运行时包成 macOS 专属的 sidecar** | 代码已有，行为已验证 | 推荐用于 macOS：模型加载、视觉预处理、前缀缓存、Gemma 工具调用修复原样保留 |
| Ollama | v0.40.22；v0.19 起在 Apple Silicon 上支持 MLX（只有 safetensors 模型走 MLX） | 跨平台、自带服务安装与模型管理；版本节奏极快，行为会漂移 |
| llama.cpp `llama-server` | 功能最全（缓存、并发、embedding、rerank） | 最透明，Linux / Windows Host 的默认候选 |
| LM Studio（llmster） | 有无界面守护进程 | 闭源 |
| `mlx_lm.server`（Python） | 文档自称不建议用于生产 | 不采用 |

注意："OpenAI 兼容"只是线格式兼容。各后端的聊天模板、工具调用解析、图像 token 预算、思考内容处理都不同。换后端必须用 Benchmark 的记忆生成与问答评价项重新测，并把（后端、版本、模型）记进每次运行的诊断信息。ADR-0002 当年否决"经 HTTP 接入 Ollama"的理由之一是 KV cache 不可控；sidecar 方案保留了自己的缓存逻辑，这条理由不适用于它，但适用于 Ollama。

**向量检索**：先用纯 Go 暴力检索（现状也是暴力余弦，`Sources/AmaiMemory/MemoryHybridSearch.swift:259-280`）。sqlite-vec 仍在 pre-v1 且 7 个月没有发布。向量属于可重建数据，换向量模型时重建并打版本标记。

### 6.9 MCP

【调研】官方 `modelcontextprotocol/go-sdk` v1.9.1，v1 起承诺 API 兼容，支持 stdio 与 Streamable HTTP。MCP 规范当前修订为 2026-07-28：改为无状态（取消 initialize 握手与会话）；授权可选；stdio 传输不走 OAuth，从环境取凭据。

**【建议】**

- 常驻 Host 在同机 socket 或回环地址上提供 Streamable HTTP，无状态模式，每个外部客户端一个由 Host 签发、可吊销的令牌。令牌决定访问主体，取代现在自报的 `--client` 参数。
- 外部 Agent 以 stdio 启动的仍然是一个可执行文件（Host 二进制的 `mcp` 子命令），但它只做帧转发，不打开数据库。
- 对外 MCP 的远程访问（非本机）需要完整的 OAuth 资源服务器，对单用户应用过重，不做；远程访问走覆盖网络。

### 6.10 需要原型验证的事项与阶段 0 的结果

结果一栏是 2026-12-15 实际运行得到的；数据与复现方法见 [E18](../eval/experiments/E18-host-client-phase0/README.md)。

| # | 事项 | 决定什么 | 阶段 0 的结果 |
|---|---|---|---|
| V1 | modernc.org/sqlite 下 FTS5 与 `contentless_delete=1` 是否开箱可用 | 驱动选择 | **通过**。SQLite 3.54.1，主数据库用到的 25 项特性全部可用 |
| V2 | Go 打开现有 GRDB 数据库：存储形态逐表核对，`quick_check`、外键检查 | 数据迁移方案 | **通过，覆盖有限**。三份合成库：完整性与外键检查通过，各列存储类型与声明一致，三种去重哈希在 Go 里全部复现（262 个），Go 写入的数据被现有 Swift 工具正常读出。合成库里没有图像、活动、人物、来源关联的行 |
| V3 | 脱敏与 L4 规则能否不用环视表达并保持判定一致 | 规则的跨语言方案 | **通过**。标准库正则加前后守卫：412,153 条输入的文本、替换次数、L4 判定全部一致。逐字照搬到回溯引擎的做法被否决（大小写折叠不同） |
| V4 | 检索分词的 Go 实现与 Swift 是否逐位一致 | 是否必须重建全文索引 | **通过，有已知例外**。1,414,129 条输入：索引词只在 39 个 Apple 私用区码点上不同；查询词另有 60 个 Unicode 16 新增码点因字形簇数据版本不同而不同。仍建议接管时重建索引 |
| V5 | 纯 Go 解码 ImageIO 产出的 HEIC 的正确性与耗时 | 图像规范格式 | **通过，样本有限**。5 个样本全部解出，与系统解码的 PSNR 47–60 dB，2360×1560 解码 15–28 ms，400 个畸形输入无 panic |
| V6 | Claude Code CLI 经 HTTP MCP 端点回调 Host | Claude 订阅引擎的接法 | **通过**。有状态与无状态两种模式下都完成了读取与写入；无令牌请求被拒。并发工具调用没有观察到，未验证 |
| V7 | Swift MLX 运行时包成独立服务后，前缀缓存命中与工具调用是否与进程内一致 | 本地模型的部署形态 | **通过**（E20，2026-12-15，GPU 约 5.5 分钟）。纯文字 5 轮与带工具 4 轮的缓存命中轨迹相同；工具调用的名称与参数相同；200 个增量逐个到达；后台不被抢占、交互式先于排队的后台；取消到闸门空出 10–22 ms；向量逐元素相同。服务边界的开销小于运行间的波动 |
| V8 | 自签证书指纹固定在 iOS 后台会话与 watchOS 上的可行性 | 配对与认证方案 | 不属于本阶段（移动端启动前） |
| V9 | `zalando/go-keyring` 在各种运行方式下的可用性与保护强度 | 凭据存放 | **部分**。终端进程里读写删除成功；确认它经 `/usr/bin/security` 命令行访问钥匙串；登录项方式未验证 |
| V10 | ChatGPT 订阅由常驻服务持有令牌并调用是否符合其条款 | 该来源在 Host 上的去留 | 不属于本阶段，需要你查阅条款 |
| V11 | macOS Client 与同机 Host 之间的传输（新增） | 同机通信的具体形态 | **通过**（E19）。`NWConnection` 走 Unix socket 可行，50 KB 负载往返 p50 0.29 ms；URLSession 走回环 TLS 并固定指纹也可行，p50 0.85 ms。选 Unix socket |

---

## 7. Go Host 的架构及目录设计

全部是【建议】。原则：保留业务语义与行为契约，不逐行翻译 Swift。

### 7.1 哪些照搬，哪些重新设计

| 照搬（以现有测试为规格） | 重新设计 |
|---|---|
| SQL 语句与 schema（手写 SQL 基本可原样使用） | 进程与并发模型（actor 换成 goroutine 加明确的所有权） |
| 52 条存储层不变式 | 访问主体的来源（鉴权得出，经 `context.Context` 传递） |
| `MemoryWriter` 的约 40 种拒绝规则与拒绝代码 | 调度（多设备的水位、晚到数据、睡眠检测） |
| 提示词、工具说明、拒绝说明、隐私分类标准（逐字） | 模型调用（进程内单例换成 Provider 接口加本地服务） |
| 去重哈希的计算方式 | 图像编解码 |
| 检索参数（权重、MMR、时间衰减） | 配置（一个混放的 JSON 换成 Host 配置加数据库里的设置） |
| 概览的切分与预算算法 | 概览的设备维度 |

Swift 版本里有三类东西**不搬**：v0.2.x 的升级迁移与 Markdown 导入、旧缓冲读取（`LegacySpoolFeeder`、`ObservationSourceHandoff`）、恒为零的保留字段（`privacy_floor_unclassified` 等）。

### 7.2 模块划分与依赖

```mermaid
flowchart TB
  CMD["cmd/amai-host"] --> APP["app<br/>装配与生命周期"]
  APP --> TRANSPORT["transport<br/>Connect 处理器·拦截器·blob 端点"]
  APP --> JOBS["jobs<br/>定时任务"]
  APP --> MCPX["mcpserver<br/>对外 MCP"]

  TRANSPORT --> AUTH["auth<br/>设备·配对·令牌"]
  TRANSPORT --> INGEST["ingest"]
  TRANSPORT --> QUERY["query<br/>界面用的读写服务"]
  TRANSPORT --> ASSIST["assistant"]

  JOBS --> MEMGEN["memorygen<br/>计划·调度·任务·工具·写入校验"]
  JOBS --> LIFECYCLE["lifecycle<br/>保留·清扫·备份"]
  JOBS --> EXPORT["export"]

  MEMGEN --> AGENT["agent<br/>运行时"]
  MEMGEN --> OVERVIEW["overview<br/>纯函数"]
  MEMGEN --> PRIVACY["privacy<br/>按需分类"]
  ASSIST --> RETRIEVAL["retrieval<br/>检索索引·混合检索"]
  ASSIST --> PRIVACY
  MCPX --> PRIVACY
  AGENT --> LLM["llm<br/>Provider 接口·外发闸门"]
  PRIVACY --> LLM
  ASSIST --> LLM
  MEMGEN --> AGENTMCP["agentmcp<br/>内部 MCP 端点"]

  INGEST --> STORE["store<br/>唯一访问数据库的包"]
  QUERY --> STORE
  MEMGEN --> STORE
  PRIVACY --> STORE
  RETRIEVAL --> STORE
  LIFECYCLE --> STORE
  EXPORT --> STORE
  MCPX --> STORE
  AUTH --> STORE
  ASSIST --> STORE

  INGEST --> RULES["textrules<br/>脱敏·L4·分词（纯函数）"]
  STORE --> RULES
  LLM --> RULES
  STORE --> BLOB["blob<br/>图像目录·编解码·遮挡"]
  STORE --> DOMAIN["domain<br/>类型·访问主体·等级·错误"]
```

依赖规则（用 `internal/` 与 lint 强制）：

- 只有 `store` 导入数据库驱动。其余包拿不到连接，只能调用 `store` 的方法。
- `store` 的每个读取方法都从 `context` 里取访问主体；取不到就拒绝。没有"不带主体"的导出方法。现状里那批返回全等级原文的内部接口（P15）成为 `store` 包内的未导出函数。
- `domain`、`textrules`、`overview` 是纯逻辑，不依赖任何其他内部包，可以单独做性质测试与跨语言一致性测试。
- `transport` 是唯一把鉴权结果转成访问主体的地方。
- 模型调用只经过 `llm`；`llm` 之外没有 HTTP 客户端指向模型服务。

### 7.3 目录结构

```text
amai/                                  （Monorepo，已确认）
├── proto/amai/v1/                     Protobuf 契约（Host 与所有 Client 共用）
│   ├── session.proto  pairing.proto  ingest.proto
│   ├── observation.proto  memory.proto  people.proto  privacy.proto
│   ├── assistant.proto  settings.proto  status.proto  export.proto
│   └── common.proto
├── spec/                              跨语言共享的规范与测试向量
│   ├── redaction/                     规则集（带版本的数据文件）+ 输入输出向量
│   ├── l4/
│   ├── searchterms/
│   └── hashes/                        去重哈希的输入输出向量
├── buf.yaml  buf.gen.yaml
└── host/
    ├── go.mod
    ├── cmd/amai-host/                 serve · mcp · pair · backup · migrate · doctor · version
    ├── gen/                           buf 生成的 Go 代码
    ├── internal/
    │   ├── app/                       装配、启动顺序、优雅关闭
    │   ├── config/                    启动配置（文件 + 环境变量 + 命令行）
    │   ├── domain/                    类型、访问主体、隐私等级、错误类别
    │   ├── transport/
    │   │   ├── rpc/                   各服务的处理器（薄层：解码 → 调用 → 编码）
    │   │   ├── interceptor/           鉴权、主体、版本、日志、限流、恢复
    │   │   ├── blobhttp/              图像上传与下载
    │   │   └── listen/                Unix socket / named pipe / TLS 监听
    │   ├── auth/                      设备表、配对、令牌、指纹校验
    │   ├── ingest/                    批次校验、复检、内容引用解析、高水位、缺口
    │   ├── store/
    │   │   ├── migrations/            版本化迁移（含对 Swift 时代数据库的接管）
    │   │   ├── queries/               sqlc 的 SQL 源文件
    │   │   ├── sqlcgen/               sqlc 生成的代码
    │   │   ├── observations.go  derived.go  privacy.go  access.go
    │   │   ├── people.go  lifecycle.go  images.go  search.go
    │   │   ├── overview_fetch.go      概览的取数（算法在 overview 包）
    │   │   ├── runs.go  cursors.go  devices.go  settings.go
    │   │   └── store.go               连接管理：一个写连接 + 读连接池
    │   ├── blob/                      图像目录、路径白名单、编解码、遮挡
    │   ├── textrules/                 凭据脱敏、L4 检测、检索分词
    │   ├── overview/                  切分、合并、摘录分配（纯函数）
    │   ├── privacy/                   分类标准与提示词、分类服务
    │   ├── agent/                     工具目录与校验、运行宿主、预算、结果封装、原生循环
    │   ├── agentmcp/                  内部 MCP 端点、Claude Code 执行器
    │   ├── memorygen/
    │   │   ├── planner.go  scheduler.go  task.go  fallback.go
    │   │   ├── writer/                写入校验，按活动 / 记忆 / 人物 / 分类分文件
    │   │   ├── tools/                 21 个工具
    │   │   └── prompts/               提示词（嵌入的文本文件，逐字来自 Swift）
    │   ├── llm/
    │   │   ├── provider.go            接口：对话、流式、工具调用、能力声明、用量
    │   │   ├── anthropic/  openaicompat/  chatgptplan/  claudecode/
    │   │   └── egress/                外发闸门
    │   ├── retrieval/                 检索索引、向量、混合检索
    │   ├── assistant/                 检索编排、上下文组装、会话、对话记录
    │   ├── query/                     界面用的读写服务（把存储操作组合成界面需要的形状）
    │   ├── mcpserver/                 对外只读 MCP
    │   ├── export/                    Markdown 与 JSON 渲染
    │   ├── lifecycle/                 保留清理、孤儿清扫、完整性检查、备份
    │   ├── jobs/                      调度器与各定时任务的登记
    │   ├── events/                    变更序号与订阅
    │   ├── secrets/                   凭据存放的抽象
    │   ├── obs/                       日志、指标、诊断
    │   └── testkit/                   假时钟、脚本化模型、临时库、黄金文件工具
    ├── conformance/                   读 spec/ 下向量的一致性测试
    └── e2e/                           起真实 Host 进程的端到端测试
```

`cmd/` 只有一个二进制。`mcp`（给外部 Agent 的 stdio 入口）、`pair`、`backup`、`doctor` 是它的子命令，都经 Host 的本地接口工作，不直接开库。唯一例外是 `migrate` 与离线的 `backup --offline`，它们要求 Host 已停止。

### 7.4 数据库访问层

- **连接**：一个专用的写连接，一组只读连接。SQLite 的单写者由这个结构显式表达，不依赖忙等。写操作经一个串行化的入口，每个业务操作一个事务。
- **每连接的设置**：WAL、`synchronous=NORMAL`、`foreign_keys=ON`、`secure_delete=ON`、忙等超时。前三项现在来自 GRDB 的默认值，代码里没有显式写（`Sources/AmaiStore/AmaiDatabase.swift:45`），Go 端必须显式设置。
- **迁移**：自写的版本表。第一条迁移是"接管"：识别 Swift 时代的数据库（`grdb_migrations` 表里恰好有 v1 到 v7），登记为基线，然后执行追加的迁移（设备表与列、助手对话记录并入、设置表）。
- **查询**：静态 SQL 经 sqlc 生成类型安全的方法；检索的动态条件与 FTS 的匹配表达式手写。访问过滤的 SQL 片段集中在一个文件里，SQL 版与内存版规则放在一起并有交叉测试。
- **`MemoryWriter` 的串行假设**：现在"先查重再写入"靠进程内串行。Go 端把查重与写入放进同一个写事务，不依赖调用方串行。
- **全文索引**：接管时用 Go 的分词实现重建四张 FTS 表。它们是可重建数据，重建比证明两种语言的分词逐位一致更可靠。
- **备份**：定时用 `VACUUM INTO` 生成快照并保留若干份；这是 §5.5 里"Host 恢复后高水位回退"的唯一防线，也是迁移回滚的基础。

### 7.5 并发与后台任务

- 每个长期运行的组件是一个接收 `context.Context` 的 `Run` 方法，由 `app` 用 `errgroup` 启动；关闭时取消上下文并等待退出，有总时限。
- 定时任务用一个自写的小调度器：登记名称、间隔、抖动、是否允许并发、超时。不引入 cron 库与持久化任务队列。任务的进度本来就在数据库的游标里，崩溃后从游标继续。
- **互斥**：记忆生成同时只有一个运行（现有的 `agentBusy`）；按需分类是单一实例，同一批内容的并发请求合并；检索索引的同步与向量补算是单一后台任务。
- **背压**：摄入端对每台设备限制并发上传数；图像解码与遮挡经有上限的工作池；模型调用有总并发上限。
- **超时与取消**：每个模型调用、每个工具调用、每次运行都有超时；取消沿 `context` 传到子进程（Claude Code CLI 被取消时必须确认终止，现状没有确认过）。
- **睡眠与唤醒**：调度器比较墙钟与单调钟的差，检测出"上次查看之后系统睡过"时不启动运行，被睡眠打断的运行不计失败。这是现有行为（提交 `95c72dc`），Go 端在三个平台上各自实现检测。
- **退避状态持久化**：失败退避现在只在内存里，重启清零。Go 端写进数据库。

### 7.6 对外 API

| 入口 | 监听 | 认证 | 用途 |
|---|---|---|---|
| Connect RPC | Unix socket / named pipe（同机）；TLS（局域网与覆盖网络） | 同机：对端凭据加引导令牌；其他：设备密钥与指纹固定 | 全部 Client |
| 图像 HTTP | 同上 | 同上 | 上传与读取 |
| 对外 MCP（Streamable HTTP） | 同机 socket 或回环 | 每个外部客户端一个令牌；校验 `Origin` 与 `Host` 头 | 外部 Agent |
| 内部 MCP | 同机 socket | 每次运行一个一次性令牌 | Claude Code CLI 回调 |
| 诊断 | 仅同机 | owner 令牌 | 健康检查、指标、性能剖析 |

错误分类统一成少数几类，映射到 Connect 的错误码：未认证、无权限（与"不存在"不可区分的场合一律返回不存在，保持现有不变式）、参数错误、冲突、前置条件不满足、资源耗尽（可重试）、不可用（可重试）、内部错误。业务拒绝（例如 `MemoryWriter` 的拒绝代码）作为结构化的错误详情返回，不混进传输层错误。

### 7.7 配置管理

三层，各管各的：

| 层 | 内容 | 存放 |
|---|---|---|
| 启动配置 | 数据目录、监听地址、日志级别、本地推理服务的地址 | 文件（TOML）加环境变量加命令行，后者覆盖前者。启动时读一次 |
| 运行时设置 | 记忆模型、记忆语言、保留期限、记忆生成开关、下发给设备的排除名单 | 数据库里的设置表，带版本号；经 `SettingsService` 修改，修改即生效并记审计 |
| 凭据 | API Key、订阅令牌、Host 私钥 | 系统的凭据存储；没有凭据存储的无界面 Linux 回退到 systemd 凭据或权限 0600 的文件 |

现状里"配置文件损坏时回退默认值并整文件重写"的行为不保留：启动配置读不出来时 Host 拒绝启动并说明原因。

### 7.8 日志、监控与错误处理

- **日志**：标准库 `log/slog`，结构化。延续现有的硬性约定：不记录任何内容字段（屏幕文字、标题、记忆正文、提示词）。用类型来保证：承载内容的类型实现 `LogValue`，输出固定的占位符，这样误把它传给日志也不会泄漏。CI 里加一条测试，用含 canary 的数据跑一遍主要流程后扫描日志输出。
- **诊断**：延续 `agent_run.diagnostics` 的做法，只含结构与数量。提供一个 `doctor` 子命令导出不含内容的诊断包。
- **指标**：进程内计数器，经同机的诊断端点以文本格式暴露：各设备的高水位与积压、摄入与检索的耗时分布、运行次数与失败原因、模型的 token 用量、存储增长。不引入 OpenTelemetry 采集器与外部监控栈；格式选通用的文本格式，用户想接自己的监控时可以直接抓取。
- **错误处理**：错误带类别并保留原因链；后台任务的失败写入状态表，界面经 `StatusService` 展示（对应现在菜单栏的异常提示）。任何地方都不静默吞掉错误。panic 在 goroutine 边界被恢复并记为内部错误，Host 不因单个请求崩溃。
- **数据库不可用**：延续现有行为。打不开或完整性检查失败时保全原文件、拒绝服务并报告，不删除重建。

### 7.9 测试策略

| 层 | 内容 | 来源 |
|---|---|---|
| 一致性测试 | 脱敏、L4、分词、去重哈希的输入输出向量，Swift 与 Go 各自跑同一份 | 从现有 Swift 实现导出；差分模糊测试补充 |
| 存储行为测试 | 52 条不变式，每条至少一个表驱动用例 | 翻译自 `Tests/AmaiStoreTests` 的 10 个规格型文件（约 180 个用例） |
| 写入规则测试 | `MemoryWriter` 的每个拒绝代码 | 翻译自 `Tests/AmaiMemoryAgentTests` |
| 黄金文件测试 | 概览的渲染输出、提示词摘要、Markdown 导出 | 现有测试没有黄金文件，需要先由 Swift 实现生成（§8 阶段一） |
| 并发测试 | 全部测试开竞态检测；用 `testing/synctest` 控制时间，测调度、退避、超时 | 新写 |
| 协议测试 | `buf breaking`；新旧版本的 Client 对新旧 Host 的兼容矩阵 | 新写 |
| 端到端测试 | 起真实的 Host 进程，用脚本化的模型与合成批次走完摄入、生成、检索、删除 | 新写 |
| 故障注入 | 在每个事务边界与每个后台任务的步骤之间注入崩溃，验证重启后的状态 | 沿用 `AmaiUpgrade` 的做法（`HookPoint`） |
| 质量回归 | Benchmark（§9） | 现有 |

不用容器化的测试依赖：没有外部服务需要起。

### 7.10 构建与部署

| 平台 | 构建 | 安装形态 | 自动更新 |
|---|---|---|---|
| macOS | 纯 Go 交叉编译；签名与公证 | 一体形态：放在 Client 的应用包里，由 Client 登记为用户级登录项。独立形态：Homebrew，登记为 LaunchAgent | 一体形态跟随 Client；独立形态经 Homebrew |
| Linux | 纯 Go，amd64 与 arm64 | 压缩包与 deb / rpm；systemd 用户服务 | 包管理器或自带的自更新 |
| Windows | 纯 Go | 安装程序；登录时启动的用户级任务 | 自带的自更新 |

- 用纯 Go 的 SQLite 驱动意味着三个平台都不需要 C 工具链，CI 在一台机器上就能产出全部二进制。这是推荐 modernc 的主要原因。
- 发布用 GoReleaser；其开源版可以在 Linux 上对裸二进制做 macOS 签名与公证【调研】。
- 版本：Host 与每个 Client 各有自己的版本号；兼容性由协议版本表达（§6.5），不由产品版本号表达。
- 现状里版本号的唯一来源是 `Resources/Info.plist`，发布流程是 `scripts/release.sh` 加 Homebrew Cask。一体形态下这条流程要多打包一个 Host 二进制，并在发布检查里加上"Host 与 Client 能握手"。

---
## 8. 分阶段迁移计划

### 8.1 迁移方式的选择

| 方式 | 做法 | 优点 | 缺点 | 结论 |
|---|---|---|---|---|
| 整体替换 | 停下现有开发，重写完再发布 | 没有过渡期的双份代码 | 约 5 万行 Host 侧逻辑一次性换语言；过程中没有可运行的产品；出问题无法定位到阶段 | 不建议 |
| 并行实现后切换 | Go Host 独立写完，最后一次切换 | 现有产品不受干扰 | 两边长期分叉；所有集成问题集中在切换那一刻暴露 | 不建议 |
| **协议先行的渐进迁移** | 先在 Swift 里把边界挪到位并定契约；Go Host 以影子方式接收真实数据；按读路径逐项切换 | 每个阶段可独立验收与回退；集成问题分散暴露；Benchmark 全程可用 | 过渡期要维护两套 Host 逻辑与一个双写开关 | **建议** |

依据来自代码结构与上一轮重构的记录，不是预设：

- **结构上可行。** 感知到 Bridge 之间已经是协议（`CaptureBatchSink`），界面到存储之间已经是约 70 个注入的闭包。这两处正好是 Host–Client 的两个接缝，可以先在 Swift 里换成"经契约"而不改变行为。
- **上一轮的先例。** 新存储先由旧采集供数（`LegacySpoolFeeder`）；记忆生成先在隔离库上影子运行（`amai-agent shadow`）；切换分四步，每步有回滚表（`docs/refactor-plan.md` §9.1）。这些做法当时查出了导出器写出 0 字节文件、草稿被当成回复等问题。
- **上一轮的教训。** 切换前只做了编译检查的装配，切换后才发现时间线、MCP、助手仍读旧数据源（`refactor-plan.md` 第 1826–1829 行）；模型开始并行调用工具后才暴露 MCP 传输的字节交错。结论是每个读取方都要在切换前用真实数据跑过。

### 8.2 阶段总览

```mermaid
flowchart LR
  S0["阶段 0<br/>决策与原型"] --> S1["阶段 1<br/>契约与边界<br/>(只动 Swift)"]
  S1 --> S2["阶段 2<br/>Go 存储与摄入<br/>(影子)"]
  S2 --> S3["阶段 3<br/>Go 记忆生成<br/>(影子)"]
  S3 --> S4["阶段 4<br/>读路径<br/>(界面·助手·MCP·导出)"]
  S4 --> S5["阶段 5<br/>单机切换"]
  S5 --> S6["阶段 6<br/>跨设备能力"]
  S5 --> S7["阶段 7<br/>清理"]
```

阶段 0 到 5 的目标是在单台 Mac 上把 Host 换成 Go，且各项能力不退化。跨设备能力在阶段 6 才打开。这个顺序是有意的：先在数据最全、Benchmark 最完整的平台上证明等价，再引入新的变量。

### 8.3 各阶段

#### 阶段 0：决策与原型验证（已完成，2026-12-15）

| 项 | 结果 |
|---|---|
| 决策 | ADR-0019、0020、0021 已写入；ADR-0002 的相应条目标为被取代 |
| 原型 | V1–V6 通过，V9 部分；V7 在阶段 0 之后补做并通过（E20，2026-12-15）；协议、认证、同机传输由 E19 确定（§0.2、§6.10） |
| 基线 | 现有 0.3.0 基线未改动；适配方案见 §9.6 |
| 补充审查 | 隐私边界、数据完整性、故障恢复、备份与回滚见 §11 |
| 缺陷 | Q1、Q2、Q4 已复核，独立修复方案见 §12 |
| 遗留 | §0.4 |

#### 阶段 1：契约与边界（只改 Swift，行为不变）

目标：在现有的单进程应用里把边界挪到目标位置，产出契约与跨语言规格，并让 Benchmark 能经协议驱动另一个实现。这个阶段不写正式的 Go 业务代码。

**工作项与顺序**

| 序 | 工作项 | 内容 | 验收条件 |
|---|---|---|---|
| 1.1 | Benchmark 的被测系统接口 | 把 harness 对产品代码的调用收进一个驱动接口（§9.6 的 11 组方法），现有的进程内调用作为第一个实现。评分代码不动 | 用改造后的 harness 在同一份代码上运行，`amai-bench check` 对现有基线通过；逐条测量的数值与改造前的一次运行相同（不带模型的 83 条要求相同；带模型的 55 条按区间判断）。`Tests/AmaiBenchmarkTests` 全部通过 |
| 1.2 | 内嵌数据集的导出与基线重录 | 访问矩阵与隐私分类集从 Swift 代码导出为带摘要的 JSON；压力场景保留参数文件并另存生成结果的摘要。旧基线目录原样保留 | 导出器的输出读回后与生成器的输出逐值相等（单元测试）；重录前后用同一份代码各跑一次，受影响的测量数值一致；新旧基线并存，`baseline.json` 指向新的，旧的仍可被 `compare` 读取；评价标准与阈值没有任何改动 |
| 1.3 | 一致性向量 | 把 E18 的输入与 Swift 输出整理成 `spec/` 下的向量：脱敏、L4、分词、三种去重哈希 | Swift 的单元测试读这些向量并通过；向量文件有摘要 |
| 1.4 | 契约的摄入部分 | `proto/amai/v1` 的已封装批次、图像引用、缺口声明、事后识别补写、每条记录的结果（ADR-0021）。包含 V11 的验证 | `buf lint` 通过；Swift 能把现有的批次编码为该格式并解码回来，逐字段相等（往返测试） |
| 1.5 | 封装从 Bridge 移到入库之前 | 凭据脱敏、L4 判定、图像永久脱敏成为独立模块，位于感知之后、`AmaiDatabase.write` 之前；存储层改为接收已封装的批次（每块带 L4 判定与规则版本），并保留复检 | 全部现有测试通过；`amai-bench check` 通过；新增测试：已封装的批次里没有未脱敏的凭据（用 Benchmark 的 canary）；封装前后写入数据库的内容逐表相同（同一份合成批次流，改动前后各入库一次后比对） |
| 1.6 | 事后识别移到设备侧模块 | `DeferredRecognizer` 不再属于 Bridge；它与存储之间只经"补写"这一个接口 | 现有的事后识别测试通过 |
| 1.7 | `AppModel` 里的业务逻辑归位 | 保留清理、导出循环、删除编排、启动维护各自进入有归属的模块，`AppModel` 只做装配 | 行为不变：现有测试、隔离实例走查、`amai-bench check` |

1.1 与 1.2 先做并先验收，然后才做 1.5–1.7。这样后面每一步都有 Benchmark 护栏。

**进度（2026-12-15）**：1.1 与 1.2 的代码部分已完成，说明在 `docs/benchmark.md` §4.4、§7.3–§7.5。

- 1.1：评测经 `SystemUnderTest` 驱动产品，进程内驱动是第一个实现；改造之前录下的参照（小场景的全部测量与证据）在改造之后逐值相同，每个值再经一次 JSON 往返也相同。不带模型的全量运行在改造前后各跑了一次（release 构建）：改造之前的 114 条测量里 92 条逐项相同，其余是 18 条实测的耗时与资源读数、1 条目录总字节数、3 条 K=1 的检索指标（同一个二进制连跑三次本身就在 6–8/12 之间变化）；压力曲线、漏斗、混淆矩阵、失败案例逐值相同（`docs/benchmark.md` §7.5）。**没有做的**：带模型的 55 条测量在改造之后没有运行过；验收条件里"`amai-bench check` 对现有基线通过"因此没有验证——登记的基线是带模型的运行，拿不带模型的结果去 `check` 不说明问题。另外，接口刚引入时有一处只在 release 构建下出现的错误（访问主体在优化后的调用处被换掉），已改正，参照测试现在在 debug 与 release 下都通过。
- 1.2：访问矩阵与隐私分类集已导出为带摘要的文件，压力场景的生成结果有快照，等价性由测试断言。**没有做的**：基线重录。重录之前，访问矩阵与隐私分类集上的 4 条测量相对现有基线不可比，`check` 返回"不完整"。
- 接口与底稿的两处差别：批次的入参仍是 `CaptureBatch`（线上格式留给 1.4 / 1.5）；事后补做识别不在接口里，只有进程内驱动能做（1.6 拆开它之后再收进来）。
- 新增了按进程分列的资源指标与包含重试的模型用量指标（§9.6 末尾两个问题里建议的做法：新增，不改原有指标）。它们在现有基线里不存在，不影响 `check`。
- 1.5（代码完成）：新 target `AmaiSealing`（只依赖 `AmaiCore`）承担凭据脱敏、L4 判定、截断、AX 双重脱敏、图像的永久脱敏与 HEIC 编码，逻辑原样从 `ObservationBridge` / `WindowImageStorage` 搬过来；已封装的值类型 `SealedBatch`、`SealedImage`、`RecognitionCompletion` 在 `AmaiCore`；存储改为 `write(_: SealedBatch, origin:)`、`ingestImage(_:for:)`、`complete(_:)`（未声明 L4 判定的仍按 L4 保存）。与 protobuf 的转换**手写**（线格式只用到 varint、fixed64、长度前缀三种），没有引入 swift-protobuf：阶段 1 只有这一族消息，Swift Client 的传输库到阶段 6 才选，到时随传输库引入生成代码；正确性由往返测试与 Go 生成代码的交叉核对保证（Swift 编出的参照字节经 Go `proto.Unmarshal` 不留未知字段、再编码逐字节相同）。契约追加了两个字段（只追加，`buf breaking` 通过）：`AccessibilityContent.redaction_count`（存储要写 AX 内容的脱敏次数，原契约漏了）与 `RecognitionCompletion.l4_rules_version`（补写的块要带规则版本）。等价性：改动之前在旧代码上录下一份合成批次流的入库结果（22 条感知数据、174 个内容块、4 张图像，含事后识别、重复、墓碑、无检测器、脱敏失败、旧缓冲图像），改动之后逐表、逐行（含自增主键）、图像文件逐字节相同（`Tests/AmaiBridgeTests/IngestEquivalenceTests.swift`）。后来查明 HEIC 编码本身不确定：ImageIO 经 VideoToolbox 编码，硬件编码器（AVE）建不起会话时（媒体引擎被占用、并发编码多）退回软件编码器（VCPHEVC），两者各自确定、输出不同（解码后逐通道最大差约 40、平均差约 1.4，遮挡区域在两份里都完整），高负载下这个测试因此偶发失败。现在的比较：`blob.hash`（脱敏后、编码前的像素摘要）仍逐字节比较；文件字节不同时，与录制时的原文件（`Fixtures/ingest-equivalence-images/`，SHA-256 即录制的摘要）解码后比较尺寸、有损误差之内的像素，以及录制图中涂黑区域在这份里仍是黑的；比较本身用软件编码器的真实输出、露出遮挡、改动画面、尺寸不同四种情况检验。对产品没有影响：同屏去重（Swift 与 Host）比较的是编码前的像素摘要，发件箱保存并重传的是同一份编码后的字节，Host 不转码。行为上的已知差别：图像现在在封装时总是编码，以前同屏去重命中时省掉一次编码（多花的是 CPU，存下的内容相同）；编码失败的错误类型名从 `ImageStoreError` 变为 `ImageSealing.Failure`（只出现在日志的类型名里）。**没有做的**：隔离实例走查、带模型的 `amai-bench check`。
- 1.6（代码完成）：`DeferredRecognizer` 移到 `AmaiSealing`（设备侧，只依赖 `AmaiCore`）。它与存储之间只经 `RecognitionCompletionSink`（AmaiCore）：取出等待中的任务、推迟、交回已封装的补写（`RecognitionCompletion`，文字先经 `Sealer.sealRecognition`，放弃的原因也是补写）、附上已封装的画面；进程内由 `ObservationBridge` 实现，统计照旧。等待中的任务在阶段 1 仍记在主数据库的 `deferred_ocr`，所以接口里还有"取出 / 推迟"两项，等待状态搬到设备上之后（阶段 6）只剩补写。等价性夹具里的事后识别部分（两条共用一次识别并附图、帧已过期、按规则排除）逐行相同；现有事后识别测试全部通过；另有一个只用替身的测试确认交给接口的补写已封装。
- 1.7（代码完成）：`AppModel` 从 1676 行减到 1590 行，移出五段逻辑，调用顺序、间隔、错误处理与日志（类别与文字）不变：`HeavyWorkPolicy`（AmaiPerception，电源档位与交互式推理两个输入注入）、`RetentionJobs`（AmaiStore，文本与图像每小时一轮，时钟与等待可注入）、`EraseCoordinator`（AmaiStore，删除的步骤由调用方注入，这里只定顺序与失败处理）、`StartupMaintenance`（AmaiBridge，完整性 → L4 重检 → 孤儿清扫）、`MarkdownExportJob`（AmaiMemoryMigration，先收尾中断的升级，每 10 分钟一轮，记忆语言每轮现取）。每个都有用替身（时钟、等待、步骤）的单元测试。引擎授权同步与菜单状态的推导仍在 `AppModel`（不在本项范围）。**没有做的**：隔离实例上的走查（采集、入库、记忆生成、助手、时间段删除）。

**阶段 1 的整体验收**

- 可发布的 Swift 版本，用户可见的行为与 v0.3.x 相同，数据库 schema 不变。
- `amai-bench check` 对（重录后的）基线通过，三项隐私硬性条件通过。
- 全部现有测试通过。只看编译通过不算：1.5–1.7 的每一项都要在隔离实例上走查一遍采集、入库、记忆生成、助手、时间段删除。
- 文档：`architecture.md` 更新模块划分。

**阶段 1 的验收结果（2026-12-16 核对）**

| 条件 | 结果 | 证据 |
|---|---|---|
| 用户可见行为与 v0.3.x 相同，schema 不变 | 部分：schema 不变；行为上的已知差别见 1.5（总是编码图像）；没有经界面走查 | 1.5–1.7 的进度段 |
| `amai-bench check` 对重录后的基线通过，三项隐私硬性条件通过 | 部分：重录的基线就是本分支的进程内运行，`check` 对它没有意义；对 0.3.0 基线是变好 10、变差 10、不可比 4，逐题分析后判为指标构造与噪声，没有找到产品退化；三项硬性条件三次都通过 | `docs/audits/2026-12-16-host-client-benchmark/README.md` |
| 全部现有测试通过 | 部分：修复后在负载下 5 次运行里 1 次全部通过，其余几次主要失败在性能断言"redaction stays linear"（上限 0.5 s，负载下 0.50–0.88 s，没有放宽） | 验收报告第 5 节 |
| 1.5–1.7 在隔离实例上走查 | **未做** | — |
| `architecture.md` 更新模块划分 | 通过（2026-12-16） | `docs/architecture.md` §8、§11 |

**不在阶段 1 做的**：任何 Go 的正式业务代码；设备、发件流等数据模型的变更；配对与远程传输；L4 内容本地保留行为的任何改变。

**回滚**：普通的版本回退。

**风险**：1.5 改变了脱敏与入库之间的接口，是这个阶段唯一触及隐私关键路径的改动，需要独立的代码审查；1.2 的重录受机器负载影响，要在空闲的机器上进行，并暂停日常运行的 Amai。

#### 阶段 2：Go 的存储与摄入（影子）

| 项 | 内容 |
|---|---|
| 目标 | Go Host 能接收真实的已封装批次，存储行为与 Swift 实现等价 |
| 范围 | `domain`、`textrules`、`store`（全部表、访问过滤、等级继承、生命周期、人物、检索）、`blob`、`ingest`、`overview`、`auth` 的同机部分、`transport` 的摄入与查询的最小集合、`jobs` 的保留与清扫 |
| 前置 | 阶段 1；V1、V2、V4、V5 的结论 |
| 做法 | Swift 应用加一个默认关闭的开关：封装后的批次在写入本地主库的同时，经协议发给一个影子 Go Host（独立的数据目录）。提供一个逐表比对工具，比较两边的内容 |
| 交付物 | 可运行的 `amai-host`；一致性测试与存储行为测试；比对工具；Benchmark 的第二个驱动（经协议驱动 Go Host） |
| 验收 | ① 一致性向量全部通过。② 存储行为测试覆盖 52 条不变式。③ 同一份合成批次流喂给两边，比对工具报告内容等价（自增主键的取值除外）。④ Benchmark 的不带模型评价项（保留、可达性、归属的前三项、存储、隐私的泄漏与访问矩阵、检索）经协议驱动 Go Host，对基线不退化，三项隐私硬性条件通过。⑤ 故障注入：摄入事务的每个边界崩溃后重启，状态一致 |
| 回滚 | 关掉开关；影子数据目录可以直接删除 |
| 风险 | 概览是移植成本最高的一块，输出要与 Swift 一致才能让后面的记忆生成可比；检索分词不一致会让命中率变化 |

影子双写需要你明确同意才在日常实例上打开（它会让真实数据多落一份在影子目录里）；在那之前只用合成数据与隔离实例。

**进度与验收（2026-12-15 完成，2026-12-16 核对）**：Go 模块 `host/`：`domain`、`textrules`、`store`（感知数据、派生数据、等级继承、生命周期、人物、检索、
墓碑日志、设备与流）、`blob`、`overview`、`ingest`、`auth`、`transport`、`export`、`mcpserver`、`backup`、`jobs`、`app`、`cmd/amai-host`。
**做法与计划不同**：Swift 应用里没有做"同时写本机库与影子 Host"的双写开关，日常实例从未把数据发给 Host；等价性改由合成数据的对照测试与（阶段 5 的）正式数据副本演练证明。

| 条件 | 结果 | 证据 |
|---|---|---|
| ① 一致性向量全部通过 | 通过 | `spec/` 的向量由 Go 与 Swift 两边的测试读取；Go 全量测试通过（验收报告第 5 节）；概览 23,243 条逐字节一致，已知的 Unicode 版本差异只在标签规则里（E21） |
| ② 存储行为测试覆盖 52 条不变式 | 大体通过：Go 测试注释里按编号引用了附录 A 的 48 条；1、5、32、49 没有按编号出现（1 由摄入的重复测试覆盖；5 已随封装移到 Client；32、49 在附录 A 里已注明随架构变化需要重新表述） | `host/internal/store/*_test.go` |
| ③ 同一份合成批次流两边内容等价 | 通过 | `HostReadPathTests`（§8.7）；`Tests/AmaiHostIngestTests` 的对照（233 行，允许的差异逐条列出，阶段 5 进度段） |
| ④ 不带模型的评价项经协议不退化，三项隐私硬性条件通过 | 通过，有两项差异：存储增长量（WAL 未截断，已修 `1e2d867`；主库约 +40% 来自多设备字段、变更日志与整数值 REAL 的存法）与检索耗时（modernc 慢约 60%）；按约定没有为了数字一致改 Host | `docs/benchmark.md` §7.6 |
| ⑤ 摄入事务边界的故障注入 | 通过 | `host/internal/store/crash_test.go`、`image_crash_test.go`；`AmaiHostIngestTests` 的 Host 在 `Submit` 途中被杀；正式数据副本上 serve 运行中 kill -9（演练审计第 3 节） |

#### 阶段 3：Go 的记忆生成与隐私分类（影子）

| 项 | 内容 |
|---|---|
| 目标 | Go Host 在影子库上生成的活动与记忆，质量不低于 Swift 实现 |
| 范围 | `agent`、`memorygen`（工具、写入校验、计划、调度、占位时间线）、`privacy`、`llm`（API Key 与 Claude Code 两种来源先做；ChatGPT 订阅与本地推理服务随后）、`agentmcp` |
| 前置 | 阶段 2；V7 的结论（V6 已通过） |
| 交付物 | 影子库上持续运行的记忆生成；提示词与工具目录的摘要比对 |
| 验收 | ① 提示词摘要与工具目录摘要和 Swift 运行记录里的一致。② 写入规则测试覆盖全部拒绝代码。③ Benchmark 的带模型评价项（记忆、事实性、一致性、归属的后五项、模型用量、隐私分类）对基线不退化：用与基线相同的模型与重复次数，按区间判断而不是看单次数值。④ 每种模型来源单独跑一遍并记录。⑤ 被取消、超时、睡眠打断的运行不前移游标 |
| 回滚 | 影子库上的记忆生成可以随时关掉，不影响正式数据 |
| 风险 | 这是质量最容易悄悄退化的阶段。样本量小，Benchmark 只能发现大的退化（§9.4）。需要在影子库上与正式库并排运行一段时间，由你对同一天的两份输出做一次人工比较 |

**进度与验收（2026-12-15 完成，2026-12-16 核对）**：`llm`（Anthropic、OpenAI 兼容、ChatGPT 订阅、推理服务四种客户端与外发闸门）、`agent`、`agentmcp`
（Claude Code 经回环 HTTP 的内部 MCP 入口）、`privacy`（p6 标准与唯一的分类服务）、`memorygen`（21 个工具与提示词、写入校验、计划、调度、占位时间线）、
`secrets`；`fb5234a` 把记忆生成接进 Host，带同机资源避让（`ReportRuntimeHints`、推理服务报告的交互式请求）。

| 条件 | 结果 | 证据 |
|---|---|---|
| ① 提示词与工具目录的摘要与 Swift 一致 | 通过 | `spec/` 的记忆生成向量；`HostModelItemsTests` 比较增量 / 日终 × 中 / 英四种运行的提示词摘要与工具目录摘要（`docs/benchmark.md` §7.4） |
| ② 写入规则测试覆盖全部拒绝代码 | 通过 | `host/internal/memorygen/writer_*_test.go`，其中 `TestWriterRejections_everySwiftTemplateAppearsInTheGoSource` |
| ③ 带模型的评价项不退化（同模型、同重复次数、按区间） | 部分：Claude Code sonnet、3 次重复，质量类 6 项变差全部判为噪声（Fisher p 0.45–1.0），没有找到移植造成的输入差异；`amai-bench check` 的形式结论是"变差 36、不完整 2"（其余是架构固有的资源与耗时差别）；追加重复没有做 | `docs/audits/2026-12-16-host-client-benchmark/` |
| ④ 每种模型来源单独跑一遍 | **未做**：只跑了 Claude 订阅（Claude Code）。API Key、ChatGPT 订阅只有单元测试与替身；本机模型经推理服务没有经 Host 跑过（Host 驱动不接受 `--engine mlx`） | — |
| ⑤ 取消、超时、睡眠打断不前移游标 | 通过（超时按失败处理，没有单独命名的用例） | `host/internal/memorygen/scheduler_test.go`、`e2e_test.go` |
| 影子并排运行与人工比较同一天的输出 | **未做**：日常实例没有打开影子 | — |

#### 阶段 4：读路径

| 项 | 内容 |
|---|---|
| 目标 | 每个读取方都能从 Go Host 取数 |
| 范围 | Go：`query`、`assistant`、`retrieval`、`mcpserver`、`export`、`events`、契约的其余服务。Swift：界面的约 70 个闭包换成协议客户端的实现（开关控制，旧实现保留）；助手面板改为经 `AssistantService`；`amai-mcp` 换成 Host 的薄转发 |
| 前置 | 阶段 3 |
| 交付物 | 开关打开时，macOS 应用的界面、助手、对外 MCP 全部经 Host 读写影子库 |
| 验收 | ① 每个界面入口用隔离预览的合成数据走查，沿用现有的截图巡检，对比两种实现的截图。② Benchmark 的问答评价项经 Go Host 对基线不退化。③ 对外 MCP 的工具在新旧规范版本的客户端下各验证一遍。④ 访问矩阵扩展到协议层：用不同身份的令牌调用，结果与矩阵一致。⑤ 列出每个读取方并逐个确认它读的是 Host（上一轮的教训） |
| 回滚 | 关开关回到进程内实现 |
| 风险 | 界面直接使用存储层类型的地方比预期多；助手的首字延迟在多一次往返后变化 |

**进度（2026-12-15，界面的读路径）**：协议客户端 `AmaiHostClient` 与界面接口的协议实现 `AmaiHostReadPath` 已完成，开关 `hostReadPath`（默认关闭）；
读取方清单、已接上的入口与缺口见 §8.7。

**进度（2026-12-15，阶段 4 的其余部分）**：开关打开时助手面板经 `AssistantService`（服务端流），`amai-mcp` 换成 `amai-host mcp` 的薄转发，
记忆模型、记忆生成开关与状态、记忆语言、云端引擎的确认、API Key、ChatGPT 登录、Claude Code 检测与测试连接都以 Host 为准，本机不运行记忆生成；
§8.7 的 11 个缺口全部补上（契约追加 4 处，见 §8.7）。`amai-host serve --memory-generation=off` 让 Host 在本次进程里不运行记忆生成（对照测试与截图走查用）。
还没做：采集经协议提交给 Host（阶段 5）；验收 ②（Benchmark 的问答经 Go Host 对基线不退化）与 ④（访问矩阵扩展到协议层）没有在这一步重跑。

**阶段 4 的验收结果（2026-12-16 核对）**

| 条件 | 结果 | 证据 |
|---|---|---|
| ① 每个界面入口的截图对比 | 通过：36 张里 13 张逐像素相同，其余 23 张内容与布局逐项相同，差别只有窗口前后台与缩略图的重新编码 | §8.7「验证」第二步 |
| ② 问答评价项经 Go Host 不退化 | 部分：问答正确 30/39 对 29/39、幻觉 3/45 对 6/45，判为噪声（Fisher p 1.0、0.49）；`compare` 本身没有给幻觉率标"可能是噪声" | `docs/audits/2026-12-16-host-client-benchmark/README.md` |
| ③ 对外 MCP 在新旧规范版本的客户端下各验证一遍 | 通过：2025-06-18、2025-11-25、2026-07-28 与 OpenAI Tunnel 的收发 | `HostMCPForwardingTests`、`host/e2e/mcp_compat_test.go` |
| ④ 访问矩阵扩展到协议层（不同身份的令牌） | 部分：224 个组合经协议驱动 Host 时用测试构建的请求头切换主体，验证的是存储层按主体过滤，不是"令牌 → 主体"的映射；对外 MCP 的令牌 → 主体、吊销后被拒有端到端测试 | `docs/benchmark.md` §7.4；`HostMCPForwardingTests.tokensFromTheSettingsPage` |
| ⑤ 逐个读取方确认读的是 Host | 通过：82 个读取方逐个列出，界面接口 68 个里 67 个接上、1 个不经 Host；标 ○ 的入口接上了但没有对照测试 | §8.7 |

#### 阶段 5：单机切换

| 项 | 内容 |
|---|---|
| 目标 | macOS 上正式由 Go Host 持有主数据库 |
| 范围 | 数据接管（§8.4）；一体形态的打包与安装；Swift 应用变成纯 Client；发布流程 |
| 前置 | 阶段 4；影子运行期间没有未解决的差异 |
| 做法 | 沿用上一轮的四步：隔离实例验证 → 正式数据的副本上演练 → 日常实例切换 → 观察期 |
| 交付物 | 新版本的安装包；升级说明；回滚工具 |
| 验收 | ① 三种安装情形（全新、从 v0.3.x 升级、升级中途被杀）在隔离实例上各走一遍。② 副本演练：接管后的数据库与接管前逐表等价，全文索引重建后检索结果一致。③ 完整的 Benchmark 对基线不退化。④ 资源占用：Host 与 Client 两个进程分别测量并建立新的资源基线（旧的不可比，见 §9.2）。⑤ 观察期内日常使用无数据丢失，记忆生成的失败率不高于切换前 |
| 回滚 | 见 §8.4 |
| 风险 | 提交点之后新写入的数据在回滚时的去留 |

日常实例的切换是不可轻易逆转的操作，必须由你明确同意后才执行。

**进度（2026-12-16）**：打包（`amai-host`、`amai-inference` 进 `Amai.app`）、App 对两个进程的启动与监管、接管与回滚工具、隔离实例上的三种安装情形，
见 §8.8。采集经协议提交给 Host 另由发件箱的子任务完成；日常实例没有切换，正式数据的副本上没有演练。

**进度（2026-12-16，Swift 应用的采集变成纯 Client）**：开关 `hostReadPath` 打开时，采集 → 封装（`Sealer`）→ 发件箱 → `IngestService` 交给 Host，
本机主数据库不再写入感知数据。新 target `AmaiHostIngest`（不放进 `AmaiHostClient`：那是 amai-mcp、amai-bench 也链接的纯传输库，这里多了本机持久化与封装）。
打包与监管见 §8.8；日常实例的切换没做。

*发件箱的设计*

| 项 | 做法 |
|---|---|
| 位置 | `~/Library/Application Support/Amai/outbox/`：`outbox.sqlite`（WAL，`synchronous = FULL`）与 `blobs/<sha256>`。目录 0700、文件 0600 |
| 内容 | 只有已封装的东西：记录体是 `SealedBatch` / `RecognitionCompletion` / `GapNotice` 的 protobuf，图像是已永久脱敏、编码好的文件；另有事后识别的等待队列（位置与几何、已脱敏的标题）、删除过的时间段、死信（只有序号、种类、标识、时间与原因类别）。未脱敏的文字与画面只在采集器与封装的内存里（单元测试扫描发件箱目录，确认没有测试用的凭据） |
| 加密 | 不另做应用层加密，与原始缓冲 `raw/`（存的还是未脱敏的画面）相同：靠用户目录的权限与系统的磁盘加密（§11.1 第 8 条） |
| 写入 | 图像先写临时文件、同步、改名，再在一个事务里写引用它的记录（序号、本地版本号、事后识别的等待一并写）；崩溃时没提交的那条不存在，没被引用的文件在下次打开时清掉。打不开的发件箱改名留在旁边（不删），换一个新的发件箱与新的流 |
| 幂等与顺序 | 批次标识是幂等键；每条记录有流内单调递增、不复用的序号与本地版本号。只依据 Host 的结论删除：逐条（序号与版本都对上），或序号不大于连续确认水位（缺口要整段都不大于水位）。被缺口替换过的序号换了版本，迟到的旧结论删不掉新的记录 |
| 上传 | 每一轮：先补做待在 Host 上执行的删除 → 按序号取记录（≤100 条、≤4 MiB）→ 图像先 `HEAD`，没有再 `PUT` → `Submit` → 逐条结论（已保存 / 重复 / 因墓碑丢弃：删除；永久拒绝：进死信区，不阻塞；稍后重试：缺图时标为未上传马上重发，其余按 Host 建议与指数退避）→ 按水位删除 → 处理墓碑。网络错误按指数退避加抖动（1 秒到 5 分钟），设备被拒时至少 5 分钟；不因重试时间而放弃。没有记录时每 60 秒发一次空的 `Submit`，取墓碑、确认墓碑编号 |
| 上限 | 默认 50,000 条、2 GiB（记录体加图像文件）、30 天。超出时裁到上限的 90%：先去掉最旧记录的图像（另记一条只占自己序号的缺口，`dropped_images`），还超再丢最旧的整条（缺口占住这些序号，紧接在同原因缺口之后的并进那一条），保留期限到了的同样换成缺口（reason `retention`）。D9 的默认值就此定下，仍可改 |
| 缺口原因 | `capacity`、`retention`、`failure`（图像被 Host 拒收或本机文件损坏，只去掉图像）、`erased`（用户删除或 Host 的墓碑；新的类别，Host 的原因格式接受它） |
| 删除 | `OutboxUploader.erase` 与上传互斥：正在发的那一批先发完，然后在一个事务里把这段时间的记录换成 `erased` 缺口、删掉等待中的事后识别、记下这段时间与一条待执行的 Host 删除，再调用 `EraseRange`。Host 不可达时删除留在待执行里，之后每一轮先补做它，补做完之前不发任何记录。之后落在这段时间里的批次与补写不再写入 |
| 墓碑 | Host 在 `Submit` 的响应里下发：清掉这台设备上那段时间的原始缓冲（`PerceptionCoordinator.erase`）与发件箱里的记录，记下处理到的编号，下一次 `Submit` 确认 |
| 规则版本 | 与 Host 的复检照 ADR-0021：L4 规则比 Host 新时 Host 回稍后重试（建议一小时），记录留在发件箱里等 Host 升级，不挡后面的记录；脱敏版本过低或缺失时永久拒绝，进死信区 |
| 事后识别 | 等待中的任务从主数据库的 `deferred_ocr` 移到发件箱的 `deferred` 表（同样的字段，`same_as` 的语义与次序相同）。补写作为记录写进发件箱，与取出等待是一个事务；补做识别后的画面是第二条补写（同样的文字加上画面，Host 对已补上的面只附图） |

*`AppModel`*（只动采集与入库）：开关打开时建 `HostIngestPipeline`（与读路径共用一个 `HostClient`），感知层的批次接收方换成它，`DeferredRecognizer`
的补写交给发件箱；不建 `ObservationBridge` / `WindowBatchIngest`，不做本机库的启动维护（完整性检查、L4 重检、孤儿清扫）与保留清理，
也不做本机库里的来源交接与旧缓冲的读完（v0.2.x 升级上来、旧缓冲还没读完的安装要先关着开关读完）。原始缓冲的保留与清理不变（`RawSpool`）。
删除时间段：原始缓冲、本机库里切换之前的数据（与开关关闭时相同）、发件箱、Host 依次删除，界面显示 Host 的结果。开关关闭时与以前完全相同。
开关打开时本机主数据库一律不打开（与 §8.8 的一体形态一致）：Markdown 导出与助手检索索引的清理是 Host 的后台任务（`export.markdown`、`recall.cleanup`，
导出目录在接管时设为原来的记忆目录），删除时间段只删原始缓冲、发件箱与 Host 上的数据。

*测试*（`Tests/AmaiHostIngestTests`，起真实的 Go Host 子进程，正式构建、记忆生成关闭；PATH 里没有 go 时跳过）：

- 发件箱的单元测试 7 个：序号与重开、只存已封装的内容与文件权限、条数上限的缺口、字节上限先丢图像、删除时间段、写到一半中断、事后识别的等待。
- 故障与恢复 8 个，结论都从 Host 读（`PrivacyService.GetStatistics`、`ObservationService`、`IngestService.GetStreamState`、`StatusService` 的设备同步状态）：
  Host 在 `Submit` 途中被杀、另有一次响应丢失 → 重启后 24 批、24 条感知数据都在，图像都附上，水位到最后一条、水位之上没有残留，丢失响应的那批回"重复"；
  发件箱满（上限 10 条，积压 25 批）→ 缺口声明占住被丢的序号，Host 的水位到底，Host 记下同样个数的缺口，留下的是最新的批次；
  发件箱写到一半时的磁盘内容（图像已落盘、记录未提交，WAL 末尾另加半页垃圾）重新打开 → 已提交的 5 批都在、孤儿图像清掉、之后的写入照常，Host 收到 7 批、水位 7；
  上传进行中删除第 5–12 批的时间段 → 删除开始之后这段时间里的批次一条也没有再发出，删除之后才到的批次被发件箱挡住，Host 上这段时间没有数据、其余 12 批都在，设备确认了墓碑；
  Host 停着时删除 → 删除留在待执行里，Host 回来之后先删再传，删除之前已经送到的也删掉了；
  L4：密码管理器、凭据关键词、没有声明 L4 判定三种在 Host 上的等级与进程内的存储完全相同，被篡改（清掉 L4 判定）的凭据行经 Host 复检仍是 L4，
  规则版本更新的那批留在发件箱里（水位停在它前面、之后的照常到达），脱敏版本缺失的进死信区；
  图像：`PUT` 成功而 Client 没收到结果，下一轮 `HEAD` 命中、不再上传；同一批两个面共用一个图像文件时见下面的差异。
- 对照 1 个：同一份合成采集流（阶段 1 等价性夹具的组成，见测试文件开头）分别走进程内与经 Host，两个库按表投影成与自增主键无关的行逐行比较：
  233 行（capture 6、context 14、block 172、content 17、observation 20、blob 3、deferred_ocr 0、tombstone 1）除下列允许的差异外全部相同：
  `capture.origin`（进程内是入库路径的名字 `unchecked` / `failing`，Host 统一为 `batch`，2 行）、`observation.raw_ref`（原始缓冲的位置留在设备上，Host 为 NULL，1 行）、时间取到毫秒。
  为了让 `content.first_seen` 相同，发件箱里补写的次序与主数据库相同（指向别人的先写）。旧原始缓冲供数的整屏画面不在经 Host 的路径上，不比较。

*发现的差异与限制*

- 同一批里几个面引用同一个图像文件时，Host 把暂存的上传留到这一批最后一个引用才用掉（之前的复制一份），一次上传、一轮附完（2026-12-16 改，Go 测试
  `TestImages_OneUploadReferencedByManySurfacesAttachesInOneRound`）。
- 进程内的存储信任同一进程里的封装、不复检 L4；Host 复检。被篡改或规则落后的 Client 封装出的内容，两边的等级会不同（Host 更严，这是复检的目的）。
- 事后识别经 Host 时，`DeferredCompletionOutcome.newBlocks` 恒为 0、附图的结果只能是"已保存 / 没保存"（同屏复用由 Host 判断），运行状态里的这两项计数与进程内不同；
  进程重启之后才来的附图没有文字可带，跳过（文字已经交出去了）。
- 界面还没有显示发件箱的积压与"未同步到 Host"（§5.5 的故障表）；计数在 `Outbox.counts()` 与 `OutboxUploader.statistics`。
- 是否保存画面以 Host 的 `stores_images` 为准（`HostImagePolicy`，读 `AppModel` 的 Host 设置镜像、记在偏好里）：Host 不可达时沿用最近一次已知的值，
  从未连上过时不保存（fail-closed）。采集总是把画面随批次交来（只在内存里），发件箱每批现定。
- 打不开而改名留下的发件箱：任何一次时间段删除（本机删除与 Host 的墓碑）都整个删掉它们（无法按时间段处理），旁置超过 30 天也删除；日志只有个数。
- 全新安装（没有 Swift 的库）时接管同样写入设置：本机模型标签按 `LocalInferenceBackend.defaultModelTag`、导出目录是记忆目录（之前设置表是空的）。
- 没有在隔离实例上经 App 的图形界面走查开关打开时的采集 → 删除 → 重启（屏幕录制的授权需要交互）。Benchmark 在 2026-12-16 补做（见下）。

**阶段 5 的验收结果（2026-12-16 核对）**

| 条件 | 结果 | 证据 |
|---|---|---|
| ① 三种安装情形在隔离实例上各走一遍 | 通过（经脚本与包里的 `amai-host`，不经 App 的图形界面） | `scripts/verify-host-adoption.sh`，§8.8「验证」 |
| ② 副本演练：逐表等价、全文索引重建后检索一致 | 通过：32 张基线表约 1,810 万行逐表相同，200 词检索比对 200/200，导出 63/63 逐字节相同（1 个冲突由演练造成），没有发现数据丢失；13 个故障检查点里只有 4 个在副本上验证，其余 9 个只在合成数据上；演练发现的问题修复之后没有在副本上重跑 | `docs/audits/2026-12-16-host-adoption-rehearsal.md` |
| ③ 完整的 Benchmark 对基线不退化 | 部分：质量类判为噪声；资源与耗时有架构固有的差别（多一个进程、modernc 的检索慢约 60%、入库耗时定义不同）；`check` 的形式结论不通过 | `docs/audits/2026-12-16-host-client-benchmark/` |
| ④ 两个进程分别测量并建立新的资源基线 | **未做**：只有 Benchmark 的分进程读数与演练时有并行负载的参考数字，没有日常使用下的长时间测量 | — |
| ⑤ 观察期内无数据丢失、失败率不高于切换前 | **未开始**：日常实例没有切换 | — |
| 交付物：安装包、升级说明、回滚工具 | 部分：打包与回滚工具（`adoption rollback`）已实现；正式签名与公证没有执行；升级说明没有写 | §8.8 |

#### 阶段 6：跨设备能力

| 项 | 内容 |
|---|---|
| 目标 | 第二台设备能配对、上报、离线后补传；多设备时间线进入记忆生成 |
| 范围 | 配对与远程传输；Client 的持久化发件箱（已在阶段 5 实现，见阶段 5 的进度）；设备维度进入概览与调度；晚到数据的处理；配置与指令的下发；第二个 Client |
| 前置 | 阶段 5；补做算法、D11、D14 已定；V8（如果第二个 Client 是移动设备） |
| 交付物 | 第二个平台的 Client（技术栈由你决定，本报告不预设）；多设备的测试套件（§9.3） |
| 验收 | §9.3 的同步、故障恢复、多设备测试全部通过；多设备场景的 Benchmark 建立新基线；单设备场景对原基线不退化 |
| 回滚 | 跨设备能力由开关控制；关闭后 Host 只接受同机 Client |
| 风险 | 概览的设备维度与晚到数据的补做是新的记忆算法，不是移植 |

**进度（2026-12-25，最小 PoC）**：Node 的协议客户端可以经 TLS 连接其他机器上的 Hub（`HubEndpoint.remote`，按 §6.2 固定证书指纹、用配对码登记）。
一个隔离的 Hub 与两个 Node 进程在一台机器上通过了配对、并发上传、断线重连、离线补传、幂等与完整性的检查；步骤、结果、没有验证的部分、
发现的问题与双机验收步骤见 [E23](../eval/experiments/E23-remote-node/README.md)。没有接入 App。

- **设备删除自己的数据（ADR-0025）**：只有 `sensor` 的设备原来会因为一条待执行的删除而永久停止上传。现在它经 `IngestService.EraseDeviceRange`
  删除自己上报的一段时间，其他设备的数据、墓碑与上传不受影响；Hub 离线时删除留在设备上，恢复后先补做再上传。数据库多一条迁移（`0007`）。
- **吊销设备**：`amai-hub devices list | revoke`（§5.4）。
- **双机验收（2026-12-26）**：隔离的 Hub 与一个 Node 在一台 Mac 上，另一个 Node 在另一台上经 Tailscale 直接连接，39/39 通过，包括真实断开 Wi-Fi、
  吊销与连续 18 分钟的上传；睡眠唤醒、换网络与 App 本身没有验证（E23「双机验收」）。
- **App 接入（2026-12-26）**：第一版已实现（连接、配对、设备管理、远程 MCP、发件箱恢复），做法与限制见 [remote-app-plan.md](remote-app-plan.md)，双机验收见 [E24](../eval/experiments/E24-remote-app/README.md)。
  多设备的记忆生成没有改。

#### 阶段 7：清理

删除 Swift 里已由 Host 取代的模块（`AmaiStore`、`AmaiAgent`、`AmaiMemoryAgent`、`AmaiPrivacy`、`AmaiCloud`、`AmaiAssistant` 的 Host 侧部分、`AmaiMCP`、`AmaiMemoryMigration` 的导出部分）、双写开关、进程内驱动之外不再需要的评测代码。更新 `AGENTS.md`、`architecture.md`、`memory.md`、`release.md`。这一步在阶段 5 的观察期结束后即可开始，与阶段 6 并行。

删除之前要确认 Benchmark 不再依赖被删的模块：进程内驱动在阶段 5 之后只用于对照，届时决定是保留一个冻结的 Swift 参考实现供对比，还是只留经协议的驱动。

### 8.4 数据迁移与兼容

**接管方式：Go Host 直接接管现有的数据库文件，追加迁移，不做导出再导入。** 依据：schema 的含义不变；感知数据量大，逐行转换没有收益；V2 验证的正是 Go 能否无损读写这个文件。

流程沿用 `AmaiUpgrade` 已经验证过的形状（`Sources/AmaiUpgrade/UpgradeMigration.swift`；日志先行、演练、单一提交点、提交前可完整回滚）：

1. **预检**：数据库的迁移集合恰好是 v1 到 v7；完整性检查通过；磁盘空间足够；没有其他进程打开它。
2. **备份**：`VACUUM INTO` 生成快照；图像目录的文件清单与哈希；配置文件副本。
3. **演练**：在快照的副本上执行全部步骤并校验。发现差异到此为止，正式库不动。
4. **接管正式库**：登记基线；追加设备表与列，把现有数据归到"本机"这台设备；重建四张全文索引；并入助手的对话记录；把配置文件里属于 Host 的项写进设置表；助手与引擎的授权以数据库为准。
5. **校验**：行数与演练一致；外键检查；抽样比对检索结果；图像可读（格式方案定了之后，含必要的转码）。
6. **提交点**：写下"由 Go Host 持有"的标记。
7. 启动 Host；Client 改为经协议工作。

**不变的东西**：数据目录的位置、图像文件的路径规则、Markdown 导出的目录与格式、对外 MCP 的工具名与返回形状（外部 Agent 的配置只需要换可执行文件路径）。

**升级路径的约束**：v0.2.x 及更早的用户必须先升级到 v0.3.x 完成 Markdown 到数据库的迁移，再升级到新架构。Go Host 不实现 v0.2.x 的迁移。

**原始缓冲与设备本机状态**不迁移：它们留在 Client，格式不变。

### 8.5 回滚机制

| 时点 | 回滚方式 | 数据影响 |
|---|---|---|
| 阶段 1–4 | 关闭开关或回退版本 | 无。正式库始终由 Swift 实现持有，schema 不变 |
| 阶段 5，提交点之前 | 自动恢复到快照 | 无 |
| 阶段 5，提交点之后、观察期内 | 用回滚工具：停止 Host，恢复快照，装回上一个 Swift 版本 | 提交点之后新产生的数据不在快照里 |
| 观察期之后 | 不再支持回到 Swift Host | — |

（实现见 §8.8：两种回滚都实现了，缺省 reverse；观察期由用户以 `adoption discard-backup --confirm` 结束，之后 snapshot 回滚不可用。）

提交点之后新数据的去留有两种做法，需要你选（D15 的一部分）：

- **只留快照**：回滚丢失提交点之后的数据。简单，观察期应当短。
- **追加的迁移对旧版本可逆**：新增的表与列都是追加的，回滚工具删掉它们并恢复迁移台账，旧的 Swift 版本就能直接打开同一个文件，提交点之后的感知数据与记忆都保留。`AmaiStore` 里已经有同类工具的先例（`removePeopleSchema`，`Sources/AmaiStore/AmaiDatabase+PersonMerge.swift:266-283`）。代价是要写并测试这个逆向步骤，并且全文索引要用 Swift 的分词再重建一次。

建议采用第二种：观察期可以更长，回滚的代价更小。

### 8.6 潜在技术风险

见 §10.1。

### 8.7 阶段 4 的读取方清单

范围：`Sources/Amai` 交给界面的闭包（`AmaiMemoryUI` 的四组界面接口）与界面直接调用的 `AppModel` 存储、记忆、人物、隐私、设置、导出、删除、状态接口；
助手面板与 `amai-mcp` 见本节末尾。采集与入库不在清单里（阶段 5）。

**统计**（2026-12-15 第二步之后）：共 82 个读取方或写入方。68 个在四组界面接口里：67 个已接上协议实现，1 个本来就不经 Host（`openEvidence`）。
`AppModel` 里另有 14 个：接上 11 个，3 个属于设备本机或暂不换。第一步留下的 11 个缺口全部补上：界面接口的形状 1 个（`imageRetention` 改成异步）、
设置与状态 7 个（按"以 Host 为准"，见下）、契约缺方法 3 个（已追加）。

**开关**：`hostReadPath`（`Sources/Amai/HostReadPathSetting.swift`，来源的解析在 `AmaiHostClient/HostConnectionSettings.swift`，amai-mcp 读同一套）。开发者设置，
读 UserDefaults（也可以作为启动参数 `-hostReadPath YES`，只进参数域、不写偏好）
与环境变量 `AMAI_HOST_READ_PATH`，环境变量优先；不进配置文件（配置文件的格式不因阶段 4 改变）。地址：`hostSocket` / `AMAI_HOST_SOCKET`、`hostDataDirectory` /
`AMAI_HOST_DATA_DIR`，默认值与 `amai-host serve` 相同（`~/Library/Application Support/Amai-Host` 与其中的 `host.sock`）。设备身份 `hostAuth` / `AMAI_HOST_AUTH`：
`device`（默认，设备密钥在钥匙串，第一次连接时用本地令牌申请配对码完成本机配对，之后挑战登录、到期前续期）或 `local`（直接用本地令牌）。
本机配对申请 `sensor` 与 `owner` 两个角色（`DeviceKeyAuthenticator.localClientRoles`：App 既上报采集数据又是界面；其他使用方按各自需要）。
2026-12-17 修正：此前只申请了 `owner`，开关打开时发件箱的 `Submit` 被 Host 以 `PERMISSION_DENIED` 拒绝（之前的上传测试都用本地令牌，`local` 设备本来就有
`sensor`，没覆盖到）。已经以旧版配对、只有 `owner` 的身份不重新配对：用已保存的身份第一次登录之前（每个进程一次），App 经本地令牌调用
`POST /v1/admin/devices/{id}/roles`（`{"roles": [...]}`，只补不减、可重复，返回之后的角色）补齐，设备标识与发件流不变、不留下废弃的设备行。
这个端点只接受本机 socket 上的本地令牌（同机、同一用户；本地令牌本来就能申请任意角色的配对码，不扩大权限），owner 设备的令牌不能改别的设备；
设备不存在或已吊销时 404。Host 是没有这个端点的旧版本（404/405）时照常登录；Host 暂时不可用（5xx、连不上）时登录失败，由调用方按各自的退避重试。
发件箱对 `PERMISSION_DENIED` 的等待保持 300 秒：角色的问题在登录前已经解决，到这里的是重试也不会变的拒绝。
开关打开时 `AppModel` 用 `.host(_:)` 构造界面接口，界面视图不变；关掉回到 `.database(_:)`。

**以 Host 为准（2026-12-15 定）**：记忆生成归 Host（ADR-0019），所以开关打开时记忆模型、记忆生成开关、记忆语言、云端引擎的确认、API Key、
菜单与设置页显示的记忆生成状态都读写 Host：`AppModel` 保留一份 Host 设置的镜像（`hostModelSettings`，启动时、每 10 秒、每次修改后更新），
`consolidationModel`、`memoryGenerationConfiguration`、`memoryLanguage`、`memoryGenerationCloudEngine`，以及 `assistantConfiguration` 里的助手模型、
助手的云端确认与输入检测（2026-12-16 追加，见下文"助手面板"）在开关打开时取镜像；修改经 `UpdateSettings`
（先读版本再写，版本冲突时重读一次），本机 `config.json` 里的这几项不读也不改（关掉开关回到本机配置）。API Key 经 `SetSecret` 存进 Host 的凭据存储，
设置页只看到掩码，明文不回到这台设备。记忆语言的选择在界面上是同步的：先显示新的选择，写入失败时恢复原来的并在菜单里提示。

**本机的记忆生成**：开关打开时 `AppModel.init` 不创建 `MemoryGenerationRunner` 与本机的按需分类服务（`PrivacyClassificationService`），也不收尾上一次的运行记录、
不同步本机库里的云端引擎授权；`syncMemoryGeneration`、`identifyPeople` 因此在本机什么都不做，"识别人物"走 `IdentifyPeople`。采集、Bridge 入库、
本机库的维护与 Markdown 导出照旧（本机库不再有新的记忆写入）。关掉开关、重新启动 App 之后本机的记忆生成照常运行。

**协议客户端**（`Sources/AmaiHostClient`）：Network.framework 的 Unix socket 上手写 HTTP/1.1（keep-alive 连接池；同时在途的一元调用 ≤ 3，给流留出 Host 每设备
4 个并发位置中的一个）；Connect 一元调用（`application/proto`）与服务端流（`application/connect+proto`，5 字节信封、结束帧里的错误）；每个请求带
`Amai-Protocol-Version` 与 `Connect-Timeout-Ms`；UNAUTHENTICATED 时作废令牌重试一次；超时（`HostTransportError.timedOut`）与取消（断开连接，Host 随之取消）；
错误分为 `HostCallError`（Connect 错误码与说明）、`HostTransportError`、`HostAuthError`。设备身份：`LocalTokenAuthenticator`（被拒时重读文件）、
`DeviceKeyAuthenticator`（P-256，CryptoKit；`KeychainDeviceKeyStore` / `InMemoryDeviceKeyStore`）。amai-bench 的 Host 驱动改用它（顺序调用、不设总时限，行为不变）。

**读路径**（`Sources/AmaiHostReadPath`）：`HostReadPath` 每个方法对应一个 RPC，把回复还原成存储层的类型（`AmaiStore` 为此加了 `package` 级的 `restored(...)`，
只赋值）；Host 的错误码还原为 `StoreError`（NOT_FOUND → `notFound`，按标识读取时还原为 nil；INVALID_ARGUMENT → `invalidWrite(说明)`；PERMISSION_DENIED →
`accessDenied`；UNAVAILABLE → `unusable`），界面的错误文案因此与进程内一致；传输层的失败不伪装成"数据文件无法打开"。

#### 界面接口

✓ 已接上，并在对照测试里与进程内实现逐项比较（`Tests/AmaiBenchmarkTests/HostReadPathTests.swift`）；○ 已接上，没有对照测试；— 不经 Host；✗ 缺口。

| 读取方 | 现有实现 | 对应 RPC | 差异或缺口 |
|---|---|---|---|
| `MemoryManagementEnvironment.searchMemories` | `searchMemories(_:as: .owner)` | `MemoryService.SearchMemories` | ✓ 偏移分页改为从头翻游标 |
| `.memory` | `memory(id:as:)` | `MemoryService.GetMemory` | ✓ NOT_FOUND → nil |
| `.createMemory` | `createMemory(_:by: .user)` | `MemoryService.CreateMemory` | ✓ |
| `.updateMemory` | `updateMemory(id:_:by: .user)` | `MemoryService.UpdateMemory` | ✓ `MemoryChange.floor` 不在契约里（只有记忆生成用，界面不设） |
| `.confirmMemory` | `confirmMemory(id:)` | `MemoryService.ConfirmMemory` | ✓ |
| `.retireMemory` | `retireMemory(id:by: .user)` | `MemoryService.RetireMemory` | ○ |
| `.deleteMemory` | `deleteMemory(id:by: .user)` + 清理助手检索索引 | `MemoryService.DeleteMemory` | ○ 删的是 Host 的数据，本机索引不变，不清理 |
| `.setMemoryPrivacy` | `setMemoryPrivacy(id:level:)` | `MemoryService.SetMemoryPrivacy` | ✓ |
| `.memoryRevisions` | `memoryRevisions(id:as:)` | `MemoryService.ListMemoryRevisions` | ✓ |
| `.mergedMemories` | `memoriesMerged(into:as:)` | `MemoryService.ListMergedMemories` | ✓ |
| `.activities(day)` | 按天分页读完 | `ActivityService.ListDayActivities` | ✓ |
| `.activity` | `activity(id:as:)` | `ActivityService.GetActivity` | ✓ |
| `.saveActivity` | `upsertActivity(_:by: .user)` | `ActivityService.SaveActivity` | ✓ |
| `.deleteActivity` | `deleteActivity(id:by: .user)` + 清理索引 | `ActivityService.DeleteActivity` | ○ 同 `deleteMemory` |
| `.setActivityPrivacy` | `setActivityPrivacy(id:level:)` | `ActivityService.SetActivityPrivacy` | ✓ |
| `.searchActivities` | `searchActivities`（关键词，100 条） | `ActivityService.SearchActivities` | ✓ |
| `.notes` | `notes(scope:as:)` | `NoteService.ListNotes` | ✓ |
| `.createNote` | `createNote(scope:body:privacy:by:)` | `NoteService.CreateNote` | ✓ |
| `.updateNote` | `updateNote(id:body:by:)` | `NoteService.UpdateNote` | ✓ |
| `.deleteNote` | `deleteNote(id:by:)` | `NoteService.DeleteNote` | ○ |
| `.setNotePrivacy` | `setNotePrivacy(id:level:)` | `NoteService.SetNotePrivacy` | ✓ |
| `.evidence` | `evidence(of:as:)` | `EvidenceService.ListEvidence` | ✓ |
| `.describeEvidence` | 活动、感知数据、内容块三种读取 | `EvidenceService.DescribeEvidence` | ✓ 批量的 RPC 每次只问一条（界面逐条调用，不改界面） |
| `.openEvidence` | App 的跳转 | — | — Client 内部 |
| `.exportMarkdown` | `MemoryExporter`（写用户选的目录，台账在本机数据库） | `ExportService.ExportMarkdown`（流）+ `ConfirmMarkdownExport` | ✓ 文件逐字节相同；冲突、另存用户版本与替换在这台设备上按同样的规则做（`HostMarkdownExport`），台账在 Host。迁移时才用的"与导入来源相同则替换"不在这里 |
| `.exportJSON` | `MemoryJSONExporter.write` | `ExportService.ExportJSON`（流） | ✓ 报告里的条数从文档本身数出 |
| `.frames` | `observationFrames` | `ObservationService.ListFrames` | ✓ |
| `.image` | `observationImage(id:as:maxHeight:)` | `GET /v1/observations/{id}/image` | ✓ 图像的隐私概况不返回（界面不用）；Host 为此追加了 owner 专用的原因头（见下） |
| `.latestObservation` | 检索第一条的末次时间 | `ObservationService.GetLatestObservationTime` | ✓ |
| `.recordingStatus` | 采集状态 + 本机游标 + 配置 | `StatusService.GetStatus` + 本机采集状态 | ○ 记忆生成的开关与进度取 Host 的（活动页显示的是 Host 的活动） |
| `PeopleEnvironment.overview` | `peopleOverview(as:)` | `PeopleService.ListPeopleOverview` | ✓ |
| `.person` | `person(id:as:)` | `GetPerson` | ✓ |
| `.memories` | `memories(ofPerson:as:)` | `ListPersonMemories` | ✓ |
| `.linkedPeople` | `people(linkedTo:as:)` | `ListLinkedPeople` | ✓ |
| `.links` | `personLinks(as:)` | `ListPersonLinks` | ✓ |
| `.sources` | `personSources(id:as:)` | `ListPersonSources` | ✓ |
| `.revisions` | `personRevisions(id:as:)` | `ListPersonRevisions` | ✓ |
| `.search` | `searchPeople`（50 条） | `SearchPeople` | ✓ |
| `.merges` | `personMerges(statuses:involving:as:)` | `ListPersonMerges` | ✓ 空的状态集合：存储层返回空，契约里表示"全部"；读路径保持存储层的语义（不发请求） |
| `.mergedProfiles` | `profilesMerged(into:as:)` | `ListMergedProfiles` | ✓ |
| `.create` | `createPerson(_:memories:by: .user)` | `CreatePerson` | ○ |
| `.update` | `updatePerson(id:_:by: .user)` | `UpdatePerson` | ✓ `addAliases`、`mergeAttributes`、`floor` 不在契约里（只有记忆生成用）；给出时拒绝而不是丢掉 |
| `.delete` | `deletePerson(id:by: .user)` | `DeletePerson` | ○ |
| `.setPrivacy` | `setPersonPrivacy(id:level:)` | `SetPersonPrivacy` | ✓ |
| `.link` / `.unlink` | `linkPersonMemory` / `unlinkPersonMemory` | `LinkPersonMemory` / `UnlinkPersonMemory` | ○ |
| `.merge` | `mergePeople(keeping:merging:by:proposal:)` | `MergePeople` | ✓ |
| `.undoMerge` / `.rejectMerge` | `undoPersonMerge` / `rejectPersonMerge` | `UndoPersonMerge` / `RejectPersonMerge` | ○ |
| `.identify` | `AppModel.identifyPeople`（记忆生成的 Agent） | `PeopleService.IdentifyPeople` | ○ 结论枚举在 App 里本地化成相同的说法；会调用模型，没有测试 |
| `ObservationBrowserEnvironment.search` | `searchObservations(_:as:)` | `ObservationService.SearchObservations` | ✓ |
| `.detail` | `observation(id:as:)` | `GetObservation` | ✓ 显示器编号、窗口编号、原始缓冲位置不在契约里（平台相关、留在设备上，ADR-0020），为 nil：检查器的"原始画面"一行不显示 |
| `.setBlockPrivacy` | `setBlockPrivacy(ids:level:basis: .user)` | `SetBlockPrivacy` | ✓ |
| `.setContextPrivacy` | `setContextPrivacy(observationId:field:level:basis:)` | `SetContextPrivacy` | ✓ |
| `.setObservationPrivacy` | `setObservationPrivacy(id:level:basis:)` | `SetObservationPrivacy` | ○ |
| `.erase` | `AppModel.eraseEverything`（原始缓冲、本机库、索引） | `ObservationService.EraseRange` | ✓ 开关打开时先删这台设备上的（与关闭时相同），再删 Host 上的，界面显示 Host 的结果：删除不因开关变弱 |
| `.derivedImpact` | `previewErase(from:to:as:)` | `PreviewErase` | ✓ |
| `.image` | 同上 | 同上 | ✓ |
| `PrivacySettingsEnvironment.grants` | `grants()` | `PrivacyService.ListGrants` | ✓ |
| `.setGrant` / `.removeGrant` | `setGrant` / `removeGrant` | `SetGrant` / `RemoveGrant` | ○ |
| `.statistics` | `statistics()` | `GetStatistics` | ✓ 去重前的引用行数与辅助功能内容块的分项不在契约里（界面不显示）；文件与索引字节数是 Host 的库 |
| `.loadTextRetentionDays` | 本机 `config.json` | `GetRetention` | ✓ |
| `.saveTextRetentionDays` | 写 `config.json` 并重启清理循环 | `SetRetention` | ○ 界面没有"读到的版本"：先读版本再写（两处同时改时后写的生效） |
| `.memoryEngine` | 本机的记忆模型配置 | `SettingsService.GetSettings`（`memory_engine`、`memory_model.source`） | ○ 名称沿用本机的来源标题 |
| `.loadCloudEngineImages` / `.saveCloudEngineImages` | `config.json` + 同步引擎授权 | `GetSettings` / `UpdateSettings`（`cloud_engine_images`） | ○ 同样先读版本再写；授权的同步由 Host 做 |
| `.imageRetention` | `config.json` | `GetRetention`（`stores_images`、`image_retention_days`） | ✓ 界面接口改成异步（`load()` 时读，读不到时不显示这一行）；对照测试比较 |

（表里把成对的写法合并成一行；按闭包计：记忆页 30、人物 20、屏幕记录 8、隐私设置 10，共 68。）

#### `AppModel` 里的其余入口

| 读取方 | 现有实现 | 对应 RPC | 差异或缺口 |
|---|---|---|---|
| `observationStatistics`（运行状态页，30 秒一次） | `statistics()` | `PrivacyService.GetStatistics` | ○ |
| `memoryGenerationState`（菜单的问题提示、运行状态页） | 本机调度器 + 配置 + 游标 | `StatusService.GetStatus`（追加 `engine_readiness`、运行计数、连续失败、最近运行时刻） | ✓ 以 Host 为准，每 10 秒读一次；Host 没有接入记忆生成（或 `--memory-generation=off`）时不提示模型问题 |
| `memoryGenerationStatus()`（设置页） | 本机调度器 | — | ○ 本机不运行记忆生成，为 nil（没有界面在用它；状态见上一行） |
| `applyConsolidationModel` / `consolidationModel` | 写 `config.json` | `SettingsService.UpdateSettings`（`memory_model`） | ✓ 以 Host 为准；`local_model_tag` 是 Host 推理服务上的模型，写回时保留 Host 原来的值 |
| `applyMemoryGeneration(enabled:confirmCloudEngine:)` | 写 `config.json` + 授权 | `UpdateSettings`（`memory_generation_enabled`、`confirmed_cloud_engine`） | ✓ 授权的同步由 Host 在保存后做 |
| `setMemoryLanguage` | 写 `config.json` | `UpdateSettings`（`memory_language`） | ✓ 界面是同步的：先显示，失败时恢复并在菜单提示 |
| `cloudEngine(for:)`（引导与设置里说明发送范围） | 本机的引擎工厂 | `GetSettings.memory_engine`；还没保存的选择用追加的 `ModelAccountService.DescribeMemoryEngine` | ✓ 改成异步（设置页两处调用相应改成 `await`） |
| 设置视图直接读写钥匙串的 API Key | `KeychainStore` | `ListSecrets` / `SetSecret` / `DeleteSecret` | ✓ 存进 Host 的凭据存储，不留在本机；设置页只拿到掩码（`AppModel.storedAPIKeys` / `saveAPIKey` / `deleteAPIKey`，关闭时仍是钥匙串） |
| `applyAssistant` / `syncAssistantAccess` | 写 `config.json` + `syncAssistantGrants` | `UpdateSettings`（`assistant`）+ 追加的 `PrivacyService.SyncAssistantGrants` | ✓ 助手模型、云端确认、输入检测以 Host 为准（先显示，失败时恢复并在菜单提示）；授权一个事务整体替换，启动时与保存后同步；快捷键与授权的选择留在本机配置 |
| ChatGPT 订阅的登录、状态、模型列表 | `ChatGPTSession` | 追加的 `ModelAccountService`（`SignInChatGPT` 服务端流等 5 个方法） | ✓ 登录在 Host 上（令牌只在 Host）；**只在 Client 与 Host 同机时可用**（回调监听在 Host 所在机器的 127.0.0.1），跨设备另行定义 |
| `claudeCodeStatus` / `testConnection` | 本机检测 | 追加的 `DetectClaudeCode` / `TestModelConnection` | ✓ 在 Host 所在机器上检测与测试；没保存的 Key 随请求带过去，Host 不保存 |
| `lastMemoryUpdate`（扫记忆目录） | 本机导出目录 | — | — 定时导出在 Host（`export_dir` 只能经 `amai-host settings` 设置），阶段 5 随导出的归属一起定 |
| 2 秒轮询（`status`、`memoryGenerationState`、`issues`） | 定时器 | `StatusService.WatchChanges` | — 未换：界面接口自己按需重读；客户端已能消费服务端流 |
| `upgradeRemnants`、本地模型的下载、采集状态、权限 | 本机 | — | — 设备本机，不经 Host |

#### 契约与 Host 的追加

- `GET /v1/observations/{id}/image`：owner 的 404 另带 `X-Amai-Image-Unavailable`（none、withheld、expired、fileMissing、unreadable）或 `X-Amai-Image-Denied`，
  界面据此区分"没能完成脱敏""已过期""损坏"；其他主体仍是不可区分的 404（`host/internal/query/image.go`，Go 测试 `TestE2E_ImageUnavailableReasonOnlyForOwner`）。
  只改了 `observation.proto` 的注释，消息与方法没有变化（`buf breaking` 通过）。
- 第一步没有追加方法或字段。第二步（2026-12-15）只追加（`buf lint`、`buf breaking --against` refactor/host-client 通过）：
  - `PrivacyService.SyncAssistantGrants`：整体替换助手的授权（L0–L2；L2 记为已确认；不授予图像）。
  - 新的 `ModelAccountService`（`model_accounts.proto`）：`GetChatGPTAccount`、`SignInChatGPT`（服务端流：先给授权页地址，登录完成后给状态）、
    `SignOutChatGPT`、`ListChatGPTModels`、`MarkChatGPTWelcomed`、`DetectClaudeCode`、`TestModelConnection`、`DescribeMemoryEngine`；
    失败类别 `ModelCallFailure.kind` 与 Go 的 `llm.ErrorKind` 同一套，Swift 还原成 `CloudError`，设置页的说法不变。
  - `MemoryGenerationStatus` 追加 `engine_readiness`（`MemoryEngineReadiness`）、`agent_runs`、`fallback_runs`、`consecutive_failures`、`last_run_time`。
  - `AskRequest.regenerate`（撤回最后一条回答再问一次）与 `AskFinished.message_id`（回答在对话记录里的标识）。
- Host：一个 ChatGPT 会话接进记忆生成、助手与按需分类（此前按"不可用"处理）；`amai-host serve --memory-generation=off`（本次进程不运行记忆生成，
  设置表不变）；`amai-host mcp` 的转发补上 2026-07-28 要求的 `Mcp-Method` / `Mcp-Name` 请求头（之前 2026-07-28 的请求经转发全部被拒）。
  测试构建的脚本助手模型 `AMAI_HOST_TEST_ASSISTANT_MODEL=scripted`。见 `host/README.md`。数据库 schema 没有改动。
- 第三步（2026-12-16，只追加，`buf lint`、`buf breaking --against` refactor/host-client 通过）：`HostSettings.assistant`（`AssistantSettings`：
  `model`、`cloud_acknowledged`、`screen_user_input`；`update_mask` 可写 `assistant` 整段或其中一项）、`GetSettingsResponse.assistant_status` 与
  `UpdateSettingsResponse.assistant_status`（`AssistantStatus`：`AssistantReadiness` 与 `failure_kind` / `failure_detail`）。设置存在已有的设置表里
  （JSON 文档的 `assistant` 键），数据库 schema 没有改动。测试构建的脚本助手模型改为在"选了模型、云端已确认"的检查之后才取代模型。

#### 助手面板（`AssistantService`）

开关打开时 `AssistantController` 带一个 `HostAssistantSession`（`Sources/AmaiHostReadPath/HostAssistant.swift`），不建进程内的会话、不常驻本地模型；
`ChatViewModel` 的提问、流式回答、重新生成、取消、对话记录的列表 / 读取 / 删除都经 Host，界面结构与文案不变（新增两句错误说明：Host 上的助手不可用、连不上 Host）。

| 面板的动作 | 进程内 | 经 Host |
|---|---|---|
| 面板唤出、换窗口、上一轮结束 | `AssistantSession.prepare` | `PrepareTurn`（屏幕在这台设备上读，经外发闸门后交出） |
| 发送 | `send`，问题与回答写本机 `assistant.sqlite` | `Ask` 服务端流；问题与回答由 Host 写进它的对话记录 |
| 停止 | 取消迭代 | 取消迭代即断开连接，Host 取消这一轮并撤回；已发出的问题留在记录里（与进程内相同） |
| 重新生成 | 删掉最后一条回答、恢复历史、再问 | `Ask(regenerate: true)`，由 Host 撤回再问 |
| 历史列表、切换、删除、全部删除 | `ChatSessionStore` | `ListAssistantSessions`、`GetAssistantTranscript`、`DeleteAssistantSession`（空标识 = 这台设备的全部） |
| 带上屏幕 | 截图经 `EgressImageScreening` 后发给模型 | 同样在设备上检查之后放进 `ScreenAttachment`；不能发时只给一句说明，Host 用固定的文字告诉模型 |

外发闸门在设备上（ADR-0020）：窗口标题、选中的文字、屏幕文字、最近状态逐段做凭据替换与本地 L4 检测，前台是密码管理器时整段换成说明；Host 组装时再过一遍。
**助手模型（2026-12-16 修正第二步留下的退化）**：第二步的 Host 助手直接用记忆模型，与进程内不同。现在 Host 设置里追加了助手段
（`HostSettings.assistant`：助手模型、助手自己的云端确认、`screen_user_input`），开关打开时助手设置页的这三项读写 Host（`AppModel` 的 Host 设置镜像；
访问授权与快捷键仍在本机配置里，授权照旧同步到 Host），本机 `config.json` 里的这三项不读也不改。Host 的选择与进程内的 `AssistantController.rebuild`
一一对应（`internal/app/services.go` 的 `selectAssistantModel`）：没有选模型 → 不可用（没有默认值）；云端来源没有确认 → 不可用；本机模型经推理服务、
交互优先级，推理服务上没有这个模型 → "本地模型尚未下载"；Claude 订阅 → `agentmcp.ClaudeCodeClient` 的流式对话（进程内的 `ClaudeCodeClient` 也是
无工具的 `ChatModel`，检索由助手先做，所以 Claude 订阅可以当助手）；API Key 与 ChatGPT 订阅与记忆模型共用凭据。改记忆模型不影响助手。
`GetSettings` / `UpdateSettings` 带 `assistant_status`（能不能用与原因类别），面板与设置页据此显示与进程内相同的说明
（"所选模型在云端运行……"、"本地模型尚未下载：…"、`CloudError` 的说法）；面板显示的模型名与"会不会离开这台 Mac"取助手模型。

**用户输入的 L4 检测**：`screen_user_input` 在 Host 组装提示词时执行（`ContextBuilder.ScreensUserInput` 取设置），屏幕上下文与检索到的记忆照旧始终检测。
选 Host 一侧的理由：问题是用户亲手输入的内容，不是感知数据，ADR-0020 允许 L4 内容到达可信的自托管 Host、由 Host 用同一套规则判定；
在 Host 做检测，对话记录里保留的是用户输入的原文（与进程内的本机对话记录相同），只有发给模型的那一份被替换。与进程内一样，开关对本机模型与云端模型都生效。

**接管时助手设置的来源**：与记忆模型相同，Host 不读 Swift 的 `config.json`。接管之后（或第一次连接时）Host 的助手段是缺省值（没有模型、没有确认、
检测用户输入），助手不可用，直到用户在设置页保存一次（写到 Host）。设置表里的键与 `config.json` 的 `assistant` 段相同，阶段 5 的数据接管可以原样导入。

#### `amai-mcp`

开关打开时（App 的偏好域 `com.amai.app` 或 `AMAI_HOST_READ_PATH=1`）`amai-mcp` 把进程换成 `amai-host mcp --token-file <令牌>`（`Sources/AmaiMCP/HostForwarding.swift`），
外部客户端里配置的命令 `amai-mcp --client <名称>` 不用改。权限隔离沿用 Host 的机制：每个客户端一个令牌，令牌决定主体 `external:mcp:<名称>`（与 `--client` 同名），只读。
令牌文件按 `--token-file`、`AMAI_MCP_TOKEN_FILE`、`<Host 数据目录>/mcp-tokens/<客户端名>.token` 的顺序找（由 `amai-host mcp-token issue --client <名称> --out` 写出）；
找不到时以退出码 2 结束并说明怎么签发，**不退回**进程内的实现（那会绕过 Host 的令牌）。`amai-host` 的位置：`--host-binary`、`AMAI_HOST_BIN`、同目录、`PATH`
（App 包里还没有带 `amai-host`，阶段 5 随打包一起定）。开关关闭时与以前完全相同。

**令牌的签发与吊销（2026-12-16）**：开关关闭时，外部 MCP 客户端的"添加"就是在隐私设置页给主体 `external:mcp:<名称>` 加授权，"吊销"就是撤销授权，
没有令牌。开关打开时界面上的操作不变，隐私设置页的协议实现（`PrivacySettingsEnvironment.host(_:memoryEngine:mcpTokens:)`、`HostMCPTokens`）在
同一步里经 Host 的管理端点处理令牌：给 MCP 客户端加授权时，如果令牌文件不在或 Host 上没有它的有效令牌，就吊销它剩下的令牌、`POST /v1/admin/mcp-tokens`
签发新的，写到 `<Host 数据目录>/mcp-tokens/<名称>.token`（目录 0700，文件 0600，先写临时文件再换名）；撤销这个客户端的最后一条授权时
`DELETE /v1/admin/mcp-tokens/{id}` 吊销它的全部令牌（立即生效）并删掉文件。权限仍由授权表执行，令牌只决定身份。Host 的数据目录与 amai-mcp 读同一套
设置（`HostConnectionSettings`）。限制：令牌文件写在这台设备上，只在 Client 与 Host 同机（或共享数据目录）时 amai-mcp 才找得到。

#### 验证

- 第三步（2026-12-16）：Go `internal/app/assistant_model_test.go`（未选、本机模型与交互优先级、本机模型没下载、云端未确认 / 已确认、记忆引擎的确认不算、
  没有 Key、Claude 订阅、经设置服务改记忆模型不影响助手、`screen_user_input` 开 / 关时模型看到的问题、整段替换的缺省值、设置表的写法）；
  Swift `HostAssistantTests.assistantSettings`（经真实 Host：缺省不可用、云端未确认 / 已确认、改记忆模型不影响、输入检测开 / 关时脚本模型回显的问题）、
  `HostMCPForwardingTests.tokensFromTheSettingsPage`（隐私设置页加授权 → 令牌文件与权限 → 真实 amai-mcp 经 Host 调工具 → 撤销最后一条授权 →
  文件删除、Host 上吊销、旧令牌被拒、amai-mcp 以退出码 2 拒绝）。

- `AmaiHostClientTests`（14 个）：按顺序回放响应的假服务端，检查请求头、keep-alive 复用、分块与 Content-Length、Connect 错误、令牌作废后重试、超时、取消、
  服务端流（拆块的信封、结束帧里的错误、没有结束帧就断开）、本机配对与挑战登录（签名用登记的公钥验证）、到期前续期、本地令牌重读。钥匙串的往返只在
  `AMAI_TEST_KEYCHAIN=1` 时运行。
- `HostReadPathTests`（3 个，需要 go）：Swift 存储层写一份合成库（Bridge 入库的感知数据，用户与 Agent 写的活动、记忆、笔记、人物、合并建议、证据关联、授权），
  正式构建的 `amai-host` 以 `--adopt-swift-database` 接管副本，经设备密钥认证连接；同一组读取在两边逐条比较，写入后读回比较，删除时间段、Markdown 与 JSON 导出比较。
  允许的差异逐条写在测试文件开头：时间取到毫秒、感知数据详情的三项本机字段、图像的隐私概况、统计里的字节数与分项、写入的时刻。
- 截图走查（隔离预览 `--memory-preview` 的活动、记忆、屏幕记录三组共 37 张）：同一份预览库，开关关闭时进程内读，打开时由接管了副本的 Host 读（`hostAuth local`）。
  21 张逐像素相同（记忆页全部）。屏幕记录页的差别是缩略图（Host 返回缩放后重新编码的 JPEG），文字与布局一致。活动页与删除预览的差别来自数据而不是读路径：
  Host 接管之后立即跑了一次记忆生成，没有推理服务时写了 16 条占位时间线。要逐像素比较活动页，需要能在接管之前关掉 Host 的记忆生成（目前没有启动参数）。
- 第二步（2026-12-15）：
  - `HostAssistantTests`（3 个，需要 go）：测试构建的 Host 接管合成库、助手用脚本模型（不调用任何模型）。经 `AssistantService` 的流式回答
    （上下文摘要 → 若干段文字 → 完整回答，拼起来相同）、对话记录、重新生成、删除消息、回答到一半时取消（断开后 Host 撤回这一轮，下一轮可以开始，
    记录里只有问题）、删除会话与全部会话；设备上的外发闸门（凭据与 L4 行在交出之前被替换，密码管理器整段不给）；设置与账户以 Host 为准
    （记忆模型、开关、确认、语言、API Key 只回掩码、没有 Key 时不联网就判定、Claude Code 检测、ChatGPT 状态、助手授权的整体同步、画面的保留方式）。
  - `HostMCPForwardingTests`（3 个，需要 go 与构建好的 amai-mcp）：开关打开时真实的 `amai-mcp --client <名称>` 进程经 `amai-host mcp` 连 Host：
    OpenAI Tunnel 的收发（同一个 stdio 进程上 `server/discover` → `initialize` → `notifications/initialized` → `tools/list` → 再次 `initialize` →
    `tools/list`，两轮，然后 `tools/call`）、2025-06-18 与 2025-11-25 的握手客户端、2026-07-28 的 `server/discover` 客户端，没有一条错误响应；
    没有令牌时退出码 2。`AmaiMCPTests` 里 `HostForwardingTests` 检查开关关闭时仍是进程内的实现。
  - `HostReadPathTests` 改用 `--memory-generation=off` 启动 Host。
  - 截图走查（同一份预览库，开关关闭 / 打开，打开时 Host 以 `--memory-generation=off` 接管副本；`.build/preview-shots`，不提交）：36 张里 13 张逐像素相同。
    其余 23 张的内容与布局逐项相同，差别只有两类：窗口是否在前台（工具栏与窗口按钮的颜色，关闭那一轮有几组画面截图时窗口不在前台）与屏幕记录、检查器里的
    缩略图（Host 返回缩放后重新编码的 JPEG）。活动页的条目与第一步不同，两边完全一致：Host 不再在接管后写占位时间线。

### 8.8 阶段 5：打包、进程管理、接管与回滚（2026-12-16）

#### 打包

`Amai.app/Contents/MacOS` 里多了两个程序，与 `amai-mcp`、`amai-agent-relay` 同一约定：

| 文件 | 来源 | 说明 |
|---|---|---|
| `amai-host` | `scripts/build-host.sh`（`bundle.sh` 调用） | darwin/arm64、`CGO_ENABLED=0`、`-trimpath`、`-X …/internal/app.Version=<Info.plist 的版本>`。正式构建：构建后检查 `go version -m` 的标签、二进制里没有 `TestControlService` / `internal/testcontrol` / 故障注入的环境变量名、`version` 不报告测试构建，任一不满足即删除产物并失败 |
| `amai-inference` | SwiftPM 的 `amai-inference` product | 与 `mlx.metallib` 同目录（MLX 在可执行文件旁边找它）；参与 Swift 运行库扫描与 rpath 清理 |

签名照旧 inside-out，四个辅助程序逐个签名（Go 的可执行文件不在任何嵌套 bundle 里，`--deep` 也不会补签）；`AMAI_CODESIGN_FLAGS="--options runtime --timestamp"`
传给每一次 codesign，公证步骤见 release.md。`verify-bundle.sh` 增加：两个程序为 arm64 且签名有效、Host 是正式构建且版本与 App 相同、`amai-inference --help` 能启动、
在临时目录里起 Host 并用 Connect 的 JSON 编码调 `Hello`（协议版本兼容）、SIGTERM 后正常退出。

#### 进程管理：子进程，不用 SMAppService 的 LaunchAgent

| 判据 | LaunchAgent（SMAppService） | App 的子进程（采用） |
|---|---|---|
| 崩溃重启 | launchd `KeepAlive`，节流至少 10 秒，退避与界面状态都不归 App | App 自己退避（1、2、5、10、30、60 秒，运行满 1 分钟清零），界面直接显示"正在重新启动（第 N 次）" |
| App 退出后 | Host 继续运行：记忆生成（可能调用云端模型）、对外 MCP、其他设备的上报都继续 | Host 随之停止（SIGTERM，宽限 25 秒）：与 v0.3 的单进程一致，"退出即停止全部后台处理" |
| 登录项 | 登记为后台项，首次需要用户在系统设置里批准 | 跟随 App（App 自己是否登录启动不变） |
| 日志 | plist 的路径不能写 `~`，Host 得自己写文件 | stderr 追加到 `<根目录>/logs/host.log`、`inference.log`，超过 5 MB 时轮换一份 |
| 资源归属 | Host 是独立的"负责进程"，活动监视器与电量不算在 Amai 名下 | 算在 Amai 名下 |
| 升级 | brew 换掉 App 之后旧 Host 继续跑旧二进制，需要版本检查与 `kickstart`；卸载后留下失效的后台项 | 随 App 一起换 |
| 可验证性 | 登记会写进用户的 launchd 域，隔离实例做不到不留痕迹 | 隔离实例可以完整验证 |

ADR-0019 要求的是 Host 与 Client 是独立的程序、只经契约通信、可以分别部署与升级——子进程不违反它：Host 仍是独立的二进制，
Client 只经 Unix socket 与契约访问它；"由谁启动"属于部署形态（§5.10）。独立形态（家用主机）由 Homebrew 登记 LaunchAgent（§7.10）。
App 退出后对外 MCP 仍然可用：`amai-mcp` 连不上 Host 时按需起一个只读的 Host（见下面的"App 不在时的对外 MCP"）。

实现：`Sources/AmaiHostSupervisor`（库，可测试），`AppModel` 只做接线。开关 `hostReadPath` 打开、且没有显式给出 Host 的位置时
（`hostLaunch` 缺省为 `managed`；显式给出 `hostSocket` / `hostDataDirectory` 时为 `external`，与阶段 4 相同），App：

1. 不再打开主数据库：同一个文件不能由两个进程写。v0.2.x 的迁移仍由 Swift 的升级流程先完成。开关打开时（一体形态或外部启动的 Host）一律如此；
   采集经发件箱提交给 Host（阶段 5 的进度），Markdown 导出与助手检索索引的清理是 Host 的后台任务，删除时间段不再删本机库。
2. 清理上一次 App 异常退出留下的子进程（`host-run/*.pid`，只结束可执行文件路径确实是这个包里的程序的进程）；
3. 启动 `amai-inference --socket … --token-file …`（令牌每次重新生成，0600），意外退出按同样的退避重启；
4. 每次启动 Host 之前运行 `amai-host adoption run`（已接管时立即返回；上一次中途被杀时先恢复再接管）；
5. 启动 `amai-host serve --config <根目录>/host-run/host.toml --data-dir <根目录>/store --socket … --listen off`，推理服务的地址与令牌文件经
   `AMAI_HOST_INFERENCE` / `AMAI_HOST_INFERENCE_TOKEN_FILE` 传入（`inferenceConfig`）；验证用的变体包（`com.amai.app.verify` 等）的凭据存文件；
   开发变体用钥匙串，前缀经 `AMAI_HOST_KEYRING_PREFIX=com.amai.host.dev` 传入（switch-to-host.md）；
   备份目录不显式传入，取缺省的 `<根目录>/store-backups`，只表示位置：定时备份默认关闭，开关在 Host 的设置表里，用户在隐私设置页开启（§11.4）；
6. 轮询 `SessionService.Hello` 直到协议版本兼容（`HostHandshake.isCompatible`：Host 的协议版本 ≥ 1，且 Client 的协议版本 ≥ Host 要求的最低版本）；
   60 秒内握不上手就杀掉按崩溃处理；版本不兼容时停掉、不重试；
7. 失败（程序不在包里、接管失败、数据库被别的进程占用、版本不兼容、serve 连续两次以退出码 2 拒绝启动）时不再重试，菜单里显示
   "连不上 Amai Host。" 加原因，操作是"重新启动 Amai"。

**就绪之后的同步**（2026-12-17）：开关打开时 `AppModel` 启动阶段对 Host 的调用——接管后的钥匙串凭据导入、Host 设置镜像（`modelSettings`、API Key 掩码、
ChatGPT 登录状态）、助手授权同步——交给 `HostReadySync`（`Sources/AmaiHostSupervisor`）：监管器每次报告 `running`（含崩溃重启之后）时每一步各自从头做一遍，
失败按 1、2、4…60 秒退避重试到成功；`restarting` / `failed` / `stopped` 时取消进行中的重试。三步都幂等，互不等待，不阻塞界面与采集。
外部启动的 Host 没有就绪信号，App 启动时就开始、连不上就重试。保存助手设置之后的授权同步也走它（Host 不在时等下一次就绪）。
此前启动时的那一次调用发生在 Host 就绪之前（`HostAuthError`），失败只记日志、不重试。其余启动期的 Host 调用不变：发件箱上传自带退避重试
（第一次在 Host 就绪之前失败是预期的）；记忆生成状态、统计、设置镜像随 2 秒一次的轮询刷新（读不到保留上一次的值）；MCP 令牌、导出、记忆管理只在用户打开相应界面时调用。

`HostClient` 的连接池在 Host 重启之后会拿到指向已经不在的进程的连接：复用的连接上出现 `connectionFailed` 时在新连接上重试一次（之前只对 `closed` 重试）。

**位置**（`ManagedHostLayout`，App 与 `amai-mcp` 同一套推导）：数据目录就是 `~/Library/Application Support/Amai/store`（§8.4"不变的东西"；
开发变体是 `Amai-Dev/store`，/tmp 退路是 `/tmp/amai-dev-…`，见 switch-to-host.md）。
socket 放在数据目录里（`host.sock`、Host 的对外 MCP `host-mcp.sock`、`inference.sock`）；三者里最长的超过 103 字节（`sun_path` 104 字节含结尾的 0）时
改放 `/tmp/amai-<uid>-<数据目录路径的哈希前 8 位>/`，启动前检查它是当前用户的真目录、权限 0700。`amai-mcp` 在 `managed` 时只用包里与它同目录的
`amai-host`（解析符号链接），不再找 `PATH`，令牌在 `<数据目录>/mcp-tokens/`。

#### App 不在时的对外 MCP（2026-12-16）

v0.3 里 App 退出之后 `amai-mcp` 仍能读数据库；为了不退化，一体形态下 `amai-mcp` 转发时带 `--start-host`（`HostForwarding`）：

| 情形 | 行为 |
|---|---|
| App 不在、Host 连不上 | 转发进程先跑 `amai-host adoption run`（已由 Host 持有时什么都不做），再起 `amai-host serve --memory-generation=off --exit-when-idle 10m`（自己的会话，日志在 `logs/host-on-demand.log`），等到 socket 可连、运行信息里有 MCP 端点 |
| 按需的 Host | 只服务读取，**不运行记忆生成**（`--memory-generation=off` 只影响本进程）；后台任务（保留期清理、Markdown 导出等）照常登记，所以运行期间仍会按保留期删除与导出；运行信息 `host.json` 里 `on_demand: true`；本机 socket 与对外 MCP 上一个连接都没有、持续 10 分钟（`AMAI_MCP_HOST_IDLE` 可改）后优雅退出。转发进程的 keep-alive 连接开着时不退出 |
| 之后的请求连不上 | 转发进程再把 Host 起来、重发这一个请求（`ForwardOptions.Reconnect`） |
| App 启动 | 监管者持有 `host-run/supervisor.lock` 的 flock（转发进程见到它被持有时不再起按需的 Host，只等 App 的）；启动自己的 Host 之前让按需的 Host 退出（SIGTERM，宽限 25 秒后 SIGKILL，只对运行信息里 `on_demand` 且可执行文件是 amai-host 的进程），等数据目录的锁放开 |
| App 退出 | App 的 Host 退出、锁放开；之后的 MCP 调用再次按需起 Host |

**互斥**：同一个数据目录同一时刻只有一个 Host——`serve`、`adoption`、回滚、离线恢复都先拿 `<数据目录>/host.lock` 的 flock（进程死亡时内核释放，
不靠 pid 文件），拿不到就以**退出码 3** 拒绝、什么都不打开。同时起来的几个转发进程或 App 之间，只有一个 serve 拿到锁，其余以 3 结束、改为连接它；
App 的 serve 以 3 结束时监管者让按需的 Host 退出后马上重试（连续 10 次拿不到才报告数据库被占用）。交接总是"旧的完全退出、放开锁之后，新的才打开数据库"。
记忆生成因此只在 App 的 Host 里运行。

测试：Go 的 `internal/app` `TestIdle_*`（只有没有连接时才到期、运行信息里 on_demand、第二个 Host 拿不到锁）；Swift 的 `HostOnDemandTests`
（真实的 amai-mcp、amai-host 与监管者，后台用 lsof 反复看主数据库被几个进程打开）。

#### 接管（§8.4）：`amai-host adoption`

选择实现成 Host 的子命令而不是应用里的流程：接管要直接读写数据库文件，而 Go 里只有 `internal/store` 能这样做；备份、恢复与墓碑日志的实现都在 Go；
同一个命令也服务于独立形态与命令行。App 只是在启动 Host 之前调用它（`serve --adopt-swift-database` 走同一个流程）。

```
amai-host adoption run      --data-dir <Amai>/store [--swift-root <Amai>] [--memory-dir <记忆目录>] [--backup-root …] [--json]
amai-host adoption status | recover | rollback [--mode reverse|snapshot]
amai-host adoption discard-backup --confirm               # 观察期结束：删除已提交的接管的备份（之后只能 reverse 回滚）
amai-host adoption compare --before <库> --after <库>    # 验证用：逐表等价 + 全文检索探测
amai-host adoption fingerprint --file <库>               # 验证用：逐表的行数与摘要、schema 是否为 v7 基线
```

| 步骤 | 内容 |
|---|---|
| 预检 | 台账恰好 v1–v7；`integrity_check` 与外键检查；空间（快照与演练各一份数据库；非 APFS 时另加图像与记忆目录）；**没有其他进程打开着数据库**：按 SQLite 自己的 fcntl 锁试探（`-shm` 的死人开关字节、数据库文件的 SHARED 区），不靠进程名——Swift 应用、进程内模式的 `amai-mcp` 都会被发现 |
| 日志先行 | `<数据目录>/host-adoption.json`（原子写、fsync）：状态、阶段、接管前数据目录顶层已有的条目、备份位置 |
| 备份 | `<数据目录>-adoption-backups/adoption-<时刻>-*/`：`VACUUM INTO` 快照（不经 Open，不迁移）与它的逐表指纹；图像目录、墓碑日志（有的话）、Markdown 记忆目录、`config.json`、对话记录快照；APFS 上图像与记忆目录用 clonefile（写时复制）；清单里每个文件的 SHA-256 |
| 演练 | 在快照的副本上 `store.Open`（追加的迁移、Go 分词重建全文索引）并导入设置，与快照比较；有差异就停，正式库不动 |
| 接管 | 日志写到 `adopting` 之后原地打开正式库（迁移是一个事务）；导入设置（只在设置表从未写过时）；对话记录复制到 `<数据目录>/index/assistant.sqlite`（Swift 的原文件不动） |
| 核对 | 基线表逐表的行数与内容摘要（只比基线的列：接管追加的列与表不参与）；完整性与外键；从数据里取的检索词（每张全文索引最多 40 个）在快照（Swift 建的索引）与接管后（Go 重建的索引）命中相同的行 |
| 提交点 | 日志记为 `committed` |

提交点之前任何一步失败：立即恢复（快照替换数据库连同 `-wal`/`-shm`、核对指纹、删掉接管过程中新建的顶层条目、图像按清单补回），日志记为 `recovered`，
**然后删除这次接管的备份**（2026-12-16 起；之前每次失败都留下约一个数据库大小的快照加图像 clone 与清单，演练里 4 次被杀留下 4 份）。
进程被杀：日志停在 `in_progress`，`serve` 以退出码 2 拒绝启动，`adoption run`（App 每次启动 Host 前都会调用）或 `adoption recover` 先恢复。

**接管备份的保留规则**：

| 备份 | 什么时候删 | 依据 |
|---|---|---|
| 失败（含被杀）的接管的备份 | 恢复成功、日志记为 `recovered` 之后立即删；删不掉时（例如删到一半被杀）由下一次 `adoption run` 在覆盖日志之前删 | 数据库已从快照恢复并核对过指纹与来历，图像已按清单补齐；记忆目录、`config.json`、Swift 的对话记录接管从不改动。恢复失败时不删（它仍是恢复的依据） |
| 已提交的接管的备份 | 自动流程从不删。用户确认观察期结束时执行 `amai-host adoption discard-backup --confirm`：先在日志里记下 `backup_discarded_at`，再删目录（删到一半时再执行一次会删完） | 它是 snapshot 回滚唯一的依据；删除之后 snapshot 回滚被拒绝，reverse 回滚不受影响。备份里有接管之后被删除的内容（B7 同类），删除它就是让这些内容离开磁盘 |
| snapshot 回滚时移进备份目录的"回滚前的数据库" | 不自动删 | 含提交点之后的数据，由用户决定 |

只删日志里记下的、在备份根目录里、名字是 `adoption-*` 的目录（日志被改过也不会删到别处）。本版之前留下的失败备份不在任何日志里，要手工删除。
故障注入：`go build -tags amai_faultinject` 的构建在环境变量 `AMAI_ADOPT_KILL_AT` 指定的检查点 kill -9 自己（正式构建没有这段代码，打包脚本检查）。

**设置的导入**（只在第一次接管时，设置表版本为 0；提交点之前失败会随快照恢复而消失、再次接管时重新导入；`config.json` 不改）：
记忆模型（解码失败时取缺省的本机模型）、本机模型标签（缺时为 `LocalInferenceBackend.defaultModelTag`）、记忆生成开关（缺省开启）、记忆语言（只认三种）、
确认过的云端引擎、云端引擎看图、文本保留期（缺省永久）、是否存图（缺省是）、图像保留期（键缺失为 30 天，`null` 为永久）、初次回填小时数（缺省 24）、
对外 MCP 的总开关、助手段（`agent`：source 解码失败时当作没有选，与 Swift 的 `try?` 相同；`cloudAcknowledged` 缺省否；`screenUserInput` 缺省是），
导出目录设为原来的记忆目录，定时备份写成关闭（v0.3.x 没有定时备份；2026-12-17 起，见 §11.4）。主时区不写：Swift 没有这一项、一直跟随系统时区，Host 的缺省（空）是 Host 进程的本地时区，同一台 Mac 上相同。

**凭据**：由 App 读自己的钥匙串（Anthropic / OpenAI 的 Key、ChatGPT 的 credential 与 host-id），经本机 socket 上 owner 的管理端点
`POST /v1/admin/secrets/import` 交给 Host；Host 只填空（已有的一项不覆盖），回复与日志里只有名字与数量。不让 Host 读 App 的钥匙串条目：
条目的访问控制属于 Amai.app 的签名，Host（`go-keyring` 经 `/usr/bin/security`）读它会弹授权框。契约的 `SetSecret` 只认两种 API Key，
ChatGPT 的登录要两项，所以走管理端点（与 `mcp-tokens`、`host-settings` 同类）。每次接管只做一次（App 记下接管日志的提交时刻），
之后在 Host 上删掉的 Key 不会被重新导入；本机钥匙串的条目不删，回滚之后 App 照常使用。凭据不在数据库里，不进任何备份。

#### 回滚（§8.5）：`amai-host adoption rollback`

要求 Host 已停止、接管已提交。两种做法都实现了；缺省是原地撤回（2026-12-16 用户确认，D15）：

- `--mode reverse`（缺省）：原地撤回追加的迁移——一个事务里删掉 Host 追加的触发器、索引、表与列（`host_migration`、设备、发件流、缺口、
  待补做、MCP 令牌、变更日志、设置表；`capture` / `observation` 的设备列），用 `textrules`（与 Swift 的分词由 `spec/textrules` 的向量测试保证一致）
  重建四张全文索引，核对 schema 与 v7 基线的对象与列逐项相同，最后检查点并截断 WAL。提交点之后的感知数据、活动、记忆、人物与删除都保留；
  Host 独有的状态（设备、水位、MCP 令牌、Host 的设置）丢弃。Host 的对话记录复制回 `<Amai>/index/assistant.sqlite`（原文件改名保留）。
- `--mode snapshot`：回滚前的数据库移进备份目录保留；接管前的快照放回原处，用 Host 打开一次——追加的迁移再执行一遍，并按**数据目录里当前的**
  墓碑日志重放快照之后的删除（`store.Open` 的 `reconcileTombstones`）——再撤回迁移。提交点之后写入的数据丢失，用户的删除不会被撤销。

两种做法之后墓碑日志都留在数据目录里：以后再次接管时，之前的删除照样重放。设置回到 `config.json` 的状态（接管时没有改它）。
v0.2.x 的降级路径不变。

两种做法都把 Host 的对话记录复制回 `<Amai>/index/assistant.sqlite`（Swift 原来的文件改名保留：接管时它没有被改动，接管之后对话里的删除
只在 Host 那份里）。日志记为 `rolled_back`（回滚的提交点）**之后**，删掉 Host 留在 `store/` 里、Swift 不认识的文件：`index/assistant.sqlite`
（连同 `-wal`/`-shm`；之前回滚后它留在原处，之后在 Swift 里删除的对话不会随之删除；Swift 的根目录不知道、复制不回去时它是唯一的一份，不删）、
Host 的助手检索索引 `index/assistant-recall.sqlite`（可重建）与 `identity/`（Host 的 TLS 私钥与证书；再次接管时
Host 生成新的身份，设备要重新配对）。提交之前任何一步失败，它们都还在，可以重新回滚；删除中途失败时再执行一次 `rollback` 会补做。
`host-adoption.json`、`host.lock`、`tombstones.journal` 按设计保留。

#### 验证

- Go：`internal/adopt`（两份 GRDB 建的合成库：接管与核对、13 个检查点各模拟一次被杀后恢复再接管、普通失败立即恢复、全新安装、
  另一个进程（`sqlite3`）打开着数据库时拒绝、reverse 回滚保留提交后的写入与删除、snapshot 回滚重放提交后的删除、再次接管不让删除的数据回来、
  设置导入的缺省值逐项与 Swift 相同、导入只做一次）；`cmd/amai-host` 的 `TestProcess_AdoptionKilledAtEveryCheckpointRecovers`（故障注入构建真的 kill -9，
  之后 serve 退出码 2、status 报告待恢复、recover、再接管）与 `TestProductionBinaryHasNoFaultInjection`；`internal/app` 的
  `TestAdoption_ImportsSettingsAndSecretsSoGenerationAndAssistantWork`（接管带 config.json 的合成库，导入 Key 之前记忆生成的引擎不可用、
  助手选不出模型，导入之后引擎 READY、助手选得出模型，测试用的假模型回答一轮；重复导入不覆盖）。
- Swift：`AmaiHostSupervisorTests`（布局与 socket 的回退、退避、退出码 2 不再重试、接管失败不启动 serve、握手超时杀掉重启、停止后没有进程、
  只清理包里程序的遗留进程）；`HostSupervisorIntegrationTests`（正式构建的 amai-host：接管 Swift 写的合成库、握手、经协议读到的数量相同、
  凭据导入只填空、kill -9 后按退避重启并重新握手、停止后没有进程与 socket）；`HostForwardingTests` 增加 managed 模式。
- 隔离实例的三种安装情形：`scripts/verify-host-adoption.sh`，2026-12-16 用 ad-hoc 签名的 `.build/host-client-bundle/Amai.app`（release）全部通过：
  - 全新安装：接管什么都不做、没有备份；Host 新建数据库、握手、经协议读到 0 条；reverse 回滚后是 v7 schema，Swift 的 `amai-store stats` 能打开；
  - 从 v0.3.x 升级（`amai-agent synth`：110 次采集、110 条感知数据、43 个内容块）：32 张基线表 410 行逐表相同、35 次检索探测结果相同、设置导入、
    记忆目录备份；Host 经协议读到 110 条；接管后删除前 20 分钟（110 → 89）再按快照回滚，重放 1 个删除，仍是 89 条、v7 schema、Swift 能打开；
    另一份接管后不写入、按 reverse 回滚，逐表回到原状，Swift 能打开；
  - 升级中途被杀：13 个检查点各一次，都被 kill -9；`preflight` 与 `commit.done` 之外 serve 都以退出码 2 拒绝启动；包里的 `amai-host` 再接管
    （`commit.done` 时报告已由 Host 持有），与原库逐表等价、检索一致；reverse 回滚后逐表回到原状。
- 演练发现的问题的修复（2026-12-16，`docs/audits/2026-12-16-host-adoption-rehearsal.md` 第 5 节注明了每一条的状态与提交）：回滚后不留 Host 的文件、
  删除后 `VACUUM`、失败接管的备份在恢复后删除与 `discard-backup`、启动时删 `.partial-*`、定时备份 clone / 硬链接与推迟、手动备份异步、
  两个慢查询改用索引、`amai-store` 不再默默打开正式库。`verify-host-adoption.sh` 增加：回滚后 `store/` 里没有 `index/`、`identity/`；
  每个检查点被杀、恢复、再接管之后只剩 1 份接管备份；`amai-store` 的参数检查。
- 正式数据副本上的演练（验收 ②）与带模型的 Benchmark（验收 ③）在 2026-12-16 补做，结果见阶段 5 的验收表。
- 实例隔离与切换准备（2026-12-17，[switch-to-host.md](switch-to-host.md)）：开发变体（`com.amai.app.dev`，"Amai Dev"）的数据根、记忆目录、钥匙串前缀
  （App `com.amai.app.dev`，Host 经新的 `keyring_prefix` / `AMAI_HOST_KEYRING_PREFIX` 用 `com.amai.host.dev`）、socket 的 /tmp 退路、偏好域、日志 subsystem
  与快捷键都与正式安装分开，全部由 `AmaiInstance` 推导，正式变体逐项不变；`bundle.sh` 缺省打开发变体、不再写 `.build/Amai.app`。
  切换、回滚与观察期的脚本在 `scripts/switch/`，只用合成数据自测过；日常实例没有切换，正式安装包没有打。
- 没有做：两个进程的资源基线（验收 ④）、App 在隔离实例里经 GUI 走一遍接管与开关打开时的采集 → 删除 → 重启
  （监管者的端到端由 `HostSupervisorIntegrationTests` 与 `HostOnDemandTests` 覆盖，没有经过 `AppModel`）、推理服务加载模型、正式签名与公证。

---
## 9. Benchmark 与测试验证方案

原则：语言迁移成功、单元测试全部通过，都不等于系统能力没有退化。每个阶段的验收以 Benchmark 的数字为准，Benchmark 测不到的部分用新增的测试补上，并且明确写出哪些东西仍然没有被测到。

### 9.1 现有 Benchmark 是什么

【已验证】`amai-bench`（2026-12-13 重新设计）：四个维度、十五个评价项、68 个指标定义。

- **驱动方式**：进程内的白盒 harness。它直接构造 `ScreenCapturer`、`ObservationBridge`、`AmaiDatabase`、`MemoryGenerationTask`、`AssistantSession`，用 Swift 方法读回中间状态。模拟的只有操作系统一侧：一个 `ScenarioWorld` 实现了时钟、帧源、窗口清单、AX、事件计数等 10 个协议；画面是真的画出来的，所以文字识别是真的 Apple Vision。
- **可利用的结构**：评分与取数是分开的。十五个评价项几乎都只读一份证据（`ScenarioRun`），对产品的调用集中在 6 个文件。结果是纯 JSON（`amai-bench/2`），`compare` 与 `check` 只读两份结果文件。
- **基线**：0.3.0，三次重复，138 条测量，三项隐私硬性条件通过。
- **样本量**：25 个事实、13 道可回答的题、2 个更新。它适合发现大的退化，不适合分辨几个百分点的差别。
- **负载敏感**：机器忙时文字识别会失败或推迟，采集阶段的数字随之变化；代码里只有一条备注，不会让 `check` 判为不完整。

### 9.2 现有 Benchmark 对各项能力的覆盖

| 能力 | 现状 | 迁移后怎样保持可比 |
|---|---|---|
| **感知质量**（采集覆盖、识别准确率、禁止采集） | 部分覆盖。正式的触发、调度、窗口级采集、Apple Vision 都被驱动；没有覆盖真实的 ScreenCaptureKit、真实的 AX 树、识别积压、音频 | **直接复用**：只要 macOS Client 仍是同一份 Swift 感知代码，这部分不经过 Host |
| **入库保留与去重** | 覆盖 | **改造取数**：批次经协议发给 Host；用 Host 的按标识读取接口取回 |
| **可达性**（概览、检索命中率） | 覆盖屏幕记录的检索；记忆与活动的检索没有独立指标 | **改造取数**：Host 的概览接口要返回结构化结果，只有渲染文本不够；检索的参数语义与分词必须一致，否则命中率会变 |
| **活动记录质量** | 部分覆盖：有活动召回、应用归属、时间误差；没有切分粒度与时长准确性 | **改造取数**：Host 需要"对指定时间段、在指定的当前时间运行一次记忆生成"的测试入口 |
| **记忆生成质量**（召回、事实性、幻觉、更新一致性） | 部分覆盖，样本小；判断类的标准答案是 Coding Agent 写的，未经你复核 | 同上。其中"Agent 实际读到了什么"依赖 Swift 里的旁听钩子，Go 端要提供等价的工具调用转录（只在测试构建开启） |
| **隐私分类** | 部分覆盖：标签是模型生成的，标为待复核 | **重写驱动**：分类的驱动在 Swift；数据集要先从 Swift 代码导出为 JSON |
| **访问控制** | 单机上能直接验证：224 个组合的访问矩阵，硬性条件 | **改造取数，工作量最大**：需要测试专用的写入口来摆放各等级的内容；并且要把矩阵从"传入主体枚举"扩展到"用不同身份的令牌调用" |
| **凭据脱敏** | 覆盖：canary 在每类产物与落盘字节里查找 | 脱敏留在 Swift Client 的部分直接复用；Host 的复检用一致性向量；落盘扫描要加上 Client 的发件箱 |
| **资源消耗** | 覆盖，但量的是 harness 自己这一个进程 | **重写，旧基线不可比**：迁移后要分别量 Client 与 Host 两个进程。这一组需要新基线，并且用迁移前后同一场景的并排测量来说明变化 |
| **耗时** | 覆盖 | 采集延迟可复用；入库、概览、检索的耗时定义变了（多了传输），由 Host 上报服务端处理耗时以保持可比，另报端到端耗时 |
| **模型用量** | 覆盖 | 改造取数：读 Host 的运行记录 |
| **下游问答** | 覆盖，13 道题 | 改造取数：经 Host 的助手入口；为保住信息漏斗的"下游检索"一级，Host 要返回提示词里的记忆块（只在测试构建开启） |

**取数的两条路线**：读 Host 的 SQLite 文件只适合看落盘内容的项（保留、存储、泄漏扫描、证据链）；访问控制、可达性、问答必须走 Host 的接口，否则测到的是 Swift 的读路径而不是 Go 的。

**对 `check` 的影响**：它的可比性规则很严，指标定义、数据集摘要、条件字符串任一不同就判为不可比并返回"不完整"。这条规则本身是对的，不应放宽。迁移中会触发它的三处及处理方式：

| 触发原因 | 处理 |
|---|---|
| 访问矩阵与隐私分类集从 Swift 代码导出为 JSON 后摘要从空变为有值（压力数据集的摘要本来就不是空的） | 一次性的全量基线重录，旧基线保留，前后用同一份代码证明数字一致（阶段 1 的 1.2；你已允许） |
| 耗时类指标的条件字符串变化（多了传输） | 保留原指标（服务端处理耗时），新增端到端指标；不改原指标的定义 |
| 资源类指标的度量对象变化 | 新指标、新基线；旧指标标为不再适用，不做跨架构的数值比较 |

这些都是新增或重录，不修改现有的评价标准。任何对基线与评价标准的改动都要先经你确认。

### 9.3 需要新增的测试

现有 Benchmark 与测试完全没有覆盖的方面：多设备、网络、同步、断线重连、跨进程幂等、Host 崩溃恢复、协议兼容、鉴权、多设备重复内容、时钟偏移、长时间运行。

**Host–Client 集成测试**（阶段 2 起）

| 测试 | 验证什么 |
|---|---|
| 批次往返 | 已封装批次经协议写入后，按标识读回的内容逐字段一致 |
| 内容引用 | 沿用结果以哈希引用上报；Host 不认识时要求重发；重发后内容完整 |
| 图像路径 | 先图像后批次；图像缺失时批次被拒且可重试；相同图像不重复存 |
| Host 复检 | 故意构造未脱敏的批次，Host 拒绝或按 L4 保存，不原样入库 |
| 身份与主体 | 请求体里伪造身份无效；sensor 角色读不到数据；吊销后立即失效 |
| 协议兼容矩阵 | 上一个版本的 Client 对当前 Host；当前 Client 对上一个版本的 Host（应被明确拒绝并继续本地缓冲） |
| 对外 MCP | 令牌决定主体；没有令牌拒绝；新旧规范版本的客户端都能工作 |

**同步测试**（阶段 2 做基础部分，阶段 6 完成）

| 测试 | 验证什么 |
|---|---|
| 幂等 | 同一批次重复提交任意次，数据库内容不变，返回"已有" |
| 乱序 | 批次乱序到达，结果与顺序到达等价；缺口被记录 |
| 断点续传 | 上传中途断开，恢复后从高水位继续，不重不漏 |
| 离线积压 | 离线期间产生的批次，恢复后全部到达；发件箱达到上限时按策略丢弃并上报缺口 |
| 删除传播 | 用户删除时间段后，离线设备补传的该时段批次被墓碑拦下；设备上线后清掉本机副本 |
| 晚到数据 | 落在游标之前的批次进入待补做的集合；补做成功后才移除；崩溃后不丢失（ADR-0021） |
| 时钟偏移 | 设备时钟快慢若干分钟、时区不同，时间线排序与"一天"的归属符合定义 |

用性质测试生成随机的"提交、重发、乱序、断开"序列，断言最终状态与理想的顺序执行一致。

**故障恢复测试**

| 测试 | 验证什么 |
|---|---|
| Host 在每个事务边界被杀 | 重启后数据一致，游标不前移，中断的运行被收尾 |
| Client 在封装、入发件箱、上传、确认的每一步被杀 | 已入发件箱的不丢；未封装的不落盘 |
| Host 从旧备份恢复 | 高水位回退被检测并记为缺口，不静默丢失 |
| 模型调用中途 Host 被杀、网络断开、系统睡眠 | 运行不计入失败退避的规则与现有行为一致；子进程被清理 |
| 数据库损坏 | Host 拒绝服务并保全原文件 |

沿用上一轮的两种手段：进程内的故障注入点，加真实的 `kill -9` 矩阵。

**多设备测试**（阶段 6）

Benchmark 的场景格式增加设备维度，新增场景：

| 场景 | 测什么 |
|---|---|
| 两台设备交替使用 | 活动的切分与归属；时间线合并 |
| 两台设备同时显示相同内容 | 内容块只存一份；记忆里不重复记述 |
| 一台设备离线一天后补传 | 晚到数据的处理；已有记忆是否被正确更新 |
| 设备能力不同（一台没有辅助功能文字、没有窗口级信息） | 概览与记忆生成不因缺少字段而出错或偏向信息多的设备 |

这些是新能力，没有旧基线可比；它们建立自己的基线。同时单设备场景必须对原基线不退化，证明加入设备维度没有损害已有能力。

**长时间运行**

现有路线图里"8 小时长跑、连续一周真实使用"的验收没有达成记录。Host 是常驻进程，这一项不能再缺：阶段 5 的观察期同时作为长时间运行的验证，记录内存、文件句柄、数据库与 WAL 的大小随时间的变化。

### 9.4 Benchmark 测不到的部分与补救

| 测不到的 | 补救 |
|---|---|
| 小幅的质量退化（样本量小，多数比例的区间很宽） | 阶段 3 在影子库上与正式库并排运行，由你对同一天的两份活动与记忆做人工比较；增加重复次数；扩充合成场景是独立的工作，建议在阶段 1 就开始 |
| 真实屏幕的复杂度 | 影子运行用的是真实数据，但没有标准答案；只能看差异，不能看对错 |
| 图像里的内容是否泄漏（文字比对不覆盖像素） | 图像脱敏留在 Swift Client，行为不变；Host 侧的遮挡用单元测试验证像素 |
| 非 macOS 平台的感知质量 | 每个新平台的 Client 需要自己的感知评测；场景格式与评分可以复用，画面渲染与系统模拟要按平台重写 |
| 判断类标准答案的可靠性（未经你复核） | 与迁移无关，但会影响迁移验收的可信度，建议在阶段 3 之前复核一遍 |

### 9.5 每个阶段的验证门槛汇总

| 阶段 | 必须通过 |
|---|---|
| 1 | harness 改造前后对现有基线数字一致；全部现有测试；隔离实例走查 |
| 2 | 一致性向量；存储不变式测试；逐表比对；不带模型的评价项经协议不退化；三项隐私硬性条件；摄入的故障注入 |
| 3 | 提示词与工具摘要一致；写入规则测试；带模型的评价项不退化（同模型、同重复次数）；影子并排的人工比较 |
| 4 | 界面截图巡检对比；问答评价项；协议层的访问矩阵；逐个读取方确认 |
| 5 | 三种安装情形；副本演练逐表等价；完整 Benchmark；新的资源基线；观察期 |
| 6 | 同步、故障恢复、多设备测试；多设备基线；单设备对原基线不退化 |

### 9.6 跨语言、跨进程的适配方案（阶段 0 核实后的版本）

依据是对 harness 的逐文件复核，完整记录在 [audits/2026-12-15-host-client/audit-benchmark-adaptation.md](audits/2026-12-15-host-client/audit-benchmark-adaptation.md)。复核修正了此前审计的两处说法：压力数据集的摘要不是空的（本章前文已改正）；记忆生成的输入约 298 万 token，而不是此前审计记录里写的约 200 万。

**现有基线的事实**【已验证】

- 138 条测量；55 条依赖模型，83 条不依赖（其中 14 条是压力实验）。
- 摘要为空的数据集只有两个：访问矩阵（`Correctness/Privacy.swift:155`）与隐私分类集（`:183`）。压力数据集的摘要是参数文件的摘要（`StressSuite.swift:86`），场景内容本身由 Swift 代码生成、不受摘要保护。
- 内嵌数据集的生成是确定的：没有随机数，不读时钟，只有标识是随机的 UUID。
- 评价器里只有隐私、识别、保留三个文件直接调用产品代码，其余只读 `ScenarioRun`。
- 基线不能由两次运行拼成；用部分运行作基线时，`check` 的覆盖范围会缩到那一部分而没有任何提示。所以重录只能全量。
- 第一版基线目录被测试直接读取（`oldResultsLoad`），不能移动。

**被测系统接口**（harness 对产品的全部调用归并为 11 组）

| 类别 | 方法组 | Host 上的形态 |
|---|---|---|
| 产品本来就该有的接口 | 提交批次；检索；读活动、记忆、人物、证据链；授权与等级设置 | 正式的协议接口 |
| 产品接口，但测试需要多返回一些字段 | 按标识读感知数据（逐块等级）；结构化的概览；运行记录；助手问答（带当前时间，返回提示词里的记忆块）；存储统计 | 正式接口加只在测试模式下返回的字段 |
| 只有测试需要的入口 | 建库与删库；等入库空闲；按显式起止时间运行一次记忆生成；工具调用的转录；以系统或导入身份直接写活动与记忆（访问矩阵摆放内容用）；把分类队列跑空；数据目录的字节数 | 只在测试构建或测试模式下开启的控制接口，正式部署里不存在 |

**时钟**：批次自带时间；记忆生成按显式的起止时间运行；助手问答的请求带当前时间。三者都可以用"请求里带时间"满足，Host 不需要一个全局可设置的时钟。harness 现在绕过产品的调度器、自己持有游标（失败重试一次后跳过），经协议驱动时保持这个做法，调度器本身用 Host 的单元测试覆盖。

一处需要在阶段 2 确认的细节：`MemoryWriter` 写活动、记忆、人物时不传当前时间，存储层用真实时间。复核没有找到它影响现有指标的路径，但没有逐条读存储层的 SQL。

**数据集载体与基线重录**

- 只为驱动 Go Host 的话，这些数据集不必导出：场景由 Swift 的 harness 解释，Host 不读场景。导出的理由是补上"摘要为空、改了数据集 `compare` 察觉不到"这个保护缺口。
- 导出后访问矩阵与隐私分类集的 4 条测量会因为摘要从空变为有值而被判为不可比（`Compare.swift:52`），其中 `unauthorized_access` 是硬性条件，所以必须重录基线。
- 重录的做法（阶段 1 的 1.2）：旧基线目录原样保留；用同一份代码在导出前后各跑一次，证明受影响的测量数值一致；然后全量重录三次重复作为新基线。评价标准、阈值、`check` 的规则都不改。
- 成本：现有基线的记录是三次重复 33.5 分钟，记忆生成输入约 298 万 token，读后分类约 31 万 token；问答与 Judge 的 token 不在结果里。

**迁移后仍然可比需要保持不变的东西**：指标的定义、公式、单位；Ground Truth 的来源；数据集的摘要；每条测量的条件字符串。

**两个需要你决定、不能由我改动的问题**

| 问题 | 说明 | 选项 |
|---|---|---|
| 资源与部分耗时指标的条件写的是"进程"的读数 | 迁移后保持字符串会继续比较不同的东西（一个进程与两个进程），改字符串则不可比 | 我的建议是新增指标（Client 进程、Host 进程、合计），原指标在迁移后标为不适用；不改原指标的定义。这属于新增而不是修改评价标准，但仍需要你确认 |
| 模型用量的 13 条测量把运行次数写进了条件（例如"11 次运行"） | 多重试一次，这 13 条就全部不可比，`check` 返回不完整 | 这是现有设计的脆弱处，与迁移无关。是否调整由你决定；不调整的话迁移验收时这一组可能需要多跑几次 |

---

## 10. 风险、尚未解决的问题及决定的状态

### 10.1 技术风险

| # | 风险 | 可能性 | 影响 | 应对 |
|---|---|---|---|---|
| R1 | 记忆质量在换语言、换推理接口时悄悄退化，而测试全部通过 | 中 | 高 | 提示词逐字保留并用摘要验收；影子并排运行加人工比较；每种模型来源单独评测；Benchmark 增加重复次数 |
| R2 | 多个实现的脱敏规则出现分歧，某个 Client 漏遮凭据 | 中 | 高 | 规则是带版本的数据文件，不是各端手写；一致性向量加差分模糊测试；Host 复检，Client 未标而 Host 判为 L4 的按 L4 保存 |
| R3 | 现有正则无法在 RE2 子集里等价表达 | 低 | 中 | 阶段 0 已验证：改写成"RE2 主体加前后守卫"后在 41 万条输入上与 Swift 零差异（E18 V3）。剩余风险是规则今后新增时要守住这个可表达的子集 |
| R4 | 概览的 Go 实现与 Swift 输出不一致，导致记忆生成不可比 | 中 | 中 | 先生成黄金文件；逐位一致做不到时，以"Benchmark 的可达性与记忆评价项不退化"为验收标准，而不是逐字相同 |
| R5 | 纯 Go 的 HEIC 解码不可靠（阶段 0 在 5 个样本上验证通过，库仍很年轻） | 中 | 低 | 有明确的替代方案（规范格式改为 JPEG）；图像默认只保留 30 天 |
| R6 | 本地模型经服务接口调用后，缓存命中率下降或工具调用出错 | 中 | 中 | macOS 上保留现有的 MLX 运行时，只在外面加接口；阶段 0 验证（V7）；用模型用量评价项里的缓存命中率验收 |
| R7 | Claude Code CLI 的行为随版本变化（参数、MCP 接法） | 中 | 中 | 现状已有此风险。执行器隔离在 `agentmcp` 里；发布检查里加一次真实调用 |
| R8 | 界面改为经协议后响应变慢或出现状态不一致 | 低 | 中 | 同机走 Unix socket；界面本来就是请求 / 响应式加写后重读，没有依赖实时通知 |
| R9 | 过渡期两套 Host 逻辑并存，修复要改两处 | 高 | 中 | 阶段 2–4 期间 Swift 侧只修缺陷不加功能；尽量缩短阶段 2 到 5 的总时长 |
| R10 | 自签证书指纹固定在移动平台的后台会话里不可行 | 中 | 中（只影响移动 Client） | 移动 Client 启动前验证（V8）；备选是设备私钥签名换短期令牌，经覆盖网络传输 |
| R11 | 一体形态下用户感知到"多了一个后台进程"，资源占用上升 | 中 | 中 | 阶段 5 建立两个进程的资源基线并与切换前对比；这是产品目标（低存在感）的硬约束 |
| R12 | Go 的钥匙串库在 macOS 上保护强度低于现状 | 中 | 中 | 阶段 0 验证（V9）。备选：macOS 上由一个很小的辅助程序直接调用 Keychain API |
| R13 | Benchmark 的 harness 改造本身引入偏差 | 低 | 高 | 改造先于一切其他改动，并用"改造前后数字一致"验收 |
| R14 | 多设备的记忆算法（概览的设备维度、晚到数据的补做）效果不好 | 中 | 中 | 放在阶段 6，由开关控制；在它验证通过之前，晚到数据只入库不触发生成 |

### 10.2 尚未解决的问题

这些问题本报告没有给出结论，因为它们依赖你的决定、原型验证，或超出了本次审计读到的范围。

1. **概览加入设备维度的具体算法。** 这是记忆算法的一部分，不是移植。
2. **晚到数据的补做运行的提示词与写入规则。** 同上。
3. **Host 部署在无界面机器上时，需要浏览器的登录流程（ChatGPT 订阅、Claude Code 登录）如何完成。**
4. **本地推理服务的生命周期管理**：谁启动、何时卸载模型、内存压力下的行为、同机的助手交互如何优先于后台的记忆生成。现状靠进程内单例，拆开后需要在服务接口上重新表达。
5. **非 macOS 平台的感知能力下限。** iOS 原型验证了两条采集路径，但都需要用户每次手动开始，没有窗口清单；这样的设备上报的数据形态与 macOS 差别很大，契约的字段设计要在看到第二个平台的真实能力后才能定稿。
6. **移动设备与手表的 Client 是否需要离线读取记忆。** 需要的话要设计只读缓存及其失效；不涉及同步引擎，但涉及"设备丢失时缓存里的数据"这一新的隐私面。
7. **Host 数据的静态加密。** 现在依赖系统的全盘加密。Host 是用户自己控制的可信自托管实例（ADR-0020 的前提），在它自己的机器上继续依赖全盘加密；第三方托管的云端 Host 不在本次范围内。
8. **各分块审计没有逐行读完的文件**（附录 B）。其中 `UpgradeMigration.perform()`、`MemoryExporter.run`、`PerceptionOverviewBuilder` 的算法主体、`SecretRedactor` 的规则细节，在对应阶段开工前需要补读。
9. **iOS 原型的工作区有未提交的改动**（6 个文件修改、5 个新文件，11 月 22–23 日），而已提交的文档描述的正是这些未提交的代码。它们与本次重构的关系需要你说明。

### 10.3 决定的状态

编号沿用本报告第一版，方便对照。

**已确认**（2026-12-15，记录在 ADR-0019、0020、0021）

| # | 事项 | 结果 |
|---|---|---|
| D1 | 脱敏边界 | Client 封装，Host 复检 |
| D2 | L4 内容是否到达 Host | 到达。维持现有 L4 语义：判定在 Client，内容上传到可信的自托管 Host，由 Host 复检、存储并执行访问控制（ADR-0020 修订） |
| D6 | 本地模型的部署形态 | 独立服务，不与 Host 的部署位置绑定；尽可能保留现有 MLX 实现的行为。具体形态待 V7 验证 |
| D8 | Client 离线编辑记忆 | 暂不支持 |
| D10 | 数据晚到 | 必须参与记忆生成；数据模型与协议支持待补做；补做算法暂不定稿 |
| D13 | 仓库结构 | Monorepo |
| D16 | 数据集载体变化所需的基线重录 | 允许；保留旧基线，验证内容等价，不改评价标准 |
| D17 | Q1、Q2、Q4 | 独立制定修复方案，不与迁移混在一起（§12）；何时实施仍由你定 |

**作为优先验证对象，尚未成为决定**

| # | 事项 | 优先验证对象 | 状态 |
|---|---|---|---|
| D3 | 通信协议 | Protobuf + Connect RPC | **已确定**（E19 实测），阶段 1–5 按此实现 |
| D4 | SQLite 驱动 | modernc | V1、V2 通过，阶段 2–5 按此实现。实测检索慢约 60%、整数值 REAL 按浮点存（`docs/benchmark.md` §7.6）；不换 cgo 驱动（见下"可复核"） |
| D5 | 图像规范格式 | 保留 HEIC，纯 Go 解码 | V5 通过，样本有限；阶段 2–5 按此实现，正式数据副本上 70,103 个图像经接管与备份没有缺失 |
| D18 | 设备认证与密钥算法 | 每设备 P-256 密钥签名换短期令牌；Host 证书指纹固定；同机 Unix socket | **已确定**（E19 实测），macOS Client 按此实现（§8.7）。Secure Enclave 里的密钥、移动平台未测 |

**已决定（2026-12-16，用户）**

| # | 事项 | 结果 |
|---|---|---|
| B7 | 备份里保留已删除内容的时长 | 删除后不作废旧备份；恢复时必须重放删除记录；旧备份按保留期限轮换清理（§11.4） |
| D15 | 切换后的回滚方式 | 缺省原地撤回（reverse）追加的迁移，保留接管后的新数据；snapshot 回滚也实现了（§8.5、§8.8）。分发形态：随应用安装、由 App 以子进程监管（§8.8），独立安装仍是计划 |
| — | MCP 按需启动 Host | 采用：flock 互斥、App 接管与退出的端到端测试完成（`HostOnDemandTests`，§8.8） |

**由实施方定下、请你复核**（2026-12-15 / 16；理由见对应章节与验收报告第 9 节）

| 事项 | 做法 | 位置 |
|---|---|---|
| 开关打开时的设置归属 | 记忆模型、助手模型、记忆语言、云端确认、API Key 以 Host 为准；本机不跑记忆生成 | §8.7 |
| 是否保存画面 | 以 Host 的 `stores_images` 为准；从未连上 Host 时不保存 | 阶段 5 进度段 |
| D9 发件箱上限 | 5 万条、2 GiB、30 天，超出时裁到 90% | 阶段 5 进度段 |
| 打不开的发件箱 | 改名旁置；任何一次时间段删除或旁置超过 30 天时删除 | 阶段 5 进度段 |
| 按需 Host | 空闲 10 分钟后退出；运行期间仍做保留期清理与导出 | §8.8 |
| 进程管理 | App 的子进程，不用 LaunchAgent | §8.8 |
| 删除时间段之后 `VACUUM` | 1.2 GB 约 36 s，WAL 峰值约一个库大小；到期清理与删除单条不做 | §11.4 |
| SQLite 驱动 | 接受 modernc 的检索慢约 60% 与整数值 REAL 的存法（`observation` 约 +14%），不换 cgo 驱动 | `docs/benchmark.md` §7.6 |
| 评价标准 | 不改；"默认授权子集"等指标问题记为已知问题 | Benchmark 审计 |

**仍待你确认**

| # | 事项 | 何时需要 | 状态 |
|---|---|---|---|
| — | 日常实例的切换（正式由 Go Host 持有主数据库） | 合并 main 之前 | 需要你明确同意；验收报告第 1、9 节 |
| — | 观察期的长度，以及何时 `adoption discard-backup --confirm` | 切换之后 | 未定 |
| D7 | Claude 订阅与 ChatGPT 订阅在 Host 上的支持范围 | — | 已实现，限制是 CLI 与 ChatGPT 登录都在 Host 所在机器，ChatGPT 登录只在 Client 与 Host 同机时可用（§8.7）；跨设备的做法未定 |
| — | Q4 的两个产品判断：未分类候选是否落盘；对话记录在时间段删除时的处理 | — | 未定（§12.3）；对话记录现在仍不随时间段删除 |
| — | Benchmark 的两个问题：资源指标的条件写的是单进程；模型用量的条件里写了运行次数 | — | 按"新增、不改原有指标"处理（新增按进程与包含重试的指标），原有条件未改 |
| — | 是否追加重复运行以区分记忆更新与幻觉率的差异 | 切换之前 | 未做；只跑 update-3day 每种驱动约 20 次，约 2000 万输入 token |
| — | 并列次序改为确定的键；"默认授权子集"按数据集固定 | — | 产品行为与评价标准的改动，未做 |
| — | 在日常实例上打开影子双写 | — | 没有实施（阶段 2 改用合成数据对照与副本演练） |

**不影响当前阶段，没有展开设计**

| # | 事项 | 何时需要 |
|---|---|---|
| D11 | "一天"的时区定义（现在：Host 设置的主时区，缺省为 Host 进程的本地时区） | 阶段 6 |
| D12 | 助手的对话记录是否跨设备（现在：存在 Host；"全部删除"只删这台设备的会话，§8.7） | 阶段 6 |
| D14 | 第一个非 macOS 的 Client 平台 | 阶段 6 之前 |
| — | 补做算法；概览的设备维度 | 阶段 6 |

---

## 11. 补充审查：隐私边界、数据完整性、故障恢复、备份与回滚

阶段 0 按新确认的决定重新审查的结果。本章是设计约束，不是实现；字段与流程在对应阶段定稿。

### 11.1 隐私边界

按数据的种类列出它允许出现的位置。"不允许"的格子是必须由测试守住的边界。

| 数据 | 采集器内存 | 设备原始缓冲 | 设备发件流 | 网络 | Host 数据库与图像目录 | Host 备份 | 云端模型 | 下游 Agent |
|---|---|---|---|---|---|---|---|---|
| 未脱敏的文字与画面 | 是 | 是（短期，现状） | **不允许** | **不允许** | **不允许** | **不允许** | **不允许** | **不允许** |
| L4 内容（已脱敏） | 是 | — | 是 | 是（加密） | 是（等级 4） | 是 | **不允许** | **不允许** |
| 已封装的批次里 L4 之外的内容 | — | — | 是 | 是（加密） | 是 | 是 | 经外发闸门，且用户确认过发送范围 | 已分类且不超过授权上限 |
| 图像（凭据行与密码框已涂黑；L4 的行在读取时按主体遮挡） | — | — | 是 | 是 | 是 | 是 | 用户允许时 | 按授权，读取时再按主体遮挡 |
| 记忆、活动、人物 | — | — | — | 是（仅对已认证的 owner 界面与授权的主体） | 是 | 是 | 经外发闸门 | 按授权 |
| 凭据（API Key、订阅令牌、设备与 Host 的私钥） | — | — | — | **不允许** | 不在数据库里；在系统凭据存储 | **不进备份** | — | — |
| 日志与诊断 | 只有计数、耗时、错误类别；任何位置都不含内容字段 |

这次审查发现的、原设计没有覆盖的几点：

1. **发件流是新的落盘位置。** 它只允许已封装的内容，文件权限限于当前用户，受容量与保留期限约束，并且在收到墓碑时清除命中的记录。Benchmark 的泄漏扫描要加上它。
2. **Host 的复检沿用现有语义。** Client 未标而 Host 判为 L4 的按 L4 保存；没有声明经过 L4 检测的按 L4 保存。复检命中说明某个 Client 的规则落后或实现有缺陷，要计数并在界面提示。
3. **"规则落后的 Client"是一个新的风险面。** 握手时交换规则集版本；Host 始终用自己的规则复检，所以落后的 Client 不会让 L4 漏标。Client 的版本低于 Host 要求的最低版本时，Host 拒绝接收（Client 继续本地缓冲，等待升级）。
4. **Host 必须是可信的自托管实例。** 它保存包括 L4 在内的全部感知数据；这个前提要写进配对界面与产品说明（ADR-0020 第 7 条）。
5. **交互式读屏的缺口（Q1）在新架构里更严重**：屏幕上下文会经网络发给 Host。Q1 的修复不依赖架构迁移，应当先做（§12.1）。
6. **同机的回环端口**（V6 表明 Claude Code CLI 只能经 URL 连接）对本机其他进程可见。每次运行用一次性令牌，端口只在运行期间监听，并校验 `Host` 与 `Origin` 头。
7. **测试专用的控制接口**（§9.6）能绕过访问控制直接写内容。它不能存在于正式构建里：用构建标签隔离，并在发布检查里确认正式二进制不含这些接口。
8. **设备被吊销或丢失**：吊销立即阻止上传与读取。设备上的原始缓冲、发件流与任何本地副本不在 Host 的控制之内，这是设备本身的磁盘加密要承担的。

### 11.2 数据完整性

| 环节 | 可能的损坏 | 检测与处置 |
|---|---|---|
| 设备上封装 → 发件流 | 进程在写入中途被杀 | 发件流用事务写入；图像先落盘并校验哈希，再写引用它的记录 |
| 发件流 → 网络 → Host | 截断、重复、乱序 | 每条记录带内容摘要；批次标识幂等；序号加连续确认水位（ADR-0021） |
| 图像上传 | 内容与声明的哈希不符 | Host 计算哈希，不符即拒绝；按哈希寻址使重传安全 |
| Host 摄入 | 崩溃 | 一个事务；图像文件"临时文件 → 同步 → 改名"（现有做法），数据库只引用已经落盘的文件 |
| Host 数据库与图像目录之间 | 有记录无文件；有文件无记录 | 现有的清扫逻辑（有记录无文件的置为过期；无记录的文件在宽限期后删除）改为周期执行，不再只在启动时 |
| Host 长期运行 | 静默的磁盘损坏 | 周期性的 `quick_check`；图像按哈希抽查；发现问题时拒绝服务并保全原文件（现有行为） |
| 序号空洞 | Client 丢了记录又没有声明缺口 | 水位停住，界面显示该设备同步停滞；不静默跳过 |
| 设备时间错误 | 批次落到错误的时间 | 同时记录 Host 接收时间；偏差超过阈值时标记并提示，不自动改写时间 |
| 证据关联 | 内容被去重、过期或删除后关联悬空 | 现有的三态关联（有效、来源已删除、来源已过期）与等级下限并入规则原样保留 |

一条从复核得到的新约束：**晚到数据的待补做范围与游标必须在同一个事务里更新**，否则崩溃后可能出现"数据已入库、范围没记下"的情况，这段数据就会永久停留在只入库的状态。

### 11.3 故障恢复

§5.5 的故障表继续有效。按新决定补充：

| 故障 | 行为 |
|---|---|
| Host 在写墓碑日志之后、删除数据之前崩溃 | 启动时重放墓碑日志，补完删除，然后才开始服务 |
| Host 在删除数据之后、清理图像文件之前崩溃 | 待删清单在数据库里（现有机制）；启动时与周期任务继续清理 |
| 设备在收到墓碑之前离线，之后补传被删时段的数据 | Host 按墓碑丢弃并告知；设备随即清除本机副本 |
| 设备收到墓碑后清除到一半崩溃 | 设备重启后从上次确认的墓碑编号继续；清除操作可重复执行 |
| Host 复检命中而 Client 未标 | 按 L4 保存；计数并上报 |
| Client 规则集版本过低 | Host 照常接收并用自己的规则复检（复检结果只会更严）；提示升级。低于 Host 要求的最低版本时拒绝接收，Client 保留数据 |
| 记忆生成在晚到数据的补做中途失败 | 待补做范围不移除；按退避重试 |
| 本地推理服务不可用 | 与现在"模型不可用"相同：感知数据照常保存，只写占位时间线 |

### 11.4 备份与回滚

**要备份的是三样东西，并且它们必须相互一致**：SQLite 数据库、图像文件、墓碑日志。只备份数据库是不够的。

| 组成 | 做法 | 一致性的保证 |
|---|---|---|
| 数据库 | `VACUUM INTO` 生成快照 | 快照是一个事务一致的视图 |
| 图像文件 | 快照生成**之后**，复制快照的图像表里列出的文件 | 图像文件落盘后从不原地修改（现有不变式）；备份期间暂停处理待删清单，所以快照引用的文件在复制完成前不会被删。快照之后新增的文件不被快照引用，不需要 |
| 墓碑日志 | 追加写的文件，独立于数据库；每条墓碑先写日志、同步，再删数据 | 不随备份回退：恢复时用的是**当前的**日志，不是备份里的 |
| 清单 | 每次备份带一份清单：快照的哈希、图像文件的哈希列表、备份时刻的墓碑编号、各设备发件流的确认水位 | 恢复后可校验 |
| 不备份的 | 凭据；可重建的索引（全文索引、检索索引、向量） | 恢复后重建 |

**恢复流程**（从备份恢复，或迁移回滚到快照）：

1. 停止服务。恢复数据库快照与图像文件，按清单校验。
2. **重放当前的墓碑日志**：删除命中的感知数据、失去全部关键证据的派生数据（现有规则）与图像文件。这一步保证在备份之后被用户删除的数据不会重新出现。
3. 重建可重建的索引。
4. 比较各发件流在备份里的确认水位。恢复后 Host 的水位低于设备已删除的序号时，这段数据不可恢复，记为缺口。
5. 恢复之前已经吊销的设备，恢复后仍然是吊销的（读恢复前的数据库；它读不出来时由用户核对）。
6. 备份之后生成的记忆不在快照里；对应的时间范围进入待补做的集合，由记忆生成重新处理。
7. 开始服务。

**阶段 5 的回滚**（§8.5）受同一条约束：恢复到切换前的快照时同样要重放墓碑日志。采用"追加的迁移可逆"的回滚方式时不涉及恢复快照，这个问题不出现。

**Host 的定时与手动备份的实现**（`host/internal/backup`、`internal/app`；2026-12-16 按接管演练的发现修改，审计第 5 节第 3、4 条）：

- **图像怎么放进备份**：先 APFS 的 `clonefile`（与接管备份同一个 `unix.Clonefile`），不支持时（非 APFS、Linux、Windows）硬链接，跨卷时逐字节复制；
  清单里的 SHA-256 从备份里的文件读出来算。clone 与硬链接都不占额外空间。硬链接安全，因为图像文件落盘后从不原地修改（写入是"临时文件 →
  同步 → 改名"，删除是 unlink）；数据目录里的图像被删除时，备份里的链接（或 clone）仍保有内容，直到这份备份按保留期限轮换掉——与 B7 一致。
  clone 优先：它是独立的文件，权限与扩展属性不共享。同一个卷上的 clone 与硬链接防误删与逻辑损坏，不防磁盘损坏；要防后者，把备份目录放到别的卷上
  （那时逐个复制）。合成数据（20,000 张、1.43 GB 图像，`backup.Create` 整份）：逐个复制 94.5 s、磁盘占用约 1.7 GB；clone 8.2 s、约 13 MB；
  硬链接 13.7 s、约 25 MB（剩下的时间主要是逐个文件算 SHA-256）。数据库快照（`VACUUM INTO`）每份仍是一整个数据库的大小。
- **首次检查推迟**：定时备份的第一次检查在 Host 启动 15 分钟之后（`JobsConfig.BackupDelay`），不与启动时的导出、设备补传和界面的首次读取争用。
- **手动备份是异步任务**：`POST /v1/admin/backups` 返回 202 与任务（已有一份在进行时返回那一个），`GET /v1/admin/backups/tasks/{id}` 查询
  `running | succeeded | failed`；`amai-host backup` 开始任务后按编号查询直到结束。任务只在内存里，Host 关闭时取消（生成到一半的目录删掉）。
- **被打断的备份**：`.partial-*` 在 Host 启动时删（持有数据目录的锁，这个数据目录不会有备份正在生成），不再等下一次备份。
- **定时备份默认关闭，由用户开启（2026-12-17 用户决定）**：v0.3.x 没有定时备份；一体形态原来因为 Host 总有备份目录而缺省开启
  （每 24 小时一份整库快照、保留 7 份，正式规模约 7 × 1.1 GB），这是没有经过用户同意的磁盘占用，也让已删除的内容多留在磁盘上一个轮换周期。
  - 开关与份数、间隔在 Host 的设置表里（`store.BackupSettings`；契约 `HostSettings.backup`：`enabled`、`keep`、`interval_hours`，只读的 `directory`），
    经 `SettingsService.UpdateSettings`（`backup`、`backup.enabled`、`backup.keep`、`backup.interval_hours`）、`amai-host settings --backup on|off`
    或 App 的隐私设置页（开关 `hostReadPath` 打开时）修改。保存后立即生效：定时任务每次检查时读生效的策略，关闭时跳过（`skipped: disabled`）；
    开关、份数或间隔变化时立即触发一次检查（刚开启而没有备份或最近一份比间隔更旧时现在就备份）。
  - 启动配置的 `backup_dir` 只表示**位置**；`backup_keep`、`backup_interval_hours` 是设置表里没有设置过时的缺省（7 份、24 小时）。
    设置表里没有选过开关时的缺省：一体形态（监管器不传备份目录）关闭；独立形态（§7.10）显式给出了备份目录（`--backup-dir`、`AMAI_HOST_BACKUP_DIR`、
    配置文件的 `backup_dir`）时开启，保持原来"给了目录就定时备份"的语义——自己运行 `amai-host serve` 并写了备份目录的人是在要求备份；
    没有显式给出时与一体形态相同，关闭。用户选过以后以设置表为准。接管 v0.3.x 时写成关闭。
  - 手动备份（`POST /v1/admin/backups`、`amai-host backup`）不受开关影响；离线备份的份数取设置表里的份数。删除后立即重新备份（`backup_after_erase`，
    B7 的第一种做法）仍是启动配置、默认关闭。
  - 界面说明占用：每份约一个数据库大小，图像用 clone 不额外占空间；已删除的内容留在较早的备份里，直到按份数轮换；关闭后已有的备份保留。

**删除之后页面里的旧副本**（审计第 5 节第 2 条）：`secure_delete` 只清零被删除的单元与释放的页。SQLite 平衡 B 树时重建页面（`btree.c` 的
`rebuildPage`）从页尾重新排放单元，不清零新内容区之前的旧字节：移到别处的单元在原页面单元指针数组与内容区之间留下一份旧副本，之后这一行被删除时
只有它当时所在的位置被清零。合成数据上复现（Go 的 `TestErase_LeavesNoDeletedBlockBytesInTheFiles`：2,100 个被删块里 7 个哈希、2 段文字留在
`block` 表叶子页的未分配区）；同一工作负载经 Swift 的 `AmaiDatabase.erase`（系统 SQLite）留下 2,100 个里的 3 个哈希——是 SQLite 的行为，
不是 Go 独有。SQL 里没有只整理某些页面的办法，所以用户删除时间段与重放墓碑之后执行 `VACUUM`（全文索引压实之后、截断 WAL 之前），失败时报告
`ErrResidueNotCleared`。代价与数据库大小成正比：合成库 100 MB 6.4 s、500 MB 15.1 s、1.2 GB 35.6 s，WAL 峰值约一个数据库大小，期间写入排队、
读取不受影响（`EraseRange` 的客户端超时是 600 s）。到期清理与删除单条记忆、活动不做（残留问题对它们同样存在，见审计）。Swift 侧没有改（App 在
一体形态下删除经 Host）。

**B7（2026-12-16 已决定：采用下表第二种——不作废旧备份，恢复时必须重放删除记录，旧备份按保留期限轮换清理）**：备份里会保留用户已经删除的内容，直到备份轮换。重放墓碑日志保证它们不会回到运行中的系统，但备份文件本身在磁盘上。两种处理：

| 做法 | 效果 | 代价 |
|---|---|---|
| 用户删除之后立即生成新快照并删除更早的备份 | 删除在备份里也立即生效 | 删除操作变慢；删除之前的备份点全部失去 |
| 保留备份直到自然轮换，并在界面写明保留多久 | 实现简单，保有恢复点 | 已删除的内容在备份里最多留存一个轮换周期 |

（阶段 0 时我倾向第一种；2026-12-16 你选了第二种，见本节标题。）

---

## 12. Q1、Q2、Q4 的独立修复方案

这三项与架构迁移无关，在现有的 Swift 代码上修，各自独立成一次改动。完整的复核记录在 [audits/2026-12-15-host-client/audit-defects-l4.md](audits/2026-12-15-host-client/audit-defects-l4.md)。阶段 0 只制定方案，没有改代码。

**实施状态（2026-12-16）**：Q1 `f74c4a4`；Q2 `d2f3423`（Go 一侧同样的分类，HTTP 408 的补充 `150e271`）；Q4 的步骤 1–3 `54c3cf9`（Host 上的对应是 `recall.cleanup` 任务）。
Q4 的步骤 4、5 是产品判断，仍未决定。

### 12.1 Q1：交互式读屏没有窗口级排除

**结论**：成立，范围比最初的说法更宽。

- 唯一的隐私检查 `checkPolicy` 只看前台应用与安全输入（`Sources/AmaiPerception/LiveContextReader.swift:373-381`）；依赖项里没有窗口策略（`:106-143`）。
- 助手实际走的是现截前台窗口（`AmaiAssistant/AssistantSession.swift:337`）。`captureFrontWindow`（`:22-53`）取目标进程面积最大的窗口，不读标题、不做判定：无痕窗口、命中标题规则的窗口会被完整截下。
- 被复用的"最新帧"也可能未涂黑：切换应用后的记录（`:229-238`）与整屏现截（`:327`）都会写入它。
- 窗口标题同样不受窗口规则约束（`:262-290`）。
- 下游的 `ContextBuilder`、`EgressGate`、`EgressImageScreening` 只管凭据与 L4，没有补窗口级排除。没有测试覆盖。

**影响**：用户在无痕窗口或命中自己设置的标题规则的窗口上唤出助手时，该窗口的文字进入提示词（选用云端模型时发给云端），截图在"带上屏幕"开启时同样。不落入主数据库。

**修复方案**

| 步骤 | 内容 |
|---|---|
| 1 | 给 `LiveContextReader` 注入窗口清单源与 `WindowPrivacyPolicy`，与后台采集用同一份配置 |
| 2 | 把 `ScreenCapturer` 里"取清单 → 截图 → 再取清单 → 涂黑"抽成共用的函数；整屏现截走它 |
| 3 | 现截前台窗口时，用窗口的标题与归属做判定；被排除时返回"被阻止"，**不退回整屏截图** |
| 4 | 窗口标题在返回之前经过同一判定 |
| 5 | 写入"最新帧"与"最近状态"的画面一律是判定并涂黑之后的 |
| 6 | 清单读不到时按现有的 fail-closed 原则处理：不返回画面与文字 |

**测试**：用现有的窗口清单替身构造无痕窗口、标题规则、被排除应用的非前台窗口三种情形，断言文字、截图、标题、最近状态里都不出现被排除的内容。

**风险**：交互式读取有延迟预算（面板唤出时要快）。多一次窗口清单的读取会增加耗时，修复后要测量面板唤出到上下文就绪的时间；复核没有测量这一点。`desktopIndependentWindow` 方式截单个窗口时是否包含被其他窗口遮挡的内容，没有确认。

### 12.2 Q2：流式的云端调用不重试

**结论**：部分成立。非流式调用会重试；记忆生成与助手实际使用的流式接口不重试。

- `SSE.events` 把 `URLError` 包成 `CloudError.network`（`Sources/AmaiCloud/CloudChat.swift:46-53`），而 `NativeLoopExecutor` 的默认判定只认 `URLError`（`Sources/AmaiAgent/NativeLoopExecutor.swift:67-76`）。应用里三处构造都用默认配置（`Sources/Amai/MemoryGenerationEngine.swift:50,62,66`）。
- 结果：网络错误、429、5xx、流中断都不重试，直接进入 30 分钟退避（`MemoryGenerationScheduler.swift:337-347`）。只有执行器自己的单次调用超时会重试。
- 全仓没有读取 `Retry-After`。
- 现有测试掩盖了问题：重试的用例测的是非流式路径；执行器的重试用例都注入了自定义的判定（`Tests/AmaiAgentTests/NativeLoopExecutorTests.swift:8-12`）。

**修复方案**

| 步骤 | 内容 |
|---|---|
| 1 | 在 `AmaiCore` 定义"瞬时失败"的协议（是否可重试、建议的等待时间）；`CloudError` 实现它：网络错误、429、5xx、流在产出内容之前中断为可重试 |
| 2 | `NativeLoopExecutor` 的默认判定改为认这个协议。重试放在执行器层：一轮模型调用在返回完成之前不执行任何工具，所以整轮重放是安全的 |
| 3 | 读取 `Retry-After` 并遵守，设上限 |
| 4 | 助手只在首个文字产出之前重试一次；已经开始输出后不重放 |
| 5 | 调度器的退避区分"重试用尽"与"不可重试的错误" |

**测试**：新增用例使用**默认**判定（不注入），让替身客户端在流式路径上抛出各类错误，断言重试次数与间隔；断言流已产出内容之后不重放。

**风险**：重试会让一次运行的总时长变长，要与单次运行的总超时一起看；不要对同一段时间范围重复计费的写入类工具重放（步骤 2 的前提保证了这一点）。

### 12.3 Q4：助手的检索索引与对话记录不随删除清理

**结论**：成立。对话记录一项是 `memory.md` 写明的行为。

- 索引存记忆与活动的正文、分词和向量，不含屏幕文字（`Sources/AmaiMemory/MemoryIndexDatabase.swift:62-95`）。
- 未分类的候选以本人身份读出后原样写入，没有任何标记（`Sources/AmaiAssistant/DatabaseMemorySource.swift:94-101,115-117`）；不交给助手只靠"命中后回主数据库按助手身份重读"这一约定。
- 同步只由使用助手触发；时间段删除（`Sources/Amai/AppModel.swift:1179-1202`）不碰 `index/`。用户删除之后不再使用助手的话，已删除的正文会一直留在索引文件里。
- 索引库没有设置 `secure_delete`，不压实全文索引，不截断 WAL；主数据库三样都做。
- `docs/product.md` 第 123 行对删除的承诺与此冲突；`docs/memory.md` 第 300 行已写明不清对话记录。

**修复方案**

| 步骤 | 内容 | 性质 |
|---|---|---|
| 1 | 时间段删除、删除单条记忆或活动之后，在同一个编排里更新索引。最简单可靠的做法是删除索引库并重建（它是可重建的数据） | 修复 |
| 2 | 索引库开启 `secure_delete`；删除后压实全文索引并截断 WAL，与主数据库的做法一致 | 修复 |
| 3 | 应用启动时同步一次索引，不再只依赖助手被使用 | 修复 |
| 4 | 未分类的候选是否落盘 | **需要你决定**：不落盘（每次检索时现读，检索变慢），或加标记并在检索时用标记而不是约定来保证不外泄 |
| 5 | 对话记录在时间段删除时如何处理 | **需要你决定**：回答里可能复述已删除的记忆。选项是按时间段一并删除对话、提示用户另行删除、或维持现状并改 `product.md` 的表述 |

**测试**：删除之后直接扫描索引文件的原始字节（沿用 Benchmark 泄漏扫描的做法），断言被删内容的 canary 不出现。

Host 化之后检索索引移到 Host，步骤 1–3 的逻辑仍然需要，只是换了位置。所以这项修复不会被迁移作废。

---

## 13. 工作区的未提交改动

阶段 0 开始时检查的结果。**我没有修改、覆盖、删除或提交其中任何一项。**

| 路径 | 状态 | 说明 |
|---|---|---|
| `Apps/AmaiIOSPoC/` 下 6 个文件 | 已修改，未提交（281 行新增，14 行删除） | `project.pbxproj`、`AmaiPoCApp.swift`、`ContentView.swift`、`SCKCapture.swift`、`FrameSink.swift`、`PoCStore.swift` |
| `Apps/AmaiIOSPoC/App/` 下 4 个文件、`UITests/`、Xcode 的工作区与共享数据目录 | 未跟踪 | `Downstream.swift`、`FrameSource.swift`、`MockFrameSource.swift`、`MockRun.swift`、`UITests/DeviceRounds.swift`（文件日期 11 月 22–23 日） |

iOS 原型唯一的提交是 `dbbb059`（2026-11-22）。已提交的 `docs/references/ios-screen-capture.md` 描述的正是这些未提交的代码：帧源抽象、模拟帧源、`MockRun`、由 `UITests/DeviceRounds.swift` 驱动的真机测试。也就是说文档已入库，它描述的代码没有。

这些改动与本次重构的关系：原型的下游走的是旧管线（事件 → 观察 → Markdown），没有用 `CaptureBatch`，也不是本阶段的输入。其他平台 Client 的技术栈与顺序尚未决定，所以我没有对它做任何评估之外的事。是否提交这些改动由你决定（B8）。

本阶段我新增与修改的文件见交付说明；它们同样没有提交。

---

## 附录 A：存储层不变式清单

Go 重写必须保持的 52 条行为，全部【已验证】。位置相对于 `Sources/AmaiStore/`。

**写入与去重**

| # | 不变式 | 位置 |
|---|---|---|
| 1 | 批次按 `capture.id` 幂等；整批一个事务 | `AmaiDatabase+Observations.swift:11-71` |
| 2 | `capture.wall_time` 落在墓碑里的批次丢弃 | `:16-20` |
| 3 | 没有声明经过 L4 检测的块与标题按 L4 保存 | `:94-95,141,156-159` |
| 4 | 去重以上下文为界；命中的块与上下文保留已有等级 | `:80-92,136-138` |
| 5 | 哈希只对脱敏后的内容计算；图像哈希只对已脱敏像素 | `:204-208`；`ImageCodec.swift:91` |
| 6 | 标为待识别却没有补做信息的存成 `skipped:deferred` | `AmaiDatabase+DeferredRecognition.swift:20-22` |
| 7 | 事后识别只填仍在等待中、不在墓碑里的行 | `:121-176` |
| 8 | 文本含 NUL 的写入拒绝 | `AmaiDatabase+Links.swift:337-341` |

**隐私等级**

| # | 不变式 | 位置 |
|---|---|---|
| 9 | 模型给的等级必须是 L0–L3，只能首次分类或升级 | `AmaiDatabase+Lifecycle.swift:244-250` |
| 10 | 非用户的等级写入跳过用户设定的字段 | `:194,203,224,231` |
| 11 | L4 重检：检出的设 L4（用户设过的除外）；没检出的只放开本地检测给的 L4 | `:312-378` |
| 12 | 感知数据的等级变化在同一事务里传播到派生数据 | `:213,236,273,337`；`AmaiDatabase+DerivedPrivacy.swift:144-209` |
| 13 | 派生数据等级 = max(声明的下限, 有效关键证据里已有等级的最高值) | `AmaiDatabase+DerivedPrivacy.swift:233-262` |
| 14 | Agent 只能声明继承式的下限且限 L0–L3；L4 只来自本地检测或用户 | `:338-363` |
| 15 | 非用户改写只升不降 | `:393-428` |
| 16 | 来源失效时失去的证据等级并入下限 | `:433-438`；`AmaiDatabase+DerivedLifecycle.swift:25-75` |
| 17 | 用户设定等级会清掉此前的下限 | `AmaiDatabase+DerivedPrivacy.swift:68-95` |
| 18 | 复用分类只在同一上下文的相同文字、或相同应用之间 | `AmaiDatabase+PrivacyClassification.swift:285-335` |

**访问**

| # | 不变式 | 位置 |
|---|---|---|
| 19 | 非 owner 每次读取先判授权；无授权抛错而不是返回空 | `AmaiDatabase+Access.swift:42-62` |
| 20 | 下游上限读取时再钳制：无确认 ≤ L1，任何情况 ≤ L2；未分类不可读 | `:21-22,57-60` |
| 21 | 引擎读 L4 之外的全部；云端引擎必须有引擎授权行 | `:19-20,48-52` |
| 22 | "不存在"与"不可见"对调用方不可区分 | `AmaiDatabase+Observations.swift:390,418` 等 |
| 23 | 看不到的应用与标题不返回，也不参与匹配与分组 | `:246-263,273-283` |
| 24 | 脱敏计数、原始缓冲引用、图像未保存的原因只给 owner | `:457-459`；`AmaiDatabase+Images.swift:305` |
| 25 | 失效关联与隐藏数量不给下游 | `AmaiDatabase+Links.swift:137,144,202` |
| 26 | 历史版本、运行记录、删除预览、全量导出只给 owner | `AmaiDatabase+AgentRuns.swift:140-144` |
| 27 | L3、L4 永不授予下游；L2 需确认 | `AmaiDatabase+Access.swift:104-115` |

**图像**

| # | 不变式 | 位置 |
|---|---|---|
| 28 | 只接受经过永久脱敏的图像 | `ImageModels.swift:12-38` |
| 29 | 无引用的图像不保留；文件删除在事务提交之后 | `AmaiDatabase+Images.swift:59-76` |
| 30 | 落盘文件从不原地修改 | `AmaiDatabase+ImageLifecycle.swift:236-295` |
| 31 | 先判权限后报有无；遮挡失败不退回原图；非 owner 读不到没有识别结果的图 | `AmaiDatabase+Images.swift:224-235,274,322` |
| 32 | 编码失败不换格式 | `ImageModels.swift:72-73`（格式方案变化后这条要重新表述） |
| 33 | 图像路径白名单，不跟随符号链接，文件 0600 | `BlobDirectory.swift` |

**派生数据**

| # | 不变式 | 位置 |
|---|---|---|
| 34 | 用户创建、编辑或确认过的记忆，非用户不能改写、撤下、删除、合并 | `AmaiDatabase+Memories.swift:96-98,142-144,161-163,216-223` |
| 35 | 用户创建或编辑过的活动，非用户只能延长时间范围与补来源 | `AmaiDatabase+Activities.swift:66-93,143-150` |
| 36 | 非用户写活动，时间范围与墓碑重叠则不写 | `:42-44,71-73` |
| 37 | 同分区逐字节相同的有效记忆不重复创建 | `AmaiDatabase+Memories.swift:27-42,99-105` |
| 38 | 字符串比较逐字节，不做 Unicode 规范等价 | `:399-405` |
| 39 | 每次内容修改、撤下、合并前留历史版本 | `:106,145,227` |
| 40 | 关联方向固定；终点必须存在；覆盖性关联可升为关键关联，不可降 | `AmaiDatabase+Links.swift:45-102` |
| 41 | 记忆只能由用户、Agent、导入写 | `AmaiDatabase+Memories.swift:379-384` |
| 42 | 笔记只能由用户与导入写 | `DerivedModels.swift:35-49` |
| 43 | 分区名固定六个 | `AmaiDatabase+Links.swift:218` |
| 44 | 活动标识必须是 UUID，大小写归一 | `AmaiDatabase+Activities.swift:23-25,230-232` |

**生命周期**

| # | 不变式 | 位置 |
|---|---|---|
| 45 | 用户删除写墓碑；过期不写 | `AmaiDatabase+Lifecycle.swift:16,73` |
| 46 | 用户删除：全部关键证据被删的派生数据一并删除，迭代到不动点；过期：派生数据保留 | `AmaiDatabase+DerivedLifecycle.swift:126-178` |
| 47 | 用户删除后必须压实全文索引并截断 WAL，做不到要报错 | `AmaiDatabase+Lifecycle.swift:27-31,149-166` |
| 48 | 主库打不开或迁移失败时保全原文件、报错 | `AmaiDatabase.swift:42-55` |
| 49 | 旁路打开不迁移，schema 不一致即拒绝 | `:59-74`（Host 化后没有旁路打开） |

**人物**

| # | 不变式 | 位置 |
|---|---|---|
| 50 | 合并只有用户能做、可撤销；被否决或撤销过的一对不能再被提议 | `AmaiDatabase+PersonMerge.swift:35-41,79-81` |
| 51 | 用户删除过的名称，非用户不能重建 | `AmaiDatabase+People.swift:123-127` |
| 52 | 用户解除的关联非用户不能重建；用户建立的关联非用户不能解除 | `:358-363,400-404` |

记忆生成一侧另有三块契约：21 个工具的名称与参数、`MemoryWriter` 约 40 种拒绝代码、`MemoryPolicy` 的阈值。它们在 `Sources/AmaiMemoryAgent/` 的 `MemoryWriter*.swift`、`*Tools.swift`、`MemoryPolicy.swift` 里，阶段 3 开工时逐条列出。

## 附录 B：审计的范围与没有读完的部分

各分块的完整审计记录与两份调研记录保存在 [audits/2026-12-15-host-client/](audits/2026-12-15-host-client/)（逐条带文件与行号）。阶段 0 增加了两份：`audit-defects-l4.md`（Q1、Q2、Q4 的复核与 L4 的代码事实）、`audit-benchmark-adaptation.md`（Benchmark 的适配事实）。正文只引用了其中对架构结论有影响的部分；开工某个模块前应读对应的记录。

| 分块 | 逐行读过 | 只读了结构、入口或调用点 |
|---|---|---|
| 感知层 | `AmaiPerception`、`AmaiCore`、iOS 原型 | `ObservationBridge.ingest` 后半段；iOS 原型能否编译与文档里的真机数据没有复核 |
| 主数据库与 Bridge | `AmaiStore` 其余文件、`AmaiBridge` 的入库路径 | `PerceptionOverviewBuilder.swift` 第 160 行之后、`PerceptionOverviewCues`、`DeferredRecognizer` 与 `LegacySpoolFeeder` 的算法体；ADR-0015、0016 没有逐条对照；测试只按文件与用例数概览，没有读测试体 |
| 记忆生成与模型 | `AmaiAgent`、`AmaiMemoryAgent`、`AmaiAgentMCP`、App 的装配 | `AmaiCloud`、`AmaiInference`、`AmaiPrivacy` 由下一级审计读完，只抽查了 6 条关键结论；`ToolSchema.swift`、`JSONValue.swift` 没有逐行读 |
| App、助手、MCP | `AppModel`、`AmaiAssistant`、`AmaiMCP`、配置 | `UpgradeMigration.perform()`、`MemoryImporter`、`MemoryMigrationVerifier`、`MemoryExporter.run` 的正文；`PrivacyClassificationService` 的并发与去重 |
| Benchmark 与历史 | harness 的驱动与取数、结果格式、比较规则 | 7 个评价器文件、压力实验的后 7 个、`Legacy/` 的正文；测试体系与历史两部分由下一级审计完成，只抽查了 schema 与 daemon 相关原文 |

我本人直接核对过的结论（正文里标 ✔）：`CaptureBatch` 的未脱敏约定与交付失败的处理；`amai-mcp` 的可写连接与云端调用；主库的三种打开方式；"能否做重活"闭包；入库水位返回当前时间；脱敏与 L4 正则里的 lookbehind；内部 MCP 入口的 socket 与令牌；`block.id` 的自增主键。

所有审计都没有运行构建、测试、Benchmark 或应用。标为【推测】的结论（例如主连接没有忙等超时的实际后果）需要在对应阶段实测。

## 附录 C：文档与代码的不一致

迁移以代码为准。这些不一致建议在阶段 1 更新文档时一并修正。

| 文档的说法 | 代码的实际情况 |
|---|---|
| `architecture.md` §2.4、`Package.swift:181`：App "不含业务逻辑" | `AppModel` 实现了保留清理、导出循环、删除编排、启动维护、"能否做重活" |
| `architecture.md` §2.7：每个读取接口都要求访问主体 | 一批 `package` 级接口返回全等级原文；若干公开接口不带主体（只返回数量、时间、标识） |
| `architecture.md` §2.6：交互式读取经过与后台采集相同的隐私策略 | 现截的画面没有窗口级排除 |
| `architecture.md` §2.5：电源档位以广播方式下发 | 是轮询加同步拉取 |
| `architecture.md` §4：`index/` 是可重建的索引 | 其中的 `assistant.sqlite` 是对话记录，不可重建 |
| `architecture.md` §5：`amai-mcp` 是单进程模型的例外 | 没有写明它直接读写主库并自己调用云端模型 |
| `Package.swift:47`：`AmaiCore` 无平台依赖 | 三个文件无条件导入 CoreGraphics |
| `AmaiMCPServer.swift:16-17` 与 ADR-0008：只读、不联网 | 会写回分类结果并调用云端模型（`docs/mcp.md` 是对的） |
| `AmaiStoreCLI/main.swift:82`：只读工具 | 读写打开并执行迁移 |
| `refactor-plan.md` §4：表结构 | 多处过时（`enrichment` 表不存在；若干列缺失；图像整体等级的规则与代码不符） |
| `refactor-plan.md` §5.5：`run` 返回事件流、`get_observation_image` 工具、工具结果先经外发闸门、内部入口用回环端口 | 都与代码不符 |
| `benchmark.md`：20 次历史运行；访问矩阵 6 个读接口 | 目录下 18 个；代码调用 5 个 |

## 附录 D：调研来源

版本与状态为 2026-12-15 查得。

- 协议：<https://connectrpc.com/docs/introduction>；<https://github.com/connectrpc/connect-go>、`connect-swift`、`connect-kotlin`、`connect-es`；<https://github.com/grpc/grpc-swift-2>；<https://www.swift.org/blog/grpc-swift-2>；<https://github.com/bufbuild/buf>
- 同步与缓冲：<https://github.com/syncthing/syncthing>；<https://github.com/immich-app/immich>；<https://github.com/atuinsh/atuin>；<https://github.com/vlcn-io/cr-sqlite>；<https://github.com/electric-sql/electric>；<https://github.com/benbjohnson/litestream>
- 发现：<https://github.com/hashicorp/mdns>；<https://github.com/grandcat/zeroconf>；<https://github.com/brutella/dnssd>
- SQLite：<https://pkg.go.dev/modernc.org/sqlite>；<https://github.com/mattn/go-sqlite3>；<https://github.com/ncruces/go-sqlite3>；<https://github.com/cvilsmeier/go-sqlite-bench>
- MCP：<https://github.com/modelcontextprotocol/go-sdk>；<https://modelcontextprotocol.io/specification/versioning>；<https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization>
- 本地推理：<https://ollama.com/blog/mlx>；<https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md>；<https://lmstudio.ai/docs/developer/core/headless>；<https://github.com/ml-explore/mlx-lm/blob/main/mlx_lm/SERVER.md>
- Claude Code 无界面模式：<https://code.claude.com/docs/en/headless>

调研没能从一手来源确认的事项：Apple 关于本地网络、后台会话与自签证书的官方页面正文；modernc 是否默认启用 FTS5；Gemma 4 在 MLX 与 llama.cpp 之间的质量与性能对比；ChatGPT 订阅由第三方常驻服务调用的条款；HEVC 专利对自带解码器的含义。它们对应 §6.10 的验证项。
