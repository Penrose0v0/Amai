# E20 · 本地 MLX 推理作为独立服务的验证（V7）

日期：2026-12-15。对应 `docs/decisions/0019-host-client-architecture.md`、`docs/host-client-architecture.md` §6.8 与 §0.4 的 B4（验证项 V7）。

问题：Host 用 Go 重写后不能内嵌 MLX，本地模型推理要放进独立的服务进程。把现有的 MLX 运行时放到服务边界之后，前缀缓存、工具调用、流式输出、排队与取消这些行为还和进程内一样吗？

结论：**在本次测到的范围内一样**。同一组合成请求分别走进程内的 `MLXChatModel` 与"服务 + `RemoteChatModel`"，五次运行（两个模型）里每一轮的 token 数、缓存命中数、输出文字、工具调用全部逐字相同；排队顺序、取消后闸门空出的时间相同；服务边界的开销小于两次运行之间的计时波动。没有测到的事项见"没有验证的事项"，不能从这次结果推出。

## 环境

| 项 | 值 |
|---|---|
| 机器 | Mac17,9，Apple M5 Pro，48 GB，macOS 27.2.1 |
| 工具链 | Swift 6.4.2，`swift build --build-system native -c release` |
| 运行时 | mlx-swift-lm 3.32.3（`Package.swift` 里锁定的版本），`mlx.metallib` 取自当天的应用构建 |
| 模型 | `mlx-community/gemma-4-e2b-it-4bit`（目录里本机已下载的最小模型，3 次）；`mlx-community/gemma-4-e4b-it-4bit`（默认模型，2 次）；向量 `mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ` |
| 负载 | 全部是合成的提示内容；没有读取任何用户数据目录 |
| GPU 占用 | 五次运行合计约 4.5 分钟，另有一次试跑约 1 分钟 |

测量期间日常使用的 Amai 实例在运行，同一台机器上还有别的构建任务，计时有波动（见"开销"一节）。两种方式先后运行，不同时加载两份权重；`run2` 调换了先后顺序。

## 做了什么

新增的 target（都没有接进 App 的装配）：

| target | 内容 |
|---|---|
| `AmaiInferenceWire` | 线上格式的 DTO（`ChatRequest` / `ChatEvent` 的 JSON 表示）与最小的 HTTP/1.1 封装。只依赖 `AmaiCore` |
| `AmaiInferenceService` | 服务端：Network.framework 手写的 HTTP 入口、鉴权、NDJSON 流式输出、断开即取消。模型运行时原样使用 `AmaiInference` |
| `AmaiInferenceServer`（产品 `amai-inference`） | 服务进程的入口 |
| `AmaiInferenceClient` | `InferenceServiceClient` 与 `RemoteChatModel`（实现 `ChatModel`）。只依赖 `AmaiCore` 与线上格式，不依赖 MLX |
| `AmaiInferenceVerify`（产品 `amai-inference-verify`） | 本实验的验证程序 |

对现有代码唯一的改动：`InferenceGate` 增加只读属性 `isBusy`（健康检查与本实验用它观察闸门），不参与调度。`AmaiCore` 的类型没有改。

服务端对话走的就是 `MLXChatModel(modelTag:priority:).stream(request)`，即 `LocalModelHost.chat`：前缀缓存、Gemma 工具调用的修复、思考块过滤、按需加载、空闲卸载、内存压力卸载、`InferenceGate` 的排队都是原来那套代码，服务层不持有任何模型状态。

### 接口

一个连接一个请求；所有接口都要 `Authorization: Bearer <令牌>`（令牌从只对所有者可读的文件或环境变量给出，不接受命令行参数）。

| 接口 | 对应 |
|---|---|
| `POST /v1/chat` | `ChatModel.stream`。请求体 `{model, priority, request}`；响应是分块传输的 NDJSON，每行一个事件：`text`、`toolCall`、`providerState`、`finished`（含 `inputTokens` / `outputTokens` / `cachedInputTokens`）、`error` |
| `POST /v1/prepare` | `ChatModel.prepare`（预填充），完成后返回 |
| `POST /v1/reset` | `ChatModel.resetConversation`：丢掉这个模型的全部对话缓存 |
| `POST /v1/embed` | `MLXTextEmbedder.embed`：`{model?, texts, kind: query\|passage}` |
| `POST /v1/residency` | `LocalModelHost.setIdleUnload` 与 `warmUp`（助手把对话模型设为常驻的那条路径） |
| `GET /v1/models` | 目录、是否已下载、是否已加载 |
| `GET /v1/health` | 状态、闸门是否被占用、进行中的请求数 |

- **取消**：客户端断开连接。服务端在流式输出期间一直监视连接，断开时取消消费生成流的任务——这正是 `ChatModel` 约定的取消方式。
- **优先级**：`priority` 为 `interactive`（缺省）或 `background`，原样交给 `InferenceGate`。
- **缓存与会话**：现有实现里 KV cache 属于**模型**（`LocalModelHost`，一个模型标签一个），不属于会话：每个模型只有一组前缀缓存（`committed` / `speculative` / `anchor`），靠"新提示词与缓存里的 token 的最长公共前缀"决定复用多少，没有任何键。所以接口上**没有会话键**——加一个不起作用的字段只会让调用方以为不同会话的缓存互不影响。`GET /v1/models` 里的 `cacheScope` 恒为 `model`。调用方要命中缓存，要做的与进程内相同：同一段对话的 system 逐字节不变、消息只追加。
- **监听**：同机 Unix socket（创建时即 0600；路径超过 103 字节、路径上已有非 socket 的文件、已有进程在监听时拒绝启动）与/或 TCP。TCP 没有传输加密，监听回环以外的地址必须显式加 `--allow-remote-plaintext`。
- 启动时检查可执行文件旁边有没有 `mlx.metallib`，没有就拒绝启动。
- 日志只有元数据（模型、优先级、消息数、token 数、耗时），没有请求或响应的内容。

## 方法

`amai-inference-verify` 的场景只面向 `ChatModel` 契约编写，两种方式跑的是同一份代码，差别只在拿到的是 `MLXChatModel` 还是 `RemoteChatModel`。温度一律为 0。`run.sh` 先后运行两种方式并各写一份 JSON，`compare.py` 逐项对照，`summary.py` 跨运行汇总。

```sh
swift build --build-system native -c release --product amai-inference
swift build --build-system native -c release --product amai-inference-verify
cp <mlx.metallib> .build/arm64-apple-macosx/release/
eval/experiments/E20-mlx-inference-service/run.sh mlx-community/gemma-4-e4b-it-4bit e4b-run1
python3 eval/experiments/E20-mlx-inference-service/compare.py results/e4b-run1-inprocess.json results/e4b-run1-remote.json results/e4b-run1-remote-tcp.json
```

带工具的多轮调用里，运行时给工具调用补的标识是随机的；验证程序在把这一轮送回历史之前换成确定的值，这样两种方式下的历史逐字相同。

不需要权重的部分（线上格式往返、分块解码、鉴权、错误的对应、断开即取消、启动检查）在 `Tests/AmaiInferenceServiceTests`，用假的运行时，11 个测试。

## 结果

### 汇总（五次运行）

| 运行 | 先跑 | token 轨迹（plain / tools / prepare / image） | 文字与工具调用 | 开始顺序（内 / 服） | 取消后闸门空出 ms（内 / 服） | 开销项总耗时中位数 ms（内 / 服 / TCP） | 流式跨度 ms（内 / 服 / TCP） |
|---|---|---|---|---|---|---|---|
| e2b-run1 | 进程内 | 四项都一致 | 一致 | ABC / ABC | 10.9 / 11.7 | 248 / 263 / 279 | 1510 / 1458 / 1508 |
| e2b-run2 | 服务 | 四项都一致 | 一致 | ABC / ABC | 11.0 / 10.3 | 275 / 246 / 246 | 1659 / 1605 / 1524 |
| e2b-run3 | 进程内 | 四项都一致 | 一致 | ABC / ABC | 11.4 / 11.6 | 296 / 275 / 251 | 1790 / 1533 / 1593 |
| e4b-run1 | 进程内 | 四项都一致 | 一致 | ABC / ABC | 21.7 / 21.4 | 1001 / 925 / 969 | 2998 / 2819 / 2799 |
| e4b-run2 | 服务 | 四项都一致 | 一致 | ABC / ABC | 20.1 / 16.1 | 984 / 913 / 855 | 3014 / 2697 / 2593 |

"一致"指两种方式下每一轮的 `inputTokens`、`cachedInputTokens`、`outputTokens` 相同，输出的文字与工具调用（名称与参数的 JSON）逐字相同。温度为 0 时没有观察到非确定性。

下面各项的明细取自 `e4b-run1`（默认模型）；每次运行的完整对照在 `results/<运行>-compare.md`。

### 前缀缓存

纯文字的五轮对话（system 约 1800 token）：

| 轮 | input（内/服） | cached（内/服） | output（内/服） | 首个事件 ms（内/服） | 总耗时 ms（内/服） |
|---|---|---|---|---|---|
| 1 | 1838 / 1838 | 0 / 0 | 9 / 9 | 823 / 668 | 959 / 818 |
| 2 | 1862 / 1862 | 1848 / 1848 | 12 / 12 | 208 / 103 | 401 / 293 |
| 3 | 1890 / 1890 | 1875 / 1875 | 10 / 10 | 175 / 112 | 334 / 260 |
| 4 | 1917 / 1917 | 1901 / 1901 | 5 / 5 | 103 / 107 | 184 / 195 |
| 5 | 1939 / 1939 | 1923 / 1923 | 5 / 5 | 104 / 100 | 185 / 175 |

带工具的多轮调用（记忆生成的负载形态：system 与三个工具定义约 2800 token，后台优先级）：

| 轮 | input（内/服） | cached（内/服） | output（内/服） | 首个事件 ms（内/服） | 总耗时 ms（内/服） |
|---|---|---|---|---|---|
| 1 | 2845 / 2845 | 0 / 0 | 17 / 17 | 1292 / 1261 | 1316 / 1282 |
| 2 | 2914 / 2914 | 2863 / 2863 | 17 / 17 | 414 / 377 | 437 / 399 |
| 3 | 2994 / 2994 | 2932 / 2932 | 81 / 81 | 1444 / 1367 | 1465 / 1389 |
| 4 | 3099 / 3099 | 3076 / 3076 | 1 / 1 | 147 / 128 | 167 / 147 |
| 第 4 轮从头算（先 reset） | 3099 / 3099 | 0 / 0 | 1 / 1 | 1365 / 1205 | 1388 / 1224 |

两种方式下从头算的回答都与带缓存的第 4 轮相同。

`prepare`（约 1500 token 的"屏幕上下文"先预填充，再提交问题）与会话路径：

| 请求 | input（内/服） | cached（内/服） | 首个事件 ms（内/服） |
|---|---|---|---|
| 不预填充 | 1541 / 1541 | 0 / 0 | 618 / 629 |
| `prepare` 调用本身 | — | — | 591 / 572（总耗时） |
| 预填充之后提交 | 1541 / 1541 | 1513 / 1513 | 124 / 115 |
| 带一张图片的一轮（448×448 的合成 JPEG） | 292 / 292 | 0 / 0 | 471 / 417 |
| 一次性请求（`ephemeral`） | 20 / 20 | 0 / 0 | 63 / 59 |
| 图片之后不带图的追问 | 52 / 52 | 0 / 0 | 117 / 105 |

结论：服务方式下缓存命中的轨迹与进程内**一致**。

### 工具调用

两种方式解析出的调用相同（E4B）：

- 第 1 轮：`search_records` `{"keywords":["Kyoto trip budget"]}`
- 第 2 轮：`get_record` `{"id":"r-41"}`
- 第 3 轮：`write_activity` `{"evidence":["r-41"],"summary":"The test user set the total budget …","title":"Kyoto Trip Budget Finalized"}`
- 第 4 轮：文字 `DONE`

`keywords` 与 `evidence` 是字符串数组，结果里是正常的 JSON 数组、没有残留的 `<|"|>` 定界符。上游解析器对数组里的字符串处理不了（`Tests/AmaiInferenceTests/GemmaUpstreamTests.swift` 把这一点钉住），所以这说明 Gemma 的修复在服务进程里**生效**。但从外面分不出走的是 `GemmaToolArguments.repairing` 还是"上游按 schema 退回、`GemmaToolCallText` 照原文重读"——两条路径各自是否被触发**没有分别验证**。

### 流式输出

| 方式 | 增量个数 | 首个增量 ms | 最后一个增量 ms | 跨度 ms | 相邻增量间隔的中位数 ms | 最大间隔 ms |
|---|---|---|---|---|---|---|
| 进程内 | 200 | 124 | 3122 | 2998 | 14.6 | 34.8 |
| 服务（Unix socket） | 200 | 120 | 2939 | 2819 | 14.0 | 22.2 |
| 服务（回环 TCP） | 200 | 137 | 2936 | 2799 | 13.9 | — |

服务方式下增量是逐个到达的：200 个增量分布在约 2.8 秒里，跨度的前一成时间内到达 20 个，与进程内的节奏相同。**一致**。

### 并发控制

A：后台的长生成（300 token），先到；C：后台的短请求，约 0.4 秒后到；B：交互式的短请求，约 0.8 秒后到。三个请求各用一个连接。

| 请求 | 方式 | 发出 ms | 首个事件 ms | 结束 ms |
|---|---|---|---|---|
| A 后台，长 | 进程内 / 服务 | 0 / 0 | 112 / 107 | 4648 / 4360 |
| C 后台，短 | 进程内 / 服务 | 418 / 420 | 5095 / 4527 | 5114 / 4546 |
| B 交互式，短 | 进程内 / 服务 | 801 / 848 | 5007 / 4439 | 5026 / 4457 |

两种方式、五次运行里开始顺序都是 A → B → C：A 不被抢占，A 结束后晚到的交互式请求 B 先于早到的后台请求 C，同一时刻只有一个生成。与 `InferenceGate` 的语义**一致**。

### 取消

生成到第 20 个增量时取消消费它的任务（服务方式下即客户端断开连接），然后每 1 毫秒查一次闸门：

| 项 | 进程内 | 服务 |
|---|---|---|
| 取消到闸门空出（E2B，三次） | 10.9 / 11.0 / 11.4 ms | 11.7 / 10.3 / 11.6 ms |
| 取消到闸门空出（E4B，两次） | 21.7 / 20.1 ms | 21.4 / 16.1 ms |
| 闸门空出后立即发的新请求：首个事件（E4B run1） | 74 ms | 79 ms |
| 新请求是否完成 | 是 | 是 |

服务端日志里"发现客户端断开"与"这次对话的任务结束"在同一毫秒（`results/*-server.log` 的 `client disconnected, cancelling` 与 `cancelled after`）；闸门在其后一个 token 的时间内空出，与进程内相同。

在闸门前排队的请求被取消（一个长生成占着闸门，第二个请求排队 0.3 秒后被取消）：两种方式下排队的请求都没有输出任何增量；占着闸门的生成照常完成（250 token）；它结束后闸门立即空出（进程内 0.0 ms，服务 0.5–0.9 ms，即一次健康检查的往返），说明排队的请求没有运行。**一致**。

### 服务边界的开销

同一个请求（584 token 输入，每次先清缓存）重复 6 次，去掉第一次后的中位数见汇总表：服务方式有时比进程内快、有时慢（E2B：248/263、275/246、296/275 ms；E4B：1001/925、984/913 ms），差别的方向不固定，量级（约 ±30–80 ms）与同一种方式两次运行之间的差别相当。**这次测量分辨不出服务边界对一次生成的开销**；可以确定的只是它小于这个波动。

不经过模型的协议往返（`GET /v1/health`，每次新建连接，各 200 次）：Unix socket p50 0.20–0.53 ms、p95 0.35–0.68 ms；回环 TCP p50 0.33–0.70 ms、p95 0.50–1.23 ms。带工具的一轮请求体约 15 KB。

### 向量、加载与卸载

- 向量：4 段合成文字 × 1024 维，`query` 与 `passage` 两种，两种方式的结果逐元素**完全相同**（最大差 0）。热的一次调用 16–43 ms（进程内）与 17–26 ms（服务）。
- 加载与空闲卸载：经 `/v1/residency` 把空闲卸载时间设为 4 秒并预热 → `GET /v1/models` 报告 `loaded: true`；空闲 6 秒后报告 `loaded: false`（五次运行都如此）。走的是 `LocalModelHost` 原有的空闲卸载逻辑。
- Unix socket 的权限：五次运行都是 `srw-------`。

## 没有验证的事项

- **内存压力卸载**：没有触发（模拟系统内存压力会影响正在使用的日常实例）。代码路径没有改，但在服务进程里没有实测。
- **默认 300 秒的空闲卸载**：只用 4 秒验证了同一条逻辑。
- **多个模型同时加载时的让位**（`LocalModelRuntime.makeRoom`，超过物理内存六成时卸载其他模型）：每次只用了一个对话模型。
- **Gemma 4 26B**：没有跑。它的对话模板在"轮到模型"的引导后加空的思考段，是 `anchor` 缓存存在的主要原因；服务用的是同一份代码，但缓存轨迹没有在这个模型上对照。
- **Gemma 修复的两条路径各自是否触发**、读不出来的调用（空的 `argumentsJSON`）在真实模型上的传递：后者只有线上格式往返的单元测试。
- **生成开始之前的取消**（还在处理提示词时断开）：运行时只在两个 token 之间检查取消，这一点与进程内相同，但没有单独计时。
- **大请求**：最大的请求体约 15 KB；几万 token 的提示词、多张大图（base64 进 JSON）的编码与传输开销没有测。
- **真实的调用方**：没有把 `RemoteChatModel` 接进记忆生成（`NativeLoopExecutor` + `GatedChatModel`）或助手，也没有跑 Benchmark。本实验只验证了 `ChatModel` 契约层面的行为。
- **Go 客户端**：线上格式只被 Swift 客户端使用过。
- **跨设备部署**：没有 TLS；回环以外的地址没有测；没有校验 Unix socket 对端的用户（E19 的 `LOCAL_PEERCRED`），只靠文件权限与令牌。
- **长时间运行**：每次运行约一分钟；几小时的稳定性、内存增长、服务进程崩溃后的重启与监管都没有测。
- **打包**：没有改 `scripts/bundle.sh`；`amai-inference` 与 `mlx.metallib` 如何随应用分发、签名没有做。
- 模型下载（`LocalModelDownloader`）没有做成接口。

## 这个服务形态下仍然存在的差别与风险

1. **"用户正在对话时后台整批推迟"看不到了。** App 现在用 `InferenceGate.shared.interactiveRecentlyActive()` 决定记忆生成与事后识别是否开始（`AppModel` 的 `heavyWorkAllowed`）。闸门搬进服务进程之后，Host 读不到这个状态；健康检查目前只给出 `gateBusy`。闸门的排队优先级仍然有效，但这层"软推迟"需要在接口上补出来，否则行为会变。
2. **缓存按模型持有，使用者变多之后更容易互相顶掉。** 这与进程内相同，不是服务带来的；但 1 Host + N Clients 之后，同一个模型上交替出现的对话（多个设备的助手、记忆生成）会比现在多，每次交替都要整段重算。是否按使用者分别保留缓存是算法与内存的取舍，本次没有动。
3. **错误类型不同。** `RemoteChatModel` 抛的是 `RemoteInferenceError`（情况与 `ModelProviderError` 一一对应，另加连接类的错误）。`Sources/Amai/Assistant/ChatViewModel.swift` 按 `ModelProviderError` 的情况给出提示文字，换用时要一起改；记忆生成只记错误的类型名，重试规则（`isTransientNetworkError`）对连接中断是否按预期重试没有验证。
4. **`sendsDataOffDevice` 的取值是一个需要确认的决定。** 现在 Unix socket 与回环地址为 false，其他地址为 true。跨设备部署到自己的另一台机器算不算"离开设备"，关系到出站闸门（`GatedChatModel`）的行为，不该由客户端的缺省值决定。
5. **多了一个要管的进程。** 服务崩溃或被系统回收时，进行中的生成表现为流中断（`incompleteStream`，记忆生成会按瞬时错误重试），缓存全部丢失；谁启动它、谁重启它、令牌与 socket 路径怎么交给 Host 都还没有设计。
6. **同一用户下的其他进程**只要读得到令牌文件就能调用服务并占用 GPU；令牌的生成、存放与轮换没有设计。
7. **传输上的简化**：一个连接一个请求（每次约 0.2–0.5 ms），没有连接复用；客户端半关闭写端会被当成断开；并发连接上限 64，超过的得到 503。
8. `MLXChatModel.prefixStats`、`lastRequestReusedCache` 这类只供测试读取的属性在服务方式下没有对应物；缓存命中只能从每轮的 `cachedInputTokens` 看。

## 文件

- `run.sh`、`compare.py`、`summary.py`：运行与对照。
- `results/<运行>-inprocess.json`、`-remote.json`、`-remote-tcp.json`：原始结果（含合成的提示对应的全部输出）。
- `results/<运行>-server.log`：服务端日志（元数据）。
- `results/<运行>-compare.md`：逐项对照。

一次更早的试跑（E2B）在调整"何时读取模型列表"之前完成，结果已被 `e2b-run1` 取代，没有保留；它的各项结论与这里相同。
