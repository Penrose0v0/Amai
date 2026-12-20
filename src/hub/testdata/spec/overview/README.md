# 感知概览的一致性向量

感知概览（记忆生成的上下文构建）纯算法部分的输入与 **Swift 参照实现**的输出。Go 的实现在 `src/hub/internal/overview`，用这些向量逐字节核对（`cd src/hub && go test ./internal/overview`）。生成方法、覆盖范围与已知的不一致见 `eval/experiments/E21-overview-golden/README.md`。

每个文件是 JSON Lines；除 `sources.jsonl` 外每行是 `{"in": 输入, "out": 参照实现的输出}`。浮点数在输出里一律写成 IEEE 754 位模式的 16 位十六进制字符串（比较位模式，不比较十进制写法）。

| 文件 | `in` | `out` |
|---|---|---|
| `sources.jsonl` | 每行 `{"name", "source"}`：构建用例引用的输入，即取数层交给算法层的、已经应用了访问可见性的行（字段见下） | — |
| `build.jsonl` | `{"name", "source"（引用 sources.jsonl）, "from", "to"（Unix 秒）, "budget": {"unit": "characters" 或 "estimatedTokens", "limit"}（不经下限）, "filtered", "parameters"（对默认参数的改动，键是 `OverviewParameters` 的字段名）, "timeZones", "dropTexts"（取不回文字的内容块）, "labelScalars"（感知数据的短标识取完整标识的前几个标量；没有时写完整标识）}` | `{"name", "timeline"（组装出的时间线的规范文本的 SHA-256）, "overview"（结构化结果）, "rendered": {时区: 渲染文本}}` |
| `primitives.jsonl` | 一个字符串 | `fp`（FNV-1a 64 指纹）、`cues`（线索分）、`tokens`（估算 token）、`scalars`（标量数）、`unitsC` / `unitsT`（截到 64 个标量后按字符 / 按估算 token 的细单位开销）、`clip64` / `clip40` / `clip24`（截断）、`norm`（标签规则用的规范化） |
| `time.jsonl` | `{"from", "to"（位模式）, "tz"}` | `preamble`（空概览的开头几行）、`from` / `to`（两个时刻在这个范围下的写法） |
| `duration.jsonl` | 秒数（位模式） | 时长的写法 |
| `annotate.jsonl` | `{"ax", "text"（内容块：`id`、`text`、`role`、`box`）, "unit", "parameters"}` | `drafts`（草稿的块标识，升序）、`labels`（`line` → `id` 与开销，按 `line` 升序） |

`source` 的字段（与 Go 的 `overview.Source` 相同，各字段由取数层如何填见 `src/hub/internal/overview/doc.go`）：

- `captures`：采集，按时间。`time`、`idleSeconds`、`skipReason`、`primary`（代表这次采集的面：`observation`、`context`、`content`）、`background`（没有焦点的窗口面）。
- `contexts`：`id`、`appName`、`bundleId`、`windowTitle`、`appVisible`、`titleVisible`。
- `blocks`：可见的内容块 `id`、`text`。
- `contents`：`id` 与按顺序的 `blocks`（块标识，可以含不可见的块）。
- `annotations`：`observations`、`ax`、`text`。
- `unclassifiedVisible`：访问主体是否看得到没有隐私等级的记录。

时间线的规范文本（`timeline` 摘要的原文）与结构化结果的字段，以 `eval/experiments/E21-overview-golden/swift/main.swift` 里的 `canonical` 与 `OutOverview` 为准。

已知的、还没有消除的不一致（只在标签规则里，只涉及印度系文字的连写、Unicode 15.1 之后新增的结合用标量与非基本平面的基字符）不在这些向量里：向量里的 23,243 条 Go 实现全部一致。

向量是参照实现在 2026-12-15 的输出。算法或参数变化时必须重新生成（`eval/experiments/E21-overview-golden/run.sh`），并在同一次提交里更新所有实现。
