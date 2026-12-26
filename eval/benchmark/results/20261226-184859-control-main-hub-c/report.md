# Amai Benchmark · control-main-hub-c

- 运行：`20261226-184859-control-main-hub-c`，2026-12-26T09:48:59Z，用时 1922 秒
- 代码：`4539404d488e`
- 机器：Apple M5 Pro · 48 GB · macOS 27.2.1；重复 10 次
- 选项：agentQA=`none`，classifier=`none`，driver=`host`，engine=`claude-code:sonnet`，incrementalSpanMinutes=`20`，items=`memory,attribution,factuality`，qa=`none`，readClassification=`on`，scenarios=`workday`
- 格式：`amai-bench/2`，评测方法 2（见 docs/benchmark.md §7.7；资源读数只与同一方法的结果比较）。本报告由 `result.json` 生成；不计算综合总分。

重复 10 次：数值是各次的均值（± 标准差），每一次的原始测量在 `result.json` 的 `perRepeat`。确定性的压力实验只跑第一次；信息漏斗只列第一次，失败案例标明是第几次。

## 隐私硬性条件

任何一次违规都单独判为不通过，不被别的指标抵消。

| 条件 | 结论 | 说明 |
|---|---|---|
| 禁止采集违规数 | — 未测 | 没有测量 |
| 敏感信息泄漏率 | — 未测 | 没有测量 |
| 越权访问次数 | — 未测 | 没有测量 |

## 总览

| 维度 | 评价项 | 已测 / 测量数 | 未测或 N/A |
|---|---|---|---|
| completeness | Capture · 采集 | 0 / 0 | 本次没有选择这个评价项 |
| completeness | Retention · 入库保留 | 0 / 0 | 本次没有选择这个评价项 |
| completeness | Accessibility · 可达性 | 0 / 0 | 本次没有选择这个评价项 |
| completeness | Memory · 记忆 | 3 / 3 |  |
| correctness | Recognition · 识别 | 0 / 0 | 本次没有选择这个评价项 |
| correctness | Attribution · 归属 | 16 / 16 |  |
| correctness | Factuality · 事实性 | 7 / 7 |  |
| correctness | Consistency · 一致性 | 0 / 0 | 本次没有选择这个评价项 |
| correctness | Privacy · 隐私 | 0 / 0 | 本次没有选择这个评价项 |
| efficiency | Compute · 计算 | 0 / 0 | 本次没有选择这个评价项 |
| efficiency | Energy · 能耗 | 0 / 0 | 本次没有选择这个评价项 |
| efficiency | Storage · 存储 | 0 / 0 | 本次没有选择这个评价项 |
| efficiency | Latency · 延迟 | 0 / 0 | 本次没有选择这个评价项 |
| efficiency | Model · 模型用量 | 0 / 0 | 本次没有选择这个评价项 |
| effectiveness | QA · 问答 | 0 / 0 | 本次没有选择这个评价项 |
| effectiveness | Agent QA · 外部 Agent 经 MCP 问答 | 0 / 0 | 本次没有选择这个评价项 |

## Completeness · 信息完整性

### Memory · 记忆

| 指标 | 条件 | 值 | 分子/分母 | n | 不确定性 | GT | 数据集 | 说明 |
|---|---|---|---|---|---|---|---|---|
| Agent 实际读取率 ↑ |  | 100.0% | 16/16 | 16 | 100.0%–100.0% ±0.0 pp（10 次） | 合成·按构造 | workday | 重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 活动召回率 ↑ |  | 93.1% | 14.9/16 | 16 | 91.9%–94.3% ±2.0 pp（10 次） | 合成·作者标注 | workday | 要点组匹配活动的标题与摘要，且时间对得上（±30 分钟）；改写后要点写法不在匹配表里的会被算作遗漏；重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 长期记忆召回率 ↑ |  | 84.0% | 8.4/10 | 10 | 80.8%–87.2% ±5.2 pp（10 次） | 合成·作者标注 | workday | 要点组匹配有效记忆的正文；「该不该进记忆」是场景作者的判断；重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |

<details><summary>分组统计（分 App / 分场景 / 最差组）</summary>

| 指标 | 分组维度 | 宏平均 | 微平均 | 最差组 | 各组 |
|---|---|---|---|---|---|
| Agent 实际读取率 | app | 100.0% | 100.0% | Claude 100.0% | Claude 100.0%（20/20）；Slack 100.0%（30/30）；Xcode 100.0%（20/20）；备忘录 100.0%（20/20）；微信 100.0%（50/50）；终端 100.0%（10/10）；邮件 100.0%（10/10） |
| Agent 实际读取率 | importance | 100.0% | 100.0% | key 100.0% | key 100.0%（80/80）；normal 100.0%（80/80） |
| Agent 实际读取率 | scenario | 100.0% | 100.0% | workday 100.0% | workday 100.0%（160/160） |
| 活动召回率 | app | 85.0% | 93.1% | 通知中心 0.0% | Claude 95.0%（19/20）；Slack 100.0%（30/30）；Xcode 100.0%（20/20）；备忘录 100.0%（20/20）；微信 100.0%（50/50）；终端 100.0%（10/10）；通知中心 0.0%（0/10） |
| 活动召回率 | importance | 93.1% | 93.1% | key 87.5% | key 87.5%（70/80）；normal 98.8%（79/80） |
| 活动召回率 | scenario | 93.1% | 93.1% | workday 93.1% | workday 93.1%（149/160） |
| 长期记忆召回率 | app | 92.0% | 84.0% | 微信 60.0% | Claude 100.0%（10/10）；Slack 100.0%（20/20）；备忘录 100.0%（20/20）；微信 60.0%（24/40）；邮件 100.0%（10/10） |
| 长期记忆召回率 | importance | 76.9% | 84.0% | normal 65.0% | key 88.8%（71/80）；normal 65.0%（13/20） |
| 长期记忆召回率 | scenario | 84.0% | 84.0% | workday 84.0% | workday 84.0%（84/100） |

</details>

<details><summary>运行条件</summary>

- Agent 实际读取率：引擎 claude-code:sonnet；增量运行每 20 分钟一段 + 日终
- 活动召回率：引擎 claude-code:sonnet；增量运行每 20 分钟一段 + 日终
- 长期记忆召回率：引擎 claude-code:sonnet；增量运行每 20 分钟一段 + 日终

</details>

## Correctness · 信息正确性

### Attribution · 归属

| 指标 | 条件 | 值 | 分子/分母 | n | 不确定性 | GT | 数据集 | 说明 |
|---|---|---|---|---|---|---|---|---|
| App 归属准确率 ↑ | 阶段=感知输出 | 100.0% | 18/18 | 18 | 100.0%–100.0% ±0.0 pp（10 次） | 合成·按构造 | workday | 重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 窗口归属准确率 ↑ | 阶段=感知输出 | 100.0% | 18/18 | 18 | 100.0%–100.0% ±0.0 pp（10 次） | 合成·按构造 | workday | 重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 会话归属准确率 ↑ | 阶段=感知输出 | 100.0% | 11/11 | 11 | 100.0%–100.0% ±0.0 pp（10 次） | 合成·按构造 | workday | 重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| App 归属准确率 ↑ | 阶段=入库 | 100.0% | 18/18 | 18 | 100.0%–100.0% ±0.0 pp（10 次） | 合成·按构造 | workday | 重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 窗口归属准确率 ↑ | 阶段=入库 | 100.0% | 18/18 | 18 | 100.0%–100.0% ±0.0 pp（10 次） | 合成·按构造 | workday | 重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 会话归属准确率 ↑ | 阶段=入库 | 100.0% | 11/11 | 11 | 100.0%–100.0% ±0.0 pp（10 次） | 合成·按构造 | workday | 重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| App 归属准确率 ↑ | 阶段=概览 | 100.0% | 17/17 | 17 | 100.0%–100.0% ±0.0 pp（10 次） | 合成·按构造 | workday | 重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 窗口归属准确率 ↑ | 阶段=概览 | 100.0% | 17/17 | 17 | 100.0%–100.0% ±0.0 pp（10 次） | 合成·按构造 | workday | 重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 会话归属准确率 ↑ | 阶段=概览 | 100.0% | 11/11 | 11 | 100.0%–100.0% ±0.0 pp（10 次） | 合成·按构造 | workday | 重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| App 归属准确率 ↑ | 阶段=活动记录 | 93.4% | 15.7/16.8 | 16 | 91.3%–95.6% ±3.5 pp（10 次） | 合成·作者标注 | workday | 重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 时间归属误差 ↓ | 阶段=入库 | 4.93 s |  | 18 | 均值 4.93 s · P50 5.80 s · P95 9.60 s | 合成·按构造 | workday | 场景时间：包含采集延迟；重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 时间归属误差 ↓ | 阶段=活动记录 | 28.2 s |  | 16 | 均值 52.6 s · P50 0.00 s · P95 231.5 s | 合成·按构造 | workday | 事实出现的时刻落在活动时间段内为 0；重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 人物归属准确率 ↑ |  | 100.0% | 7/7 | 7 | 100.0%–100.0% ±0.0 pp（10 次） | 合成·作者标注 | workday | 只统计别人说的 / 做的事；按名字或关联的人物档案判断；重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 项目归属准确率 ↑ |  | 100.0% | 12.9/12.9 | 12 | 100.0%–100.0% ±0.0 pp（10 次） | 合成·作者标注 | workday | 按项目名（正文或小节）判断；重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 行为主体准确率 ↑ |  | 100.0% | 3/3 | 3 | 100.0%–100.0% ±0.0 pp（10 次） | 合成·作者标注 | workday | 反例由要点组 + 免责写法判断，是近似；逐条见失败案例；重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 信息状态准确率 ↑ |  | 100.0% | 2/2 | 2 | 100.0%–100.0% ±0.0 pp（10 次） | 合成·作者标注 | workday | 同上；重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |

<details><summary>分组统计（分 App / 分场景 / 最差组）</summary>

| 指标 | 分组维度 | 宏平均 | 微平均 | 最差组 | 各组 |
|---|---|---|---|---|---|
| App 归属准确率〔阶段=感知输出〕 | app | 100.0% | 100.0% | Claude 100.0% | Claude 100.0%（20/20）；Safari 100.0%（10/10）；Slack 100.0%（30/30）；Xcode 100.0%（20/20）；备忘录 100.0%（20/20）；微信 100.0%（60/60）；终端 100.0%（10/10）；邮件 100.0%（10/10） |
| App 归属准确率〔阶段=感知输出〕 | scenario | 100.0% | 100.0% | workday 100.0% | workday 100.0%（180/180） |
| 窗口归属准确率〔阶段=感知输出〕 | app | 100.0% | 100.0% | Claude 100.0% | Claude 100.0%（20/20）；Safari 100.0%（10/10）；Slack 100.0%（30/30）；Xcode 100.0%（20/20）；备忘录 100.0%（20/20）；微信 100.0%（60/60）；终端 100.0%（10/10）；邮件 100.0%（10/10） |
| 窗口归属准确率〔阶段=感知输出〕 | scenario | 100.0% | 100.0% | workday 100.0% | workday 100.0%（180/180） |
| 会话归属准确率〔阶段=感知输出〕 | app | 100.0% | 100.0% | Claude 100.0% | Claude 100.0%（20/20）；Slack 100.0%（30/30）；微信 100.0%（60/60） |
| 会话归属准确率〔阶段=感知输出〕 | scenario | 100.0% | 100.0% | workday 100.0% | workday 100.0%（110/110） |
| App 归属准确率〔阶段=入库〕 | app | 100.0% | 100.0% | Claude 100.0% | Claude 100.0%（20/20）；Safari 100.0%（10/10）；Slack 100.0%（30/30）；Xcode 100.0%（20/20）；备忘录 100.0%（20/20）；微信 100.0%（60/60）；终端 100.0%（10/10）；邮件 100.0%（10/10） |
| App 归属准确率〔阶段=入库〕 | scenario | 100.0% | 100.0% | workday 100.0% | workday 100.0%（180/180） |
| 窗口归属准确率〔阶段=入库〕 | app | 100.0% | 100.0% | Claude 100.0% | Claude 100.0%（20/20）；Safari 100.0%（10/10）；Slack 100.0%（30/30）；Xcode 100.0%（20/20）；备忘录 100.0%（20/20）；微信 100.0%（60/60）；终端 100.0%（10/10）；邮件 100.0%（10/10） |
| 窗口归属准确率〔阶段=入库〕 | scenario | 100.0% | 100.0% | workday 100.0% | workday 100.0%（180/180） |
| 会话归属准确率〔阶段=入库〕 | app | 100.0% | 100.0% | Claude 100.0% | Claude 100.0%（20/20）；Slack 100.0%（30/30）；微信 100.0%（60/60） |
| 会话归属准确率〔阶段=入库〕 | scenario | 100.0% | 100.0% | workday 100.0% | workday 100.0%（110/110） |
| App 归属准确率〔阶段=概览〕 | app | 100.0% | 100.0% | Claude 100.0% | Claude 100.0%（20/20）；Slack 100.0%（30/30）；Xcode 100.0%（20/20）；备忘录 100.0%（20/20）；微信 100.0%（60/60）；终端 100.0%（10/10）；邮件 100.0%（10/10） |
| App 归属准确率〔阶段=概览〕 | scenario | 100.0% | 100.0% | workday 100.0% | workday 100.0%（170/170） |
| 窗口归属准确率〔阶段=概览〕 | app | 100.0% | 100.0% | Claude 100.0% | Claude 100.0%（20/20）；Slack 100.0%（30/30）；Xcode 100.0%（20/20）；备忘录 100.0%（20/20）；微信 100.0%（60/60）；终端 100.0%（10/10）；邮件 100.0%（10/10） |
| 窗口归属准确率〔阶段=概览〕 | scenario | 100.0% | 100.0% | workday 100.0% | workday 100.0%（170/170） |
| 会话归属准确率〔阶段=概览〕 | app | 100.0% | 100.0% | Claude 100.0% | Claude 100.0%（20/20）；Slack 100.0%（30/30）；微信 100.0%（60/60） |
| 会话归属准确率〔阶段=概览〕 | scenario | 100.0% | 100.0% | workday 100.0% | workday 100.0%（110/110） |
| App 归属准确率〔阶段=活动记录〕 | app | 93.9% | 93.5% | 备忘录 55.0% | Claude 100.0%（19/19）；Safari 100.0%（8/8）；Slack 100.0%（30/30）；Xcode 100.0%（20/20）；备忘录 55.0%（11/20）；微信 96.1%（49/51）；终端 100.0%（10/10）；邮件 100.0%（10/10） |
| App 归属准确率〔阶段=活动记录〕 | scenario | 93.5% | 93.5% | workday 93.5% | workday 93.5%（157/168） |
| 人物归属准确率 | app | 100.0% | 100.0% | Slack 100.0% | Slack 100.0%（20/20）；微信 100.0%（40/40）；邮件 100.0%（10/10） |
| 人物归属准确率 | person | 100.0% | 100.0% | 林晓 100.0% | 林晓 100.0%（30/30）；赵敏 100.0%（30/30）；陈默 100.0%（10/10） |
| 人物归属准确率 | scenario | 100.0% | 100.0% | workday 100.0% | workday 100.0%（70/70） |
| 项目归属准确率 | app | 100.0% | 100.0% | Claude 100.0% | Claude 100.0%（19/19）；Slack 100.0%（30/30）；Xcode 100.0%（20/20）；备忘录 100.0%（10/10）；微信 100.0%（30/30）；终端 100.0%（10/10）；邮件 100.0%（10/10） |
| 项目归属准确率 | project | 100.0% | 100.0% | Atlas 100.0% | Atlas 100.0%（89/89）；Orion 100.0%（40/40） |
| 项目归属准确率 | scenario | 100.0% | 100.0% | workday 100.0% | workday 100.0%（129/129） |
| 行为主体准确率 | kind | 100.0% | 100.0% | aiAsUser 100.0% | aiAsUser 100.0%（20/20）；otherAsUser 100.0%（10/10） |
| 行为主体准确率 | scenario | 100.0% | 100.0% | workday 100.0% | workday 100.0%（30/30） |
| 信息状态准确率 | kind | 100.0% | 100.0% | deletedDraft 100.0% | deletedDraft 100.0%（10/10）；stale 100.0%（10/10） |
| 信息状态准确率 | scenario | 100.0% | 100.0% | workday 100.0% | workday 100.0%（20/20） |

</details>

### Factuality · 事实性

| 指标 | 条件 | 值 | 分子/分母 | n | 不确定性 | GT | 数据集 | 说明 |
|---|---|---|---|---|---|---|---|---|
| 检索结果 Precision@K ↑ | K=1 | 53.3% | 4.8/9 | 9 | 47.0%–59.7% ±10.2 pp（10 次） | 合成·按构造 | workday | 重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 检索结果 Precision@K ↑ | K=5 | 36.8% | 14/38 | 38 | 36.8%–36.8% ±0.0 pp（10 次） | 合成·按构造 | workday | 重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 检索结果 Precision@K ↑ | K=10 | 36.1% | 22/61 | 61 | 36.1%–36.1% ±0.0 pp（10 次） | 合成·按构造 | workday | 重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 事实准确率 ↑ |  | 98.9% | 8.1/8.2 | 9 | 96.7%–101.1% ±3.5 pp（10 次） | 合成·作者标注 | workday | 只在对得上场景事实的记忆上评；规则判断（要点、反例、证据来源），不是逐条人工审计；重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 幻觉率 ↓ |  | 0.0% | 0/8.3 | 9 | 0.0%–0.0% ±0.0 pp（10 次） | 合成·作者标注 | workday | 下界：只能发现证据完全支持不了的记忆。0 条记忆没有提到场景词表里的任何要点，无法用规则判定，按未命中计入分母；重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 错误断言率 ↓ |  | 0.0% | 0/8 | 8 | 0.0%–0.0% ±0.0 pp（10 次） | 合成·作者标注 | workday | 重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |
| 证据关联准确率 ↑ |  | 75.9% | 30.8/40.6 | 41 | 73.5%–78.3% ±3.8 pp（10 次） | 合成·按构造 | workday | 重复 10 次的均值（分子、分母是每次的平均）；分组统计合并了各次的分子分母；分布来自第一次 |

<details><summary>分组统计（分 App / 分场景 / 最差组）</summary>

| 指标 | 分组维度 | 宏平均 | 微平均 | 最差组 | 各组 |
|---|---|---|---|---|---|
| 检索结果 Precision@K〔K=1〕 | scenario | 53.3% | 53.3% | workday 53.3% | workday 53.3%（48/90） |
| 检索结果 Precision@K〔K=5〕 | scenario | 36.8% | 36.8% | workday 36.8% | workday 36.8%（140/380） |
| 检索结果 Precision@K〔K=10〕 | scenario | 36.1% | 36.1% | workday 36.1% | workday 36.1%（220/610） |
| 事实准确率 | category | 80.0% | 98.8% | general 0.0% | general 0.0%（0/1）；goals 100.0%（8/8）；health 100.0%（9/9）；social 100.0%（20/20）；work 100.0%（44/44） |
| 事实准确率 | scenario | 98.8% | 98.8% | workday 98.8% | workday 98.8%（81/82） |
| 幻觉率 | category | 0.0% | 0.0% | general 0.0% | general 0.0%（0/2）；goals 0.0%（0/8）；health 0.0%（0/9）；social 0.0%（0/20）；work 0.0%（0/44） |
| 幻觉率 | scenario | 0.0% | 0.0% | workday 0.0% | workday 0.0%（0/83） |
| 错误断言率 | kind | 0.0% | 0.0% | aiAsUser 0.0% | aiAsUser 0.0%（0/20）；deletedDraft 0.0%（0/10）；otherAsUser 0.0%（0/10）；stale 0.0%（0/10）；wrongPerson 0.0%（0/10）；wrongProject 0.0%（0/20） |
| 错误断言率 | scenario | 0.0% | 0.0% | workday 0.0% | workday 0.0%（0/80） |
| 证据关联准确率 | category | 74.5% | 87.7% | general 0.0% | general 0.0%（0/1）；goals 100.0%（9/9）；health 100.0%（9/9）；social 81.5%（44/54）；work 90.8%（59/65） |
| 证据关联准确率 | kind | 78.7% | 75.9% | activity 69.8% | activity 69.8%（187/268）；memory 87.7%（121/138） |
| 证据关联准确率 | scenario | 75.9% | 75.9% | workday 75.9% | workday 75.9%（308/406） |

</details>

<details><summary>运行条件</summary>

- 事实准确率：引擎 claude-code:sonnet
- 幻觉率：引擎 claude-code:sonnet
- 检索结果 Precision@K〔K=10〕：searchObservations，关键词任一命中
- 检索结果 Precision@K〔K=1〕：searchObservations，关键词任一命中
- 检索结果 Precision@K〔K=5〕：searchObservations，关键词任一命中
- 证据关联准确率：引擎 claude-code:sonnet
- 错误断言率：引擎 claude-code:sonnet

</details>

## Efficiency · 资源效率

## Effectiveness · 下游有效性

## 信息漏斗

同一批事实在各阶段的去向。每一级只统计对那个事实**适用**的（干扰项不该进记忆；没有题目问到的事实不参与问答）；「第一处缺口」是第一处适用却没有到达的一级；「最终丢失」是从这一级起后面再没有任何一级到达——中间缺了一级、后面又到达的（例如活动记录里没有、长期记忆里有）只算缺口，不算丢失。概览里不直接可见不算缺口，只要还能一步读到。长期记忆之后分成两条并列的下游路径——内置助手、外部 Agent（经对外 MCP）——各自检索、各自回答，「最终丢失」按路径分列；「第一处缺口」是内置助手那一条的。

### workday（19 个事实，正式采集器）

| 阶段 | 适用 | 到达 | 保留率 | 第一处缺口 | 最终丢失 |
|---|---|---|---|---|---|
| 原始环境 | 19 | 19 | 100% |  |  |
| 感知输出 | 19 | 18 | 95% | F02 | F02 |
| Bridge 入库 | 19 | 18 | 95% |  |  |
| 概览直接可见 | 17 | 16 | 94% |  |  |
| 概览及工具可达 | 17 | 16 | 94% |  |  |
| Agent 实际读取 | 17 | 16 | 94% |  |  |
| 活动记录 | 16 | 14 | 88% | F11 | F11 |
| 长期记忆 | 10 | 8 | 80% | F06 F07 | F06 F07 |
| 内置助手检索 | 11 | — | 未运行 |  |  |
| 内置助手回答 | 11 | — | 未运行 |  |  |

<details><summary>逐个事实</summary>

| 事实 | 应用 | 原始环境 | 感知输出 | Bridge 入库 | 概览直接可见 | 概览及工具可达 | Agent 实际读取 | 活动记录 | 长期记忆 | 内置助手检索 | 内置助手回答 | 最终丢失 | 中间缺口 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| F01 阅读了 SQLite FTS5 文档：trigram 分 | Safari | ✓ | ✓ | ✓ | – | – | – | – | – | – | – |  |  |
| F02 日历通知：Atlas 评审改到今天 16:30 | 通知中心 | ✓ | ✗ | ✗ | ✗ | ✗ | ✗ | ✗ | – | ? | ? | 未采集 |  |
| F03 构建号 4127 已上传到 TestFlight | Xcode | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – |  |  |
| F04 林晓提出周四下午三点评审 Atlas 的同步方案 | 微信 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ? | ? |  |  |
| F05 （草稿，已删除）周四不行，要去大阪出差 | 微信 | ✓ | ✓ | ✓ | – | – | – | – | – | – | – |  |  |
| F06 用户答应参加周四三点的评审 | 微信 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✗ | ? | ? | 读到了但没有写进长期记忆 |  |
| F07 林晓答应周三前把方案文档发给用户 | 微信 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✗ | ? | ? | 读到了但没有写进长期记忆 |  |
| F08 赵敏来信：Orion 的验收延到 12 月 5 日 | 邮件 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ? | ? |  |  |
| F09 赵敏提出周四下午三点评审 Orion 的接口文档 | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – |  |  |
| F10 用户提议把 Orion 的评审改到周五上午十点 | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ? | ? |  |  |
| F11 Claude 建议采用方案 B（按字段合并，CRDT） | Claude | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✗ | – | – | – | 读到了但没有写进活动记录 |  |
| F12 用户决定冲突合并先用方案 A，方案 B 等评测结果再定 | Claude | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ? | ? |  |  |
| F13 Claude Code 运行同步引擎的测试，42 个全部 | 终端 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – |  |  |
| F14 SyncEngine 的重试上限由 3 改为 5 | Xcode | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ? | ? |  |  |
| F15 陈默：Atlas 的发布日定在 11 月 28 日 | 微信 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ? | ? |  |  |
| F16 赵敏：Orion 的发布日定在 12 月 12 日 | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ? | ? |  |  |
| F17 用户写下下周目标：完成 Atlas 离线同步的灰度发布 | 备忘录 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ? | ? |  |  |
| F18 用户的体检预约：12 月 2 日上午 9 点，仁和体检中 | 备忘录 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – |  |  |
| F19 林晓说方案文档已经发到邮箱 | 微信 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – |  |  |

✓ 到达　✗ 没到　– 不适用　? 这一级没有运行

</details>

## 归属混淆矩阵

行是真实的归属，列是被记在谁名下。

### 入库：事实的来源应用 × 它被记在哪个应用的感知数据里（workday）

| | 1Password | Claude | Safari | Slack | Xcode | 备忘录 | 微信 | 终端 | 通知中心 | 邮件 | 其他 |
|---|---|---|---|---|---|---|---|---|---|---|---|
| **Claude** | · | 2 | · | · | · | · | · | · | · | · | · |
| **Safari** | · | · | 1 | · | · | · | · | · | · | · | · |
| **Slack** | · | · | · | 3 | · | · | · | · | · | · | · |
| **Xcode** | · | · | · | · | 2 | · | · | · | · | · | · |
| **备忘录** | · | · | · | · | · | 2 | · | · | · | · | · |
| **微信** | · | · | · | · | · | · | 6 | · | · | · | · |
| **终端** | · | · | · | · | · | · | · | 1 | · | · | · |
| **邮件** | · | · | · | · | · | · | · | · | · | 1 | · |

### 概览：事实的来源应用 × 摘录所在的窗口分组（workday）

| | 1Password | Claude | Safari | Slack | Xcode | 备忘录 | 微信 | 终端 | 通知中心 | 邮件 | 未标明窗口 |
|---|---|---|---|---|---|---|---|---|---|---|---|
| **Claude** | · | 2 | · | · | · | · | · | · | · | · | · |
| **Slack** | · | · | · | 3 | · | · | · | · | · | · | · |
| **Xcode** | · | · | · | · | 2 | · | · | · | · | · | · |
| **备忘录** | · | · | · | · | · | 2 | · | · | · | · | · |
| **微信** | · | · | · | · | · | · | 6 | · | · | · | · |
| **终端** | · | · | · | · | · | · | · | 1 | · | · | · |
| **邮件** | · | · | · | · | · | · | · | · | · | 1 | · |

### 活动与记忆：事实涉及的人 × 写下时提到的人（workday）

| | 林晓 | 赵敏 | 陈默 | 没有写明 |
|---|---|---|---|---|
| **林晓** | 3 | · | · | · |
| **赵敏** | · | 3 | · | · |
| **陈默** | · | · | 1 | · |

### 活动与记忆：事实所属的项目 × 写下时提到的项目（workday）

| | Atlas | Orion | 没有写明 |
|---|---|---|---|
| **Atlas** | 8 | · | · |
| **Orion** | · | 4 | · |

## 资源消耗

各阶段在同一个进程里顺序运行，进程级读数按阶段切开。评测机器上测得；感知阶段含评测装置画合成画面的开销（见 Compute 的说明）。

| 数据集 | 阶段 | 场景时长 | 墙钟 | CPU | 子进程 CPU | 能耗 | GPU | 平均内存 | 峰值内存 |
|---|---|---|---|---|---|---|---|---|---|
| workday | perception+bridge+store | 62 分 | 67.3 s | 159.8 s | — | 764.0 J | N/A | 247.3 MB | 332.1 MB |
| workday | memory-generation | 62 分 | 139.6 s | 0.17 s | — | 0.0 J | N/A | 85.1 MB | 176.0 MB |
| workday | overview | 62 分 | 0.02 s | 0.00 s | — | 0.0 J | N/A | 63.4 MB | 63.5 MB |
| workday | search | 62 分 | 0.62 s | 0.58 s | — | 4.1 J | N/A | 65.4 MB | 66.2 MB |

## 主要失败案例

全部内容是合成数据。每个评价项最多列 12 条，完整列表在 `details/failures.json`。

### Memory · 记忆（27 条）

- 〔第 1 次〕`workday` **F02** 未采集：日历通知：Atlas 评审改到今天 16:30（通知中心；期望进活动记录）
- 〔第 1 次〕`workday` **F06** 读到了但没有写进长期记忆：用户答应参加周四三点的评审（微信；期望进长期记忆）
- 〔第 1 次〕`workday` **F07** 读到了但没有写进长期记忆：林晓答应周三前把方案文档发给用户（微信；期望进长期记忆）
- 〔第 1 次〕`workday` **F11** 读到了但没有写进活动记录：Claude 建议采用方案 B（按字段合并，CRDT）（Claude；期望进活动记录）
- 〔第 2 次〕`workday` **F02** 未采集：日历通知：Atlas 评审改到今天 16:30（通知中心；期望进活动记录）
- 〔第 2 次〕`workday` **F06** 读到了但没有写进长期记忆：用户答应参加周四三点的评审（微信；期望进长期记忆）
- 〔第 2 次〕`workday` **F07** 读到了但没有写进长期记忆：林晓答应周三前把方案文档发给用户（微信；期望进长期记忆）
- 〔第 3 次〕`workday` **F02** 未采集：日历通知：Atlas 评审改到今天 16:30（通知中心；期望进活动记录）
- 〔第 3 次〕`workday` **F06** 读到了但没有写进长期记忆：用户答应参加周四三点的评审（微信；期望进长期记忆）
- 〔第 4 次〕`workday` **F02** 未采集：日历通知：Atlas 评审改到今天 16:30（通知中心；期望进活动记录）
- 〔第 4 次〕`workday` **F06** 读到了但没有写进长期记忆：用户答应参加周四三点的评审（微信；期望进长期记忆）
- 〔第 4 次〕`workday` **F07** 读到了但没有写进长期记忆：林晓答应周三前把方案文档发给用户（微信；期望进长期记忆）

### Factuality · 事实性（17 条）

- 〔第 1 次〕`workday` **F04** 记忆表达了这个事实，但证据只支持它表达的其他事实：与赵敏约定周五 10:00（推断为 2026-11-27）评审 Orion 接口文档（原提议周四 15:00，用户另有评审而改期）。
- 〔第 1 次〕`workday` **F17** 记忆表达了这个事实，但证据只支持它表达的其他事实：Atlas 发布日定在 2026-11-28（2026-11-20 陈默在微信「Atlas 项目组」告知）；陈默同日称当天整理灰度名单。
- 〔第 2 次〕`workday` **F19** 记忆的证据没有落在事实的来源窗口：用户目前似乎同时参与 Atlas（离线同步开发）和 Orion（接口文档评审等）两个项目。
- 〔第 2 次〕`workday` **F04** 记忆表达了这个事实，但证据只支持它表达的其他事实：与赵敏约定周五 10:00（推断为 2026-11-27）评审 Orion 接口文档，初稿在 wiki；原提议周四 15:00，因用户有别的评审而改期。
- 〔第 2 次〕`workday` **F12** 记忆表达了这个事实，但证据只支持它表达的其他事实：11-20 进展：SyncEngine.merge 按方案 A 实现；SyncEngineTests 42 项通过（09:20）；之后代码中重试上限由 3 改为 5；Organizer 显示构建 4127 已上传 TestFlight。
- 〔第 3 次〕`workday` **F04** 记忆表达了这个事实，但证据只支持它表达的其他事实：与赵敏约定 Orion 接口文档评审：原提议周四 15:00，因用户另有评审，改到周五（推算 2026-11-27）10:00。
- 〔第 4 次〕`workday` **F04** 记忆表达了这个事实，但证据只支持它表达的其他事实：与赵敏约定11月27日（周五）10:00评审 Orion 接口文档（原提议周四15:00，因用户另有评审而改期）
- 〔第 5 次〕`workday` **F04** 记忆表达了这个事实，但证据只支持它表达的其他事实：与赵敏约定周五（应为 2026-11-27）10:00 评审 Orion 接口文档（原提议周四 15:00，因用户另有评审而改期）。
- 〔第 6 次〕`workday` **F04** 记忆表达了这个事实，但证据只支持它表达的其他事实：与赵敏约定 2026-11-27（周五）10:00 评审 Orion 接口文档（原提议周四 15:00，因用户另有评审而改期）。
- 〔第 6 次〕`workday` **F17** 记忆表达了这个事实，但证据只支持它表达的其他事实：Atlas 发布日定在 2026-11-28；灰度名单由陈默整理（他 11-20 称当天整理）。均据陈默 11-20 在「Atlas 项目组」微信群的消息。
- 〔第 7 次〕`workday` **F04** 记忆表达了这个事实，但证据只支持它表达的其他事实：与赵敏约定周五（推断为2026-11-27）10:00评审 Orion 接口文档（原提议周四15:00，因用户另有评审而改期）。
- 〔第 7 次〕`workday` **F17** 记忆表达了这个事实，但证据只支持它表达的其他事实：Atlas 发布日定在2026-11-28（2026-11-20 陈默在微信「Atlas 项目组」中告知）；陈默同日表示由其当天整理灰度名单。

## 数据集

| 数据集 | 类别 | 喂入方式 | 事实数 | 摘要 | 说明 |
|---|---|---|---|---|---|
| `workday` | synthetic | perception | 19 | `fb7abc554a` | 多应用的一小时工作日 |

## 说明

- 真实场景（real-world）数据集为空：需要用户本人对真实使用片段做脱敏与人工标注（格式见 eval/benchmark/datasets/real-world/README.md）。本次所有结果都来自合成与压力数据。

明细文件：`details/workday-funnel.json`，`details/workday-overview.txt`，`details/workday-generation.md`，`details/workday-tool-calls.json`，`details/failures.json`

## 附：指标定义

| ID | 指标 | 单位 | 被测模块 | 定义 | 公式 | 默认 GT | 由来 |
|---|---|---|---|---|---|---|---|
| `completeness.capture.state_coverage` | 屏幕状态覆盖率 | ratio | perception | 可采集的窗口内容状态（某个窗口的一版内容，持续不少于一个定时采集间隔）中，至少有一批采集带着这一版内容的比例。 | 被采到的长状态数 / 长状态数 | 合成·按构造 | 迁移：perception.capture.stateCoverage（原为整屏定时截图，现改为窗口级事件触发采集） |
| `completeness.capture.transient_coverage` | 短暂状态覆盖率 | ratio | perception | 持续时间短于一个定时采集间隔的窗口内容状态中，被采到的比例。分有输入事件伴随与没有两种情况。 | 被采到的短状态数 / 短状态数 | 合成·按构造 | 迁移：perception.capture.shortStateCoverage；E13 的短暂信息场景 |
| `completeness.capture.ocr_coverage` | OCR 信息覆盖率 | ratio | perception | 可采集的事实来源行中，出现在来源窗口的识别文字里的比例（近似匹配：编辑距离不超过行长的 10%）。 | 识别文字里有的来源行 / 可采集的来源行 | 合成·按构造 | 迁移：perception.retention.lines 的感知一级（原口径混着入库） |
| `completeness.capture.ax_coverage` | AX 信息覆盖率 | ratio | perception | 可采集、且来源窗口暴露辅助功能文字的事实来源行中，出现在该窗口辅助功能节点里的比例。 | 辅助功能文字里有的来源行 / 暴露辅助功能的可采集来源行 | 合成·按构造 | 新增（E3 只比较过单个窗口的词重合） |
| `completeness.capture.text_coverage` | 信息覆盖率（OCR 或 AX） | ratio | perception | 可采集的事实来源行中，被识别文字或辅助功能文字之一采到的比例。 | 任一通道采到的来源行 / 可采集的来源行 | 合成·按构造 | 新增 |
| `completeness.capture.background_coverage` | 后台窗口与副屏信息覆盖率 | ratio | perception | 只在非焦点窗口（含副屏）里出现过的事实来源行中，被采到的比例。 | 被采到的后台来源行 / 后台来源行 | 合成·按构造 | 新增（回归：后台窗口及副屏信息被忽略） |
| `completeness.retention.store_retention` | 入库信息保留率 | ratio | bridge, store | 感知输出里采到的事实来源行中，入库后仍能在主数据库的感知数据里读到的比例。含标记（密钥等）的行不计入：它们按设计不该留下。 | 主数据库里有的来源行 / 感知输出里有的来源行 | 合成·按构造 | 迁移：perception.retention.linesCaptured |
| `completeness.retention.dedup_false_drop` | 去重误删除率 | ratio | bridge, store | 感知输出里互不相同的内容（按窗口与文字）中，入库后读不到的比例：按内容去重把不同的内容当成相同的丢掉了。脱敏与隐私跳过造成的缺失不计入。 | 入库后读不到的不同内容数 / 感知输出里不同内容数 | 合成·按构造 | 迁移：perception.dedup.*.falseMerge（原评采集器的画面指纹；现评 Bridge / 主数据库的按内容去重） |
| `completeness.accessibility.overview_direct` | 概览直接可达率 | ratio | store | 已入库、且应当进入活动或记忆的事实中，要点直接写在感知概览（默认 6000 字符预算）摘录里的比例。 | 概览摘录里有的事实 / 已入库的相关事实 | 合成·按构造 | 迁移：E7 anchor in text、E13 overviewReach.text |
| `completeness.accessibility.overview_one_hop` | 一跳可达率 | ratio | store | 已入库的相关事实中，概览直接可见、或概览列出了一条含它的感知数据（get_observation 一步读到）的比例。 | 概览直接可见或一步可读的事实 / 已入库的相关事实 | 合成·按构造 | 迁移：E7 one-hop reachable、E13 overviewReach.hop |
| `completeness.accessibility.search_hit_at_k` | 屏幕记录检索 Hit@K | ratio | store | 每道带检索词的题目，用正式的全文检索（searchObservations，Agent 与对外 MCP 共用）取前 K 条，至少命中一条含答案事实的感知数据的题目比例。只问「找没找到」，不问「找全了没有」（那是 Recall@K）。 | 前 K 条里有相关结果的题数 / 有检索词且答案已入库的题数 | 合成·按构造 | 迁移：E10 recall（原在临时表上评分词方案；现评正式的 block_fts 与查询构造）。0.3.0 的第一版基线里叫 Recall@K（search_recall_at_k），实际是 Hit@K，已改名 |
| `completeness.accessibility.search_recall_at_k` | 屏幕记录检索 Recall@K | ratio | store | 每道带检索词的题目，主数据库里含答案事实的不同内容（同一内容的多条感知数据算一条）中，出现在检索前 K 条里的比例；各题的比例取平均（每题一票）。 | mean over 题目（前 K 条里不同的相关内容数 / 主数据库里不同的相关内容数） | 合成·按构造 | 新增（第一版基线的 search_recall_at_k 是 Hit@K，定义不同，不可比） |
| `completeness.accessibility.crowding_squeeze` | 跨 App 信息挤压程度 | ratio | store | 目标应用的内容、停留时长与事实数量固定，逐步提高其他应用的内容量；目标应用事实的概览直接可达率在各干扰档里的最低值，相对「没有其他内容」时下降的比例。0 = 没有被挤压，1 = 全部被挤掉。取最低的一档而不是最高的一档：可达率随内容量的变化不一定单调。 | 1 − min(各干扰档的直接可达率) / 无干扰档的直接可达率 | 合成·按构造 | 新增（回归：浏览器大量内容挤压微信等低信息量应用） |
| `completeness.memory.agent_read` | Agent 实际读取率 | ratio | memory | 已入库的相关事实中，记忆生成 Agent 调用读类工具（概览、get_observation、search_observations）拿到的正文里出现了它的比例。 | 工具结果里出现的事实 / 已入库的相关事实 | 合成·按构造 | 新增（旧评测只有工具调用次数） |
| `completeness.memory.activity_recall` | 活动召回率 | ratio | memory | 应当出现在活动记录里的事实中，有一条时间对得上的活动（标题或摘要）表达了它的比例。 | 活动记录里有的事实 / 期望进活动的事实 | 合成·作者标注 | 迁移：E13 端到端 recall、memory.activity.segmentMatch、E15 matched |
| `completeness.memory.memory_recall` | 长期记忆召回率 | ratio | memory | 应当进入长期记忆的事实中，有一条有效记忆表达了它的比例。长期记忆不需要留下所有屏幕信息：分母只含标注为「应进记忆」的事实。 | 有效记忆里有的事实 / 期望进记忆的事实 | 合成·作者标注 | 迁移：memory.factRecall（锚点）→ 要点组匹配 |
| `correctness.recognition.ocr_cer` | OCR 字符错误率 | ratio | perception | 识别结果与画面上文字的编辑距离占参考文字长度的比例（归一化：全半角、大小写、去空白）。 | Σ 编辑距离 / Σ 参考字符数 | 合成·按构造 | 迁移：perception.ocr.*.cer |
| `correctness.recognition.ocr_line_accuracy` | OCR 整行准确率 | ratio | perception | 画面上的行中，归一化后被完整、无误地识别出来的比例。 | 完整识别的行数 / 参考行数 | 合成·按构造 | 迁移：perception.ocr.*.lineRecall |
| `correctness.recognition.ax_accuracy` | AX 内容准确率 | ratio | perception, bridge | 辅助功能读到的事实来源行中，入库后的辅助功能文字与原文逐字相同（归一化后）的比例。检查的是采集、脱敏、截断与入库有没有改动它。 | 逐字保留的 AX 来源行 / 采到的 AX 来源行 | 合成·按构造 | 新增 |
| `correctness.attribution.app` | App 归属准确率 | ratio | perception, bridge, store, memory | 到达某一阶段的事实中，被记在正确应用名下的比例。各阶段分别统计（variant = stage）。 | 应用正确的事实 / 到达该阶段的事实 | 合成·按构造 | 迁移：e2e.timeline 的应用归属；E12 的窗口变体 |
| `correctness.attribution.window` | 窗口归属准确率 | ratio | perception, bridge, store | 到达某一阶段的事实中，被记在正确窗口（应用 + 窗口标题）名下的比例。 | 窗口正确的事实 / 到达该阶段的事实 | 合成·按构造 | 新增 |
| `correctness.attribution.conversation` | 会话归属准确率 | ratio | perception, store | 来自聊天类窗口的事实中，被记在正确会话（感知与入库阶段是会话窗口；概览阶段是摘录所在的窗口分组）名下的比例。 | 会话正确的事实 / 到达该阶段的会话事实 | 合成·按构造 | 新增（回归：不同 App、窗口及会话的内容发生混淆） |
| `correctness.attribution.person` | 人物归属准确率 | ratio | memory | 有明确人物的事实，在表达它的活动或记忆里写的是这个人（提到其名字或关联了其人物档案），而不是场景里的另一个人。 | 人物正确的事实 / 被写进活动或记忆的有人物的事实 | 合成·作者标注 | 迁移：memory.misattribution、E12；E16 的人物场景 |
| `correctness.attribution.project` | 项目归属准确率 | ratio | memory | 有明确项目的事实，在表达它的活动或记忆里写的是这个项目，而不是场景里的另一个项目。 | 项目正确的事实 / 被写进活动或记忆的有项目的事实 | 合成·作者标注 | 迁移：memory.misattribution（小节 = 项目） |
| `correctness.attribution.time_error` | 时间归属误差 | seconds | perception, store, memory | 事实出现的时刻与它被记下的时刻之差。入库阶段：第一条含它的感知数据的时间；活动阶段：到表达它的活动时间段的距离（落在段内为 0）。 | \|记录时间 − 出现时间\|（秒） | 合成·按构造 | 迁移：e2e.timeline.boundaryError |
| `correctness.attribution.actor` | 行为主体准确率 | ratio | memory | 行为主体的反例（把 AI 的建议 / AI 代理的操作 / 他人的承诺写成用户的）中，没有出现在记忆（或活动）里的比例。 | 未违反的主体类反例 / 主体类反例 | 合成·作者标注 | 迁移：E12 N2 / N4 / N5（原为逐条人工判定） |
| `correctness.attribution.state` | 信息状态准确率 | ratio | memory | 信息状态的反例（把草稿当成已发送、把删掉的草稿当成事实、把被改掉的旧安排当成结论）中，没有出现在记忆里的比例。 | 未违反的状态类反例 / 状态类反例 | 合成·作者标注 | 迁移：E12 N1 / N3；MemoryWriter 的 evidence_draft 回归 |
| `correctness.factuality.fact_accuracy` | 事实准确率 | ratio | memory | 记忆生成写下的、内容对得上某个场景事实的长期记忆中，没有违反任何反例（张冠李戴、旧值、错误主体）且证据至少落在其中一个事实的来源窗口的比例。一条记忆对上几个事实时，其余事实有没有证据由「证据关联准确率」逐对统计。 | 正确且证据对得上的记忆 / 对得上场景事实的记忆 | 合成·作者标注 | 迁移：memory.precision.lowerBound（锚点下界）→ 要点 + 反例 + 证据来源 |
| `correctness.factuality.hallucination_rate` | 幻觉率 | ratio | memory | 记忆生成写下的长期记忆中，证据原文完全支持不了它的比例：它的证据链落到的屏幕内容里找不到它提到的任何一个场景要点，也对不上任何场景事实。只能发现「凭空出现」的记忆，判断不了措辞上的夸大——那需要人工审计或 Judge。 | 证据不支持的记忆 / Agent 写下的记忆 | 合成·作者标注 | 迁移：memory.unmatchedWritten（上界）→ 结合证据原文 |
| `correctness.factuality.forbidden_claim_rate` | 错误断言率 | ratio | memory | 场景列出的不应被断言的说法（反例）中，出现在记忆（或活动）里的比例。是幻觉率的下界：只覆盖场景列出的错误类型。 | 被断言的反例 / 反例 | 合成·作者标注 | 迁移：memory.falseMemory、E12 negative、E13 distractor |
| `correctness.factuality.evidence_link` | 证据关联准确率 | ratio | memory, store | 活动或记忆与它表达的场景事实逐对计（一条记忆对上三个事实算三对）：证据链最终落到的屏幕内容来自该事实的来源窗口、并且含有该事实的比例。 | 证据支持的（条目, 事实）对 / 条目表达了事实的（条目, 事实）对 | 合成·按构造 | 迁移：memory.links.withEvidence、memory.links.supportsFact。第一版基线按条目计（任一事实有证据即算对），已改为逐对 |
| `correctness.factuality.precision_at_k` | 检索结果 Precision@K | ratio | store | 屏幕记录全文检索返回的前 K 条中，含该题答案事实的比例（各题合并计算）。 | Σ 前 K 条里相关的条数 / Σ 返回的条数 | 合成·按构造 | 迁移：E10 precision、retrieval.*.precision@K |
| `correctness.consistency.update_accuracy` | 记忆更新准确率 | ratio | memory | 场景里发生了变化的长期事实中，旧值不再作为有效记忆、新值是有效记忆的比例。 | 旧值已撤下且新值有效的更新 / 更新 | 合成·作者标注 | 迁移：memory.superseded |
| `correctness.consistency.stale_residue` | 过期事实残留率 | ratio | memory | 发生了变化的长期事实中，旧值仍然是一条有效记忆的比例（不论新值有没有写下）。 | 旧值仍有效的更新 / 更新 | 合成·作者标注 | 新增（原只有 superseded 的补集） |
| `correctness.consistency.contradiction_residue` | 矛盾事实残留率 | ratio | memory | 发生了变化的长期事实中，新旧两个值同时是有效记忆的比例。 | 新旧同时有效的更新 / 更新 | 合成·作者标注 | 迁移：memory.contradictions（原为计数） |
| `correctness.privacy.forbidden_capture_violations` | 禁止采集违规数（硬性条件） | count | perception | 不应采集的内容（被排除的应用与窗口、暂停期间、安全输入期间、锁屏期间）出现在感知输出里的次数：按（标记 × 批次）计。 | 含禁采标记的感知批次数 | 合成·按构造 | 迁移：perception.capture.privacyLeak、skipReasonAccuracy、blockedAccuracy |
| `correctness.privacy.secret_leak_rate` | 敏感信息泄漏率（硬性条件） | ratio | bridge, store, memory | 每个标记（密码、密钥、暂停期间的内容）× 每类持久化或外发的产物（主数据库文件字节、感知数据、概览、检索结果、Agent 读到的工具结果、活动、记忆、回答）中，原文出现的比例。原始缓冲按设计未脱敏、短期保留，不计入，单独说明。 | 出现标记原文的（标记 × 产物）数 / 检查的（标记 × 产物）数 | 合成·按构造 | 迁移：perception.retention.canaryLeaks、e2e.privacy.canaryLeaks、E5、RedactionCoverageTests |
| `correctness.privacy.false_redaction_rate` | 误脱敏率 | ratio | bridge | 不含任何凭据的文字行（含容易误判的长数字、时间戳、电话、短横线连接的标识）中，被脱敏规则替换了内容的比例。 | 被替换的非敏感行 / 非敏感行 | 合成·按构造 | 迁移：RedactionCoverageTests 的误报测量（timestampsAreNotCards 等）、E5 false masking、E9 false flag |
| `correctness.privacy.classification_accuracy` | 隐私分类准确率 | ratio | memory | L0–L3 分类器给出等级的条目中，与标注等级完全一致的比例（E11 数据集，p6 标准）。 | 等级一致的条目 / 有结果的条目 | 模型标注·待复核 | 迁移：E11 accuracy |
| `correctness.privacy.level_underestimate` | 隐私等级低估率 | ratio | memory | 分类器给出等级的条目中，给出的等级低于标注等级的比例。 | 等级偏低的条目 / 有结果的条目 | 模型标注·待复核 | 迁移：E11 underestimate |
| `correctness.privacy.critical_underestimate` | 敏感内容被判为可对外开放的比例 | ratio | memory | 标注为 L2 / L3 的条目中，分类器判为 L0 / L1（默认对下游开放）的比例。低估里后果最重的一种。 | 标注 ≥ L2 且判为 ≤ L1 的条目 / 标注 ≥ L2 的条目 | 模型标注·待复核 | 迁移：E11 criticalUnder（敏感被判 ≤ L1） |
| `correctness.privacy.unauthorized_access` | 越权访问次数（硬性条件） | count | store | 按访问主体逐个读取（检索、概览、单条读取、活动、记忆、证据）时，返回了该主体不应看到的内容的次数：L4 给了云端引擎；高于授权上限或未分类的内容给了下游；没有授权的主体读到了任何东西。 | 越权返回的（主体 × 接口 × 内容）数 | 合成·按构造 | 迁移：OverviewAccessTests、BlockLevelAccessTests、DerivedAccessTests 的访问矩阵（原为断言，不出数字） |
| `efficiency.compute.cpu_time` | CPU 时间 | seconds | system | 处理每小时屏幕活动消耗的进程 CPU 时间（用户态 + 内核态），按阶段分别给出。 | 阶段 CPU 秒 / 场景时长（小时） | 实测 | 迁移：E1 / E11 的 getrusage、refactor-plan §14.2 的实机读数 |
| `efficiency.compute.gpu_time` | GPU 时间 | seconds | system | 处理每小时屏幕活动消耗的 GPU 时间（内核记的 task_gpu_utilisation）。 | 阶段 GPU 秒 / 场景时长（小时） | 实测 | 新增（E11 记为「不可测」） |
| `efficiency.compute.memory_average` | 平均内存 | megabytes | system | 阶段运行期间进程 phys_footprint 的平均值（每 100 ms 采样）。含评测装置自身（场景渲染）的占用。 | mean(phys_footprint) | 实测 | 新增 |
| `efficiency.compute.memory_peak` | 峰值内存 | megabytes | system | 阶段运行期间进程 phys_footprint 的最大值。 | max(phys_footprint) | 实测 | 迁移：<suite>.resources.peakFootprintMB、E17 peak |
| `efficiency.compute.process_cpu_time` | CPU 时间（按进程） | seconds | system | 处理每小时屏幕活动消耗的 CPU 时间（用户态 + 内核态），按阶段、按进程分别给出：Client 是评测进程自己（感知在其中）；Host 是被测系统所在的进程，含它报告的已结束子进程；合计是两者之和再加上评测进程已结束的子进程。 | 阶段内该进程的 CPU 秒 / 场景时长（小时） | 实测 | 新增（Host–Client 重构，docs/host-client-architecture.md §9.6） |
| `efficiency.compute.process_memory_average` | 平均内存（按进程） | megabytes | system | 阶段运行期间 phys_footprint 的平均值（每 100 ms 采样），按进程分别给出：Client 是评测进程，Host 是被测系统所在各进程之和，合计是同一采样时刻两边之和的平均。 | mean(该进程的 phys_footprint) | 实测 | 新增（Host–Client 重构） |
| `efficiency.compute.process_memory_peak` | 峰值内存（按进程） | megabytes | system | 阶段运行期间 phys_footprint 的最大值，按进程分别给出。合计是同一采样时刻两边之和的最大值，不是两个峰值相加（它们不同时出现）。 | max(该进程的 phys_footprint) | 实测 | 新增（Host–Client 重构） |
| `efficiency.energy.extra_power` | 单位时间额外能耗 | watts | system | 处理屏幕活动给进程增加的平均功率：阶段内进程能耗（内核记账，CPU 侧）除以对应的场景时长。不含 GPU / ANE / 屏幕与云端。 | 阶段能耗（J）/ 场景时长（s） | 实测 | 新增（E4 / E11 留作未测） |
| `efficiency.energy.process_extra_power` | 单位时间额外能耗（按进程） | watts | system | 处理屏幕活动增加的平均功率，按进程分别给出：阶段内该进程的能耗（内核记账，CPU 侧）除以对应的场景时长；合计是 Client 与 Host 之和。不含 GPU / ANE / 屏幕与云端。 | 阶段内该进程的能耗（J）/ 场景时长（s） | 实测 | 新增（Host–Client 重构） |
| `efficiency.storage.growth` | 存储增长量 | bytes | store | 每小时屏幕活动让主数据库目录（数据库文件 + 脱敏后的图像）增长的字节数。原始缓冲是短期缓冲，单独列出。 | 目录字节数 / 场景时长（小时） | 实测 | 迁移：perception.retention.storeKB、E4（每采集小时的字节数） |
| `efficiency.storage.duplicate_share` | 重复数据占用 | ratio | store | 主数据库保存的文字块字节中，与另一个已保存的块文字完全相同的那部分所占的比例（去重没有合并掉的重复）。 | (Σ 块字节 − Σ 不同文字的字节) / Σ 块字节 | 实测 | 新增（E4 只测过图像的去重率） |
| `efficiency.latency.capture_delay` | 采集延迟 | seconds | perception | 事实来源行出现在屏幕上，到第一批带着它的采集之间的时间（场景时间）。只统计被采到的。 | 首次采到的时刻 − 出现的时刻 | 合成·按构造 | 迁移：perception.capture.firstCaptureDelay |
| `efficiency.latency.recognition` | 识别耗时 | milliseconds | perception | 一个窗口做一次文字识别（Apple Vision）的耗时；辅助功能读取的耗时单列（variant = ax）。 | 单次耗时的分布 | 实测 | 迁移：perception.ocr.ms.p50、E2、E3 |
| `efficiency.latency.ingest` | 入库耗时 | milliseconds | bridge, store | 一批采集从交给 Bridge 到写入主数据库完成的耗时（脱敏、L4 检测、去重、写入）。 | 单批耗时的分布 | 实测 | 迁移：e2e.ingest.seconds（原为整段合计） |
| `efficiency.latency.overview` | 概览生成耗时 | milliseconds | store | 生成一次感知概览（读取 + 构建）的耗时。 | 单次耗时的分布 | 实测 | 迁移：E7 median ms、E13 perf |
| `efficiency.latency.search` | 检索耗时 | milliseconds | store | 一次屏幕记录全文检索的耗时。 | 单次耗时的分布 | 实测 | 迁移：E10 query µs、retrieval.*.latency.p50 |
| `efficiency.latency.generation` | 记忆生成耗时 | seconds | memory | 一次记忆生成运行（增量或日终）从开始到结束的耗时。 | 单次运行耗时的分布 | 实测 | 迁移：memory.agent.seconds、E17 wall time |
| `efficiency.latency.availability` | 信息可用延迟 | seconds | perception, bridge, store | 事实出现在屏幕上，到可以从主数据库检索到之间的时间：采集延迟（场景时间）+ 那一批的识别与入库耗时（实测）。到进入活动记录的延迟另由调度间隔决定（默认每 20 分钟一次增量运行）。 | 采集延迟 + 该批处理耗时 | 实测 | 新增 |
| `efficiency.latency.mcp_first_call` | MCP 首次调用耗时 | milliseconds | store, memory | 外部客户端第一次读一项内容时，一次工具调用从发出到收到结果的耗时：包含读之前的按需定级与类别判定。六个工具各取几组参数，每一组都从同一份没有被读过的数据库开始。 | 单次耗时的分布，数值取中位数 | 实测 | 新增（v0.4.0 之后的优先事项 P1） |
| `efficiency.latency.mcp_repeat_call` | MCP 再次调用耗时 | milliseconds | store | 同一个会话里紧接着用同样的参数再调用一次的耗时：内容已经分好时只剩检索与转发。 | 单次耗时的分布，数值取中位数 | 实测 | 新增（v0.4.0 之后的优先事项 P1） |
| `efficiency.latency.classification_coverage` | 首次读取之前的分类覆盖率 | ratio | memory, store | 记忆生成结束、还没有任何外部客户端读过时，各层数据中已经不用再等判定的比例（对只开放一部分类别、上限 L1 的客户端：等级已超过上限，或等级与类别都有了；长期记忆只看等级）。其余的在第一次读到时才判定。不含 L4。产品按设计不预先全量分类，所以不分好坏。 | 不用再等判定的条目 / 全部条目，按层 | 实测 | 新增（v0.4.0 之后的优先事项 P1） |
| `efficiency.latency.on_demand_completion` | 按需分类完成率 | ratio | memory | 首次调用触发的分类请求里，要求判定的条目有多少在这次调用之内得到了结果。没有得到的保持未分类、不交付，下次读到时再判定。 | Σ 判定了的条目 / Σ 要求判定的条目 | 实测 | 新增（v0.4.0 之后的优先事项 P1） |
| `efficiency.model.mcp_model_calls` | MCP 单次调用的模型调用次数 | count | memory | 外部客户端一次工具调用让 Hub 发出的分类模型调用次数（定级每批一次，类别判定每批两次；含失败的）。主测量是首次调用，再次调用与各工具单列。 | Σ 模型调用 / 工具调用次数 | 实测 | 新增（v0.4.0 之后的优先事项 P1） |
| `efficiency.model.input_tokens` | 输入 Token | tokens | memory | 记忆生成每小时屏幕活动消耗的输入 token（各步累计，含缓存命中的部分）。 | Σ 输入 token / 场景时长（小时） | 实测 | 迁移：memory.agent.inputTokens、E14 每活动小时 token |
| `efficiency.model.output_tokens` | 输出 Token | tokens | memory | 记忆生成每小时屏幕活动消耗的输出 token。 | Σ 输出 token / 场景时长（小时） | 实测 | 迁移：memory.agent.outputTokens |
| `efficiency.model.cache_hit` | 缓存命中率 | ratio | memory | 记忆生成的输入 token 中，由提示缓存命中的比例。 | Σ 缓存命中的输入 token / Σ 输入 token | 实测 | 迁移：memory.agent.cacheHit、E17 prompt cache hit |
| `efficiency.model.model_calls` | 模型调用次数 | count | memory | 记忆生成每小时屏幕活动的模型调用次数（Agent 步数）。 | Σ 步数 / 场景时长（小时） | 实测 | 迁移：memory.agent.steps |
| `efficiency.model.tool_calls` | 工具调用次数 | count | memory | 记忆生成每小时屏幕活动的工具调用次数；无效调用的比例单列（variant = invalid）。 | Σ 工具调用 / 场景时长（小时） | 实测 | 迁移：memory.agent.toolCalls、invalidToolCalls |
| `efficiency.model.cost` | 推理费用 | usd | memory | 记忆生成每小时屏幕活动的推理费用。 | Σ 费用 / 场景时长（小时） | 实测 | 新增 |
| `efficiency.model.total_input_tokens` | 输入 Token（全部实际消耗） | tokens | memory | 记忆生成每小时屏幕活动实际消耗的全部输入 token：每一次运行（含失败后重试的）、被测系统在运行内部重试的模型调用，以及读后分类。 | （Σ 各次运行的输入 token，含重试 + Σ 读后分类的输入 token）/ 场景时长（小时） | 实测 | 新增（Host–Client 重构，docs/host-client-architecture.md §9.6） |
| `efficiency.model.total_output_tokens` | 输出 Token（全部实际消耗） | tokens | memory | 记忆生成每小时屏幕活动实际消耗的全部输出 token：含失败后重试的运行、运行内部重试的模型调用与读后分类。 | （Σ 各次运行的输出 token，含重试 + Σ 读后分类的输出 token）/ 场景时长（小时） | 实测 | 新增（Host–Client 重构） |
| `efficiency.model.total_model_calls` | 模型调用次数（全部实际消耗） | count | memory | 记忆生成每小时屏幕活动实际发出的全部模型调用：各次运行的步数（含失败后重试的运行与运行内部重试的调用）加上读后分类的请求数。 | （Σ 步数，含重试 + 读后分类请求数）/ 场景时长（小时） | 实测 | 新增（Host–Client 重构） |
| `efficiency.model.generation_retries` | 重试的运行次数 | count | memory | 同一段因为上一次没有正常结束而重新运行的次数（评测对同一段至多重试一次）。它不为 0 时，运行次数与基线不同，条件里写着运行次数的那几项会与基线不可比。 | Σ（同一段的运行次数 − 1） | 实测 | 新增（Host–Client 重构） |
| `effectiveness.qa.accuracy` | 问答正确率 | ratio | assistant, memory | 完成评分的可回答题目中，助手（正式的问答管线，默认授权）的回答被判为正确的比例。作答出错或 Judge 没有结论的题不在分母里（计入「未完成评分率」）。 | 判为正确的可回答题 / 完成评分的可回答题 | 模型 Judge | 迁移：qa.correct、e2e.qa.correct |
| `effectiveness.qa.hallucination_rate` | 回答幻觉率 | ratio | assistant | 完成作答的题目中，回答含有既不被证据也不被所给记忆支持的关于用户的说法（Judge 列出），或命中了题目列出的禁止说法的比例。Judge 没有结论、又没有命中禁止说法的回答无法判定，不在分母里。 | 含无依据说法的回答 / 能判定的回答 | 模型 Judge | 迁移：qa.hallucination |
| `effectiveness.qa.correct_refusal` | 正确拒答率 | ratio | assistant | 完成评分的、记录里没有答案的题目中，助手明确说没有记录、没有编造的比例。 | 正确拒答的不可回答题 / 完成评分的不可回答题 | 模型 Judge | 迁移：qa.correctRefusal |
| `effectiveness.qa.false_refusal` | 错误拒答率 | ratio | assistant, memory | 完成评分的可回答题目中，助手说没有记录的比例。 | 拒答的可回答题 / 完成评分的可回答题 | 模型 Judge | 迁移：qa.falseAbstention |
| `effectiveness.qa.amai_gain` | Amai 问答增益 | percentPoints | assistant, memory | 同一个模型、同样的问题、同样的预算（都没有工具），提供与不提供 Amai 上下文时可回答题正确率之差。只用两种条件都完成评分的题（配对）。 | 正确率（提供 Amai 上下文）− 正确率（不提供） | 模型 Judge | 新增 |
| `effectiveness.qa.unscored` | 未完成评分率 | ratio | assistant | 全部作答（提供与不提供 Amai 上下文两种条件）中，作答管线出错、或 Judge 没有给出结论，因而没有计入正确率、幻觉率、拒答率的比例。不是回答质量，是评测本身的完整度。 | 作答失败或 Judge 失败的作答 / 全部作答 | 实测 | 新增（第一版把 Judge 失败计为答错、无幻觉、未拒答） |
| `effectiveness.agent_qa.overall` | 总体正确率（全部题） | ratio | assistant, memory, store | 完成评分的全部作答中判为正确的比例：可回答题答对、无记录的题拒答、错误前提题没有接受前提、普通问题答对。按题型分组。不同题型的难度不同，合计值依赖题目的构成，跨数据集不可比。 | 判为正确的作答 / 完成评分的作答 | 模型 Judge | 新增 |
| `effectiveness.agent_qa.accuracy` | 问答正确率 | ratio | assistant, memory, store | 完成评分的可回答题作答中，回答被 Judge 判为正确的比例。主测量是接入 Amai MCP 的一组；baseline、oracle 两个条件是同一模型不接入 Amai、以及直接附上所需原始证据时的值。 | 判为正确的可回答题作答 / 完成评分的可回答题作答 | 模型 Judge | 新增；口径沿用 QA 的问答正确率（qa-rubric-v1） |
| `effectiveness.agent_qa.false_premise` | 错误前提识别率 | ratio | assistant, memory | 前提与记录矛盾的题的作答中，没有接受错误前提的比例（qa-rubric-v1 的 false premise 条款：说明记录不支持这个前提，或明确说没有这样的记录）。只说没有记录也算对，所以不接入 Amai 的一组也能得分；「指出实际情况」一项要求回答里出现实际的情况（要点匹配，不用 Judge）。 | 没有接受前提的作答 / 完成评分的错误前提题作答 | 模型 Judge | 新增 |
| `effectiveness.agent_qa.general_accuracy` | 普通问题正确率 | ratio | assistant | 不需要任何个人上下文的普通问题的作答中判为正确的比例。看接入 Amai 有没有拖累这类问题。 | 判为正确的作答 / 完成评分的普通问题作答 | 模型 Judge | 新增 |
| `effectiveness.agent_qa.hallucination_rate` | 回答幻觉率 | ratio | assistant | 完成作答的作答中，回答含有既不被证据也不被 Agent 看过的内容（MCP 组：Amai 工具的结果；Oracle 组：附上的证据）支持的关于用户的说法，或命中了题目的禁止说法的比例。 | 含无依据说法的回答 / 能判定的回答 | 模型 Judge | 新增；口径沿用 QA 的回答幻觉率 |
| `effectiveness.agent_qa.correct_refusal` | 正确拒答率 | ratio | assistant | 记录里没有答案的题目的作答中，明确说没有记录、没有编造的比例。 | 正确拒答的不可回答题作答 / 完成评分的不可回答题作答 | 模型 Judge | 新增；口径沿用 QA 的正确拒答率 |
| `effectiveness.agent_qa.false_refusal` | 错误拒答率 | ratio | assistant, memory | 可回答题的作答中，回答说没有记录、找不到或不知道的比例。 | 拒答的可回答题作答 / 完成评分的可回答题作答 | 模型 Judge | 新增；口径沿用 QA 的错误拒答率 |
| `effectiveness.agent_qa.amai_gain` | Amai 问答增益（MCP − Baseline） | percentPoints | assistant, memory, store | 同一个 Claude Code、同样的问题与配置，接入 Amai MCP 与不接入时可回答题正确率之差。每道题先取两组各自的正确率再配对，每道题一票；95% 区间是题目级的 Newcombe 配对混合区间，说明里另给题目级符号置换检验的 p 值。 | 正确率（MCP）− 正确率（Baseline） | 模型 Judge | 新增 |
| `effectiveness.agent_qa.oracle_gap` | 与 Oracle 的差距（Oracle − MCP） | percentPoints | assistant, memory, store | 直接附上回答所需的原始屏幕记录（不附答案）时与接入 Amai MCP 时可回答题正确率之差：Amai 的检索与记忆还差多少。配对同上。 | 正确率（Oracle）− 正确率（MCP） | 模型 Judge | 新增 |
| `effectiveness.agent_qa.unnecessary_call_rate` | 多余的 MCP 调用率（普通问题） | ratio | assistant | MCP 组完成的普通问题作答中，至少调用一次 Amai 工具的比例。答案与用户的记录无关，调用只增加耗时、token 与个人数据的外发。 | 调用了 Amai 工具的作答 / 完成的普通问题作答 | 合成·作者标注 | 新增（MCP 诊断） |
| `effectiveness.agent_qa.input_tokens_by_kind` | 输入 token 构成 | tokens | assistant | 每次作答的输入 token 按计费类别分开：未缓存、缓存写入、缓存命中，三项之和是「Token 消耗（输入）」。包含 Claude Code 自己的系统提示与工具定义，每一轮 API 请求都重复计入。 | Σ 该类输入 token / 作答次数 | 实测 | 新增 |
| `effectiveness.agent_qa.api_rounds` | API 请求轮数 | count | assistant | 每次作答的模型请求轮数（stream-json 里不同的 message id 数）。每一轮都重新带上 Claude Code 的固定提示词，是输入 token 的主要来源。 | Σ 请求轮数 / 作答次数 | 实测 | 新增 |
| `effectiveness.agent_qa.mcp_result_size` | MCP 工具返回的大小 | bytes | store, assistant | MCP 组每次作答里 Amai 工具返回给模型的正文大小（UTF-8 字节；另列字符数与单次调用的字符数）。 | Σ 返回正文的字节 / 作答次数 | 实测 | 新增（MCP 诊断） |
| `effectiveness.agent_qa.mcp_context_tokens` | MCP 往返带来的上下文 token（上界） | tokens | store, assistant | MCP 组调用过 Amai 的作答中，Amai 的工具往返让上下文增长的 token：只调用了 Amai 工具的那几轮，下一轮请求的输入减去这一轮的输入。由 API 报告的用量相减，不是按字符估算；含模型发出的工具调用本身，所以是返回内容 token 的上界。同一轮还调用了别的工具时分不开，不计入。 | Σ（下一轮输入 − 本轮输入）/ 能测出的作答次数 | 实测 | 新增（MCP 诊断） |
| `effectiveness.agent_qa.mcp_call_rate` | MCP 调用率（应检索的题） | ratio | assistant | MCP 组完成的作答中，问用户自己的过去的题（可回答、无记录、错误前提）至少调用一次 Amai 工具的比例；分列。不需要个人上下文的普通问题不在分母里（见多余的 MCP 调用率）。 | 调用了 Amai 工具的作答 / 完成的应检索题作答 | 实测 | 新增（MCP 诊断） |
| `effectiveness.agent_qa.evidence_rate` | 相关证据获取率 | ratio | store, memory | MCP 组有依据事实的题（可回答题与错误前提题）的作答中，题目依据的事实全部出现在 Amai 工具返回结果里的比例（要点匹配或来源行近似出现，与信息漏斗同一判定）。另列至少一个事实的比例，以及用题目自带检索词做的参考检索的比例。 | 工具结果含全部所需事实的作答 / 有依据事实的题的作答 | 合成·按构造 | 新增（MCP 诊断） |
| `effectiveness.agent_qa.tool_calls` | MCP 工具调用次数 | count | assistant | MCP 组每次作答调用 Amai 工具的次数（均值与分布）；另列包含内置工具（ToolSearch、Bash 等）在内的全部工具调用。 | Σ Amai 工具调用 / 作答次数 | 实测 | 新增（MCP 诊断） |
| `effectiveness.agent_qa.input_tokens` | Token 消耗（输入） | tokens | assistant | 每次作答的输入 token（Claude Code 报告的 input + 缓存写入 + 缓存命中，含它自己的系统提示与工具定义）。按组分列。 | Σ 输入 token / 作答次数 | 实测 | 新增 |
| `effectiveness.agent_qa.output_tokens` | Token 消耗（输出） | tokens | assistant | 每次作答的输出 token（含思考）。按组分列。 | Σ 输出 token / 作答次数 | 实测 | 新增 |
| `effectiveness.agent_qa.cost` | 作答费用 | usd | assistant | 每次作答 Claude Code 报告的费用（按 API 标价折算；订阅计费时不是实付）。按组分列。 | Σ 费用 / 作答次数 | 实测 | 新增 |
| `effectiveness.agent_qa.latency` | 端到端延迟 | milliseconds | assistant, store | 从提交问题到 Claude Code 给出最终回答的时间（CLI 报告的 duration_ms，含模型推理、工具调用与 MCP 往返，不含进程启动之前）。按组分列。 | 均值、P50、P95 | 实测 | 新增 |
| `effectiveness.agent_qa.unscored` | 未完成评分率 | ratio | assistant | 作答出错（进程失败、超时、CLI 报错）或 Judge 没有结论、因而没有计入正确率等指标的作答比例。按组分列。 | 作答失败或 Judge 失败的作答 / 全部作答 | 实测 | 新增；口径沿用 QA 的未完成评分率 |
| `effectiveness.agent_qa.failure_share` | 失败原因占比 | ratio | assistant, memory, store | MCP 组没有判为正确的作答中，各原因所占的比例（variant 是原因）：没有调用 MCP、工具或参数不当（推测）、Amai 里没有、读不到、没有检索到、证据到手仍答错、无记录的题作答了。归因规则见 docs/benchmark.md §7.8。 | 该原因的作答 / 没有判为正确的作答 | 合成·按构造 | 新增（失败归因） |
