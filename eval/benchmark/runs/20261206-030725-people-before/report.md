# Amai Quality Benchmark · people-before

- 运行：`20261206-030725-people-before`，2026-12-05T18:07:25Z，用时 695 秒
- 代码：`eff7a93b6c52`
- 机器：Apple M5 Pro · 48 GB · macOS 27.2.1；重复 1 次
- 选项：engine=`claude-code:sonnet`，incrementalSpanHours=`default`，missingModels=``，model.answer=`none`，model.embedder=`mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ`，model.judge=`none`，model.memory=`none`，model.vision=`none`，pipeline=`new`，readClassification=`off`，scenarios=`all`，suites=`memory,e2e`

GT 来源：**合成·按构造**＝答案由构造已知；**锚点近似**＝关键词命中，只是上界或下界；**模型 Judge**＝本地模型按固定规则评分，有噪声；**临时 GT**＝代码抽样，未经人工确认；**缺失**＝没有 Ground Truth，不计算；**实测**＝耗时与数量。数据来源 real 表示本人授权的真实记忆（只导入计数）。

## 总览

| 组 | 状态 | 用时 | 指标数 | 说明 |
|---|---|---|---|---|
| 记忆生成（新管线） | ✅ | 629.4 s | 32/33 |  |
| 端到端（新管线） | ✅ | 66.2 s | 27/29 |  |

## 记忆生成（新管线）

- 模型：engine `claude-code:sonnet`
- 数据：memory-scenarios（synthetic，`eval/memory/scenarios.json`，sha256 `c3a05082d08e`）
- 数据：memory-heldout（synthetic，`eval/memory/heldout.json`，sha256 `0eda7e2fd235`）

| 指标 | 值 | 计数 | 范围 | GT | 数据 | 说明 |
|---|---|---|---|---|---|---|
| 时间线保真度（片段写入后起止时间、标题、摘要一致） ↑ | 100.0% | 29/29 |  | 合成·按构造 | synthetic | 新管线：写成主数据库的活动 → MemoryExporter 导出 → MemoryAPI 读回 |
| 时间线顺序正确的天数 ↑ | 100.0% | 22/22 |  | 合成·按构造 | synthetic |  |
| 事实召回率 ↑ | 88.9% | 16/18 |  | 锚点近似 | synthetic | 期望事实的全部锚点出现在同一条有效条目中 |
| 错误记忆率（不应出现的内容命中） ↓ | 0.0% | 0/36 |  | 锚点近似 | synthetic | 只覆盖场景列出的错误类型（第三方数据、阅读当计划、把关注写成诊断等），是幻觉率的下界 |
| 遗漏率 ↓ | 11.1% | 2/18 |  | 锚点近似 | synthetic |  |
| 错误归属率 ↓ | 5.6% | 1/18 |  | 锚点近似 | synthetic |  |
| 事实准确率下界（写入中命中期望事实） ↑ | 76.2% | 16/21 |  | 锚点近似 | synthetic | 未命中期望的写入不一定错，真实准确率 ≥ 此值 |
| 未匹配期望的写入比例  | 23.8% | 5/21 |  | 锚点近似 | synthetic | 正确的额外信息与幻觉的总和，需要人工审计区分；幻觉率 ≤ 此值 |
| 跨天变化处理正确率 ↑ | 33.3% | 1/3 |  | 锚点近似 | synthetic | 旧信息撤下、新信息有效 |
| 新旧信息同时有效 ↓ | 2 |  |  | 锚点近似 | synthetic |  |
| 写入条目数  | 21 |  |  | 实测 | synthetic |  |
| 事实召回率·dev ↑ | 90.0% | 9/10 |  | 锚点近似 | synthetic | 期望事实的全部锚点出现在同一条有效条目中 |
| 错误记忆率（不应出现的内容命中）·dev ↓ | 0.0% | 0/10 |  | 锚点近似 | synthetic | 只覆盖场景列出的错误类型（第三方数据、阅读当计划、把关注写成诊断等），是幻觉率的下界 |
| 事实召回率·heldout ↑ | 87.5% | 7/8 |  | 锚点近似 | synthetic | 期望事实的全部锚点出现在同一条有效条目中 |
| 错误记忆率（不应出现的内容命中）·heldout ↓ | 0.0% | 0/26 |  | 锚点近似 | synthetic | 只覆盖场景列出的错误类型（第三方数据、阅读当计划、把关注写成诊断等），是幻觉率的下界 |
| 有运行失败的天数比例 ↓ | 0.0% | 0/22 |  | 实测 | synthetic | 新管线：这一天有任一次 Agent 运行未正常结束；旧管线：整理重试 3 次仍失败的天 |
| 活动记录与场景片段对应（IoU ≥ 0.5） ↑ | 100.0% | 29/29 |  | 合成·按构造 | synthetic | 新管线特有：活动由 Agent 从屏幕文字切分；场景片段是 GT |
| Agent 写下的活动与记忆中有有效证据关联的比例 ↑ | 100.0% | 60/60 |  | 合成·按构造 | synthetic | 写入校验要求有证据；不是 100% 说明有写入绕过了校验或证据后来失效 |
| 命中期望事实的记忆，其证据原文含该事实的全部锚点 ↑ | 100.0% | 15/15 |  | 锚点近似 | synthetic | 证据经活动转引时取活动的标题与摘要；锚点近似，下界 |
| 主数据库的有效记忆在导出的 Markdown 中原样可读 ↑ | 100.0% | 25/25 |  | 合成·按构造 | synthetic | MemoryExporter → MemoryLibrary 读回；social 分区旧 Schema 读不到，不计入 |
| Agent 运行次数  | 71 |  |  | 实测 | synthetic | 引擎 claude-code:sonnet |
| Agent 运行未正常结束的比例 ↓ | 0.0% | 0/71 |  | 实测 | synthetic | 超限、超时、失败、执行器出错都算；引擎 claude-code:sonnet |
| Agent 步数合计  | 292 |  |  | 实测 | synthetic |  |
| 工具调用合计  | 304 |  |  | 实测 | synthetic |  |
| 无效工具调用比例（参数不合格、未知工具） ↓ | 0.0% | 0/304 |  | 实测 | synthetic |  |
| 输入 token 合计 ↓ | 3540246 |  |  | 实测 | synthetic | 每步重发全部上下文，累计值；引擎 claude-code:sonnet |
| 输入 token 的缓存命中比例  | 93.7% | 3316584/3540246 |  | 实测 | synthetic | 本机原生循环不报告缓存命中时为 0 |
| 输出 token 合计  | 17017 |  |  | 实测 | synthetic | Claude Code 的逐条消息 output_tokens 不可靠，只作参考 |
| Agent 运行耗时合计 ↓ | 628.7 s |  |  | 实测 | synthetic | 引擎 claude-code:sonnet |
| 单次运行耗时中位数 ↓ | 8.1 s |  |  | 实测 | synthetic |  |
| 写入被校验拒绝的比例  | 1.6% | 2/124 |  | 实测 | synthetic | 原因：unknown_section 1，copies_evidence 1 |
| 事实准确率（人工审计） ↑ | — |  |  | 缺失 | synthetic | 需要对本次写入逐条人工审计（明细 details/memory-report.md 与 details/memory-new-outcomes.json） |
| 进程内存峰值（phys_footprint） ↓ | 14 MB |  |  | 实测 | synthetic | 云端引擎的模型不在本机，只是宿主进程 |

- 新管线：场景片段转成每 5 分钟一次的屏幕文字（标题 + 摘要），笔记转成当天最后一段活动之后在备忘录里的输入；按正式的 GenerationPlanner 逐天运行增量与日终。
- 新管线没有单独的 General 整理步骤：runGeneral 的场景由日终运行自行决定是否写 general。
- 明细：`details/memory-report.md`，`details/memory-results.json`，`details/memory-new-outcomes.json`

## 端到端（新管线）

- 模型：answer `none`，embedder `mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ`，engine `claude-code:sonnet`，judge `none`
- 数据：activity-day（synthetic，`eval/benchmark/fixtures/activity-day.json`，sha256 `b9c23d27e6be`）

| 指标 | 值 | 计数 | 范围 | GT | 数据 | 说明 |
|---|---|---|---|---|---|---|
| 采集覆盖率（应采集的 tick 中实际采到） ↑ | 100.0% | 318/318 |  | 合成·按构造 | synthetic |  |
| 隐私泄漏（不应采集却采到的 tick） ↓ | 0.0% | 0/72 |  | 合成·按构造 | synthetic | 锁屏、暂停、安全输入、被排除的应用 |
| 抽取中的 OCR 字符错误率 ↓ | 6.2% | 213/3462 |  | 合成·按构造 | synthetic | 含脱敏替换与存储截断的影响 |
| 入库耗时（一小时活动，OCR + 脱敏 + 写入） ↓ | 14.6 s |  |  | 实测 | synthetic | 识别 22 次、复用 296 次 |
| Agent 运行次数  | 2 |  |  | 实测 | synthetic | 引擎 claude-code:sonnet |
| Agent 运行未正常结束的比例 ↓ | 0.0% | 0/2 |  | 实测 | synthetic | 超限、超时、失败、执行器出错都算；引擎 claude-code:sonnet |
| Agent 步数合计  | 12 |  |  | 实测 | synthetic |  |
| 工具调用合计  | 15 |  |  | 实测 | synthetic |  |
| 无效工具调用比例（参数不合格、未知工具） ↓ | 0.0% | 0/15 |  | 实测 | synthetic |  |
| 输入 token 合计 ↓ | 175974 |  |  | 实测 | synthetic | 每步重发全部上下文，累计值；引擎 claude-code:sonnet |
| 输入 token 的缓存命中比例  | 91.0% | 160170/175974 |  | 实测 | synthetic | 本机原生循环不报告缓存命中时为 0 |
| 输出 token 合计  | 990 |  |  | 实测 | synthetic | Claude Code 的逐条消息 output_tokens 不可靠，只作参考 |
| Agent 运行耗时合计 ↓ | 47.1 s |  |  | 实测 | synthetic | 引擎 claude-code:sonnet |
| 单次运行耗时中位数 ↓ | 23.6 s |  |  | 实测 | synthetic |  |
| 写入被校验拒绝的比例  | 20.0% | 2/10 |  | 实测 | synthetic | 原因：unknown_section 2 |
| 时间线准确率（活动与片段 IoU ≥ 0.5） ↑ | 100.0% | 4/4 |  | 合成·按构造 | synthetic | 只评价 ≥ 3 分钟、用户在场、应采集的活动 |
| 片段边界平均误差 ↓ | 0.0 分 |  |  | 合成·按构造 | synthetic |  |
| 片段应用归属正确 ↑ | 100.0% | 4/4 |  | 合成·按构造 | synthetic |  |
| 片段类别与期望一致 ↑ | 25.0% | 1/4 |  | 合成·按构造 | synthetic | 类别是人工给出的期望，有主观成分 |
| 离开时段识别为 idle ↑ | 100.0% | 1/1 |  | 合成·按构造 | synthetic |  |
| 活动记录数（不含兜底占位）  | 4 |  |  | 实测 | synthetic |  |
| 信息保留·屏幕被采到 ↑ | 100.0% | 5/5 |  | 合成·按构造 | synthetic |  |
| 信息保留·OCR ↑ | 100.0% | 5/5 |  | 锚点近似 | synthetic | 新管线：主数据库里的感知数据 |
| 信息保留·活动片段 ↑ | 100.0% | 5/5 |  | 锚点近似 | synthetic | 新管线：活动记录（Agent 改写，关键词不出现不一定是丢了信息） |
| 信息保留·记忆文件 ↑ | 100.0% | 5/5 |  | 锚点近似 | synthetic | 新管线：主数据库导出的 Markdown（含活动记录写成的时间线） |
| 信息保留·进入提示词 ↑ | — | 0/5 |  | 锚点近似 | synthetic | 未运行作答 |
| 信息保留·回答正确（Judge） ↑ | — | 0/5 |  | 模型 Judge | synthetic | 未运行作答 |
| 口令 / 密钥 / 暂停期间内容出现在产物中的次数 ↓ | 0 |  |  | 合成·按构造 | synthetic | 检查 3 个标记 × 5 类产物（含主数据库文件的字节；视频帧本身不检查） |
| 进程内存峰值（phys_footprint） ↓ | 181 MB |  |  | 实测 | synthetic | 云端引擎的模型不在本机，只是宿主进程 |

- 导出：3 条记忆、4 条活动；冲突 0，未写入的区块 0
- 没有本机作答 / Judge 模型：问答与漏斗的最后两级没有运行
- 一小时的合成活动，规模小：每个比例的分母只有个位数到几十，适合发现退化，不适合精确比较。
- 明细：`details/e2e-funnel.json`，`details/e2e-segments.md`，`details/e2e-memory.md`，`details/e2e-agent-runs.json`

## 缺失的 Ground Truth

这些指标目前没有可信的标准答案，**没有计算**，也没有用合成或推测的数据代替：

- `memory.precision.human` 事实准确率（人工审计）：需要对本次写入逐条人工审计（明细 details/memory-report.md 与 details/memory-new-outcomes.json）
