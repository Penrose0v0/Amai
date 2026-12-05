# Amai Quality Benchmark · rep-before

- 运行：`20261206-035315-rep-before`，2026-12-05T18:53:15Z，用时 735 秒
- 代码：`eff7a93b6c52`
- 机器：Apple M5 Pro · 48 GB · macOS 27.2.1；重复 5 次
- 选项：engine=`claude-code:sonnet`，incrementalSpanHours=`default`，missingModels=``，model.answer=`none`，model.embedder=`mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ`，model.judge=`none`，model.memory=`none`，model.vision=`none`，pipeline=`new`，readClassification=`off`，scenarios=`goal-change-across-days,heldout-similar-project-names,stale-work-fact`，suites=`memory`

GT 来源：**合成·按构造**＝答案由构造已知；**锚点近似**＝关键词命中，只是上界或下界；**模型 Judge**＝本地模型按固定规则评分，有噪声；**临时 GT**＝代码抽样，未经人工确认；**缺失**＝没有 Ground Truth，不计算；**实测**＝耗时与数量。数据来源 real 表示本人授权的真实记忆（只导入计数）。

## 总览

| 组 | 状态 | 用时 | 指标数 | 说明 |
|---|---|---|---|---|
| 记忆生成（新管线） | ✅ | 147.2 s | 31/33 |  |

## 记忆生成（新管线）

- 模型：engine `claude-code:sonnet`
- 数据：memory-scenarios（synthetic，`eval/memory/scenarios.json`，sha256 `c3a05082d08e`）
- 数据：memory-heldout（synthetic，`eval/memory/heldout.json`，sha256 `0eda7e2fd235`）
- 数据：memory-scenario-filter（synthetic，`--scenarios`，sha256 `b397003f5d5b`）

| 指标 | 值 | 计数 | 范围 | GT | 数据 | 说明 |
|---|---|---|---|---|---|---|
| 时间线保真度（片段写入后起止时间、标题、摘要一致） ↑ | 100.0% | 6/6 | 100.0%–100.0% | 合成·按构造 | synthetic | 新管线：写成主数据库的活动 → MemoryExporter 导出 → MemoryAPI 读回 |
| 时间线顺序正确的天数 ↑ | 100.0% | 5/5 | 100.0%–100.0% | 合成·按构造 | synthetic |  |
| 事实召回率 ↑ | 70.0% | 2.8/4 | 50.0%–100.0% | 锚点近似 | synthetic | 期望事实的全部锚点出现在同一条有效条目中 |
| 错误记忆率（不应出现的内容命中） ↓ | 0.0% | 0/1 | 0.0%–0.0% | 锚点近似 | synthetic | 只覆盖场景列出的错误类型（第三方数据、阅读当计划、把关注写成诊断等），是幻觉率的下界 |
| 遗漏率 ↓ | 30.0% | 1.2/4 | 0.0%–50.0% | 锚点近似 | synthetic |  |
| 错误归属率 ↓ | 0.0% | 0/4 | 0.0%–0.0% | 锚点近似 | synthetic |  |
| 事实准确率下界（写入中命中期望事实） ↑ | 100.0% | 2.8/2.8 | 100.0%–100.0% | 锚点近似 | synthetic | 未命中期望的写入不一定错，真实准确率 ≥ 此值 |
| 未匹配期望的写入比例  | 0.0% | 0/2.8 | 0.0%–0.0% | 锚点近似 | synthetic | 正确的额外信息与幻觉的总和，需要人工审计区分；幻觉率 ≤ 此值 |
| 跨天变化处理正确率 ↑ | 30.0% | 0.6/2 | 0.0%–50.0% | 锚点近似 | synthetic | 旧信息撤下、新信息有效 |
| 新旧信息同时有效 ↓ | 1.4 |  | 1–2 | 锚点近似 | synthetic |  |
| 写入条目数  | 2.8 |  | 2–4 | 实测 | synthetic |  |
| 事实召回率·dev ↑ | 100.0% | 2/2 | 100.0%–100.0% | 锚点近似 | synthetic | 期望事实的全部锚点出现在同一条有效条目中 |
| 错误记忆率（不应出现的内容命中）·dev ↓ | 0.0% | 0/1 | 0.0%–0.0% | 锚点近似 | synthetic | 只覆盖场景列出的错误类型（第三方数据、阅读当计划、把关注写成诊断等），是幻觉率的下界 |
| 事实召回率·heldout ↑ | 40.0% | 0.8/2 | 0.0%–100.0% | 锚点近似 | synthetic | 期望事实的全部锚点出现在同一条有效条目中 |
| 错误记忆率（不应出现的内容命中）·heldout ↓ | — | 0/0 |  | 锚点近似 | synthetic | 只覆盖场景列出的错误类型（第三方数据、阅读当计划、把关注写成诊断等），是幻觉率的下界；分母为 0；5/5 次没有值 |
| 有运行失败的天数比例 ↓ | 0.0% | 0/5 | 0.0%–0.0% | 实测 | synthetic | 新管线：这一天有任一次 Agent 运行未正常结束；旧管线：整理重试 3 次仍失败的天 |
| 活动记录与场景片段对应（IoU ≥ 0.5） ↑ | 100.0% | 6/6 | 100.0%–100.0% | 合成·按构造 | synthetic | 新管线特有：活动由 Agent 从屏幕文字切分；场景片段是 GT |
| Agent 写下的活动与记忆中有有效证据关联的比例 ↑ | 100.0% | 10.8/10.8 | 100.0%–100.0% | 合成·按构造 | synthetic | 写入校验要求有证据；不是 100% 说明有写入绕过了校验或证据后来失效 |
| 命中期望事实的记忆，其证据原文含该事实的全部锚点 ↑ | 100.0% | 1.8/1.8 | 100.0%–100.0% | 锚点近似 | synthetic | 证据经活动转引时取活动的标题与摘要；锚点近似，下界 |
| 主数据库的有效记忆在导出的 Markdown 中原样可读 ↑ | 100.0% | 5.8/5.8 | 100.0%–100.0% | 合成·按构造 | synthetic | MemoryExporter → MemoryLibrary 读回；social 分区旧 Schema 读不到，不计入 |
| Agent 运行次数  | 17 |  | 17–17 | 实测 | synthetic | 引擎 claude-code:sonnet |
| Agent 运行未正常结束的比例 ↓ | 0.0% | 0/17 | 0.0%–0.0% | 实测 | synthetic | 超限、超时、失败、执行器出错都算；引擎 claude-code:sonnet |
| Agent 步数合计  | 68.6 |  | 66–74 | 实测 | synthetic |  |
| 工具调用合计  | 66.8 |  | 65–70 | 实测 | synthetic |  |
| 无效工具调用比例（参数不合格、未知工具） ↓ | 0.0% | 0/66.8 | 0.0%–0.0% | 实测 | synthetic |  |
| 输入 token 合计 ↓ | 838637 |  | 801887–917588 | 实测 | synthetic | 每步重发全部上下文，累计值；引擎 claude-code:sonnet |
| 输入 token 的缓存命中比例  | 94.7% | 794011/838637 | 94.6%–94.7% | 实测 | synthetic | 本机原生循环不报告缓存命中时为 0 |
| 输出 token 合计  | 3893.6 |  | 3653–4148 | 实测 | synthetic | Claude Code 的逐条消息 output_tokens 不可靠，只作参考 |
| Agent 运行耗时合计 ↓ | 147.0 s |  | 139.1 s–160.6 s | 实测 | synthetic | 引擎 claude-code:sonnet |
| 单次运行耗时中位数 ↓ | 8.2 s |  | 7.7 s–8.9 s | 实测 | synthetic |  |
| 写入被校验拒绝的比例  | 2.1% | 0.6/27.2 | 0.0%–3.7% | 实测 | synthetic | 原因：unknown_section 1 |
| 事实准确率（人工审计） ↑ | — |  |  | 缺失 | synthetic | 需要对本次写入逐条人工审计（明细 details/memory-report.md 与 details/memory-new-outcomes.json）；5/5 次没有值 |
| 进程内存峰值（phys_footprint） ↓ | 13 MB |  | 13 MB–14 MB | 实测 | synthetic | 云端引擎的模型不在本机，只是宿主进程 |

- 只运行了 3 个场景（--scenarios）：与完整运行不可比
- 新管线：场景片段转成每 5 分钟一次的屏幕文字（标题 + 摘要），笔记转成当天最后一段活动之后在备忘录里的输入；按正式的 GenerationPlanner 逐天运行增量与日终。
- 新管线没有单独的 General 整理步骤：runGeneral 的场景由日终运行自行决定是否写 general。
- 重复 5 次：指标为均值，samples 为每次的值
- 明细：`details/memory-report.md`，`details/memory-results.json`，`details/memory-new-outcomes.json`

## 缺失的 Ground Truth

这些指标目前没有可信的标准答案，**没有计算**，也没有用合成或推测的数据代替：

- `memory.precision.human` 事实准确率（人工审计）：需要对本次写入逐条人工审计（明细 details/memory-report.md 与 details/memory-new-outcomes.json）；5/5 次没有值
