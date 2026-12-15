模型：`mlx-community/gemma-4-e2b-it-4bit`。进程内：2026-12-15T08:45:09Z；服务（unix socket）：2026-12-15T08:45:24Z。

### 前缀缓存：纯文字多轮对话

| 轮 | input（内/服） | cached（内/服） | output（内/服） | 首个事件 ms（内/服） | 总耗时 ms（内/服） | 文字 | 工具调用 |
|---|---|---|---|---|---|---|---|
| turn 1 | 1838 / 1838 | 0 / 0 | 6 / 6 | 205 / 193 | 256 / 243 | 一致 | 一致 |
| turn 2 | 1859 / 1859 | 1845 / 1845 | 5 / 5 | 56 / 50 | 100 / 93 | 一致 | 一致 |
| turn 3 | 1880 / 1880 | 1865 / 1865 | 7 / 7 | 56 / 52 | 116 / 109 | 一致 | 一致 |
| turn 4 | 1904 / 1904 | 1888 / 1888 | 6 / 6 | 56 / 52 | 108 / 106 | 一致 | 一致 |
| turn 5 | 1927 / 1927 | 1911 / 1911 | 5 / 5 | 57 / 73 | 101 / 132 | 一致 | 一致 |

### 前缀缓存与工具调用：带工具的多轮调用（后台优先级）

| 轮 | input（内/服） | cached（内/服） | output（内/服） | 首个事件 ms（内/服） | 总耗时 ms（内/服） | 文字 | 工具调用 |
|---|---|---|---|---|---|---|---|
| round 1 | 2845 / 2845 | 0 / 0 | 17 / 17 | 427 / 531 | 440 / 551 | 一致 | 一致 |
| round 2 | 2914 / 2914 | 2863 / 2863 | 17 / 17 | 208 / 230 | 221 / 241 | 一致 | 一致 |
| round 3 | 2994 / 2994 | 2932 / 2932 | 61 / 61 | 581 / 555 | 596 / 567 | 一致 | 一致 |
| round 4 | 3079 / 3079 | 3056 / 3056 | 1 / 1 | 81 / 81 | 92 / 92 | 一致 | 一致 |

工具调用（服务方式）：

- round 1：`search_records` `{"keywords":["Kyoto trip budget"]}`
- round 2：`get_record` `{"id":"r-41"}`
- round 3：`write_activity` `{"evidence":["r-41"],"summary":"The total budget for the Kyoto trip was 180,000 yen, and the hotel was near Gion for three nights.","title":"Kyoto Trip Budget Details"}`

### 最后一轮从头算一遍（不带缓存）

| 轮 | input（内/服） | cached（内/服） | output（内/服） | 首个事件 ms（内/服） | 总耗时 ms（内/服） | 文字 | 工具调用 |
|---|---|---|---|---|---|---|---|
| last round from scratch | 3079 / 3079 | 0 / 0 | 1 / 1 | 306 / 298 | 317 / 309 | 一致 | 一致 |

- 进程内：从头算的回答与带缓存的最后一轮一致。

- 服务：从头算的回答与带缓存的最后一轮一致。

### prepare（预填充）

| 轮 | input（内/服） | cached（内/服） | output（内/服） | 首个事件 ms（内/服） | 总耗时 ms（内/服） | 文字 | 工具调用 |
|---|---|---|---|---|---|---|---|
| without prepare | 1541 / 1541 | 0 / 0 | 2 / 2 | 182 / 176 | 200 / 196 | 一致 | 一致 |
| prepare call | 0 / 0 | 0 / 0 | 0 / 0 | — / — | 147 / 159 | 一致 | 一致 |
| after prepare | 1541 / 1541 | 1513 / 1513 | 2 / 2 | 72 / 62 | 92 / 82 | 一致 | 一致 |

### 图片与一次性请求（会话路径）

| 轮 | input（内/服） | cached（内/服） | output（内/服） | 首个事件 ms（内/服） | 总耗时 ms（内/服） | 文字 | 工具调用 |
|---|---|---|---|---|---|---|---|
| image turn | 292 / 292 | 0 / 0 | 1 / 1 | 301 / 444 | 314 / 455 | 一致 | 一致 |
| ephemeral | 20 / 20 | 0 / 0 | 16 / 16 | 33 / 34 | 156 / 162 | 一致 | 一致 |
| follow-up without image | 52 / 52 | 0 / 0 | 1 / 1 | 49 / 52 | 60 / 63 | 一致 | 一致 |

### 流式输出

| 方式 | 增量个数 | 首个增量 ms | 最后一个增量 ms | 跨度 ms | 相邻增量间隔的中位数 ms | 文字 |
|---|---|---|---|---|---|---|
| 进程内 | 200 | 48 | 1837 | 1790 | 8.2 | 一致 |
| 服务（unix socket） | 200 | 82 | 1615 | 1533 | 7.5 | 一致 |
| 服务（loopback tcp） | 200 | 49 | 1642 | 1593 | 7.7 | 一致 |

### 并发控制

| 请求 | 方式 | 发出 ms | 首个事件 ms | 结束 ms | 结果 |
|---|---|---|---|---|---|
| A background, long | 进程内 | 0 | 50 | 2477 | finished，300 token |
| C background, short | 进程内 | 420 | 2572 | 2584 | finished，1 token |
| B interactive, short | 进程内 | 802 | 2521 | 2532 | finished，1 token |
| A background, long | 服务 | 0 | 51 | 2446 | finished，300 token |
| C background, short | 服务 | 420 | 2535 | 2547 | finished，1 token |
| B interactive, short | 服务 | 818 | 2489 | 2499 | finished，1 token |

- 进程内：开始生成的顺序 A → B → C。

- 服务：开始生成的顺序 A → B → C。

### 取消

| 项 | 进程内 | 服务 |
|---|---|---|
| cancelAtMs | 199.0 | 202.8 |
| cancelledStreamReportedFinished | 0.0 | 0.0 |
| cancelledStreamTextDeltas | 20.0 | 20.0 |
| deltasBeforeCancel | 20.0 | 20.0 |
| followUpFirstEventMs | 43.3 | 41.1 |
| followUpSentAfterCancelMs | 11.4 | 11.6 |
| gateBusyBeforeCancel | 1.0 | 1.0 |
| gateFreeAfterCancelMs | 11.4 | 11.6 |
| 随后请求：首个事件 ms | 43 | 41 |
| 随后请求：总耗时 ms | 54 | 53 |
| 随后请求：完成 | True | True |

排队中的请求被取消：

| 项 | 进程内 | 服务 |
|---|---|---|
| gateFreeAfterHolderMs | 0.0 | 0.9 |
| holderEndedMs | 2407.5 | 2084.1 |
| holderFinished | 1.0 | 1.0 |
| holderOutputTokens | 250.0 | 250.0 |
| queuedEndedMs | 620.9 | 610.9 |
| queuedEndedWithCancellation | 0.0 | 0.0 |
| queuedTextDeltas | 0.0 | 0.0 |

### 服务边界的开销（每次先清缓存，同一请求重复）

| 方式 | 次数 | 总耗时 ms：中位数（最小–最大） | 首个事件 ms：中位数（最小–最大） | input / output |
|---|---|---|---|---|
| 进程内 | 5 | 296（275–307） | 100（98–104） | 584 / 21 |
| 服务（unix socket） | 5 | 275（269–285） | 96（96–99） | 584 / 21 |
| 服务（loopback tcp） | 5 | 251（248–252） | 84（83–85） | 584 / 21 |

- `GET /v1/health` 往返（unix socket，200 次）：p50 0.38 ms，p95 0.57 ms。

- `GET /v1/health` 往返（loopback tcp，200 次）：p50 0.70 ms，p95 1.23 ms。

### 向量

- query：4 段 × 1024 维；两种方式逐元素最大差 0。
- passage：4 段 × 1024 维；两种方式逐元素最大差 0。
- 耗时 ms（query 冷 / 热，passage 冷 / 热）：进程内 [898, 23, 18, 18]，服务 [752, 25, 20, 19]。

### 加载与空闲卸载（只在服务方式下）

{"loadedAfter6sIdle": "false", "loadedAfterWarmUp": "true", "loadedBefore": "true"}

### `GET /v1/models`

- `mlx-community/gemma-4-e2b-it-4bit`（chat）：installed=True，loaded=True
- `mlx-community/gemma-4-e4b-it-4bit`（chat）：installed=True，loaded=False
- `mlx-community/gemma-3-12b-it-qat-4bit`（chat）：installed=False，loaded=False
- `mlx-community/gemma-4-26b-a4b-it-4bit`（chat）：installed=True，loaded=False
- `mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ`（embedding）：installed=True，loaded=None
