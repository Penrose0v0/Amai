模型：`mlx-community/gemma-4-e2b-it-4bit`。进程内：2026-12-15T08:44:54Z；服务（unix socket）：2026-12-15T08:44:29Z。

### 前缀缓存：纯文字多轮对话

| 轮 | input（内/服） | cached（内/服） | output（内/服） | 首个事件 ms（内/服） | 总耗时 ms（内/服） | 文字 | 工具调用 |
|---|---|---|---|---|---|---|---|
| turn 1 | 1838 / 1838 | 0 / 0 | 6 / 6 | 196 / 196 | 249 / 245 | 一致 | 一致 |
| turn 2 | 1859 / 1859 | 1845 / 1845 | 5 / 5 | 81 / 63 | 156 / 106 | 一致 | 一致 |
| turn 3 | 1880 / 1880 | 1865 / 1865 | 7 / 7 | 55 / 55 | 114 / 114 | 一致 | 一致 |
| turn 4 | 1904 / 1904 | 1888 / 1888 | 6 / 6 | 57 / 59 | 125 / 118 | 一致 | 一致 |
| turn 5 | 1927 / 1927 | 1911 / 1911 | 5 / 5 | 56 / 55 | 101 / 99 | 一致 | 一致 |

### 前缀缓存与工具调用：带工具的多轮调用（后台优先级）

| 轮 | input（内/服） | cached（内/服） | output（内/服） | 首个事件 ms（内/服） | 总耗时 ms（内/服） | 文字 | 工具调用 |
|---|---|---|---|---|---|---|---|
| round 1 | 2845 / 2845 | 0 / 0 | 17 / 17 | 415 / 415 | 429 / 428 | 一致 | 一致 |
| round 2 | 2914 / 2914 | 2863 / 2863 | 17 / 17 | 211 / 220 | 224 / 232 | 一致 | 一致 |
| round 3 | 2994 / 2994 | 2932 / 2932 | 61 / 61 | 576 / 602 | 590 / 619 | 一致 | 一致 |
| round 4 | 3079 / 3079 | 3056 / 3056 | 1 / 1 | 68 / 73 | 79 / 85 | 一致 | 一致 |

工具调用（服务方式）：

- round 1：`search_records` `{"keywords":["Kyoto trip budget"]}`
- round 2：`get_record` `{"id":"r-41"}`
- round 3：`write_activity` `{"evidence":["r-41"],"summary":"The total budget for the Kyoto trip was 180,000 yen, and the hotel was near Gion for three nights.","title":"Kyoto Trip Budget Details"}`

### 最后一轮从头算一遍（不带缓存）

| 轮 | input（内/服） | cached（内/服） | output（内/服） | 首个事件 ms（内/服） | 总耗时 ms（内/服） | 文字 | 工具调用 |
|---|---|---|---|---|---|---|---|
| last round from scratch | 3079 / 3079 | 0 / 0 | 1 / 1 | 306 / 302 | 317 / 313 | 一致 | 一致 |

- 进程内：从头算的回答与带缓存的最后一轮一致。

- 服务：从头算的回答与带缓存的最后一轮一致。

### prepare（预填充）

| 轮 | input（内/服） | cached（内/服） | output（内/服） | 首个事件 ms（内/服） | 总耗时 ms（内/服） | 文字 | 工具调用 |
|---|---|---|---|---|---|---|---|
| without prepare | 1541 / 1541 | 0 / 0 | 2 / 2 | 248 / 165 | 271 / 183 | 一致 | 一致 |
| prepare call | 0 / 0 | 0 / 0 | 0 / 0 | — / — | 145 / 131 | 一致 | 一致 |
| after prepare | 1541 / 1541 | 1513 / 1513 | 2 / 2 | 60 / 54 | 79 / 72 | 一致 | 一致 |

### 图片与一次性请求（会话路径）

| 轮 | input（内/服） | cached（内/服） | output（内/服） | 首个事件 ms（内/服） | 总耗时 ms（内/服） | 文字 | 工具调用 |
|---|---|---|---|---|---|---|---|
| image turn | 292 / 292 | 0 / 0 | 1 / 1 | 287 / 247 | 298 / 256 | 一致 | 一致 |
| ephemeral | 20 / 20 | 0 / 0 | 16 / 16 | 32 / 36 | 154 / 148 | 一致 | 一致 |
| follow-up without image | 52 / 52 | 0 / 0 | 1 / 1 | 106 / 40 | 130 / 50 | 一致 | 一致 |

### 流式输出

| 方式 | 增量个数 | 首个增量 ms | 最后一个增量 ms | 跨度 ms | 相邻增量间隔的中位数 ms | 文字 |
|---|---|---|---|---|---|---|
| 进程内 | 200 | 46 | 1705 | 1659 | 7.9 | 一致 |
| 服务（unix socket） | 200 | 47 | 1652 | 1605 | 7.7 | 一致 |
| 服务（loopback tcp） | 200 | 44 | 1568 | 1524 | 7.4 | 一致 |

### 并发控制

| 请求 | 方式 | 发出 ms | 首个事件 ms | 结束 ms | 结果 |
|---|---|---|---|---|---|
| A background, long | 进程内 | 0 | 46 | 2491 | finished，300 token |
| C background, short | 进程内 | 411 | 2576 | 2587 | finished，1 token |
| B interactive, short | 进程内 | 844 | 2530 | 2541 | finished，1 token |
| A background, long | 服务 | 0 | 41 | 2239 | finished，300 token |
| C background, short | 服务 | 421 | 2311 | 2322 | finished，1 token |
| B interactive, short | 服务 | 838 | 2271 | 2281 | finished，1 token |

- 进程内：开始生成的顺序 A → B → C。

- 服务：开始生成的顺序 A → B → C。

### 取消

| 项 | 进程内 | 服务 |
|---|---|---|
| cancelAtMs | 191.3 | 180.4 |
| cancelledStreamReportedFinished | 0.0 | 0.0 |
| cancelledStreamTextDeltas | 20.0 | 20.0 |
| deltasBeforeCancel | 20.0 | 20.0 |
| followUpFirstEventMs | 40.6 | 33.3 |
| followUpSentAfterCancelMs | 11.0 | 10.3 |
| gateBusyBeforeCancel | 1.0 | 1.0 |
| gateFreeAfterCancelMs | 11.0 | 10.3 |
| 随后请求：首个事件 ms | 41 | 33 |
| 随后请求：总耗时 ms | 50 | 44 |
| 随后请求：完成 | True | True |

排队中的请求被取消：

| 项 | 进程内 | 服务 |
|---|---|---|
| gateFreeAfterHolderMs | 0.0 | 0.5 |
| holderEndedMs | 2242.4 | 1938.9 |
| holderFinished | 1.0 | 1.0 |
| holderOutputTokens | 250.0 | 250.0 |
| queuedEndedMs | 612.0 | 617.0 |
| queuedEndedWithCancellation | 0.0 | 0.0 |
| queuedTextDeltas | 0.0 | 0.0 |

### 服务边界的开销（每次先清缓存，同一请求重复）

| 方式 | 次数 | 总耗时 ms：中位数（最小–最大） | 首个事件 ms：中位数（最小–最大） | input / output |
|---|---|---|---|---|
| 进程内 | 5 | 275（267–321） | 96（93–107） | 584 / 21 |
| 服务（unix socket） | 5 | 246（240–251） | 83（79–88） | 584 / 21 |
| 服务（loopback tcp） | 5 | 246（239–248） | 81（79–82） | 584 / 21 |

- `GET /v1/health` 往返（unix socket，200 次）：p50 0.37 ms，p95 0.55 ms。

- `GET /v1/health` 往返（loopback tcp，200 次）：p50 0.33 ms，p95 0.50 ms。

### 向量

- query：4 段 × 1024 维；两种方式逐元素最大差 0。
- passage：4 段 × 1024 维；两种方式逐元素最大差 0。
- 耗时 ms（query 冷 / 热，passage 冷 / 热）：进程内 [803, 23, 18, 18]，服务 [711, 24, 19, 18]。

### 加载与空闲卸载（只在服务方式下）

{"loadedAfter6sIdle": "false", "loadedAfterWarmUp": "true", "loadedBefore": "true"}

### `GET /v1/models`

- `mlx-community/gemma-4-e2b-it-4bit`（chat）：installed=True，loaded=True
- `mlx-community/gemma-4-e4b-it-4bit`（chat）：installed=True，loaded=False
- `mlx-community/gemma-3-12b-it-qat-4bit`（chat）：installed=False，loaded=False
- `mlx-community/gemma-4-26b-a4b-it-4bit`（chat）：installed=True，loaded=False
- `mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ`（embedding）：installed=True，loaded=None
