模型：`mlx-community/gemma-4-e4b-it-4bit`。进程内：2026-12-15T08:45:50Z；服务（unix socket）：2026-12-15T08:46:23Z。

### 前缀缓存：纯文字多轮对话

| 轮 | input（内/服） | cached（内/服） | output（内/服） | 首个事件 ms（内/服） | 总耗时 ms（内/服） | 文字 | 工具调用 |
|---|---|---|---|---|---|---|---|
| turn 1 | 1838 / 1838 | 0 / 0 | 9 / 9 | 823 / 668 | 959 / 818 | 一致 | 一致 |
| turn 2 | 1862 / 1862 | 1848 / 1848 | 12 / 12 | 208 / 103 | 401 / 293 | 一致 | 一致 |
| turn 3 | 1890 / 1890 | 1875 / 1875 | 10 / 10 | 175 / 112 | 334 / 260 | 一致 | 一致 |
| turn 4 | 1917 / 1917 | 1901 / 1901 | 5 / 5 | 103 / 107 | 184 / 195 | 一致 | 一致 |
| turn 5 | 1939 / 1939 | 1923 / 1923 | 5 / 5 | 104 / 100 | 185 / 175 | 一致 | 一致 |

### 前缀缓存与工具调用：带工具的多轮调用（后台优先级）

| 轮 | input（内/服） | cached（内/服） | output（内/服） | 首个事件 ms（内/服） | 总耗时 ms（内/服） | 文字 | 工具调用 |
|---|---|---|---|---|---|---|---|
| round 1 | 2845 / 2845 | 0 / 0 | 17 / 17 | 1292 / 1261 | 1316 / 1282 | 一致 | 一致 |
| round 2 | 2914 / 2914 | 2863 / 2863 | 17 / 17 | 414 / 377 | 437 / 399 | 一致 | 一致 |
| round 3 | 2994 / 2994 | 2932 / 2932 | 81 / 81 | 1444 / 1367 | 1465 / 1389 | 一致 | 一致 |
| round 4 | 3099 / 3099 | 3076 / 3076 | 1 / 1 | 147 / 128 | 167 / 147 | 一致 | 一致 |

工具调用（服务方式）：

- round 1：`search_records` `{"keywords":["Kyoto trip budget"]}`
- round 2：`get_record` `{"id":"r-41"}`
- round 3：`write_activity` `{"evidence":["r-41"],"summary":"The test user set the total budget for the Kyoto trip at 180,000 yen and booked a hotel near Gion for three nights, updating the spreadsheet on 2026-11-02.","title":"Kyoto Trip Budget Finalized"}`

### 最后一轮从头算一遍（不带缓存）

| 轮 | input（内/服） | cached（内/服） | output（内/服） | 首个事件 ms（内/服） | 总耗时 ms（内/服） | 文字 | 工具调用 |
|---|---|---|---|---|---|---|---|
| last round from scratch | 3099 / 3099 | 0 / 0 | 1 / 1 | 1365 / 1205 | 1388 / 1224 | 一致 | 一致 |

- 进程内：从头算的回答与带缓存的最后一轮一致。

- 服务：从头算的回答与带缓存的最后一轮一致。

### prepare（预填充）

| 轮 | input（内/服） | cached（内/服） | output（内/服） | 首个事件 ms（内/服） | 总耗时 ms（内/服） | 文字 | 工具调用 |
|---|---|---|---|---|---|---|---|
| without prepare | 1541 / 1541 | 0 / 0 | 2 / 2 | 618 / 629 | 653 / 663 | 一致 | 一致 |
| prepare call | 0 / 0 | 0 / 0 | 0 / 0 | — / — | 591 / 572 | 一致 | 一致 |
| after prepare | 1541 / 1541 | 1513 / 1513 | 2 / 2 | 124 / 115 | 159 / 148 | 一致 | 一致 |

### 图片与一次性请求（会话路径）

| 轮 | input（内/服） | cached（内/服） | output（内/服） | 首个事件 ms（内/服） | 总耗时 ms（内/服） | 文字 | 工具调用 |
|---|---|---|---|---|---|---|---|
| image turn | 292 / 292 | 0 / 0 | 1 / 1 | 471 / 417 | 493 / 434 | 一致 | 一致 |
| ephemeral | 20 / 20 | 0 / 0 | 1 / 1 | 63 / 59 | 82 / 77 | 一致 | 一致 |
| follow-up without image | 52 / 52 | 0 / 0 | 1 / 1 | 117 / 105 | 135 / 122 | 一致 | 一致 |

### 流式输出

| 方式 | 增量个数 | 首个增量 ms | 最后一个增量 ms | 跨度 ms | 相邻增量间隔的中位数 ms | 文字 |
|---|---|---|---|---|---|---|
| 进程内 | 200 | 124 | 3122 | 2998 | 14.6 | 一致 |
| 服务（unix socket） | 200 | 120 | 2939 | 2819 | 14.0 | 一致 |
| 服务（loopback tcp） | 200 | 137 | 2936 | 2799 | 13.9 | 一致 |

### 并发控制

| 请求 | 方式 | 发出 ms | 首个事件 ms | 结束 ms | 结果 |
|---|---|---|---|---|---|
| A background, long | 进程内 | 0 | 112 | 4648 | finished，300 token |
| C background, short | 进程内 | 418 | 5095 | 5114 | finished，1 token |
| B interactive, short | 进程内 | 801 | 5007 | 5026 | finished，1 token |
| A background, long | 服务 | 0 | 107 | 4360 | finished，300 token |
| C background, short | 服务 | 420 | 4527 | 4546 | finished，1 token |
| B interactive, short | 服务 | 848 | 4439 | 4457 | finished，1 token |

- 进程内：开始生成的顺序 A → B → C。

- 服务：开始生成的顺序 A → B → C。

### 取消

| 项 | 进程内 | 服务 |
|---|---|---|
| cancelAtMs | 366.4 | 378.9 |
| cancelledStreamReportedFinished | 0.0 | 0.0 |
| cancelledStreamTextDeltas | 20.0 | 20.0 |
| deltasBeforeCancel | 20.0 | 20.0 |
| followUpFirstEventMs | 73.9 | 78.6 |
| followUpSentAfterCancelMs | 21.7 | 21.4 |
| gateBusyBeforeCancel | 1.0 | 1.0 |
| gateFreeAfterCancelMs | 21.7 | 21.4 |
| 随后请求：首个事件 ms | 74 | 79 |
| 随后请求：总耗时 ms | 93 | 97 |
| 随后请求：完成 | True | True |

排队中的请求被取消：

| 项 | 进程内 | 服务 |
|---|---|---|
| gateFreeAfterHolderMs | 0.0 | 0.8 |
| holderEndedMs | 3822.8 | 3671.4 |
| holderFinished | 1.0 | 1.0 |
| holderOutputTokens | 250.0 | 250.0 |
| queuedEndedMs | 609.7 | 602.1 |
| queuedEndedWithCancellation | 0.0 | 0.0 |
| queuedTextDeltas | 0.0 | 0.0 |

### 服务边界的开销（每次先清缓存，同一请求重复）

| 方式 | 次数 | 总耗时 ms：中位数（最小–最大） | 首个事件 ms：中位数（最小–最大） | input / output |
|---|---|---|---|---|
| 进程内 | 5 | 1001（948–1363） | 266（255–278） | 584 / 48 |
| 服务（unix socket） | 5 | 925（911–1065） | 254（246–263） | 584 / 48 |
| 服务（loopback tcp） | 5 | 969（905–1007） | 273（259–310） | 584 / 48 |

- `GET /v1/health` 往返（unix socket，200 次）：p50 0.53 ms，p95 0.68 ms。

- `GET /v1/health` 往返（loopback tcp，200 次）：p50 0.69 ms，p95 1.00 ms。

### 向量

- query：4 段 × 1024 维；两种方式逐元素最大差 0。
- passage：4 段 × 1024 维；两种方式逐元素最大差 0。
- 耗时 ms（query 冷 / 热，passage 冷 / 热）：进程内 [922, 27, 33, 27]，服务 [807, 26, 21, 19]。

### 加载与空闲卸载（只在服务方式下）

{"loadedAfter6sIdle": "false", "loadedAfterWarmUp": "true", "loadedBefore": "true"}

### `GET /v1/models`

- `mlx-community/gemma-4-e2b-it-4bit`（chat）：installed=True，loaded=False
- `mlx-community/gemma-4-e4b-it-4bit`（chat）：installed=True，loaded=True
- `mlx-community/gemma-3-12b-it-qat-4bit`（chat）：installed=False，loaded=False
- `mlx-community/gemma-4-26b-a4b-it-4bit`（chat）：installed=True，loaded=False
- `mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ`（embedding）：installed=True，loaded=None
