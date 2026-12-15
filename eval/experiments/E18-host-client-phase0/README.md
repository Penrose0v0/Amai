# E18 · Host–Client 重构阶段 0 的技术原型验证

日期：2026-12-15。对应 `docs/host-client-architecture.md` §6.10 的验证项。

这里的代码是一次性的原型，与正式代码隔离：`go/` 是独立的 Go 模块（不在 `Package.swift` 里），Swift 参考输出工具由 `build-swift.sh` 把 `Sources/AmaiCore` **复制**到临时目录后用 `swiftc` 直接编译。没有修改任何正式源码，没有打开任何正式数据。

环境：macOS 27.2（Apple M5 Pro），Go 1.27.5（本次用 Homebrew 安装），Swift 6.4.2，Claude Code CLI 2.1.346。

## 结果一览

| 项 | 问题 | 结果 | 证据 |
|---|---|---|---|
| V1 | `modernc.org/sqlite` 是否支持主数据库用到的 SQLite 特性 | **通过** | `go run ./v1sqlite`：SQLite 3.54.1；FTS5 `contentless_delete=1`、按 rowid 删除、短语与前缀匹配、`optimize`、BM25、`json_each`、窗口函数、递归 CTE、`WITHOUT ROWID`、部分索引、`INDEXED BY`、行值 `IN`、触发器、`VACUUM INTO`、`wal_checkpoint(TRUNCATE)`、`dbstat` 共 25 项全部成功 |
| V2 | Go 能否无损读写 GRDB 创建的数据库 | **通过，覆盖有限** | 见下 |
| V3 | 脱敏与 L4 规则能否不用环视表达并与 Swift 一致 | **通过** | 412,153 条输入零差异，见下 |
| V4 | 检索分词的 Go 实现与 Swift 是否一致 | **通过，有已知例外** | 1,414,129 条输入，见下 |
| V5 | 纯 Go 解码 ImageIO 产出的 HEIC | **通过** | 见下 |
| V6 | Claude Code CLI 经 HTTP 回调 Go 里的 MCP 工具 | **通过，并发未观察到** | 见下 |
| V7 | 现有 MLX 运行时包成独立服务后缓存与工具调用是否一致 | **未做** | 需要写一个链接 `AmaiInference` 的服务并做本机 GPU 推理，等待确认后进行 |
| V9 | `zalando/go-keyring` 在 macOS 上的读写 | **部分** | 终端进程里读写删除成功；LaunchAgent 下未验证 |

V8（移动平台的证书固定）与 V10（ChatGPT 订阅条款）不属于本阶段。

## V2：读写 GRDB 数据库

输入是 `amai-agent synth` 生成的三份合成数据库（`default`、`attribution --variant window`、`people`），在副本上操作。

- 打开：`journal_mode = wal`，`quick_check = ok`，外键检查 0 处违反，迁移台账读出 v1–v7。
- 存储形态：30 张表里有数据的每一列，实际存储类型都与声明一致。时间是 `REAL`（Unix 秒），标识是 `TEXT`，哈希是 `BLOB`，坐标是 `INTEGER`。
- **三种去重哈希在 Go 里全部复现**：`context.hash` 10/10，`block.hash` 175/175，`content.hash` 77/77。
- Go 写入一条新的采集与感知数据后，现有的 Swift 工具 `amai-store stats` 与 `amai-store get` 正常读出；悬空外键被拒绝；写入后 `quick_check = ok`。

没有覆盖的：合成库里没有图像（`blob`）、活动、人物、来源关联的行，这些表只验证了结构，没有验证 Swift 写入的数据。`block.hash` 的坐标是从存储值（万分之一）除以 10 反推的，原始值恰好落在舍入边界时可能反推不出，这批数据里没有出现。

## V3：脱敏与 L4 规则

Swift 参考实现：`SecretRedactor.redact` 与 `RuleCloudProhibitionDetector`（`rules-2`，不带应用上下文）。输入 412,153 条：数据集里的字符串 2,065 条、测试源码里的字符串字面量 10,088 条、按规则片段随机拼接 400,000 条（固定种子）。Swift 判定其中 74,479 条有替换、146,591 条为 L4。

| Go 实现 | 文本不一致 | 替换次数不一致 | L4 不一致 |
|---|---|---|---|
| A：回溯引擎 `dlclark/regexp2`，规则近乎逐字照搬 | 172 | 125 | 3,337 |
| B：标准库 `regexp`（RE2）加前后守卫 | **0** | **0** | **0** |

- 方式 A 的全部差异都出现在含 `İ`（U+0130）、`ſ`（U+017F）、`K`（U+212A）的输入里（60,510 条，是故意高比例注入的）。原因是不区分大小写时两种引擎的大小写折叠不同。去掉这三个字符后 A 也是零差异。
- 方式 B 把每条规则表达成"锚定的 RE2 主体 + 前一个字符不属于某类 + 后一个字符不属于某类"，逐个起点尝试。`sk-` 规则的"前 256 个字符内出现数字"与银行卡规则的回溯用几行手写代码表达。ICU 的 `\s` 写成显式的 `[\t\n\f\r\p{Z}]`。

结论：规则集可以写成不依赖环视的形式，并且在这批输入上与现有实现逐字节一致。这不是等价性的证明；`linesToMask`（图像遮挡的定位，只在设备上用）没有移植。

## V4：检索分词

输入 1,414,129 条：每个 Unicode 标量各一条（夹在拉丁、汉字、假名之间）、数据集里的字符串、随机混排 300,000 条。

| 函数 | 不一致 | 原因 |
|---|---|---|
| `indexTerms`（写入索引的词） | 39 | 全部是私用区的码点（已逐个确认的 35 个：U+F882、F89A–F89E、F8A2–F8A7、F8B8、F8C1–F8D6；其余 4 个没有逐个列出）：Swift 把它们当作字母或数字，Go 当作分隔符 |
| `queryTerms`、`queryPhrases` | 99 | 上面的 39 条，加 60 条 Unicode 16 新增的组合字符：`String.count`（字形簇个数）在 Swift 与 Go 的 `rivo/uniseg`（Unicode 15）里结果不同，只影响"词是否短于两个字符"的判断 |

结论：对所有非私用区的已分配码点，写入索引的词逐字节一致。接管数据库时仍建议重建全文索引（成本低，且不必依赖这条结论）。

## V5：HEIC 解码

样本：5 张合成预览截图（`docs/assets/main-window/`）用 `sips`（ImageIO）以质量 50 编码成 HEIC，4 张 2360×1560，1 张放大到 5200×3437。参照是 ImageIO 自己解码出的 PNG。

| 样本 | 大小 | 解码耗时 | 与 ImageIO 的 PSNR | 分量差大于 8 的比例 | 涂黑并编码 JPEG |
|---|---|---|---|---|---|
| 2360×1560 ×4 | 91–130 KB | 15–28 ms | 47.2–60.5 dB | 0.008%–0.038% | 26–29 ms |
| 5200×3437 | 209 KB | 54 ms | 48.1 dB | 0.009% | 123 ms |

每个样本另做 80 个畸形输入（截断与位翻转）：没有 panic，全部返回错误。

没有覆盖的：应用实际写出的 HEIC（`ImageCodec` 质量 0.5，经 `CGImageDestination`）没有直接取样，用的是同一框架的命令行工具；10 位、带透明通道的图像没有测；个别像素的差异最大到 62，集中在边缘，推测来自色度上采样与色彩转换的实现差别，没有逐项确认。`gen2brain/h265` 当前版本 v0.3.2。

## V6：Claude Code CLI 经 HTTP 回调

Go 进程用官方 `modelcontextprotocol/go-sdk` v1.9.1 在回环地址上提供 Streamable HTTP，带一次性的 bearer 令牌；按现有 `ClaudeCodeExecutor` 的参数启动 `claude -p`（`--tools ""`、`--strict-mcp-config`、`--allowedTools mcp__amai`、`--permission-mode dontAsk` 等），`--mcp-config` 里是 HTTP 类型的服务器与令牌头。有状态与无状态两种模式各跑一次（模型 `haiku`，提示词与工具结果都是合成内容）。

- 两种模式下 CLI 都报告 `status: connected`，列出两个工具，按要求完成 3 次读取与 1 次写入，最终回答正确，各耗时 6–7 秒。
- 没带令牌的请求返回 401。
- 无状态模式下 CLI 发出的全部请求带 `Mcp-Protocol-Version: 2026-07-28`；有状态模式下是 `2025-11-25`。
- **没有观察到并发的工具调用**：提示词要求一次发出三个调用，实际是每条消息一个，服务端同时处理的最大数是 1。并行调用下的行为因此没有被验证。

这条路径可以取代现在的"Unix socket + `amai-agent-relay` 转接进程"。CLI 的 HTTP 配置只接受 URL，所以这里是回环 TCP 加令牌，不是 Unix socket。

## 复现

```sh
cd eval/experiments/E18-host-client-phase0
./build-swift.sh /tmp/e18ref                       # Swift 参考输出工具
cd go
go run ./v1sqlite
.build/arm64-apple-macosx/debug/amai-agent synth --store /tmp/e18db   # 在仓库根目录执行
go run ./v2grdb /tmp/e18db /tmp/e18db-work
go run ./v3redact gen /tmp/r.jsonl ../../../benchmark/datasets/synthetic ../../../../Tests
/tmp/e18ref/e18ref redact < /tmp/r.jsonl > /tmp/r-swift.jsonl && go run ./v3redact cmp /tmp/r.jsonl /tmp/r-swift.jsonl
go run ./v4terms gen /tmp/t.jsonl ../../../benchmark/datasets/synthetic
/tmp/e18ref/e18ref terms < /tmp/t.jsonl > /tmp/t-swift.jsonl && go run ./v4terms cmp /tmp/t.jsonl /tmp/t-swift.jsonl
go run ./v5heic <含 *.heic 与同名 *.ref.png 的目录>
go run ./v6mcp [stateless]                         # 会真实调用一次 Claude Code
go run ./v9keyring
```
