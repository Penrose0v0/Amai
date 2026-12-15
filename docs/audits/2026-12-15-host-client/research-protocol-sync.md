# Host–Client 协议、配对、拓扑、离线同步与版本管理：技术调研

调研日期：2026-12-15。场景：1 个 Go Host（集中存储 + 记忆生成）+ N 个 Client（<10 台，多平台、多语言），单用户，数据高度敏感，Client 离线缓冲后补传"感知批次"（几 KB–几百 KB 文本 + 若干张几十到几百 KB 的图像），UI Client 需要查询、订阅、流式 LLM 输出。

## 0. 阅读说明：事实与判断的标注

- **[查证]**：本次调研中实际打开了一手页面（官方文档、仓库、RFC、release feed）并读到了对应内容，后面附链接。
- **[记忆]**：来自我已有的知识，本次**没有**成功读到一手页面正文（多为 Apple 开发者文档，页面是 JS 渲染，抓取只拿到标题）。链接给出的是应当去核对的官方出处，结论需要在落地前自行核对。
- **[判断]**：我的推荐或推断，不是来源里的原话。
- 版本与"最近提交/最新发布"日期来自各仓库的 `commits.atom` / `releases.atom`（2026-12-15 抓取）。

### 0.1 各项目当前状态（[查证]，2026-12-15）

| 项目 | 最新发布 | 最近提交 | 备注 |
|---|---|---|---|
| [connect-go](https://github.com/connectrpc/connect-go/releases) | v2.2.0（2026-12-09） | 2026-12-14 | 官方称 Stable |
| [connect-es](https://github.com/connectrpc/connect-es/releases) | v2.4.1（2026-12-11） | 2026-12-14 | Stable（Web + Node） |
| [connect-swift](https://github.com/connectrpc/connect-swift/releases) | 1.2.3（2026-05-21） | 2026-11-23 | Stable；iOS 13 / macOS 10.15 / tvOS 13 / watchOS 6 起；需 Swift 6.2（Xcode 26）；仅 SwiftPM |
| [connect-kotlin](https://github.com/connectrpc/connect-kotlin/releases) | v0.10.0（2026-10-22） | 2026-12-14 | **仍是 0.x，官方标 Beta**，但持续发版 |
| [connect-dart](https://github.com/connectrpc/connect-dart) | v2.0.1（2026-10-21） | 2026-10-26 | 官方称 Stable（v2） |
| [connect-rust](https://github.com/connectrpc/connect-rust) | v0.10.0（2026-12-10） | 2026-12-14 | **Pre-1.0**（"API surface is settling but may shift in 0.x"）；客户端+服务端、四种流、Connect/gRPC/gRPC-Web |
| [grpc-go](https://github.com/grpc/grpc-go/releases) | 1.86.0（2026-12-11） | 2026-12-14 | |
| [grpc-swift-2](https://github.com/grpc/grpc-swift-2) | 2.4.4（2026-10-13） | 2026-10-12 | README 示例 `platforms: [.macOS("15.0")]`；唯一正式传输是 SwiftNIO 的 [grpc-swift-nio-transport](https://github.com/grpc/grpc-swift-nio-transport) 2.13.3 |
| [twirp](https://github.com/twitchtv/twirp) | v8.1.3（**2022-10-24**） | 2026-10-08 | 四年没有发版，事实上处于维护模式 |
| [oapi-codegen](https://github.com/oapi-codegen/oapi-codegen) | v2.9.0（2026-11-21） | 2026-12-08 | 活跃 |
| [ogen](https://github.com/ogen-go/ogen) | v1.27.0（2026-12-02） | 2026-12-14 | 活跃 |
| [huma](https://github.com/danielgtaylor/huma) | v2.41.0（2026-11-17） | 2026-11-29 | 活跃 |
| [buf](https://github.com/bufbuild/buf) | v1.76.0（2026-12-03） | 2026-12-14 | 活跃 |
| [go-capnp](https://github.com/capnproto/go-capnp) | v3.1.0-alpha.2（2025-10-25） | 2026-07-27 | 仍是 alpha，提交稀疏 |
| [hashicorp/mdns](https://github.com/hashicorp/mdns) | v1.0.7（2026-06-12） | 2026-11-02 | 有维护；功能偏简单 |
| [grandcat/zeroconf](https://github.com/grandcat/zeroconf) | v1.0.0（**2020-01-29**） | **2023-01-19** | 实际已停止维护，38 个未处理 issue |
| [libp2p/zeroconf](https://github.com/libp2p/zeroconf) | v2.2.0（2022-08-19） | 2025-03-28 | grandcat 的分叉（README 自述因上游无人维护而建）；自身也低活跃 |
| [brutella/dnssd](https://github.com/brutella/dnssd) | v1.2.14（2024-10-22） | 2026-02-27 | README 称通过 Apple Bonjour Conformance Test 的 mDNS 部分；低频但仍有提交 |
| [pion/mdns](https://github.com/pion/mdns) | v2.2.2（2026-10-01） | 2026-11-23 | 活跃，但面向 WebRTC 的 mDNS 名称解析，不是完整 DNS-SD |
| [cr-sqlite](https://github.com/vlcn-io/cr-sqlite) | v0.16.3（**2024-01-17**） | 2026-08-10 | 近三年没有发版；偶有提交。视为停滞 |
| [electric](https://github.com/electric-sql/electric) | — | — | README 自述 "read-path sync engine for Postgres"，状态徽章为 Beta；需要 Postgres 逻辑复制 |
| [powersync-service](https://github.com/powersync-ja/powersync-service) | v1.31.1（2026-12-11） | 2026-12-14 | 活跃；后端为 Postgres/MongoDB/MySQL 等 |
| [automerge](https://github.com/automerge/automerge) | 3.6.0-alpha.0（2026-12-01） | 2026-12-14 | 活跃 |
| [yjs](https://github.com/yjs/yjs) | v14.0.0-rc.31（2026-12-14） | 2026-12-14 | 活跃 |
| [litestream](https://github.com/benbjohnson/litestream) | v0.5.20（2026-12-08） | 2026-12-14 | 活跃 |
| [litefs](https://github.com/superfly/litefs) | v0.5.14（2025-04-22） | 2026-10-30 | 低活跃 |
| [rqlite](https://github.com/rqlite/rqlite) | v10.10.1（2026-12-15） | 2026-12-15 | 活跃 |
| [atuin](https://github.com/atuinsh/atuin) | 18.28.0（2026-12-12） | 2026-12-15 | 活跃 |
| [tusd](https://github.com/tus/tusd) | v2.10.4（2026-11-26） | 2026-12-02 | 活跃（Go 实现的 tus 服务端） |
| [TUSKit](https://github.com/tus/TUSKit) | 3.7.1（2026-02-27） | 2026-10-11 | Swift 客户端 |
| [iroh](https://github.com/n0-computer/iroh) | v1.7.0（2026-12-10） | 2026-12-10 | 已过 1.0 |
| [headscale](https://github.com/juanfont/headscale) | v0.29.8（2026-11-26） | 2026-12-14 | 仍是 0.x，活跃 |
| [syncthing](https://github.com/syncthing/syncthing) | v2.2.0（2026-12-08） | 2026-12-14 | |
| [immich](https://github.com/immich-app/immich) | v4.0.0 系列预发布（2026-12-15） | 2026-12-14 | |
| [flynn/noise](https://github.com/flynn/noise) | v1.1.0（2024-02-02） | 2026-12-11 | Go 的 Noise 实现 |

没有查到的：Electric 与 Screenpipe 的 release feed 抓取为空（仓库可能改名/迁移；搜索结果提示 Screenpipe 官方仓库现为 `github.com/screenpipe/screenpipe`，未进一步核实）。搜索结果中有一条二手来源称 Electric 在 2026-08 被 Databricks 收购、托管云在 9 月关闭——**只有单一二手来源，未能从官方渠道确认**，请勿当作事实引用。

---

## 1. Host–Client 通信协议与接口契约

### 1.1 候选方案对比

| 方案 | 多语言代码生成 | 流式 | 移动端 / 浏览器 / watchOS | 调试性 | 成熟度与维护 | 主要问题 |
|---|---|---|---|---|---|---|
| **Connect RPC**（protobuf + connect-go） | Go/TS/Swift/Dart 稳定；Kotlin Beta；Rust pre-1.0；C# 无官方 Connect 实现，但 **connect-go 同一 handler 同时说 gRPC 与 gRPC-Web**，C# 可用 grpc-dotnet | 服务端流、客户端流、双向流（双向需 HTTP/2） | Unary 是普通 HTTP POST（可用 JSON），HTTP/1.1 即可；浏览器可用；**connect-swift 默认走 URLSession**，所以 watchOS 可用 | 好：`curl` + JSON 直接可调 | CNCF sandbox；Go/ES 很活跃 | Kotlin、Rust 实现未到 1.0；Swift 发版节奏慢（半年一次） |
| **gRPC**（grpc-go） | 官方覆盖面最广（含 C#、Kotlin、Dart、Swift、C++） | 全部四种 | 必须 HTTP/2 + trailers；浏览器要 gRPC-Web 代理；**grpc-swift-2 只有 SwiftNIO 传输**，不走 URLSession → watchOS 与后台上传基本不可用 | 差一些：需 grpcurl 等工具 | 非常成熟 | Apple 平台尤其手表上的可用性；穿反向代理 / Cloudflare 等时配置多 |
| **REST + OpenAPI**（oapi-codegen / ogen / huma） | 每种语言都有生成器，但质量参差（Swift 有 Apple 的 swift-openapi-generator，Kotlin/C#/TS 较好，Rust/Dart 一般） | 流只能靠 SSE / NDJSON / WebSocket，另行约定 | 处处可用；**后台上传（background URLSession）天然契合** | 最好 | Go 侧三个库都活跃 | 流式与二进制没有统一契约；schema 兼容性检查工具不如 buf 严格 |
| **WebSocket + JSON** | 无标准代码生成（AsyncAPI 生态弱） | 天然双向 | 浏览器/移动端可用；**watchOS 上 URLSessionWebSocketTask 被视为低层网络，通常不可用**（见 1.3） | 中 | 取决于自研 | 请求-响应关联、重连、背压、版本化全要自己做 |
| **JSON-RPC 2.0** | 弱（OpenRPC 生态小） | 无内建流，靠通知消息 | 传输自选 | 好 | 规范稳定 | 同上，契约与流都要自建 |
| **Twirp** | Go 官方，其他语言靠社区 | **无流式** | HTTP/1.1 可用 | 好 | 2022 年后无发版 | 已被 Connect 在功能上覆盖 |
| **Cap'n Proto** | Go 仍 alpha；Swift/Kotlin/C#/Dart 无成熟官方实现 [记忆] | 有（promise pipelining） | 差 | 差 | Go 实现低活跃 | 语言覆盖不满足要求 |
| **MQTT** | 无契约代码生成，载荷格式自定 | 发布/订阅 | 可用 | 中 | 成熟 | **需要 broker**，属于"不必要的消息中间件"；请求-响应与大对象都别扭 |

来源：[Connect 介绍页（各语言状态、CNCF sandbox）](https://connectrpc.com/docs/introduction)、[connect-swift 客户端文档](https://connectrpc.com/docs/swift/using-clients)、[grpc-swift-2 README](https://github.com/grpc/grpc-swift-2)、[Introducing gRPC Swift 2](https://www.swift.org/blog/grpc-swift-2)、§0.1 表。

### 1.2 connect-swift / connect-kotlin 的现状（重点问题）

- **connect-swift** [查证]：官方标 Stable，1.0 于 2024-11 发布，2026 年内发了 1.2.1、1.2.2、1.2.3 三个版本，最近提交 2026-11-23。支持 iOS 13 / macOS 10.15 / tvOS 13 / **watchOS 6** 起，要求 Swift 6.2（Xcode 26）。默认 HTTP 客户端是 `URLSessionHTTPClient`；**URLSession 不支持 trailers，所以用 gRPC 协议必须换成基于 SwiftNIO 的 `ConnectNIO`**，用 Connect 协议或 gRPC-Web 则不需要。结论：仍在维护，但节奏偏慢，属于"稳定、低流量"的库。
- **connect-kotlin** [查证]：官方标 Beta，版本仍是 0.x（v0.10.0，2026-10-22），2026 年发了 0.8.0–0.10.0，最近提交 2026-12-14。**仍然活跃，但三年多没有到 1.0**，0.x 之间有过破坏性变更（如 v0.7.0 要求 protobuf 4.x）。
- 文档没有讲清的一点：connect-swift 在 URLSession 上做**客户端流/双向流**的具体限制，本次没有查到明确说明（文档只描述了服务端流的用法）。**不确定，需要自己做一次小验证。**

### 1.3 Apple 平台上的硬约束

- **watchOS** [部分查证]：TN3135 正文抓取失败，以下来自 Apple 开发者论坛中引用该 technote 的帖子：低层网络（Network framework、`URLSessionStreamTask`、`URLSessionWebSocketTask`）在 watchOS 上只在特定场景（如音频流会话）可用，Apple 工程师建议改用普通的 HTTPS data task。→ [TN3135](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos)、[论坛帖](https://developer.apple.com/forums/thread/717615)、[论坛帖 127232](https://developer.apple.com/forums/thread/127232)。**含义 [判断]：手表客户端只能依赖"普通 HTTPS 请求-响应"，不能依赖 WebSocket、长连接流或基于 NIO 的 gRPC。**
- **后台上传** [记忆]：background `URLSession` 只支持 download task 和"从文件上传"的 upload task，不支持 data task / stream task，也就不能承载 gRPC 或 Connect 的流；由系统决定调度时机。出处应核对：[Downloading files in the background](https://developer.apple.com/documentation/foundation/downloading-files-in-the-background)。**含义 [判断]：iOS/watchOS 的补传必须能表达成"把一个文件 POST/PUT 到一个 URL"。**
- **可恢复上传** [查证]：IETF "Resumable Uploads for HTTP" 仍是草案，最新为 [draft-ietf-httpbis-resumable-upload-15（2026-11）](https://datatracker.ietf.org/doc/html/draft-ietf-httpbis-resumable-upload-15)，尚未成为 RFC。Apple 文档称 URLSession 自 iOS 17 起支持该草案（[Pausing and resuming uploads](https://developer.apple.com/documentation/foundation/pausing-and-resuming-uploads)），但搜索结果显示其文档链接的是很早的草案版本，与当前修订可能不一致；论坛上也有后台会话中续传出问题的报告。tus 仍是 1.0.0 协议（[tus.io](https://tus.io/protocols/resumable-upload)），没有查到 tus 2.0 发布。

### 1.4 大二进制：内联 bytes 还是独立上传

[判断] 本场景的图像是几十到几百 KB，一批总量通常 <1–2 MB：

- **不需要 tus / 分块可恢复上传**。可恢复上传解决的是"几十 MB 以上、中断后重传代价高"的问题；Nextcloud 的分块上传 v2 规定每块 5 MB–5 GB（[Nextcloud chunking](https://docs.nextcloud.com/server/latest/developer_manual/client_apis/WebDAV/chunking.html)），量级完全不同。几百 KB 的对象失败后整体重传即可。
- 推荐**内容寻址 blob + 独立的普通 HTTP PUT**：批次消息里只放图像的哈希与元数据；图像走 `PUT /v1/blobs/{sha256}`（请求体即文件，天然适配后台上传，也便于以后换成流式落盘）；Host 以哈希去重，重复 PUT 幂等。可选的"先问有没有再传"用一个批量检查接口。
- 这正是 Immich 的做法 [查证]：上传接口带 `x-immich-checksum`（SHA-1）头用于在上传前判重，返回状态为 created / replaced / duplicate；另有 `bulk-upload-check` 接口，移动端先提交 id + 校验和列表。→ [Immich upload asset API](https://immich.app/docs/api/upload-asset)、[相关讨论](https://github.com/immich-app/immich/discussions/8847)。
- 小批次且在桌面端，内联 `bytes` 也可以（protobuf 单消息建议远小于 gRPC 默认 4 MB 上限 [记忆]）。但为了让各平台只有一条路径，统一走 blob 接口更简单。

### 1.5 同机通信

- [记忆] Go 的 `net` 支持 Unix domain socket，Windows 10 1803 起也支持 AF_UNIX；grpc-go 支持 `unix://` 目标；Windows named pipe 需要 `Microsoft/go-winio` 之类的库。HTTP/Connect 走 UDS 只需自定义 `net.Listener` / `DialContext`。
- Tailscale 的 LocalAPI [查证]：客户端包文档写明"连接和认证本地守护进程的方式因平台而异"，有 `Socket`（本地 socket 路径，平台默认值）字段，macOS GUI 变体有回退机制并且"截至 2024-08-12 只有 macOS 使用认证令牌"。→ [tailscale.com/client/local](https://pkg.go.dev/tailscale.com/client/local)。Windows 上用 named pipe 是 [记忆]。
- Screenpipe [查证]：本机 REST API 监听 `localhost:3030`（`/search`、`/health`、`/frames/{id}/metadata` 等 60+ 端点），鉴权为 bearer token，是否强制各文档说法不一。→ [docs.screenpi.pe CLI reference](https://docs.screenpi.pe/cli-reference)、[API reference](https://docs.screenpi.pe/docs/api-reference)。
- [判断] 推荐：同机默认 **UDS（macOS/Linux，文件权限 0600，靠文件系统权限认证）/ named pipe（Windows）**；loopback TCP 作为备选且**必须带令牌**（本机其他进程、浏览器里的网页都能访问 loopback 端口）。同一套 Connect handler 挂在两个 listener 上，不需要两套协议。

### 1.6 参考项目的实际做法

| 项目 | 做法 | 来源 |
|---|---|---|
| OpenTelemetry（OTLP） | **同一份 protobuf schema，gRPC（4317）与 HTTP（4318，protobuf 或 JSON）双栈**；HTTP 可回退到 HTTP/1.1；明确的可重试状态码（HTTP 408/429/502/503/504）与 `Retry-After`/RetryInfo 限流；partial success；承认重发会产生重复，取"保证送达"；**没有显式协议版本号，靠可选能力 + protobuf 向后兼容** | [OTLP 规范](https://opentelemetry.io/docs/specs/otlp/) [查证] |
| Syncthing（BEP） | TLS 1.3 之上的自定义帧 + protobuf；认证前先交换 Hello（设备名、客户端名、版本）；设备 ID = 证书 SHA-256；每文件夹 {index ID, max sequence} 做增量索引 | [BEP v1](https://docs.syncthing.net/specs/bep-v1.html) [查证] |
| Home Assistant | REST + WebSocket；原生 App 先 OAuth2（IndieAuth）登录，再 `POST /api/mobile_app/registrations` 注册设备，拿到一次性返回的 `webhook_id`（与可选的加密 `secret`），之后传感器数据都发到该 webhook | [Companion app 注册流程](https://contributors.home-assistant.io/companion/mobile-app-api/setup/)、[Auth API](https://contributors.home-assistant.io/core/internals/auth-api/) [查证] |
| Immich | REST（OpenAPI 生成各端 SDK）+ multipart 上传 + 校验和判重；iOS 交给系统后台传输服务，官方文档直说"应用无法控制后台上传任务何时运行" | [Immich mobile backup](https://docs.immich.app/features/mobile-backup) [查证，部分来自二手解读] |
| Ollama | REST，流式响应是逐个 JSON 对象（`stream:false` 关闭） | [Ollama API](https://github.com/ollama/ollama/blob/main/docs/api.md) [查证；"NDJSON"一词文档未用] |
| Tailscale | control 协议为 Noise 之上的 HTTP/2 [记忆]；本机 LocalAPI 走 socket | 见 1.5 |
| Nextcloud | WebDAV 分块上传（MKCOL → PUT 块 → MOVE 合并） | 见 1.4 |
| Atuin | 自托管同步服务器（HTTP），端到端加密，密钥只在客户端 | [Atuin sync](https://docs.atuin.sh/latest/reference/sync/) [查证] |
| ActivityWatch | aw-server 是本机 REST；**aw-sync 不自己做传输**，把每台设备的 `sync.db` 放进共享文件夹，由 Syncthing/Dropbox 同步；每台设备只写自己的子目录，从而不需要冲突解决；自述"仍然早期" | [aw-sync README](https://github.com/ActivityWatch/aw-server-rust/blob/master/aw-sync/README.md) [查证] |
| Obsidian LiveSync | 基于 CouchDB 复制协议 [记忆，未查证] | [仓库](https://github.com/vrtmrz/obsidian-livesync) |
| Jellyfin | REST（OpenAPI）+ WebSocket [记忆]；局域网发现用 UDP 7359 广播 [查证] | [Jellyfin networking](https://jellyfin.org/docs/general/post-install/networking/) |

### 1.7 推荐（[判断]）

**Protobuf 作为唯一契约 + Connect RPC（connect-go）作为 Host 的 RPC 层 + 少量普通 HTTP 端点（blob 上传/下载）。**

理由：
1. connect-go 的一个 handler 同时支持 Connect、gRPC、gRPC-Web 三种协议 → 语言覆盖是"Connect 客户端 ∪ gRPC 客户端"：Swift/TS/Dart 用 Connect（稳定），Kotlin 用 connect-kotlin（Beta）或 grpc-kotlin，C# 用 grpc-dotnet，Rust 用 connect-rust 或 tonic。任何一个 Connect 客户端库停更，都能退到 gRPC 而**不改 Host**。
2. Unary RPC 是普通 HTTP POST → 可以走 URLSession、可以在 watchOS 用、可以 `curl` 调试、可以过任何反向代理。这是纯 gRPC 做不到的。
3. 与 OTLP 的范式一致（同一份 protobuf、两种传输），这是"设备端采集器向中心上报"最成熟的先例。
4. `buf breaking` 给出机器可检查的兼容性保证（§5）。

关键设计约束：
- **上报路径只用 Unary RPC**（`SubmitBatch`），不用客户端流/双向流。这样手表、后台会话、HTTP/1.1 代理全部可用，重试语义也最简单。
- 流式只用**服务端流**（订阅变更、LLM 输出），且只是"加速通道"，断了靠游标重新拉（§6）。
- blob 走独立的 HTTP PUT/GET（protobuf 里只放哈希）。

不推荐：纯 gRPC（Apple 平台受限）、WebSocket+JSON / JSON-RPC（契约与代码生成要自建）、Twirp（停滞且无流）、Cap'n Proto（语言覆盖不足）、MQTT（要 broker）。

REST+OpenAPI 是合理的次选：如果最看重"任何语言零依赖可调"与后台上传，它更直接；代价是流式与二进制没有统一契约，兼容性检查弱于 buf。

### 1.8 风险

- connect-kotlin 长期 Beta、connect-rust pre-1.0：有破坏性变更的可能。缓解：Host 同时暴露 gRPC，客户端生成代码隔离在一层薄封装后面。
- connect-swift 在 URLSession 上的客户端流/双向流行为未查清。缓解：协议设计上不依赖它们。
- watchOS 的结论部分来自论坛而非 technote 正文，需在真机上验证（论坛明确提醒模拟器用的是 macOS 网络栈，不能代表真机）。
- protobuf 的 JSON 映射对 64 位整数、bytes（base64）有特殊规则，手写客户端容易踩坑；尽量都用生成代码。

---

## 2. 设备注册、配对、身份认证与授权

### 2.1 方案对比

| 方案 | 防中间人 | 防局域网嗅探 | 吊销 | 轮换 | 实现复杂度 | 无公共 CA 的局域网适用性 |
|---|---|---|---|---|---|---|
| **TLS + 证书指纹固定（Syncthing 模式）**：Host 与每台设备各有自签证书，互相只认指纹 | 强（前提是指纹经带外渠道传递，如二维码） | 强 | 从信任列表删除指纹即可 | 换证书 = 重新配对（除非另做签名交接） | 低–中 | 很好：完全不需要 CA 与域名 |
| **mTLS + Host 自建 CA 签发设备证书** | 强 | 强 | 需要 CRL 或短期证书 + 续签；否则仍要一张"已吊销序列号"表 | 可做自动续签 | 中–高（签发、续签、吊销、时钟依赖） | 可用，但客户端仍要固定 CA 根 |
| **Noise 协议**（如 Noise_IK/XX） | 强 | 强 | 删除公钥 | 换密钥 = 重新配对 | 高：非 HTTP，Connect/URLSession/浏览器都用不了，要自带帧与流 | 好，但与 §1 的 HTTP 栈冲突 |
| **PAKE 配对（SPAKE2 / SPAKE2+）**：短码即可抵抗主动中间人 | 强，且**短码就够**（每次配对攻击者只有一次猜测机会） | 强 | — （只是配对阶段，之后仍需长期密钥） | — | 中–高：各语言都要有可靠的 PAKE 库 | 好 |
| **OAuth 2.0 Device Authorization Grant（RFC 8628）** | **依赖已有的可信 TLS 通道**，本身不解决"怎么信任 Host" | 依赖 TLS | 吊销 refresh token | 标准的 token 刷新 | 中 | 一般：为"有浏览器的第二设备 + 公网授权服务器"设计，局域网里要先解决 TLS 信任 |
| **简单 bearer token**（HA 长期令牌、Immich API key） | 取决于 TLS；明文 HTTP 下**无** | 明文 HTTP 下**无** | 删除 token | 重新生成 | 最低 | 仅在已有可信通道（Tailscale / 正规 HTTPS）时可接受 |

来源：[Syncthing device IDs](https://docs.syncthing.net/dev/device-ids.html) [查证]、[RFC 8628](https://datatracker.ietf.org/doc/html/rfc8628)、[RFC 9382 SPAKE2](https://datatracker.ietf.org/doc/html/rfc9382)、[RFC 9383 SPAKE2+](https://datatracker.ietf.org/doc/html/rfc9383)、[Noise 规范](https://noiseprotocol.org/noise.html)、[HA Auth API](https://contributors.home-assistant.io/core/internals/auth-api/) [查证]。RFC 与 Noise 的内容为 [记忆]，链接是规范出处。

### 2.2 参考项目

- **Syncthing** [查证]：首次启动生成密钥对（当前为 Ed25519，2.0 之前为 ECDSA）与自签证书——文档明说自签名本身不提供安全性，只是为了能做标准 TLS；设备 ID = 证书 DER 的 SHA-256（base32 + 校验位）；握手后从对端证书算出设备 ID，不在配置里就断开。文档承认的弱点：**本地发现没有密码学保护**（任何设备都能冒充别人的 ID 做公告，只是之后 TLS 认证会失败）、ID 太长难以口述/输入，并提到可考虑类似蓝牙的 PIN 配对。
- **Home Assistant** [查证]：OAuth2 授权码流程（原生 App 要求 PKCE）；access token 30 分钟；refresh token 90 天不用则过期；`/auth/revoke` 吊销；长期令牌有效期 10 年且只显示一次。设备注册后得到 `webhook_id` 与可选的负载加密 `secret`——负载加密是为了在明文 HTTP 局域网下仍保护内容 [后半句为判断]。
- **Immich**：API key / 登录 token（bearer）；远程访问文档明确警告不要把 2283 端口以 HTTP 直接暴露到公网（[Immich remote access](https://docs.immich.app/guides/remote-access/) [查证]）。
- **KDE Connect** [二手来源]：自签长期证书，身份 = 证书 SHA-256 指纹，证书 CN 必须等于设备 ID；首次连接 TOFU，并提供由双方证书派生的"验证码"供用户比对；协议 v8 起 identity 包在 TLS 之后交换。来源为第三方实现的文档（[kdeconnect-proto](https://docs.rs/crate/kdeconnect-proto/0.2.0)）与 [2016 年邮件列表讨论](https://mail.kde.org/pipermail/kdeconnect/2016-November/001729.html)，**未读到官方规范**。
- **Tailscale** [记忆]：节点密钥 + 机器密钥，control 通道为 Noise；节点密钥有到期与轮换；授权由 control 端 ACL 执行。
- **Matter** [记忆]：配对码（二维码/数字码）经 PASE（SPAKE2+）建立会话，再签发运营证书（NOC），之后用证书会话（CASE）。即"PAKE 配对 → 长期证书"的两段式。
- **Apple 的 Bonjour + TLS-PSK** [记忆，页面抓取失败]：Network framework 示例用 Bonjour 发现 + 由口令派生的 TLS 预共享密钥。出处：[Building a custom peer-to-peer protocol](https://developer.apple.com/documentation/network/building-a-custom-peer-to-peer-protocol)。注意 TLS-PSK 需要 Network framework，**URLSession 不支持**，watchOS 上也受 TN3135 限制。
- **magic-wormhole** [记忆]：短码 + SPAKE2。

### 2.3 平台约束

- **iOS ATS**：文档表述为 ATS 不保护对 IP 地址的连接，`NSAllowsLocalNetworking` 放宽对 `.local` 与无限定名主机的限制（[NSAppTransportSecurity](https://developer.apple.com/documentation/bundleresources/information-property-list/nsapptransportsecurity)、[论坛引用](https://developer.apple.com/forums/thread/66417) [部分查证]）。自签证书可通过 `URLSessionDelegate` 的 server trust 回调自行校验（比对固定的指纹/公钥）——这是 [记忆]，出处 [Preventing insecure network connections](https://developer.apple.com/documentation/security/preventing-insecure-network-connections)。**不确定点：后台 URLSession 中认证回调的行为是否与前台完全一致，需要实测。**
- **iOS 本地网络权限** [部分查证]：iOS 14 起访问局域网（含 Bonjour）需要用户授权；DTS 表示没有专门的 API 主动请求或可靠查询该权限状态；iOS 18 有状态不同步的已知 bug。→ [TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)。需要在 Info.plist 声明 `NSLocalNetworkUsageDescription` 与 `NSBonjourServices` [记忆]。
- **Android** [查证]：API 28 起默认禁止明文；`network_security_config.xml` 可按域名配置自定义信任锚与 SPKI pin。注意它是**构建时的静态资源**，无法写入"用户自己的 Host 的 CA"——运行时配对得到的指纹必须在代码里用自定义 `TrustManager`/OkHttp `CertificatePinner` 校验 [后半句为判断]。→ [Network security configuration](https://developer.android.com/privacy-and-security/security-config)。
- **安全存储** [记忆]：Apple Keychain（可配合 Secure Enclave，仅 P-256，不支持 Ed25519）、Android Keystore（硬件支持以 EC P-256 为主）、Windows DPAPI / Credential Manager、Linux libsecret（无桌面会话的机器上常不可用，需回退到 0600 文件）。**含义 [判断]：如果想让私钥不可导出地存进硬件，设备密钥应选 ECDSA P-256 而不是 Ed25519**；选 Ed25519 则只能"软件密钥 + 安全存储加密保存"。

### 2.4 推荐（[判断]）

**二维码/配对码带外传递 Host 指纹 + 每设备长期密钥 + TLS 双向指纹固定（Syncthing 模式），不建 CA。**

流程：
1. Host 首次启动生成密钥与自签证书，Host ID = 证书公钥（SPKI）的 SHA-256。
2. Host 的界面显示二维码：`{Host 地址候选, Host 指纹, 一次性配对令牌（高熵、几分钟过期、单次使用）}`。
3. Client 扫码 → 生成自己的密钥对 → 用**固定了 Host 指纹**的 TLS 连接 Host → 提交配对令牌 + 自己的公钥/证书 + 设备名。因为指纹来自二维码（带外通道），中间人无法冒充 Host；因为令牌高熵且经加密通道传输，旁听者拿不到。
4. Host 把设备写入设备表（公钥指纹、名称、平台、角色/权限、创建时间、最近活跃）。之后设备用 mTLS 客户端证书认证；**对不能做 mTLS 的环境（浏览器、经反向代理/Cloudflare 的访问、部分后台会话）提供备选：用设备私钥签名换取短期 access token**。
5. 吊销 = 在设备表里标记，Host 在握手/每个请求时查表。<10 台设备不需要 CRL。

为什么不选其他：
- **不建 CA**：CA 的价值在于"验证方不需要认识每个设备"，而这里验证方只有一个 Host，它本来就有设备表。建 CA 只多出续签、吊销、时钟依赖的复杂度。
- **PAKE 只在"无摄像头、只能手输短码"时才需要**（如桌面 ↔ 桌面、CLI 配对）。二维码能承载完整指纹与高熵令牌，已经防住主动中间人；PAKE 要求每个客户端语言都有可靠实现，成本不低。建议先做二维码 + "长字符串手动粘贴"，短码 PAKE 作为以后的选项。
- **Noise**：安全性很好，但脱离 HTTP 栈，与 §1 的全部推荐冲突。
- **RFC 8628**：解决的是"输入受限设备借另一台设备的浏览器完成授权"，不解决局域网里如何信任 Host。它的交互形式（设备显示码，用户在已登录的 Host 界面确认）可以借鉴为"Host 侧确认新设备"这一步。
- **纯 bearer token**：只有在传输已经可信时才够用。

授权：设备表里给每台设备一个角色（仅上报 / 可查询 / 可管理），由 Host 在 RPC 拦截器里执行——与"访问权限由后端执行"的现有原则一致。

### 2.5 风险

- 自签证书 + 指纹固定在 **iOS 后台会话、watchOS、Android 的系统级网络栈**上的行为需要逐个平台实测；这是本主题最大的不确定点。
- 浏览器客户端无法做指纹固定，也无法静默信任自签证书 → Web UI 只能走"同机 loopback"或"有正规证书的域名（Tailscale HTTPS / 反向代理）"。
- 设备丢失：吊销只能阻止之后的访问，设备本地 outbox 里的未上传数据仍在设备上 → outbox 需要依赖系统级数据保护（iOS Data Protection 等）并设容量/时间上限。
- Host 密钥丢失或更换 = 全部设备重新配对。需要把 Host 身份密钥纳入备份方案。
- Syncthing 文档指出的问题同样适用：局域网发现公告本身不可信，只能当"地址提示"，身份必须靠 TLS 指纹。

---

## 3. 连接拓扑

### 3.1 三种场景

| 场景 | 候选 | 推荐（[判断]） |
|---|---|---|
| 同机 | UDS / named pipe / loopback TCP | UDS（Unix）+ named pipe（Windows），loopback TCP 备选且必须带令牌（见 1.5） |
| 局域网 | mDNS/DNS-SD 自动发现；手动输入地址；配对二维码内嵌地址 | 配对二维码带地址候选 + mDNS 作为"地址变了以后重新找到 Host"的手段 + 始终允许手动输入 |
| 远程 | Tailscale / WireGuard / Headscale；Cloudflare Tunnel；反向代理 + 公网域名；自建中继/打洞 | **不自己做**：文档里推荐用户使用 Tailscale 或 WireGuard，Client 只需要支持"为同一个 Host 配置多个地址，按顺序尝试" |

### 3.2 Go 的 mDNS/DNS-SD 库（[查证] 状态见 §0.1）

| 库 | 状态 | 评价（[判断]） |
|---|---|---|
| grandcat/zeroconf | 最近提交 2023-01，最近发布 2020 | 不要用于新项目 |
| libp2p/zeroconf | grandcat 分叉，最近提交 2025-03 | 修过上游一些问题，但也基本停了 |
| hashicorp/mdns | v1.0.7（2026-06），仍有提交 | 能用，API 简单；对 DNS-SD 的完整性与多网卡处理历来较弱 [记忆] |
| brutella/dnssd | v1.2.14（2024-10），2026-02 仍有提交 | 自述通过 Bonjour Conformance Test 的 mDNS 部分，支持名称冲突探测、TXT 更新；被 HomeKit 实现 brutella/hap 使用 [后半句记忆] —— **功能上最合适，但只有单一维护者** |
| pion/mdns | 活跃 | 只做 `.local` 名称解析，不是服务发现 |

替代做法 [判断]：Host 在 macOS 上可以直接调系统的 Bonjour（`dns-sd` / `DNSServiceRegister`），Linux 上通过 Avahi 的 D-Bus 接口注册，从而不自带 mDNS 响应器、避免与系统响应器抢 5353 端口。代价是平台分支代码。

客户端原生 API [记忆]：Apple 用 Network framework 的 `NWBrowser`（需要本地网络权限与 `NSBonjourServices`）；Android 用 `NsdManager`；Windows 10+ 有系统内建的 DNS-SD API。Home Assistant 的官方 App 正是浏览 `_home-assistant._tcp.local.` 来找实例，找不到就让用户输入 URL（[查证](https://contributors.home-assistant.io/companion/mobile-app-api/setup/)）。Jellyfin 则用 UDP 7359 广播做局域网发现（[查证](https://jellyfin.org/docs/general/post-install/networking/)）。

### 3.3 三个项目对"远程访问"的官方建议（[查证]）

- **Immich**（[Remote access](https://docs.immich.app/guides/remote-access/)）：三选一——① VPN 回家（WireGuard/OpenVPN）；② Tailscale（不需要开路由器端口）；③ 反向代理 + HTTPS。前两者的优点写的是"Immich 即使有 0-day 也不会暴露"。明确警告不要直接转发 2283 端口。
- **Home Assistant**（[Remote access](https://www.home-assistant.io/docs/configuration/remote/)）：首推自家的付费中继服务（页面当前称之为 "Home Assistant Link"，说它是"对多数人最简单也最安全的选项"——名称以页面为准，我记忆中它此前叫 Home Assistant Cloud）；其余为 VPN（点名 Tailscale、ZeroTier）、反向代理、端口转发 + 加密。
- **Jellyfin**（[Networking](https://jellyfin.org/docs/general/post-install/networking/)）：列出端口转发（"不安全、不推荐"）、反向代理、VPN、VPS 反代；**强烈不建议自签证书**，建议 Let's Encrypt，并建议在反向代理上终结 HTTPS。

共同点 [判断]：三家都把"VPN / 覆盖网络"列为安全的默认路线，都不建议把服务直接暴露到公网，都没有在开源版本里自建打洞/中继（Home Assistant 的中继是其商业服务）。

### 3.4 自建中继/打洞的成本

- **Syncthing relay / 全球发现** [记忆]：需要运营公共发现服务器与中继池，是多年社区基础设施投入的结果。
- **iroh** [查证]：已发布 1.0（当前 v1.7.0），"按公钥拨号"，QUIC 打洞失败时回落到中继；中继只转发加密包。官方公共中继**限速，仅供开发测试**，生产需要共享/专用中继或自托管（自托管需要公网 IP + 域名）。→ [iroh 1.0 博文](https://iroh.computer/blog/v1)、[自托管中继](https://docs.iroh.computer/iroh-services/relays/self-hosted)。iroh 是 Rust 库，Go Host 要用它得走 FFI [判断]。
- **libp2p** [记忆]：功能最全也最重，Go 实现成熟，但移动端与 Swift/Kotlin 实现弱。
- **Cloudflare Tunnel** [记忆]：免费、无需开端口，但流量在 Cloudflare 侧解密——对"数据高度敏感"的定位是实质性让步；而且 mTLS 客户端证书无法端到端穿透。

[判断] 对单用户少量设备：**自建中继/打洞不值得**。一旦自建，就多了一个要长期运营的公网服务，直接违背"不引入不必要基础设施"。

### 3.5 推荐的最小可靠方案（[判断]）

1. Host 监听：UDS/named pipe（同机）+ 一个 TCP 端口（局域网，TLS）。
2. 每个 Client 为 Host 保存**有序地址列表**（配对时得到的局域网地址、`.local` 名称、用户手填的 Tailscale 名称/IP 或域名），逐个尝试；无论走哪条路径，**都用同一个 Host 指纹校验**——身份与地址解耦，这是 Syncthing/Tailscale 的共同思路。
3. mDNS 只用来更新地址列表，不承担任何信任。
4. 远程访问写进文档：推荐 Tailscale（或 WireGuard/Headscale）。因为应用层自己已经有 TLS + 设备认证，覆盖网络只是"可达性"，不是唯一的安全边界。
5. 离线缓冲（§4）让"暂时连不上 Host"成为正常状态，而不是错误——这大幅降低了对远程连通性的要求：不在家时数据先攒着也可以。

### 3.6 风险

- iOS 本地网络权限被拒时，mDNS 与局域网直连都会失败，且没有 API 能可靠检测 → 需要有明确的排障提示与手填地址的回退。
- Tailscale 是第三方服务（控制面），对"本地优先"的用户可能是心理门槛；Headscale 仍是 0.x。
- 手机上的 Tailscale 与其他 VPN 互斥（iOS/Android 同时只能有一个 VPN 配置生效）[记忆]。
- Go mDNS 库都不算健壮；多网卡、VPN 接口、容器网络下容易出问题。

---

## 4. 离线缓冲与重新同步

### 4.1 这是什么问题

[判断] 数据流的形状：**Client → Host 的追加型、不可变事件**（感知批次）为主；Host → Client 只有少量配置/状态；Client 的 UI 是对 Host 的**查询**，不持有可离线编辑的副本。Host 是唯一真相。这属于"遥测上报"问题，不是"多副本协同编辑"问题。成熟的先例是 OTel Collector、日志采集器、分析 SDK，而不是 CRDT。

### 4.2 模式对比

| 模式 | 作用 | 谁在用 | 对本场景 |
|---|---|---|---|
| Client 持久化 outbox + 批量上传 + 确认后删除 | 断网/崩溃不丢数据 | OTel persistent queue、Vector/Fluent Bit 磁盘缓冲、Sentry/Segment SDK | **必须** |
| 每设备单调序号 + Host 高水位 | 断点续传、发现缺口、顺序保证 | Syncthing {index ID, max sequence}、Atuin record store（每 host 每 tag 的追加日志 + 索引）[Atuin 细节为记忆] | **推荐**（很便宜，且让"我上传到哪了"可观测） |
| 幂等键（客户端生成 UUIDv7/ULID） | at-least-once 下的服务端去重 | 普遍做法；UUIDv7 见 [RFC 9562](https://datatracker.ietf.org/doc/html/rfc9562) | **必须** |
| 内容哈希寻址 | 大对象去重、"先问有没有再传" | Immich（SHA-1 校验和 + bulk-upload-check） | **推荐用于图像** |
| 可恢复分块上传（tus / S3 multipart / IETF 草案） | 大文件中断续传 | Nextcloud、tusd | **不需要**（对象才几百 KB） |
| 背压 + 容量上限 + 丢弃策略 | 防止 outbox 无限增长 | OTel（满了默认拒绝新数据）、Sentry（删最旧） | **必须** |

### 4.3 参考实现的具体行为（[查证]）

- **OTel Collector exporterhelper**（[README](https://github.com/open-telemetry/opentelemetry-collector/blob/main/exporter/exporterhelper/README.md)）：
  - `retry_on_failure`：初始 5s、倍率 1.5、上限 30s、**总时长 300s 后放弃**（设 0 表示永不放弃）。
  - `sending_queue`：默认内存队列、容量 1000（可按 requests / items / bytes 计量）；**队列满时默认直接拒绝新数据（丢弃）**，`block_on_overflow` 可改为阻塞等待。
  - 配 `storage`（file_storage 扩展）即为持久化队列，重启后恢复；文档明说"磁盘满或 I/O 失败时数据仍可能丢失"。
  - [file_storage](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/extension/storage/filestorage/README.md)：Beta，底层是 bbolt，可选每次写入 fsync，队列排空后需要 compaction 才回收空间。
- **OTLP 规范**（[链接](https://opentelemetry.io/docs/specs/otlp/)）：确认丢失时客户端无法区分是否送达，只能重发，**规范明确接受重复**以换取送达保证；服务端用 429/503 + `Retry-After` 限流；`partial_success` 时客户端**不得重试**。
- **Sentry（Apple SDK）**（[options](https://docs.sentry.io/platforms/apple/configuration/options/)）：本地缓存最多 `maxCacheItems` = 30 个 envelope，**超出时删除最旧的**。
- **ActivityWatch aw-sync**：每设备只写自己的文件 → 无冲突；**不同步删除**；对已有事件的修改只在 7 天窗口内被拾取。
- **Immich**：校验和判重（见 1.4）；iOS 后台上传何时运行由系统决定。
- Vector / Fluent Bit 的磁盘缓冲、Segment SDK 的事件队列 [记忆，本次未打开文档]：都是"有上限的本地缓冲 + 批量 flush + 满时丢弃或阻塞可配置"。出处：[Vector buffering model](https://vector.dev/docs/about/under-the-hood/architecture/buffering-model/)、[Fluent Bit buffering](https://docs.fluentbit.io/manual/administration/buffering-and-storage)。

### 4.4 推荐设计（[判断]）

**Client 侧**
- outbox 用本地 SQLite（WAL）：桌面端本来就有；移动端各平台都有 SQLite。表里一行一个批次：`batch_id`（UUIDv7，幂等键）、`device_seq`（每设备单调递增，不复用）、设备墙钟时间、单调时钟读数、序列化后的 protobuf、引用的 blob 哈希列表、状态。
- 上传循环：按 `device_seq` 顺序 → 先确保该批次引用的 blob 已上传（`PUT /v1/blobs/{sha256}`，Host 已有则直接成功）→ 再 `SubmitBatch`（Unary）→ 收到确认后删除本地行与不再被引用的 blob 文件。先 blob 后批次，保证 Host 上不会出现"引用了不存在的图像"的批次。
- 重试：指数退避 + 抖动；区分可重试（网络错误、408/429/502/503/504、`Retry-After`）与不可重试（4xx 校验失败 → 移入死信区并上报，不要无限重试堵住队列）。这套分类直接抄 OTLP。
- **不要像 OTel 默认那样 300 秒后放弃**：这里离线几小时到几天是正常状态，应当"永不因时间放弃，只因容量/保留期放弃"。
- 容量上限：按字节数 + 最长保留时间双重限制。满时的丢弃策略需要产品决策，我的建议顺序是：**先丢图像（保留文本）→ 再丢最旧的整批**，并且把"丢了多少、哪个时间段"作为一条记录上报给 Host，让时间线上能显示"此处有缺口"而不是静默丢失。这一点是判断，取舍应由你定。

**Host 侧**
- 每设备记录 `high_water_seq`（已连续收到的最大序号）。`SubmitBatch` 在一个 SQLite 事务里做：按 `batch_id` 去重 → 写入 → 推进高水位。响应里返回当前高水位，Client 据此清理。
- 提供 `GetSyncState(device)` 返回高水位 → Client 重装/恢复后能知道从哪继续；也便于在 UI 上显示"每台设备同步到什么时候"。
- 去重键以 `batch_id` 为准；`device_seq` 用来发现缺口与排序。不建议强制"必须按序到达"——允许乱序到达并记录缺口，否则一个坏批次会卡死整台设备。
- 入口处的脱敏问题：**脱敏应在 Client 侧（上传前）完成还是 Host 侧完成，是架构决策而不是协议问题**。若在 Host 侧，则未脱敏数据会经过网络并在 Client outbox 里落盘，与现有"未脱敏数据到 Bridge 为止、只在短期缓冲保留"的原则有张力。这里只提示冲突，不替你决定。

**Host → Client 的配置下发**
- 量小、Host 为唯一真相：用"整份配置 + 版本号"，Client 在每次 `SubmitBatch` 响应或心跳里看到版本号变了就重新拉。不需要任何同步引擎。

### 4.5 是否需要 CRDT / 通用同步引擎

| 方案 | 现状（见 §0.1） | 适用前提 | 对本场景 |
|---|---|---|---|
| Automerge / Yjs | 都活跃 | 多方并发编辑同一份文档 | 过度：感知数据不可变，没有并发编辑 |
| cr-sqlite | **最近发版 2024-01，停滞** | SQLite 多主合并 | 过度，且不应依赖 |
| ElectricSQL | 现在是 **Postgres 的只读路径同步引擎**；2024 年重写时去掉了原先的 SQLite 双向同步与 CRDT [二手来源] | 后端是 Postgres | 不适用：Host 是 SQLite；而且只管读路径 |
| PowerSync | 活跃；[后端支持 Postgres/MongoDB/MySQL/SQL Server 等](https://docs.powersync.com/intro/powersync-overview)，客户端 SQLite，SDK 覆盖 Swift/Kotlin/Dart/JS/.NET/Rust(Beta) | 后端是上述数据库之一，且要离线可读写的本地副本 | 不适用：没有 SQLite 作为后端源；还要多跑一个同步服务 |
| Litestream | 活跃 | 单写者 SQLite 的流式**备份** | 不是同步方案，但**很适合做 Host 数据库的备份** |
| LiteFS | 低活跃 | 多节点只读副本 | 不需要 |
| rqlite | 活跃 | 基于 Raft 的多节点高可用 SQLite | 不需要：只有一个 Host |

**结论 [判断]：现在不需要 CRDT 或通用同步引擎。** 理由：数据追加且不可变、Host 是唯一真相、Client 只查询。引入同步引擎会带来第二套数据模型与一个额外服务，并且把"访问权限由后端执行"变得更难（数据副本到了设备上）。

**什么时候才需要：**
1. Client 要**离线编辑**记忆（修正、删除），并且希望联网后合并 → 即便如此，单用户场景先考虑"操作日志 + 最后写入者胜（按 Host 接收顺序）+ 冲突时提示"，仍不必上 CRDT。
2. Client 要**离线浏览**大量历史 → 这是"只读缓存"问题：按 Host 的变更序号做增量拉取即可（§6 的游标），也不需要 CRDT。
3. 出现多个 Host 或 Host 间多主 → 才真正进入同步引擎的范畴。

### 4.6 时钟

[判断，基于通行做法]
- 每个批次/事件同时记录：**设备墙钟时间（UTC）**、**设备当时的 UTC 偏移或 IANA 时区**（用于"这是用户当地的几点"）、**Host 接收时间**、**设备序号**（设备内的权威顺序）。
- 偏移估计：每次请求时 Client 带上自己的当前时间，Host 记录 `host_now - client_now`（忽略网络延迟，精度到几百毫秒足够）。离线期间产生的批次，用"上传那一刻估计的偏移"回推修正——前提是 Client 同时记录了单调时钟读数，这样才能发现离线期间墙钟被改过。保留原始设备时间，不要覆盖；修正后的时间另存。
- 设备内顺序用序号，跨设备顺序用修正后的时间。人不会在毫秒级上同时操作两台设备，跨设备的时间线对齐到秒级已经够用。
- **HLC 不需要**。HLC 解决的是"多个节点并发写同一份数据时，需要一个与因果一致的全序"。这里没有并发写同一条记录的情况。只有走到 4.5 的"离线编辑记忆"时才值得考虑，而即便那时，单用户下"Host 接收顺序"通常也够了。
- UUIDv7 里的时间戳来自设备墙钟，**不能当作可信的排序依据**，只当作唯一 ID。

### 4.7 风险

- iOS/Android 后台执行时间受系统调度，补传可能延迟数小时（Immich 官方文档与用户反馈都印证了这一点）；手表更甚。outbox 的容量规划要按"最坏几天不上传"来算。
- outbox 中是敏感数据的明文副本（即使已脱敏）→ 依赖系统级存储加密，并且要有上限与用户可见的"清空待上传数据"入口。
- at-least-once + 去重依赖 `batch_id` 永久（或足够久）保留在 Host；去重表需要保留策略（例如与高水位结合：低于高水位的序号直接判重，无需查表）。
- 死信批次如果处理不当会造成静默丢数据；必须可见。
- bbolt / SQLite 在队列排空后不会自动缩小文件（OTel 文档专门为此做了 compaction）；Client outbox 需要定期 `VACUUM` 或用 `auto_vacuum`。

---

## 5. 协议版本管理与向后兼容

### 5.1 机制

| 机制 | 内容 | 来源 |
|---|---|---|
| protobuf 演进规则 | 只加字段不改号；删除字段要 `reserved` 编号与名称；不改字段类型（少数兼容类型除外）；未知字段在二进制编码下会被保留，JSON 下接收方必须忽略未知字段；枚举要有 `UNSPECIFIED = 0`，接收方必须能处理未知枚举值 | [Protobuf: Updating a message type](https://protobuf.dev/programming-guides/proto3/#updating)、[Proto best practices](https://protobuf.dev/best-practices/dos-donts/) [记忆] |
| `buf breaking` | 四档规则，从严到宽：**FILE（默认）**、PACKAGE、**WIRE_JSON（官方称"推荐的最低要求"）**、WIRE | [Buf breaking rules](https://buf.build/docs/breaking/rules/) [查证] |
| 包名版本化 | `amai.v1` 这样的包名；破坏性变更开 `v2` 包并与 `v1` 并存一段时间 | [Buf style guide](https://buf.build/docs/best-practices/style-guide/) [记忆] |
| 能力协商 | 握手时双方交换版本与能力 | 见下 |

### 5.2 参考项目的做法

- **Tailscale** [查证]：`CapabilityVersion` 是"客户端的简单版本号：一个单调递增的整数"，而不是 semver；客户端每获得一项新能力或改变与 control/peer 的交互行为就 +1，并在源码注释里逐条记录（当前为 153，2026-12-02）。服务端根据这个整数决定给该客户端发什么。→ [tailcfg.go](https://github.com/tailscale/tailscale/blob/main/tailcfg/tailcfg.go)。
- **OTLP** [查证]：**没有显式协议版本号**；定义必选与可选能力，新的可选能力在连接建立后发现；protobuf 变更必须向后兼容；未稳定的信号放在 `v1development` 包里并用专门的 header 声明开发版本。
- **Syncthing** [查证]：认证前的 Hello 带客户端名与 semver 版本；BEP 文档没有正式的版本协商机制，靠 proto3 的"字段全部可选 + 保留编号 + 弃用枚举值"演进；不支持某项行为时"应当关闭连接"。
- **Kubernetes** [查证]：kubelet 不得比 apiserver 新，最多可旧 3 个小版本；kubectl 允许 ±1；升级顺序固定为**先 apiserver，后节点组件**。→ [Version skew policy](https://kubernetes.io/releases/version-skew-policy/)。
- **Home Assistant** [查证]：App 注册时上报 `app_version`、`os_version`、`supports_encryption` 等，由服务端按能力决定行为。

### 5.3 推荐（[判断]）

1. **契约**：protobuf 包名 `…v1`；CI 里跑 `buf lint` + `buf breaking`。因为 Connect 的 JSON 编码会被用到（调试、浏览器），规则档位至少用 **WIRE_JSON**；如果生成代码是公开 SDK，再考虑 FILE。
2. **握手**：每个 Client 启动/重连时调一次 `Hello`（Unary）：
   - Client 发：`protocol_version`（单调整数，Tailscale 式）、客户端名与应用版本、平台、能力列表。
   - Host 回：Host 版本、`protocol_version`、`min_supported_client_protocol`、Host 能力列表、服务器时间（顺带做 §4.6 的偏移估计）、配置版本号。
   - 低于最低版本 → 返回明确的错误码（如 `FAILED_PRECONDITION` + 结构化详情"需要升级"），Client 显示升级提示；**但此时 Client 应继续本地采集与缓冲**，升级后补传。
3. **单调整数 + 能力列表各管一件事**：整数管"行为随时间的变化"（便宜、好比较）；能力列表管"与平台相关的可选功能"（这台设备有没有音频、能不能做 OCR），这类不是新旧问题。
4. **兼容矩阵策略**（借 Kubernetes 的形状）：**Host 先升级；Host 必须兼容比自己旧的 Client，至少 N 个版本/若干个月；Client 不保证能连比自己旧的 Host**（遇到则提示升级 Host）。理由：Host 只有一个、由用户直接掌控；而手机/手表 App 的更新受应用商店审核与用户更新习惯影响，必然滞后。
5. **outbox 里的旧数据**：Client 升级后，outbox 里可能还躺着旧 schema 编码的批次。protobuf 向后兼容保证了 Host 仍能解析；这也是"上报消息只增不改"的硬性理由之一。批次里带上生成它的 `protocol_version` 便于排障。
6. **与现有 schema 迁移的关系**：协议版本与 Host 的数据库 schema 版本应当解耦——协议消息不直接映射数据库表。

### 5.4 风险

- 版本整数与能力列表如果没有纪律（每次行为变化都要 +1 并记录），很快失去意义。Tailscale 的做法是把变更历史写在常量旁边的注释里。
- 强制升级提示对"手表独立 App"这类更新最慢的端最容易触发，最低支持版本要保守。
- 手写（非生成）客户端最容易违反"忽略未知字段/未知枚举"的规则。

---

## 6. 变更订阅与实时更新

### 6.1 对比

| 方式 | 方向 | 代理/HTTP 版本 | 浏览器 | 移动端 | watchOS | 备注 |
|---|---|---|---|---|---|---|
| **服务端流 RPC**（Connect） | 服务端→客户端 | HTTP/1.1 即可（Connect 协议） | 可（fetch 流） | 可（URLSession / OkHttp） | 理论上是普通 HTTPS 长响应；**未查证在真机上的表现** | 与其余 RPC 同一份 schema、同一套生成代码 |
| **SSE** | 服务端→客户端 | HTTP/1.1 即可 | 原生 `EventSource`（自带重连与 `Last-Event-ID`） | 需第三方库或手写解析 | 同上 | LLM API 的事实标准之一；无类型契约 |
| **NDJSON 流** | 服务端→客户端 | 同上 | fetch 流 | 手写解析 | 同上 | Ollama 的做法 |
| **WebSocket** | 双向 | 需要 Upgrade；部分代理要额外配置 | 原生 | 可 | **通常不可用**（1.3） | Home Assistant 的主通道 |
| **长轮询** | 伪推送 | 任何环境 | 可 | 可 | 可 | 最稳妥的兜底；延迟与开销略高 |

[记忆]：SSE/`EventSource` 的规范行为、Home Assistant WebSocket API 的细节（认证阶段、`subscribe_events`、消息 id）——HA 文档本次因重定向未读到正文，出处：[HA WebSocket API](https://contributors.home-assistant.io/core/internals/websocket-api/)。

### 6.2 移动端后台限制

[记忆 + 部分查证] iOS/Android 都不允许普通应用在后台长期保持连接；应用被挂起后流就断了。Immich 文档与 TN3135 的论坛讨论都印证了"后台网络由系统调度、不可依赖"。真正的后台实时推送只能靠 APNs/FCM——**那会让数据（至少是元数据）经过 Apple/Google 的服务器，并且通常需要一个公网可达的推送发送方**，与本地优先的定位有张力。

[判断] 所以订阅流只应被当作**前台体验优化**，协议的正确性必须建立在"可随时从游标恢复"之上。

### 6.3 推荐（[判断]）

1. **Host 维护一个全局单调的变更序号**（每次对活动记录/记忆/设备状态的修改 +1，可以就是一张变更日志表）。
2. **`ListChanges(since_cursor)`（Unary）是权威接口**：任何 Client 任何时候都能用它补齐。手表与后台刷新只用这一个。
3. **`WatchChanges(since_cursor)`（服务端流）是加速通道**：前台时打开；流里只推"变更通知 + 新游标"（或小的变更体），断开后用最后的游标重连，中间错过的由 `ListChanges` 补。定期发心跳消息，避免中间代理因空闲断开。
4. **LLM 流式回答**：服务端流 RPC，消息里是增量文本 + 最终的完成消息（含用量、引用的证据 id）。客户端取消流 = 取消 Host 上的生成（connect-go 会把取消传到 handler 的 context）——这满足"异步任务必须考虑取消"的要求。如果希望"断线后能接着看同一个回答"，则生成应当与流解耦：Host 把生成结果落库，流只是订阅它；这会多一些复杂度，是否需要取决于产品。
5. 不单独引入 WebSocket 或 SSE：服务端流 RPC 已覆盖，且共享契约与认证。唯一值得保留 SSE/NDJSON 的理由是"想让没有生成代码的脚本也能订阅"——而 Connect 的服务端流本身就可以用 JSON 编码，脚本解析其简单的分帧即可。

### 6.4 风险

- 长时间挂起的 HTTP 响应会被某些反向代理/隧道缓冲或超时（Nginx 默认缓冲、Cloudflare 的空闲超时等 [记忆]）→ 需要心跳与文档说明。
- 变更日志表需要保留策略；Client 的游标如果早于保留窗口，要有"游标过期 → 全量重新加载"的明确错误码。
- watchOS 上服务端流的实际可用性未查证；按"不可用"来设计（只用 Unary）最安全。

---

## 7. 汇总

### 7.1 推荐的整体形状（[判断]）

- **契约**：protobuf（`v1` 包）+ buf lint/breaking（WIRE_JSON 档）。
- **传输**：connect-go（同一 handler 提供 Connect / gRPC / gRPC-Web）+ 两三个普通 HTTP 端点（blob PUT/GET）。上报只用 Unary；订阅与 LLM 输出用服务端流。
- **同机**：UDS / named pipe；loopback TCP 备选且带令牌。
- **身份**：二维码带外传递 Host 指纹 + 一次性配对令牌 → 每设备长期密钥 → TLS 双向指纹固定；Host 设备表负责授权与吊销；不建 CA。
- **拓扑**：有序地址列表 + mDNS 仅作地址提示 + 文档推荐 Tailscale/WireGuard 做远程；不自建中继。
- **同步**：Client SQLite outbox + UUIDv7 幂等键 + 每设备序号与 Host 高水位 + 内容寻址 blob；at-least-once + Host 去重；有上限、有明确丢弃策略并记录缺口；不用 CRDT/同步引擎、不用 HLC、不用 tus。
- **版本**：`Hello` 握手（单调协议版本整数 + 能力列表 + 最低支持版本）；Host 先升级并向后兼容旧 Client。
- **实时**：变更序号 + `ListChanges`（权威）+ `WatchChanges`（前台加速）。

没有引入任何额外的服务进程、消息中间件或数据库。

### 7.2 未能查证或不确定的事项（落地前应验证）

1. connect-swift 在 URLSession 上的客户端流/双向流限制——文档未说明。（设计上已规避。）
2. TN3135、后台 URLSession、ATS 的官方页面正文均未能抓取；相关结论来自论坛引用与既有知识。**自签证书指纹固定在 iOS 后台会话与 watchOS 上是否可行，是全方案中最需要先做原型验证的一点。**
3. Apple 的 Bonjour + TLS-PSK 示例、Matter PASE、magic-wormhole、Tailscale control 协议细节、Windows 上的 LocalAPI named pipe——均为记忆，未重新查证。
4. KDE Connect 的配对细节来自第三方实现文档，不是官方规范。
5. Electric 被收购/云服务关闭的说法只有单一二手来源；Electric 与 Screenpipe 的 release 信息未取到。
6. Atuin record store（sync v2）的内部设计（每 host 每 tag 的追加日志）来自记忆；官方用户文档只描述了端到端加密与自托管。
7. Obsidian LiveSync（CouchDB 复制）、Jellyfin 的 API 形态、Vector/Fluent Bit/Segment 的缓冲细节本次未打开文档。
8. Home Assistant 的远程访问服务在页面上称为 "Home Assistant Link"，与我记忆中的名称不同；以页面为准，但未进一步核实是否为更名。
9. Apple 文档称 URLSession 自 iOS 17 支持的可恢复上传所对应的草案版本，与当前 IETF 草案（-15）是否互通，未查证。（本方案不依赖它。）
10. Go mDNS 库在多网卡/VPN 环境下的实际可靠性没有可引用的测量数据。

### 7.3 需要你做决定的点（不应由调研代为确定）

- 脱敏发生在 Client 还是 Host（影响未脱敏数据是否经过网络与落在 outbox）。
- outbox 满时的丢弃策略与容量上限。
- 设备密钥算法：Ed25519（简单、与 Syncthing 一致）还是 P-256（可存入 Secure Enclave / Android 硬件密钥库）。
- 是否允许 Client 离线编辑记忆（决定 §4.5 的结论是否仍成立）。
- 是否接受浏览器形态的 Client（它无法做指纹固定，会改变 §2 的认证设计）。
