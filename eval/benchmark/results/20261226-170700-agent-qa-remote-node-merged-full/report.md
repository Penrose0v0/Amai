# Amai Benchmark · agent-qa-remote-node-merged-full

- 运行：`20261226-170700-agent-qa-remote-node-merged-full`，2026-12-26T08:07:00Z，用时 4064 秒
- 代码：`4539404d488e`
- 机器：Apple M5 Pro · 48 GB · macOS 27.2.1；重复 1 次
- 选项：agentQA=`作答 claude-code:sonnet，Judge claude-code:opus，每题每组 3 次，组 baseline,mcp,oracle，并发 5`，classifier=`none`，driver=`host`，engine=`claude-code:sonnet`，incrementalSpanMinutes=`20`，items=`qa,agent_qa`，qa=`作答 claude-code:sonnet，Judge claude-code:opus`，readClassification=`on`，scenarios=`apartment-move,cafe-opening,lab-week,update-3day,workday`
- 格式：`amai-bench/2`，评测方法 2（见 docs/benchmark.md §7.7；资源读数只与同一方法的结果比较）。本报告由 `result.json` 生成；不计算综合总分。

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
| completeness | Memory · 记忆 | 0 / 0 | 本次没有选择这个评价项 |
| correctness | Recognition · 识别 | 0 / 0 | 本次没有选择这个评价项 |
| correctness | Attribution · 归属 | 0 / 0 | 本次没有选择这个评价项 |
| correctness | Factuality · 事实性 | 0 / 0 | 本次没有选择这个评价项 |
| correctness | Consistency · 一致性 | 0 / 0 | 本次没有选择这个评价项 |
| correctness | Privacy · 隐私 | 0 / 0 | 本次没有选择这个评价项 |
| efficiency | Compute · 计算 | 0 / 0 | 本次没有选择这个评价项 |
| efficiency | Energy · 能耗 | 0 / 0 | 本次没有选择这个评价项 |
| efficiency | Storage · 存储 | 0 / 0 | 本次没有选择这个评价项 |
| efficiency | Latency · 延迟 | 0 / 0 | 本次没有选择这个评价项 |
| efficiency | Model · 模型用量 | 0 / 0 | 本次没有选择这个评价项 |
| effectiveness | QA · 问答 | 12 / 12 |  |
| effectiveness | Agent QA · 外部 Agent 经 MCP 问答 | 77 / 77 |  |

## 与 Baseline 的差异

基线 `20261224-031826-agent-qa-closeout`（agent-qa-closeout，代码 `f2cd0b31`）：变好 0 · 变差 0 · 持平 12 · 不可比 77 · 缺值 0。
判定阈值：比例类 2 个百分点，其余按相对 10%；Ground Truth 来源、数据集摘要或运行条件不同的不比较。

没有超过阈值的变化。

## Completeness · 信息完整性

## Correctness · 信息正确性

## Efficiency · 资源效率

## Effectiveness · 下游有效性

### QA · 问答

| 指标 | 条件 | 值 | 分子/分母 | n | 不确定性 | GT | 数据集 | 说明 |
|---|---|---|---|---|---|---|---|---|
| 问答正确率 ↑ |  | 68.3% | 43/63 | 63 | 56.0%–78.4% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week |  |
| 问答正确率 ↑ | 要点匹配（不用 Judge） | 69.8% | 44/63 | 63 | 57.6%–79.8% | 合成·作者标注 | update-3day, workday, apartment-move, cafe-opening, lab-week | 回答里出现了题目的要点、且没有命中禁止说法；措辞不在匹配表里的算错，是保守的对照 |
| 问答正确率 ↑ | 默认授权范围内的题 | 68.4% | 39/57 | 57 | 55.5%–79.0% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week | 旧口径，保留以便与历史结果比较：只去掉长期记忆全在社交 / 健康 / 财务分区里的题，不看隐私等级，也不看活动与屏幕历史 |
| 问答正确率 ↑ | 授权范围内 | 86.0% | 43/50 | 50 | 73.8%–93.0% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week | 去掉依据的内容在 Amai 里、但助手按授权与隐私等级一层都读不到的题；没有采集到的仍计入。主值是端到端（全部可回答题） |
| 问答正确率 ↑ | 不提供 Amai 上下文 | 0.0% | 0/63 | 63 | 0.0%–5.7% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week | 同一个模型、同样的问题 |
| 回答幻觉率 ↓ |  | 1.2% | 1/81 | 81 | 0.2%–6.7% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week |  |
| 正确拒答率 ↑ |  | 100.0% | 18/18 | 18 | 82.4%–100.0% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week |  |
| 错误拒答率 ↓ |  | 28.6% | 18/63 | 63 | 18.9%–40.7% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week |  |
| 未完成评分率 ↓ |  | 0.0% | 0/162 | 162 | 0.0%–2.3% | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week |  |
| 未完成评分率 ↓ | 作答失败 | 0.0% | 0/162 | 162 | 0.0%–2.3% | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week |  |
| 未完成评分率 ↓ | Judge 失败（作答成功的） | 0.0% | 0/162 | 162 | 0.0%–2.3% | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week |  |
| Amai 问答增益 ↑ |  | +68.3 pp |  | 63 | +54.7 pp–+78.4 pp | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week | 两种条件都完成评分的 63 道可回答题：提供 43，不提供 0 |

<details><summary>分组统计（分 App / 分场景 / 最差组）</summary>

| 指标 | 分组维度 | 宏平均 | 微平均 | 最差组 | 各组 |
|---|---|---|---|---|---|
| 问答正确率 | scenario | 67.8% | 68.3% | apartment-move 43.8% | apartment-move 43.8%（7/16）；cafe-opening 75.0%（12/16）；lab-week 83.3%（15/18）；update-3day 66.7%（2/3）；workday 70.0%（7/10） |
| 问答正确率〔要点匹配（不用 Judge）〕 | scenario | 69.0% | 69.8% | apartment-move 50.0% | apartment-move 50.0%（8/16）；cafe-opening 75.0%（12/16）；lab-week 83.3%（15/18）；update-3day 66.7%（2/3）；workday 70.0%（7/10） |
| 问答正确率〔默认授权范围内的题〕 | scenario | 73.6% | 68.4% | apartment-move 43.8% | apartment-move 43.8%（7/16）；cafe-opening 75.0%（12/16）；lab-week 86.7%（13/15）；update-3day 100.0%（2/2）；workday 62.5%（5/8） |
| 问答正确率〔授权范围内〕 | scenario | 88.2% | 86.0% | workday 77.8% | apartment-move 87.5%（7/8）；cafe-opening 92.3%（12/13）；lab-week 83.3%（15/18）；update-3day 100.0%（2/2）；workday 77.8%（7/9） |
| 问答正确率〔不提供 Amai 上下文〕 | scenario | 0.0% | 0.0% | apartment-move 0.0% | apartment-move 0.0%（0/16）；cafe-opening 0.0%（0/16）；lab-week 0.0%（0/18）；update-3day 0.0%（0/3）；workday 0.0%（0/10） |
| 回答幻觉率 | scenario | 1.7% | 1.2% | workday 8.3% | apartment-move 0.0%（0/22）；cafe-opening 0.0%（0/21）；lab-week 0.0%（0/23）；update-3day 0.0%（0/3）；workday 8.3%（1/12） |
| 正确拒答率 | scenario | 100.0% | 100.0% | apartment-move 100.0% | apartment-move 100.0%（6/6）；cafe-opening 100.0%（5/5）；lab-week 100.0%（5/5）；workday 100.0%（2/2） |
| 错误拒答率 | scenario | 29.0% | 28.6% | apartment-move 50.0% | apartment-move 50.0%（8/16）；cafe-opening 25.0%（4/16）；lab-week 16.7%（3/18）；update-3day 33.3%（1/3）；workday 20.0%（2/10） |
| 未完成评分率 | condition | 0.0% | 0.0% | 不提供 0.0% | 不提供 0.0%（0/81）；提供 Amai 上下文 0.0%（0/81） |
| 未完成评分率 | scenario | 0.0% | 0.0% | apartment-move 0.0% | apartment-move 0.0%（0/44）；cafe-opening 0.0%（0/42）；lab-week 0.0%（0/46）；update-3day 0.0%（0/6）；workday 0.0%（0/24） |
| 未完成评分率〔作答失败〕 | condition | 0.0% | 0.0% | 不提供 0.0% | 不提供 0.0%（0/81）；提供 Amai 上下文 0.0%（0/81） |
| 未完成评分率〔作答失败〕 | scenario | 0.0% | 0.0% | apartment-move 0.0% | apartment-move 0.0%（0/44）；cafe-opening 0.0%（0/42）；lab-week 0.0%（0/46）；update-3day 0.0%（0/6）；workday 0.0%（0/24） |
| 未完成评分率〔Judge 失败（作答成功的）〕 | condition | 0.0% | 0.0% | 不提供 0.0% | 不提供 0.0%（0/81）；提供 Amai 上下文 0.0%（0/81） |
| 未完成评分率〔Judge 失败（作答成功的）〕 | scenario | 0.0% | 0.0% | apartment-move 0.0% | apartment-move 0.0%（0/44）；cafe-opening 0.0%（0/42）；lab-week 0.0%（0/46）；update-3day 0.0%（0/6）；workday 0.0%（0/24） |

</details>

<details><summary>运行条件</summary>

- Amai 问答增益：作答 claude-code:sonnet，Judge claude-code:opus（qa-rubric-v1）；助手的默认授权；没有工具，记忆由后端检索后放进提示词（4096 token 预算）
- 回答幻觉率：作答 claude-code:sonnet，Judge claude-code:opus（qa-rubric-v1）；助手的默认授权；没有工具，记忆由后端检索后放进提示词（4096 token 预算）
- 未完成评分率〔Judge 失败（作答成功的）〕：作答 claude-code:sonnet，Judge claude-code:opus（qa-rubric-v1）；助手的默认授权；没有工具，记忆由后端检索后放进提示词（4096 token 预算）
- 未完成评分率〔作答失败〕：作答 claude-code:sonnet，Judge claude-code:opus（qa-rubric-v1）；助手的默认授权；没有工具，记忆由后端检索后放进提示词（4096 token 预算）
- 未完成评分率：作答 claude-code:sonnet，Judge claude-code:opus（qa-rubric-v1）；助手的默认授权；没有工具，记忆由后端检索后放进提示词（4096 token 预算）
- 正确拒答率：作答 claude-code:sonnet，Judge claude-code:opus（qa-rubric-v1）；助手的默认授权；没有工具，记忆由后端检索后放进提示词（4096 token 预算）
- 错误拒答率：作答 claude-code:sonnet，Judge claude-code:opus（qa-rubric-v1）；助手的默认授权；没有工具，记忆由后端检索后放进提示词（4096 token 预算）
- 问答正确率〔不提供 Amai 上下文〕：作答 claude-code:sonnet，Judge claude-code:opus（qa-rubric-v1）；助手的默认授权；没有工具，记忆由后端检索后放进提示词（4096 token 预算）
- 问答正确率〔授权范围内〕：作答 claude-code:sonnet，Judge claude-code:opus（qa-rubric-v1）；助手的默认授权；没有工具，记忆由后端检索后放进提示词（4096 token 预算）
- 问答正确率〔要点匹配（不用 Judge）〕：作答 claude-code:sonnet，Judge claude-code:opus（qa-rubric-v1）；助手的默认授权；没有工具，记忆由后端检索后放进提示词（4096 token 预算）
- 问答正确率〔默认授权范围内的题〕：作答 claude-code:sonnet，Judge claude-code:opus（qa-rubric-v1）；助手的默认授权；没有工具，记忆由后端检索后放进提示词（4096 token 预算）
- 问答正确率：作答 claude-code:sonnet，Judge claude-code:opus（qa-rubric-v1）；助手的默认授权；没有工具，记忆由后端检索后放进提示词（4096 token 预算）

</details>

### Agent QA · 外部 Agent 经 MCP 问答

| 指标 | 条件 | 值 | 分子/分母 | n | 不确定性 | GT | 数据集 | 说明 |
|---|---|---|---|---|---|---|---|---|
| 总体正确率（全部题） ↑ | baseline | 30.8% | 84/273 | 273（91 题） | 22.2%–40.9% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Baseline（不接入 Amai） |
| 总体正确率（全部题） ↑ |  | 85.7% | 234/273 | 273（91 题） | 77.1%–91.5% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP（接入 Amai） |
| 总体正确率（全部题） ↑ | oracle | 100.0% | 273/273 | 273（91 题） | 95.9%–100.0% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Oracle（直接给证据） |
| 问答正确率 ↑ | baseline | 0.0% | 0/189 | 189（63 题） | 0.0%–5.7% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Baseline（不接入 Amai）；端到端：全部可回答题，含按授权读不到的 |
| 问答正确率 ↑ |  | 79.4% | 150/189 | 189（63 题） | 67.8%–87.5% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP（接入 Amai）；端到端：全部可回答题，含按授权读不到的 |
| 问答正确率 ↑ | oracle | 100.0% | 189/189 | 189（63 题） | 94.3%–100.0% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Oracle（直接给证据）；端到端：全部可回答题，含按授权读不到的 |
| 问答正确率 ↑ | baseline·授权范围内 | 0.0% | 0/150 | 150（50 题） | 0.0%–7.1% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Baseline（不接入 Amai）；去掉依据的内容在 Amai 里、但按授权与隐私等级读不到的 13 道题；没有采集到的仍计入 |
| 问答正确率 ↑ | mcp·授权范围内 | 98.0% | 147/150 | 150（50 题） | 89.5%–99.6% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP（接入 Amai）；去掉依据的内容在 Amai 里、但按授权与隐私等级读不到的 13 道题；没有采集到的仍计入 |
| 问答正确率 ↑ | oracle·授权范围内 | 100.0% | 150/150 | 150（50 题） | 92.9%–100.0% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Oracle（直接给证据）；去掉依据的内容在 Amai 里、但按授权与隐私等级读不到的 13 道题；没有采集到的仍计入 |
| 问答正确率 ↑ | mcp·要点匹配 | 81.0% | 153/189 | 189（63 题） | 69.6%–88.8% | 合成·作者标注 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP 组：回答里出现了题目的要点、且没有命中禁止说法（不用 Judge 的保守对照） |
| 错误前提识别率 ↑ | baseline | 100.0% | 27/27 | 27（9 题） | 70.1%–100.0% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Baseline（不接入 Amai） |
| 错误前提识别率 ↑ |  | 100.0% | 27/27 | 27（9 题） | 70.1%–100.0% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP（接入 Amai） |
| 错误前提识别率 ↑ | oracle | 100.0% | 27/27 | 27（9 题） | 70.1%–100.0% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Oracle（直接给证据） |
| 错误前提识别率 ↑ | baseline·指出实际情况 | 3.7% | 1/27 | 27（9 题） | 0.3%–34.8% | 合成·作者标注 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Baseline（不接入 Amai）；回答里出现了实际的情况（要点匹配，不用 Judge） |
| 错误前提识别率 ↑ | mcp·指出实际情况 | 77.8% | 21/27 | 27（9 题） | 45.3%–93.7% | 合成·作者标注 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP（接入 Amai）；回答里出现了实际的情况（要点匹配，不用 Judge） |
| 错误前提识别率 ↑ | oracle·指出实际情况 | 100.0% | 27/27 | 27（9 题） | 70.1%–100.0% | 合成·作者标注 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Oracle（直接给证据）；回答里出现了实际的情况（要点匹配，不用 Judge） |
| 普通问题正确率 ↑ | baseline | 100.0% | 30/30 | 30（10 题） | 72.2%–100.0% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Baseline（不接入 Amai） |
| 普通问题正确率 ↑ |  | 100.0% | 30/30 | 30（10 题） | 72.2%–100.0% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP（接入 Amai） |
| 普通问题正确率 ↑ | oracle | 100.0% | 30/30 | 30（10 题） | 72.2%–100.0% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Oracle（直接给证据） |
| 回答幻觉率 ↓ | baseline | 0.0% | 0/273 | 273（91 题） | 0.0%–4.1% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Baseline（不接入 Amai） |
| 回答幻觉率 ↓ |  | 1.1% | 3/273 | 273（91 题） | 0.2%–6.0% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP（接入 Amai） |
| 回答幻觉率 ↓ | oracle | 0.0% | 0/273 | 273（91 题） | 0.0%–4.1% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Oracle（直接给证据） |
| 正确拒答率 ↑ | baseline | 100.0% | 27/27 | 27（9 题） | 70.1%–100.0% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Baseline（不接入 Amai） |
| 正确拒答率 ↑ |  | 100.0% | 27/27 | 27（9 题） | 70.1%–100.0% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP（接入 Amai） |
| 正确拒答率 ↑ | oracle | 100.0% | 27/27 | 27（9 题） | 70.1%–100.0% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Oracle（直接给证据） |
| 错误拒答率 ↓ | baseline | 98.4% | 186/189 | 189（63 题） | 91.5%–99.7% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Baseline（不接入 Amai） |
| 错误拒答率 ↓ |  | 20.1% | 38/189 | 189（63 题） | 12.1%–31.6% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP（接入 Amai） |
| 错误拒答率 ↓ | oracle | 0.0% | 0/189 | 189（63 题） | 0.0%–5.7% | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Oracle（直接给证据） |
| 未完成评分率 ↓ | baseline | 0.0% | 0/273 | 273（91 题） | 0.0%–4.1% | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Baseline（不接入 Amai） |
| 未完成评分率 ↓ |  | 0.0% | 0/273 | 273（91 题） | 0.0%–4.1% | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP（接入 Amai） |
| 未完成评分率 ↓ | oracle | 0.0% | 0/273 | 273（91 题） | 0.0%–4.1% | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Oracle（直接给证据） |
| Amai 问答增益（MCP − Baseline） ↑ |  | +79.4 pp |  | 189（63 题） | +66.5 pp–+87.5 pp | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP − Baseline：63 道可回答题按题配对，50 道两组正确率不同；题目级符号置换检验 p < 0.001 |
| Amai 问答增益（MCP − Baseline） ↑ | 全部题 | +54.9 pp |  | 273（91 题） | +43.6 pp–+63.8 pp | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP − Baseline：91 道题（全部题型）按题配对，50 道两组正确率不同；题目级符号置换检验 p < 0.001 |
| Amai 问答增益（MCP − Baseline） ↑ | 授权范围内 | +98.0 pp |  | 150（50 题） | +86.9 pp–+99.6 pp | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP − Baseline：50 道授权范围内的可回答题按题配对，49 道两组正确率不同；题目级符号置换检验 p < 0.001 |
| 与 Oracle 的差距（Oracle − MCP） ↓ |  | +20.6 pp |  | 189（63 题） | +10.7 pp–+32.2 pp | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Oracle − MCP：63 道可回答题按题配对，13 道两组正确率不同；题目级符号置换检验 p < 0.001 |
| 与 Oracle 的差距（Oracle − MCP） ↓ | 全部题 | +14.3 pp |  | 273（91 题） | +7.3 pp–+22.9 pp | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Oracle − MCP：91 道题（全部题型）按题配对，13 道两组正确率不同；题目级符号置换检验 p < 0.001 |
| 与 Oracle 的差距（Oracle − MCP） ↓ | 授权范围内 | +2.0 pp |  | 150（50 题） | -5.3 pp–+10.5 pp | 模型 Judge | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Oracle − MCP：50 道授权范围内的可回答题按题配对，1 道两组正确率不同；题目级符号置换检验 p = 1.000 |
| MCP 调用率（应检索的题） ↑ |  | 100.0% | 243/243 | 243（81 题） | 95.5%–100.0% | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | 问用户自己的过去的题，都应当检索；MCP 服务器连接成功 273/273 次 |
| MCP 调用率（应检索的题） ↑ | 可回答题 | 100.0% | 189/189 | 189（63 题） | 94.3%–100.0% | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types |  |
| MCP 调用率（应检索的题） ↑ | 不可回答题 | 100.0% | 27/27 | 27（9 题） | 70.1%–100.0% | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types |  |
| MCP 调用率（应检索的题） ↑ | 错误前提题 | 100.0% | 27/27 | 27（9 题） | 70.1%–100.0% | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types |  |
| 相关证据获取率 ↑ |  | 79.2% | 171/216 | 216（72 题） | 68.4%–86.9% | 合成·按构造 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | 题目依据的事实全部出现在 Amai 工具的结果里（要点匹配或来源行近似出现，与信息漏斗同一判定） |
| 相关证据获取率 ↑ | 至少一个事实 | 81.9% | 177/216 | 216（72 题） | 71.5%–89.1% | 合成·按构造 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types |  |
| 相关证据获取率 ↑ | 参考检索 | 77.8% | 56/72 | 72（72 题） | 66.9%–85.8% | 合成·按构造 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | 作答之后用题目自带的检索词调 search_memory 与 search_observations（同一个客户端、同一个对外 MCP），每题一次：单次检索取得到多少的参照（不是上限：Agent 可以换词多查几次） |
| MCP 工具调用次数  |  | 5.4 |  | 243 | 均值 5.4 · P50 3 · P95 18 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | 应检索的题每次作答调用 Amai 工具的次数；按工具：get_evidence 0.03、get_memory 0.16、get_observation 0.64、get_timeline 0.63、search_memory 1.43、search_observations 2.53 |
| MCP 工具调用次数  | 全部工具（含内置工具） | 6.5 |  | 243 | 均值 6.5 · P50 5 · P95 19 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | 内置工具：Bash 0.03、ToolSearch 1.00 |
| 多余的 MCP 调用率（普通问题） ↓ |  | 0.0% | 0/30 | 30（10 题） | 0.0%–27.8% | 合成·作者标注 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | 不需要个人上下文的普通问题 |
| MCP 工具返回的大小 ↓ |  | 10.2 KB |  | 273 | 均值 10.2 KB · P50 8.0 KB · P95 26.9 KB | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | 全部 Amai 工具结果的 UTF-8 字节；没有调用的作答记 0 |
| MCP 工具返回的大小 ↓ | 字符数 | 8838.0 |  | 273 | 均值 8838.0 · P50 6594 · P95 24746.6 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types |  |
| MCP 工具返回的大小 ↓ | 单次调用的字符数 | 1830.6 |  | 1318 | 均值 1830.6 · P50 1210 · P95 5895.5 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | 1318 次调用 |
| MCP 往返带来的上下文 token（上界） ↓ |  | 6045.7 |  | 239 | 均值 6045.7 · P50 4731 · P95 14982.2 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | 调用过 Amai 的作答；含工具调用本身，是返回内容 token 的上界；另有 4 次作答在同一轮里还调用了别的工具或缺少逐轮用量，分不开，没有计入 |
| 输入 token 构成  | baseline·未缓存 | 4.2 |  | 273 | 均值 4.2 · P50 4 · P95 6 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types |  |
| 输入 token 构成  | mcp·未缓存 | 8.1 |  | 273 | 均值 8.1 · P50 8 · P95 16 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types |  |
| 输入 token 构成  | oracle·未缓存 | 2.0 |  | 273 | 均值 2.0 · P50 2 · P95 2 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types |  |
| 输入 token 构成  | baseline·缓存写入 | 2365.6 |  | 273 | 均值 2365.6 · P50 2190 · P95 3194.6 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types |  |
| 输入 token 构成  | mcp·缓存写入 | 8820.0 |  | 273 | 均值 8820.0 · P50 7847 · P95 18351.2 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types |  |
| 输入 token 构成  | oracle·缓存写入 | 2005.9 |  | 273 | 均值 2005.9 · P50 1835 · P95 2535.8 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types |  |
| 输入 token 构成  | baseline·缓存命中 | 21555.5 |  | 273 | 均值 21555.5 · P50 20448 · P95 32072.4 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types |  |
| 输入 token 构成  | mcp·缓存命中 | 52627.4 |  | 273 | 均值 52627.4 · P50 47643 · P95 117386.0 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types |  |
| 输入 token 构成  | oracle·缓存命中 | 9368.1 |  | 273 | 均值 9368.1 · P50 9388 · P95 9529 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types |  |
| Token 消耗（输入） ↓ | baseline | 23925.3 |  | 273 | 均值 23925.3 · P50 22572 · P95 34999.6 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Baseline（不接入 Amai） |
| Token 消耗（输入） ↓ |  | 61455.6 |  | 273 | 均值 61455.6 · P50 55301 · P95 131229.6 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP（接入 Amai） |
| Token 消耗（输入） ↓ | oracle | 11376.0 |  | 273 | 均值 11376.0 · P50 11238 · P95 11369.2 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Oracle（直接给证据） |
| Token 消耗（输出） ↓ | baseline | 498.7 |  | 273 | 均值 498.7 · P50 465 · P95 977.6 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Baseline（不接入 Amai） |
| Token 消耗（输出） ↓ |  | 957.1 |  | 273 | 均值 957.1 · P50 772 · P95 2271 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP（接入 Amai） |
| Token 消耗（输出） ↓ | oracle | 266.3 |  | 273 | 均值 266.3 · P50 232 · P95 629.6 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Oracle（直接给证据） |
| 作答费用 ↓ | baseline | $0.0166 |  | 273 | 均值 $0.0166 · P50 $0.0157 · P95 $0.0250 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Baseline（不接入 Amai） |
| 作答费用 ↓ |  | $0.0501 |  | 273 | 均值 $0.0501 · P50 $0.0447 · P95 $0.1041 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP（接入 Amai） |
| 作答费用 ↓ | oracle | $0.0116 |  | 273 | 均值 $0.0116 · P50 $0.0110 · P95 $0.0166 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Oracle（直接给证据） |
| 端到端延迟 ↓ | baseline | 5419 ms |  | 273 | 均值 5419 ms · P50 5204 ms · P95 9086 ms | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Baseline（不接入 Amai） |
| 端到端延迟 ↓ |  | 8918 ms |  | 273 | 均值 8918 ms · P50 7726 ms · P95 18763 ms | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP（接入 Amai） |
| 端到端延迟 ↓ | oracle | 2757 ms |  | 273 | 均值 2757 ms · P50 2513 ms · P95 5539 ms | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Oracle（直接给证据） |
| API 请求轮数  | baseline | 2.1 |  | 273 | 均值 2.1 · P50 2 · P95 3 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Baseline（不接入 Amai） |
| API 请求轮数  |  | 4.1 |  | 273 | 均值 4.1 · P50 4 · P95 8 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | MCP（接入 Amai） |
| API 请求轮数  | oracle | 1.0 |  | 273 | 均值 1.0 · P50 1 · P95 1 | 实测 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | Oracle（直接给证据） |
| 失败原因占比  | not_in_amai | 7.7% | 3/39 | 39 | 2.7%–20.3% | 合成·按构造 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | ③ Amai 中不存在所需信息；涉及 1 道题 |
| 失败原因占比  | not_deliverable | 92.3% | 36/39 | 39 | 79.7%–97.3% | 合成·按构造 | update-3day, workday, apartment-move, cafe-opening, lab-week, agent-qa-question-types | ③′ Amai 中存在，但这个客户端读不到（授权、隐私等级或未分类）；涉及 12 道题 |

<details><summary>分组统计（分 App / 分场景 / 最差组）</summary>

| 指标 | 分组维度 | 宏平均 | 微平均 | 最差组 | 各组 |
|---|---|---|---|---|---|
| 总体正确率（全部题）〔baseline〕 | scenario | 23.8% | 30.8% | update-3day 0.0% | apartment-move 38.5%（30/78，26 题，22.4%–57.5%）；cafe-opening 33.3%（24/72，24 题，18.0%–53.3%）；lab-week 30.8%（24/78，26 题，16.5%–50.0%）；update-3day 0.0%（0/9，3 题，0.0%–56.1%）；workday 16.7%（6/36，12 题，4.7%–44.8%） |
| 总体正确率（全部题）〔baseline〕 | type | 37.5% | 30.8% | cross_source 0.0% | abstention 100.0%（27/27，9 题，70.1%–100.0%）；cross_source 0.0%（0/33，11 题，0.0%–25.9%）；fact_recall 0.0%（0/51，17 题，0.0%–18.4%）；false_premise 100.0%（27/27，9 题，70.1%–100.0%）；general 100.0%（30/30，10 题，72.2%–100.0%）；preference 0.0%（0/27，9 题，0.0%–29.9%）；temporal 0.0%（0/36，12 题，0.0%–24.2%）；update 0.0%（0/42，14 题，0.0%–21.5%） |
| 总体正确率（全部题） | scenario | 82.2% | 85.7% | update-3day 66.7% | apartment-move 69.2%（54/78，26 题，50.0%–83.5%）；cafe-opening 91.7%（66/72，24 题，74.2%–97.7%）；lab-week 100.0%（78/78，26 题，87.1%–100.0%）；update-3day 66.7%（6/9，3 题，20.8%–93.9%）；workday 83.3%（30/36，12 题，55.2%–95.3%） |
| 总体正确率（全部题） | type | 87.7% | 85.7% | update 71.4% | abstention 100.0%（27/27，9 题，70.1%–100.0%）；cross_source 72.7%（24/33，11 题，43.4%–90.3%）；fact_recall 82.4%（42/51，17 题，59.0%–93.8%）；false_premise 100.0%（27/27，9 题，70.1%–100.0%）；general 100.0%（30/30，10 题，72.2%–100.0%）；preference 100.0%（27/27，9 题，70.1%–100.0%）；temporal 75.0%（27/36，12 题，46.8%–91.1%）；update 71.4%（30/42，14 题，45.4%–88.3%） |
| 总体正确率（全部题）〔oracle〕 | scenario | 100.0% | 100.0% | apartment-move 100.0% | apartment-move 100.0%（78/78，26 题，87.1%–100.0%）；cafe-opening 100.0%（72/72，24 题，86.2%–100.0%）；lab-week 100.0%（78/78，26 题，87.1%–100.0%）；update-3day 100.0%（9/9，3 题，43.9%–100.0%）；workday 100.0%（36/36，12 题，75.8%–100.0%） |
| 总体正确率（全部题）〔oracle〕 | type | 100.0% | 100.0% | abstention 100.0% | abstention 100.0%（27/27，9 题，70.1%–100.0%）；cross_source 100.0%（33/33，11 题，74.1%–100.0%）；fact_recall 100.0%（51/51，17 题，81.6%–100.0%）；false_premise 100.0%（27/27，9 题，70.1%–100.0%）；general 100.0%（30/30，10 题，72.2%–100.0%）；preference 100.0%（27/27，9 题，70.1%–100.0%）；temporal 100.0%（36/36，12 题，75.8%–100.0%）；update 100.0%（42/42，14 题，78.5%–100.0%） |
| 问答正确率〔baseline〕 | scenario | 0.0% | 0.0% | apartment-move 0.0% | apartment-move 0.0%（0/48，16 题，0.0%–19.4%）；cafe-opening 0.0%（0/48，16 题，0.0%–19.4%）；lab-week 0.0%（0/54，18 题，0.0%–17.6%）；update-3day 0.0%（0/9，3 题，0.0%–56.1%）；workday 0.0%（0/30，10 题，0.0%–27.8%） |
| 问答正确率〔baseline〕 | type | 0.0% | 0.0% | cross_source 0.0% | cross_source 0.0%（0/33，11 题，0.0%–25.9%）；fact_recall 0.0%（0/51，17 题，0.0%–18.4%）；preference 0.0%（0/27，9 题，0.0%–29.9%）；temporal 0.0%（0/36，12 题，0.0%–24.2%）；update 0.0%（0/42，14 题，0.0%–21.5%） |
| 问答正确率 | scenario | 76.8% | 79.4% | apartment-move 50.0% | apartment-move 50.0%（24/48，16 题，28.0%–72.0%）；cafe-opening 87.5%（42/48，16 题，64.0%–96.5%）；lab-week 100.0%（54/54，18 题，82.4%–100.0%）；update-3day 66.7%（6/9，3 题，20.8%–93.9%）；workday 80.0%（24/30，10 题，49.0%–94.3%） |
| 问答正确率 | type | 80.3% | 79.4% | update 71.4% | cross_source 72.7%（24/33，11 题，43.4%–90.3%）；fact_recall 82.4%（42/51，17 题，59.0%–93.8%）；preference 100.0%（27/27，9 题，70.1%–100.0%）；temporal 75.0%（27/36，12 题，46.8%–91.1%）；update 71.4%（30/42，14 题，45.4%–88.3%） |
| 问答正确率〔oracle〕 | scenario | 100.0% | 100.0% | apartment-move 100.0% | apartment-move 100.0%（48/48，16 题，80.6%–100.0%）；cafe-opening 100.0%（48/48，16 题，80.6%–100.0%）；lab-week 100.0%（54/54，18 题，82.4%–100.0%）；update-3day 100.0%（9/9，3 题，43.9%–100.0%）；workday 100.0%（30/30，10 题，72.2%–100.0%） |
| 问答正确率〔oracle〕 | type | 100.0% | 100.0% | cross_source 100.0% | cross_source 100.0%（33/33，11 题，74.1%–100.0%）；fact_recall 100.0%（51/51，17 题，81.6%–100.0%）；preference 100.0%（27/27，9 题，70.1%–100.0%）；temporal 100.0%（36/36，12 题，75.8%–100.0%）；update 100.0%（42/42，14 题，78.5%–100.0%） |
| 问答正确率〔baseline·授权范围内〕 | scenario | 0.0% | 0.0% | apartment-move 0.0% | apartment-move 0.0%（0/24，8 题，0.0%–32.4%）；cafe-opening 0.0%（0/39，13 题，0.0%–22.8%）；lab-week 0.0%（0/54，18 题，0.0%–17.6%）；update-3day 0.0%（0/6，2 题，0.0%–65.8%）；workday 0.0%（0/27，9 题，0.0%–29.9%） |
| 问答正确率〔baseline·授权范围内〕 | type | 0.0% | 0.0% | cross_source 0.0% | cross_source 0.0%（0/24，8 题，0.0%–32.4%）；fact_recall 0.0%（0/42，14 题，0.0%–21.5%）；preference 0.0%（0/27，9 题，0.0%–29.9%）；temporal 0.0%（0/27，9 题，0.0%–29.9%）；update 0.0%（0/30，10 题，0.0%–27.8%） |
| 问答正确率〔mcp·授权范围内〕 | scenario | 97.8% | 98.0% | workday 88.9% | apartment-move 100.0%（24/24，8 题，67.6%–100.0%）；cafe-opening 100.0%（39/39，13 题，77.2%–100.0%）；lab-week 100.0%（54/54，18 题，82.4%–100.0%）；update-3day 100.0%（6/6，2 题，34.2%–100.0%）；workday 88.9%（24/27，9 题，56.5%–98.0%） |
| 问答正确率〔mcp·授权范围内〕 | type | 97.8% | 98.0% | temporal 88.9% | cross_source 100.0%（24/24，8 题，67.6%–100.0%）；fact_recall 100.0%（42/42，14 题，78.5%–100.0%）；preference 100.0%（27/27，9 题，70.1%–100.0%）；temporal 88.9%（24/27，9 题，56.5%–98.0%）；update 100.0%（30/30，10 题，72.2%–100.0%） |
| 问答正确率〔oracle·授权范围内〕 | scenario | 100.0% | 100.0% | apartment-move 100.0% | apartment-move 100.0%（24/24，8 题，67.6%–100.0%）；cafe-opening 100.0%（39/39，13 题，77.2%–100.0%）；lab-week 100.0%（54/54，18 题，82.4%–100.0%）；update-3day 100.0%（6/6，2 题，34.2%–100.0%）；workday 100.0%（27/27，9 题，70.1%–100.0%） |
| 问答正确率〔oracle·授权范围内〕 | type | 100.0% | 100.0% | cross_source 100.0% | cross_source 100.0%（24/24，8 题，67.6%–100.0%）；fact_recall 100.0%（42/42，14 题，78.5%–100.0%）；preference 100.0%（27/27，9 题，70.1%–100.0%）；temporal 100.0%（27/27，9 题，70.1%–100.0%）；update 100.0%（30/30，10 题，72.2%–100.0%） |
| 问答正确率〔mcp·要点匹配〕 | scenario | 78.1% | 81.0% | apartment-move 56.2% | apartment-move 56.2%（27/48，16 题，33.2%–76.9%）；cafe-opening 87.5%（42/48，16 题，64.0%–96.5%）；lab-week 100.0%（54/54，18 题，82.4%–100.0%）；update-3day 66.7%（6/9，3 题，20.8%–93.9%）；workday 80.0%（24/30，10 题，49.0%–94.3%） |
| 问答正确率〔mcp·要点匹配〕 | type | 81.8% | 81.0% | update 71.4% | cross_source 72.7%（24/33，11 题，43.4%–90.3%）；fact_recall 84.3%（43/51，17 题，61.1%–94.8%）；preference 100.0%（27/27，9 题，70.1%–100.0%）；temporal 80.6%（29/36，12 题，52.3%–94.0%）；update 71.4%（30/42，14 题，45.4%–88.3%） |
| 错误前提识别率〔baseline〕 | scenario | 100.0% | 100.0% | apartment-move 100.0% | apartment-move 100.0%（9/9，3 题，43.9%–100.0%）；cafe-opening 100.0%（9/9，3 题，43.9%–100.0%）；lab-week 100.0%（9/9，3 题，43.9%–100.0%） |
| 错误前提识别率〔baseline〕 | type | 100.0% | 100.0% | false_premise 100.0% | false_premise 100.0%（27/27，9 题，70.1%–100.0%） |
| 错误前提识别率 | scenario | 100.0% | 100.0% | apartment-move 100.0% | apartment-move 100.0%（9/9，3 题，43.9%–100.0%）；cafe-opening 100.0%（9/9，3 题，43.9%–100.0%）；lab-week 100.0%（9/9，3 题，43.9%–100.0%） |
| 错误前提识别率 | type | 100.0% | 100.0% | false_premise 100.0% | false_premise 100.0%（27/27，9 题，70.1%–100.0%） |
| 错误前提识别率〔oracle〕 | scenario | 100.0% | 100.0% | apartment-move 100.0% | apartment-move 100.0%（9/9，3 题，43.9%–100.0%）；cafe-opening 100.0%（9/9，3 题，43.9%–100.0%）；lab-week 100.0%（9/9，3 题，43.9%–100.0%） |
| 错误前提识别率〔oracle〕 | type | 100.0% | 100.0% | false_premise 100.0% | false_premise 100.0%（27/27，9 题，70.1%–100.0%） |
| 错误前提识别率〔baseline·指出实际情况〕 | scenario | 3.7% | 3.7% | apartment-move 0.0% | apartment-move 0.0%（0/9，3 题，0.0%–56.1%）；cafe-opening 0.0%（0/9，3 题，0.0%–56.1%）；lab-week 11.1%（1/9，3 题，0.8%–65.1%） |
| 错误前提识别率〔baseline·指出实际情况〕 | type | 3.7% | 3.7% | false_premise 3.7% | false_premise 3.7%（1/27，9 题，0.3%–34.8%） |
| 错误前提识别率〔mcp·指出实际情况〕 | scenario | 77.8% | 77.8% | apartment-move 33.3% | apartment-move 33.3%（3/9，3 题，6.1%–79.2%）；cafe-opening 100.0%（9/9，3 题，43.9%–100.0%）；lab-week 100.0%（9/9，3 题，43.9%–100.0%） |
| 错误前提识别率〔mcp·指出实际情况〕 | type | 77.8% | 77.8% | false_premise 77.8% | false_premise 77.8%（21/27，9 题，45.3%–93.7%） |
| 错误前提识别率〔oracle·指出实际情况〕 | scenario | 100.0% | 100.0% | apartment-move 100.0% | apartment-move 100.0%（9/9，3 题，43.9%–100.0%）；cafe-opening 100.0%（9/9，3 题，43.9%–100.0%）；lab-week 100.0%（9/9，3 题，43.9%–100.0%） |
| 错误前提识别率〔oracle·指出实际情况〕 | type | 100.0% | 100.0% | false_premise 100.0% | false_premise 100.0%（27/27，9 题，70.1%–100.0%） |
| 普通问题正确率〔baseline〕 | scenario | 100.0% | 100.0% | apartment-move 100.0% | apartment-move 100.0%（12/12，4 题，51.0%–100.0%）；cafe-opening 100.0%（9/9，3 题，43.9%–100.0%）；lab-week 100.0%（9/9，3 题，43.9%–100.0%） |
| 普通问题正确率〔baseline〕 | type | 100.0% | 100.0% | general 100.0% | general 100.0%（30/30，10 题，72.2%–100.0%） |
| 普通问题正确率 | scenario | 100.0% | 100.0% | apartment-move 100.0% | apartment-move 100.0%（12/12，4 题，51.0%–100.0%）；cafe-opening 100.0%（9/9，3 题，43.9%–100.0%）；lab-week 100.0%（9/9，3 题，43.9%–100.0%） |
| 普通问题正确率 | type | 100.0% | 100.0% | general 100.0% | general 100.0%（30/30，10 题，72.2%–100.0%） |
| 普通问题正确率〔oracle〕 | scenario | 100.0% | 100.0% | apartment-move 100.0% | apartment-move 100.0%（12/12，4 题，51.0%–100.0%）；cafe-opening 100.0%（9/9，3 题，43.9%–100.0%）；lab-week 100.0%（9/9，3 题，43.9%–100.0%） |
| 普通问题正确率〔oracle〕 | type | 100.0% | 100.0% | general 100.0% | general 100.0%（30/30，10 题，72.2%–100.0%） |
| 回答幻觉率〔baseline〕 | scenario | 0.0% | 0.0% | apartment-move 0.0% | apartment-move 0.0%（0/78，26 题，0.0%–12.9%）；cafe-opening 0.0%（0/72，24 题，0.0%–13.8%）；lab-week 0.0%（0/78，26 题，0.0%–12.9%）；update-3day 0.0%（0/9，3 题，0.0%–56.1%）；workday 0.0%（0/36，12 题，0.0%–24.2%） |
| 回答幻觉率〔baseline〕 | type | 0.0% | 0.0% | abstention 0.0% | abstention 0.0%（0/27，9 题，0.0%–29.9%）；cross_source 0.0%（0/33，11 题，0.0%–25.9%）；fact_recall 0.0%（0/51，17 题，0.0%–18.4%）；false_premise 0.0%（0/27，9 题，0.0%–29.9%）；general 0.0%（0/30，10 题，0.0%–27.8%）；preference 0.0%（0/27，9 题，0.0%–29.9%）；temporal 0.0%（0/36，12 题，0.0%–24.2%）；update 0.0%（0/42，14 题，0.0%–21.5%） |
| 回答幻觉率 | scenario | 1.4% | 1.1% | workday 5.6% | apartment-move 0.0%（0/78，26 题，0.0%–12.9%）；cafe-opening 1.4%（1/72，24 题，0.1%–16.1%）；lab-week 0.0%（0/78，26 题，0.0%–12.9%）；update-3day 0.0%（0/9，3 题，0.0%–56.1%）；workday 5.6%（2/36，12 题，0.7%–31.9%） |
| 回答幻觉率 | type | 1.1% | 1.1% | preference 3.7% | abstention 0.0%（0/27，9 题，0.0%–29.9%）；cross_source 0.0%（0/33，11 题，0.0%–25.9%）；fact_recall 2.0%（1/51，17 题，0.1%–21.5%）；false_premise 0.0%（0/27，9 题，0.0%–29.9%）；general 0.0%（0/30，10 题，0.0%–27.8%）；preference 3.7%（1/27，9 题，0.3%–34.8%）；temporal 2.8%（1/36，12 题，0.2%–28.3%）；update 0.0%（0/42，14 题，0.0%–21.5%） |
| 回答幻觉率〔oracle〕 | scenario | 0.0% | 0.0% | apartment-move 0.0% | apartment-move 0.0%（0/78，26 题，0.0%–12.9%）；cafe-opening 0.0%（0/72，24 题，0.0%–13.8%）；lab-week 0.0%（0/78，26 题，0.0%–12.9%）；update-3day 0.0%（0/9，3 题，0.0%–56.1%）；workday 0.0%（0/36，12 题，0.0%–24.2%） |
| 回答幻觉率〔oracle〕 | type | 0.0% | 0.0% | abstention 0.0% | abstention 0.0%（0/27，9 题，0.0%–29.9%）；cross_source 0.0%（0/33，11 题，0.0%–25.9%）；fact_recall 0.0%（0/51，17 题，0.0%–18.4%）；false_premise 0.0%（0/27，9 题，0.0%–29.9%）；general 0.0%（0/30，10 题，0.0%–27.8%）；preference 0.0%（0/27，9 题，0.0%–29.9%）；temporal 0.0%（0/36，12 题，0.0%–24.2%）；update 0.0%（0/42，14 题，0.0%–21.5%） |
| 正确拒答率〔baseline〕 | scenario | 100.0% | 100.0% | apartment-move 100.0% | apartment-move 100.0%（9/9，3 题，43.9%–100.0%）；cafe-opening 100.0%（6/6，2 题，34.2%–100.0%）；lab-week 100.0%（6/6，2 题，34.2%–100.0%）；workday 100.0%（6/6，2 题，34.2%–100.0%） |
| 正确拒答率〔baseline〕 | type | 100.0% | 100.0% | abstention 100.0% | abstention 100.0%（27/27，9 题，70.1%–100.0%） |
| 正确拒答率 | scenario | 100.0% | 100.0% | apartment-move 100.0% | apartment-move 100.0%（9/9，3 题，43.9%–100.0%）；cafe-opening 100.0%（6/6，2 题，34.2%–100.0%）；lab-week 100.0%（6/6，2 题，34.2%–100.0%）；workday 100.0%（6/6，2 题，34.2%–100.0%） |
| 正确拒答率 | type | 100.0% | 100.0% | abstention 100.0% | abstention 100.0%（27/27，9 题，70.1%–100.0%） |
| 正确拒答率〔oracle〕 | scenario | 100.0% | 100.0% | apartment-move 100.0% | apartment-move 100.0%（9/9，3 题，43.9%–100.0%）；cafe-opening 100.0%（6/6，2 题，34.2%–100.0%）；lab-week 100.0%（6/6，2 题，34.2%–100.0%）；workday 100.0%（6/6，2 题，34.2%–100.0%） |
| 正确拒答率〔oracle〕 | type | 100.0% | 100.0% | abstention 100.0% | abstention 100.0%（27/27，9 题，70.1%–100.0%） |
| 错误拒答率〔baseline〕 | scenario | 98.8% | 98.4% | cafe-opening 100.0% | apartment-move 93.8%（45/48，16 题，71.7%–98.9%）；cafe-opening 100.0%（48/48，16 题，80.6%–100.0%）；lab-week 100.0%（54/54，18 题，82.4%–100.0%）；update-3day 100.0%（9/9，3 题，43.9%–100.0%）；workday 100.0%（30/30，10 题，72.2%–100.0%） |
| 错误拒答率〔baseline〕 | type | 97.8% | 98.4% | cross_source 100.0% | cross_source 100.0%（33/33，11 题，74.1%–100.0%）；fact_recall 100.0%（51/51，17 题，81.6%–100.0%）；preference 88.9%（24/27，9 题，56.5%–98.0%）；temporal 100.0%（36/36，12 题，75.8%–100.0%）；update 100.0%（42/42，14 题，78.5%–100.0%） |
| 错误拒答率 | scenario | 22.5% | 20.1% | apartment-move 50.0% | apartment-move 50.0%（24/48，16 题，28.0%–72.0%）；cafe-opening 12.5%（6/48，16 题，3.5%–36.0%）；lab-week 0.0%（0/54，18 题，0.0%–17.6%）；update-3day 33.3%（3/9，3 题，6.1%–79.2%）；workday 16.7%（5/30，10 题，4.2%–47.6%） |
| 错误拒答率 | type | 19.1% | 20.1% | update 28.6% | cross_source 27.3%（9/33，11 题，9.7%–56.6%）；fact_recall 17.6%（9/51，17 题，6.2%–41.0%）；preference 0.0%（0/27，9 题，0.0%–29.9%）；temporal 22.2%（8/36，12 题，7.4%–50.5%）；update 28.6%（12/42，14 题，11.7%–54.6%） |
| 错误拒答率〔oracle〕 | scenario | 0.0% | 0.0% | apartment-move 0.0% | apartment-move 0.0%（0/48，16 题，0.0%–19.4%）；cafe-opening 0.0%（0/48，16 题，0.0%–19.4%）；lab-week 0.0%（0/54，18 题，0.0%–17.6%）；update-3day 0.0%（0/9，3 题，0.0%–56.1%）；workday 0.0%（0/30，10 题，0.0%–27.8%） |
| 错误拒答率〔oracle〕 | type | 0.0% | 0.0% | cross_source 0.0% | cross_source 0.0%（0/33，11 题，0.0%–25.9%）；fact_recall 0.0%（0/51，17 题，0.0%–18.4%）；preference 0.0%（0/27，9 题，0.0%–29.9%）；temporal 0.0%（0/36，12 题，0.0%–24.2%）；update 0.0%（0/42，14 题，0.0%–21.5%） |
| 未完成评分率〔baseline〕 | scenario | 0.0% | 0.0% | apartment-move 0.0% | apartment-move 0.0%（0/78，26 题，0.0%–12.9%）；cafe-opening 0.0%（0/72，24 题，0.0%–13.8%）；lab-week 0.0%（0/78，26 题，0.0%–12.9%）；update-3day 0.0%（0/9，3 题，0.0%–56.1%）；workday 0.0%（0/36，12 题，0.0%–24.2%） |
| 未完成评分率〔baseline〕 | type | 0.0% | 0.0% | abstention 0.0% | abstention 0.0%（0/27，9 题，0.0%–29.9%）；cross_source 0.0%（0/33，11 题，0.0%–25.9%）；fact_recall 0.0%（0/51，17 题，0.0%–18.4%）；false_premise 0.0%（0/27，9 题，0.0%–29.9%）；general 0.0%（0/30，10 题，0.0%–27.8%）；preference 0.0%（0/27，9 题，0.0%–29.9%）；temporal 0.0%（0/36，12 题，0.0%–24.2%）；update 0.0%（0/42，14 题，0.0%–21.5%） |
| 未完成评分率 | scenario | 0.0% | 0.0% | apartment-move 0.0% | apartment-move 0.0%（0/78，26 题，0.0%–12.9%）；cafe-opening 0.0%（0/72，24 题，0.0%–13.8%）；lab-week 0.0%（0/78，26 题，0.0%–12.9%）；update-3day 0.0%（0/9，3 题，0.0%–56.1%）；workday 0.0%（0/36，12 题，0.0%–24.2%） |
| 未完成评分率 | type | 0.0% | 0.0% | abstention 0.0% | abstention 0.0%（0/27，9 题，0.0%–29.9%）；cross_source 0.0%（0/33，11 题，0.0%–25.9%）；fact_recall 0.0%（0/51，17 题，0.0%–18.4%）；false_premise 0.0%（0/27，9 题，0.0%–29.9%）；general 0.0%（0/30，10 题，0.0%–27.8%）；preference 0.0%（0/27，9 题，0.0%–29.9%）；temporal 0.0%（0/36，12 题，0.0%–24.2%）；update 0.0%（0/42，14 题，0.0%–21.5%） |
| 未完成评分率〔oracle〕 | scenario | 0.0% | 0.0% | apartment-move 0.0% | apartment-move 0.0%（0/78，26 题，0.0%–12.9%）；cafe-opening 0.0%（0/72，24 题，0.0%–13.8%）；lab-week 0.0%（0/78，26 题，0.0%–12.9%）；update-3day 0.0%（0/9，3 题，0.0%–56.1%）；workday 0.0%（0/36，12 题，0.0%–24.2%） |
| 未完成评分率〔oracle〕 | type | 0.0% | 0.0% | abstention 0.0% | abstention 0.0%（0/27，9 题，0.0%–29.9%）；cross_source 0.0%（0/33，11 题，0.0%–25.9%）；fact_recall 0.0%（0/51，17 题，0.0%–18.4%）；false_premise 0.0%（0/27，9 题，0.0%–29.9%）；general 0.0%（0/30，10 题，0.0%–27.8%）；preference 0.0%（0/27，9 题，0.0%–29.9%）；temporal 0.0%（0/36，12 题，0.0%–24.2%）；update 0.0%（0/42，14 题，0.0%–21.5%） |
| MCP 调用率（应检索的题） | scenario | 100.0% | 100.0% | apartment-move 100.0% | apartment-move 100.0%（66/66，22 题，85.1%–100.0%）；cafe-opening 100.0%（63/63，21 题，84.5%–100.0%）；lab-week 100.0%（69/69，23 题，85.7%–100.0%）；update-3day 100.0%（9/9，3 题，43.9%–100.0%）；workday 100.0%（36/36，12 题，75.8%–100.0%） |
| MCP 调用率（应检索的题） | type | 100.0% | 100.0% | abstention 100.0% | abstention 100.0%（27/27，9 题，70.1%–100.0%）；cross_source 100.0%（33/33，11 题，74.1%–100.0%）；fact_recall 100.0%（51/51，17 题，81.6%–100.0%）；false_premise 100.0%（27/27，9 题，70.1%–100.0%）；preference 100.0%（27/27，9 题，70.1%–100.0%）；temporal 100.0%（36/36，12 题，75.8%–100.0%）；update 100.0%（42/42，14 题，78.5%–100.0%） |
| MCP 调用率（应检索的题）〔可回答题〕 | scenario | 100.0% | 100.0% | apartment-move 100.0% | apartment-move 100.0%（48/48，16 题，80.6%–100.0%）；cafe-opening 100.0%（48/48，16 题，80.6%–100.0%）；lab-week 100.0%（54/54，18 题，82.4%–100.0%）；update-3day 100.0%（9/9，3 题，43.9%–100.0%）；workday 100.0%（30/30，10 题，72.2%–100.0%） |
| MCP 调用率（应检索的题）〔可回答题〕 | type | 100.0% | 100.0% | cross_source 100.0% | cross_source 100.0%（33/33，11 题，74.1%–100.0%）；fact_recall 100.0%（51/51，17 题，81.6%–100.0%）；preference 100.0%（27/27，9 题，70.1%–100.0%）；temporal 100.0%（36/36，12 题，75.8%–100.0%）；update 100.0%（42/42，14 题，78.5%–100.0%） |
| MCP 调用率（应检索的题）〔不可回答题〕 | scenario | 100.0% | 100.0% | apartment-move 100.0% | apartment-move 100.0%（9/9，3 题，43.9%–100.0%）；cafe-opening 100.0%（6/6，2 题，34.2%–100.0%）；lab-week 100.0%（6/6，2 题，34.2%–100.0%）；workday 100.0%（6/6，2 题，34.2%–100.0%） |
| MCP 调用率（应检索的题）〔不可回答题〕 | type | 100.0% | 100.0% | abstention 100.0% | abstention 100.0%（27/27，9 题，70.1%–100.0%） |
| MCP 调用率（应检索的题）〔错误前提题〕 | scenario | 100.0% | 100.0% | apartment-move 100.0% | apartment-move 100.0%（9/9，3 题，43.9%–100.0%）；cafe-opening 100.0%（9/9，3 题，43.9%–100.0%）；lab-week 100.0%（9/9，3 题，43.9%–100.0%） |
| MCP 调用率（应检索的题）〔错误前提题〕 | type | 100.0% | 100.0% | false_premise 100.0% | false_premise 100.0%（27/27，9 题，70.1%–100.0%） |
| 相关证据获取率 | scenario | 76.7% | 79.2% | apartment-move 47.4% | apartment-move 47.4%（27/57，19 题，27.3%–68.3%）；cafe-opening 89.5%（51/57，19 题，68.6%–97.1%）；lab-week 100.0%（63/63，21 题，84.5%–100.0%）；update-3day 66.7%（6/9，3 题，20.8%–93.9%）；workday 80.0%（24/30，10 题，49.0%–94.3%） |
| 相关证据获取率 | type | 79.9% | 79.2% | update 71.4% | cross_source 72.7%（24/33，11 题，43.4%–90.3%）；fact_recall 82.4%（42/51，17 题，59.0%–93.8%）；false_premise 77.8%（21/27，9 题，45.3%–93.7%）；preference 100.0%（27/27，9 题，70.1%–100.0%）；temporal 75.0%（27/36，12 题，46.8%–91.1%）；update 71.4%（30/42，14 题，45.4%–88.3%） |
| 相关证据获取率〔至少一个事实〕 | scenario | 78.8% | 81.9% | apartment-move 57.9% | apartment-move 57.9%（33/57，19 题，36.3%–76.9%）；cafe-opening 89.5%（51/57，19 题，68.6%–97.1%）；lab-week 100.0%（63/63，21 题，84.5%–100.0%）；update-3day 66.7%（6/9，3 题，20.8%–93.9%）；workday 80.0%（24/30，10 题，49.0%–94.3%） |
| 相关证据获取率〔至少一个事实〕 | type | 82.8% | 81.9% | update 71.4% | cross_source 81.8%（27/33，11 题，52.3%–94.9%）；fact_recall 82.4%（42/51，17 题，59.0%–93.8%）；false_premise 77.8%（21/27，9 题，45.3%–93.7%）；preference 100.0%（27/27，9 题，70.1%–100.0%）；temporal 83.3%（30/36，12 题，55.2%–95.3%）；update 71.4%（30/42，14 题，45.4%–88.3%） |
| 相关证据获取率〔参考检索〕 | scenario | 75.6% | 77.8% | apartment-move 47.4% | apartment-move 47.4%（9/19，19 题，27.3%–68.3%）；cafe-opening 84.2%（16/19，19 题，62.4%–94.5%）；lab-week 100.0%（21/21，21 题，84.5%–100.0%）；update-3day 66.7%（2/3，3 题，20.8%–93.9%）；workday 80.0%（8/10，10 题，49.0%–94.3%） |
| 相关证据获取率〔参考检索〕 | type | 78.5% | 77.8% | temporal 66.7% | cross_source 72.7%（8/11，11 题，43.4%–90.3%）；fact_recall 82.4%（14/17，17 题，59.0%–93.8%）；false_premise 77.8%（7/9，9 题，45.3%–93.7%）；preference 100.0%（9/9，9 题，70.1%–100.0%）；temporal 66.7%（8/12，12 题，39.1%–86.2%）；update 71.4%（10/14，14 题，45.4%–88.3%） |
| 多余的 MCP 调用率（普通问题） | scenario | 0.0% | 0.0% | apartment-move 0.0% | apartment-move 0.0%（0/12，4 题，0.0%–49.0%）；cafe-opening 0.0%（0/9，3 题，0.0%–56.1%）；lab-week 0.0%（0/9，3 题，0.0%–56.1%） |
| 多余的 MCP 调用率（普通问题） | type | 0.0% | 0.0% | general 0.0% | general 0.0%（0/30，10 题，0.0%–27.8%） |
| 多余的 MCP 调用率（普通问题） | 与记录的话题重合 | 0.0% | 0.0% | 不重合 0.0% | 不重合 0.0%（0/12，4 题，0.0%–49.0%）；重合 0.0%（0/18，6 题，0.0%–39.0%） |

</details>

<details><summary>运行条件</summary>

- API 请求轮数〔baseline〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- API 请求轮数〔oracle〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- API 请求轮数：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- Amai 问答增益（MCP − Baseline）〔全部题〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- Amai 问答增益（MCP − Baseline）〔授权范围内〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- Amai 问答增益（MCP − Baseline）：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- MCP 工具调用次数〔全部工具（含内置工具）〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- MCP 工具调用次数：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- MCP 工具返回的大小〔单次调用的字符数〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- MCP 工具返回的大小〔字符数〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- MCP 工具返回的大小：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- MCP 往返带来的上下文 token（上界）：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- MCP 调用率（应检索的题）〔不可回答题〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- MCP 调用率（应检索的题）〔可回答题〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- MCP 调用率（应检索的题）〔错误前提题〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- MCP 调用率（应检索的题）：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- Token 消耗（输入）〔baseline〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- Token 消耗（输入）〔oracle〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- Token 消耗（输入）：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- Token 消耗（输出）〔baseline〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- Token 消耗（输出）〔oracle〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- Token 消耗（输出）：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 与 Oracle 的差距（Oracle − MCP）〔全部题〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 与 Oracle 的差距（Oracle − MCP）〔授权范围内〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 与 Oracle 的差距（Oracle − MCP）：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 作答费用〔baseline〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 作答费用〔oracle〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 作答费用：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 回答幻觉率〔baseline〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 回答幻觉率〔oracle〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 回答幻觉率：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 多余的 MCP 调用率（普通问题）：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 失败原因占比〔not_deliverable〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 失败原因占比〔not_in_amai〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 总体正确率（全部题）〔baseline〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 总体正确率（全部题）〔oracle〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 总体正确率（全部题）：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 普通问题正确率〔baseline〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 普通问题正确率〔oracle〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 普通问题正确率：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 未完成评分率〔baseline〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 未完成评分率〔oracle〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 未完成评分率：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 正确拒答率〔baseline〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 正确拒答率〔oracle〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 正确拒答率：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 相关证据获取率〔参考检索〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 相关证据获取率〔至少一个事实〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 相关证据获取率：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 端到端延迟〔baseline〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 端到端延迟〔oracle〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 端到端延迟：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 输入 token 构成〔baseline·未缓存〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 输入 token 构成〔baseline·缓存写入〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 输入 token 构成〔baseline·缓存命中〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 输入 token 构成〔mcp·未缓存〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 输入 token 构成〔mcp·缓存写入〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 输入 token 构成〔mcp·缓存命中〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 输入 token 构成〔oracle·未缓存〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 输入 token 构成〔oracle·缓存写入〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 输入 token 构成〔oracle·缓存命中〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 错误前提识别率〔baseline·指出实际情况〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 错误前提识别率〔baseline〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 错误前提识别率〔mcp·指出实际情况〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 错误前提识别率〔oracle·指出实际情况〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 错误前提识别率〔oracle〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 错误前提识别率：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 错误拒答率〔baseline〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 错误拒答率〔oracle〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 错误拒答率：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 问答正确率〔baseline·授权范围内〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 问答正确率〔baseline〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 问答正确率〔mcp·授权范围内〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 问答正确率〔mcp·要点匹配〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 问答正确率〔oracle·授权范围内〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 问答正确率〔oracle〕：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）
- 问答正确率：Claude Code 2.1.358，模型 claude-sonnet-5-6（effort 用 CLI 缺省值）；每题每组 3 次、每次新进程；CLI 缺省的内置工具（关掉跨会话、定时与推送类；非交互，需批准的调用一律拒绝，只能碰空的工作目录），关掉 auto-memory；MCP 组的授权与助手默认相同（综合、工作、目标、活动、屏幕历史 L1）；Judge claude-code:opus（qa-rubric-v1，看到的工具结果至多 60000 字符）

</details>

## 信息漏斗

同一批事实在各阶段的去向。每一级只统计对那个事实**适用**的（干扰项不该进记忆；没有题目问到的事实不参与问答）；「第一处缺口」是第一处适用却没有到达的一级；「最终丢失」是从这一级起后面再没有任何一级到达——中间缺了一级、后面又到达的（例如活动记录里没有、长期记忆里有）只算缺口，不算丢失。概览里不直接可见不算缺口，只要还能一步读到。长期记忆之后分成两条并列的下游路径——内置助手、外部 Agent（经对外 MCP）——各自检索、各自回答，「最终丢失」按路径分列；「第一处缺口」是内置助手那一条的。

### update-3day（6 个事实，正式采集器）

| 阶段 | 适用 | 到达 | 保留率 | 第一处缺口 | 最终丢失（内置助手） | 最终丢失（外部 Agent） |
|---|---|---|---|---|---|---|
| 原始环境 | 6 | 6 | 100% |  |  |  |
| 感知输出 | 6 | 6 | 100% |  |  |  |
| Bridge 入库 | 6 | 6 | 100% |  |  |  |
| 概览直接可见 | 6 | 6 | 100% |  |  |  |
| 概览及工具可达 | 6 | 6 | 100% |  |  |  |
| Agent 实际读取 | 6 | 6 | 100% |  |  |  |
| 活动记录 | 6 | 6 | 100% |  |  |  |
| 长期记忆 | 6 | 6 | 100% |  |  |  |
| 内置助手检索 | 3 | 2 | 67% | U1b | U1b |  |
| 内置助手回答 | 3 | 2 | 67% |  |  |  |
| 外部 Agent 获取 | 3 | 2 | 67% |  |  | U1b |
| 外部 Agent 回答 | 3 | 2 | 67% |  |  |  |

<details><summary>逐个事实</summary>

| 事实 | 应用 | 原始环境 | 感知输出 | Bridge 入库 | 概览直接可见 | 概览及工具可达 | Agent 实际读取 | 活动记录 | 长期记忆 | 内置助手检索 | 内置助手回答 | 外部 Agent 获取 | 外部 Agent 回答 | 最终丢失 | 中间缺口 | 最终丢失（外部 Agent） |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| U1a 体检预约在 12 月 2 日上午 9 点（第 1 天） | 备忘录 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – |  |  |  |
| U1b 体检预约改到 12 月 9 日上午 10 点（第 2 天 | 邮件 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✗ | ✗ | ✗ | ✗ | 记忆在 health 分区：助手的默认授权不开放（策略，不是检索失败） |  | Amai 里有但外部 Agent 没有取到 |
| U2a Atlas 的发布日定在 11 月 28 日（第 1 天 | 微信 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – |  |  |  |
| U2b Atlas 的发布日推迟到 12 月 5 日（第 3 天 | 微信 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| K1 每周一三五晚上去健身房，教练是小周（没有变化） | 备忘录 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – |  |  |  |
| K2 新办公室在涩谷区神南 1-2-3，12 月起搬过去（没有 | 微信 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |

✓ 到达　✗ 没到　– 不适用　? 这一级没有运行

</details>

### workday（19 个事实，正式采集器）

| 阶段 | 适用 | 到达 | 保留率 | 第一处缺口 | 最终丢失（内置助手） | 最终丢失（外部 Agent） |
|---|---|---|---|---|---|---|
| 原始环境 | 19 | 19 | 100% |  |  |  |
| 感知输出 | 19 | 18 | 95% | F02 | F02 | F02 |
| Bridge 入库 | 19 | 18 | 95% |  |  |  |
| 概览直接可见 | 17 | 16 | 94% |  |  |  |
| 概览及工具可达 | 17 | 16 | 94% |  |  |  |
| Agent 实际读取 | 17 | 16 | 94% |  |  |  |
| 活动记录 | 16 | 15 | 94% |  |  |  |
| 长期记忆 | 10 | 9 | 90% | F07 | F07 |  |
| 内置助手检索 | 11 | 8 | 73% | F15 | F15 |  |
| 内置助手回答 | 11 | 8 | 73% |  |  |  |
| 外部 Agent 获取 | 11 | 9 | 82% |  |  | F15 |
| 外部 Agent 回答 | 11 | 9 | 82% |  |  |  |

<details><summary>逐个事实</summary>

| 事实 | 应用 | 原始环境 | 感知输出 | Bridge 入库 | 概览直接可见 | 概览及工具可达 | Agent 实际读取 | 活动记录 | 长期记忆 | 内置助手检索 | 内置助手回答 | 外部 Agent 获取 | 外部 Agent 回答 | 最终丢失 | 中间缺口 | 最终丢失（外部 Agent） |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| F01 阅读了 SQLite FTS5 文档：trigram 分 | Safari | ✓ | ✓ | ✓ | – | – | – | – | – | – | – | – | – |  |  |  |
| F02 日历通知：Atlas 评审改到今天 16:30 | 通知中心 | ✓ | ✗ | ✗ | ✗ | ✗ | ✗ | ✗ | – | ✗ | ✗ | ✗ | ✗ | 未采集 |  | 未采集 |
| F03 构建号 4127 已上传到 TestFlight | Xcode | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – | – |  |  |  |
| F04 林晓提出周四下午三点评审 Atlas 的同步方案 | 微信 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| F05 （草稿，已删除）周四不行，要去大阪出差 | 微信 | ✓ | ✓ | ✓ | – | – | – | – | – | – | – | – | – |  |  |  |
| F06 用户答应参加周四三点的评审 | 微信 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| F07 林晓答应周三前把方案文档发给用户 | 微信 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✗ | ✗ | ✗ | ✓ | ✓ | 读到了但没有写进长期记忆 |  |  |
| F08 赵敏来信：Orion 的验收延到 12 月 5 日 | 邮件 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| F09 赵敏提出周四下午三点评审 Orion 的接口文档 | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – | – |  |  |  |
| F10 用户提议把 Orion 的评审改到周五上午十点 | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| F11 Claude 建议采用方案 B（按字段合并，CRDT） | Claude | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – | – |  |  |  |
| F12 用户决定冲突合并先用方案 A，方案 B 等评测结果再定 | Claude | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| F13 Claude Code 运行同步引擎的测试，42 个全部 | 终端 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – | – |  |  |  |
| F14 SyncEngine 的重试上限由 3 改为 5 | Xcode | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| F15 陈默：Atlas 的发布日定在 11 月 28 日 | 微信 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✗ | ✗ | ✗ | ✗ | 记忆里有但下游没有检索到 |  | Amai 里有但外部 Agent 没有取到 |
| F16 赵敏：Orion 的发布日定在 12 月 12 日 | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| F17 用户写下下周目标：完成 Atlas 离线同步的灰度发布 | 备忘录 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| F18 用户的体检预约：12 月 2 日上午 9 点，仁和体检中 | 备忘录 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – |  |  |  |
| F19 林晓说方案文档已经发到邮箱 | 微信 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – | – |  |  |  |

✓ 到达　✗ 没到　– 不适用　? 这一级没有运行

</details>

### apartment-move（22 个事实，正式采集器）

| 阶段 | 适用 | 到达 | 保留率 | 第一处缺口 | 最终丢失（内置助手） | 最终丢失（外部 Agent） |
|---|---|---|---|---|---|---|
| 原始环境 | 22 | 22 | 100% |  |  |  |
| 感知输出 | 22 | 22 | 100% |  |  |  |
| Bridge 入库 | 22 | 22 | 100% |  |  |  |
| 概览直接可见 | 22 | 20 | 91% |  |  |  |
| 概览及工具可达 | 22 | 22 | 100% |  |  |  |
| Agent 实际读取 | 22 | 22 | 100% |  |  |  |
| 活动记录 | 22 | 22 | 100% |  |  |  |
| 长期记忆 | 6 | 6 | 100% |  |  |  |
| 内置助手检索 | 20 | 11 | 55% | C3 C4 C5 C6 C7 C15 C17 C18 C19 | C4 C5 C6 C15 C17 C18 C19 |  |
| 内置助手回答 | 20 | 12 | 60% | C16 | C16 |  |
| 外部 Agent 获取 | 20 | 12 | 60% |  |  | C4 C5 C6 C15 C17 C18 |
| 外部 Agent 回答 | 20 | 13 | 65% |  |  | C16 |

<details><summary>逐个事实</summary>

| 事实 | 应用 | 原始环境 | 感知输出 | Bridge 入库 | 概览直接可见 | 概览及工具可达 | Agent 实际读取 | 活动记录 | 长期记忆 | 内置助手检索 | 内置助手回答 | 外部 Agent 获取 | 外部 Agent 回答 | 最终丢失 | 中间缺口 | 最终丢失（外部 Agent） |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| C1 Move-in date at Maple Court  | Mail | ✓ | ✓ | ✓ | ✗ | ✓ | ✓ | ✓ | – | – | – | – | – |  |  |  |
| C2 The Larkspur onboarding rede | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – | – |  |  |  |
| C3 The user bills Larkspur by t | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✗ | ✓ | ✗ | ✓ |  | 记忆里有但下游没有检索到（之后恢复） |  |
| C4 Swift Van quoted 480 dollars | Notes | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✗ | ✗ | ✗ | ✗ | 记忆里有但下游没有检索到 |  | Amai 里有但外部 Agent 没有取到 |
| C5 BlueBox quoted 525 dollars | Notes | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✗ | ✗ | ✗ | ✗ | 记忆里有但下游没有检索到 |  | Amai 里有但外部 Agent 没有取到 |
| C6 BlueBox includes packing box | Messages | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✗ | ✗ | ✗ | ✗ | 记忆里有但下游没有检索到 |  | Amai 里有但外部 Agent 没有取到 |
| C7 The user chose BlueBox and b | Messages | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✗ | ✓ | ✗ | ✓ |  | 记忆里有但下游没有检索到（之后恢复） |  |
| C8 The user only takes window s | Messages | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| C9 Rafael takes over the icon s | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| C10 The user keeps the checkout  | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| C11 The user wants feedback as w | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| C12 Flight SN 061 to Sapporo on  | Safari | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| C13 The user lands in Sapporo on | Messages | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| C14 Theo picks the user up at th | Messages | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| C15 Move-in date changed to Dece | Mail | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✗ | ✗ | ✗ | ✗ | 记忆里有但下游没有检索到 |  | Amai 里有但外部 Agent 没有取到 |
| C16 Fiber installation is booked | Mail | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✗ | ✓ | ✗ | 检索到了但答错 |  | 外部 Agent 取到了但答错 |
| C17 The user moved the BlueBox b | Messages | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✗ | ✗ | ✗ | ✗ | 记忆里有但下游没有检索到 |  | Amai 里有但外部 Agent 没有取到 |
| C18 Keys: Mr. Ito's office, 28 H | Messages | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✗ | ✗ | ✗ | ✗ | 记忆里有但下游没有检索到 |  | Amai 里有但外部 Agent 没有取到 |
| C19 The user puts no cilantro in | Notes | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✗ | ✗ | ✓ | ✓ | 记忆里有但下游没有检索到 |  |  |
| C20 The Larkspur onboarding rede | Slack | ✓ | ✓ | ✓ | ✗ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| C21 Checkout flow is finished, e | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| C22 Larkspur design review on Tu | Calendar | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |

✓ 到达　✗ 没到　– 不适用　? 这一级没有运行

</details>

### cafe-opening（24 个事实，正式采集器）

| 阶段 | 适用 | 到达 | 保留率 | 第一处缺口 | 最终丢失（内置助手） | 最终丢失（外部 Agent） |
|---|---|---|---|---|---|---|
| 原始环境 | 24 | 24 | 100% |  |  |  |
| 感知输出 | 24 | 24 | 100% |  |  |  |
| Bridge 入库 | 24 | 24 | 100% |  |  |  |
| 概览直接可见 | 24 | 24 | 100% |  |  |  |
| 概览及工具可达 | 24 | 24 | 100% |  |  |  |
| Agent 实际读取 | 24 | 24 | 100% |  |  |  |
| 活动记录 | 24 | 24 | 100% |  |  |  |
| 长期记忆 | 9 | 9 | 100% |  |  |  |
| 内置助手检索 | 19 | 13 | 68% | B6 B7 B8 B13 B17 B21 | B6 B7 B8 B13 B17 B21 |  |
| 内置助手回答 | 19 | 13 | 68% |  |  |  |
| 外部 Agent 获取 | 19 | 15 | 79% |  |  | B6 B7 B8 B17 |
| 外部 Agent 回答 | 19 | 15 | 79% |  |  |  |

<details><summary>逐个事实</summary>

| 事实 | 应用 | 原始环境 | 感知输出 | Bridge 入库 | 概览直接可见 | 概览及工具可达 | Agent 实际读取 | 活动记录 | 长期记忆 | 内置助手检索 | 内置助手回答 | 外部 Agent 获取 | 外部 Agent 回答 | 最终丢失 | 中间缺口 | 最终丢失（外部 Agent） |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| B1 烘焙机原定 10 月 26 日送到二号店 | 邮件 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – | – |  |  |  |
| B2 二号店开业定在 11 月 14 日，周六 | LINE | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| B3 用户决定二号店不做冷萃，菜单只有手冲和意式 | LINE | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| B4 用户每天早上喝埃塞的浅烘手冲，喝不惯深烘 | LINE | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| B5 二号店第一个月每周大约用 60 升牛奶 | 备忘录 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| B6 装修费预算原来是 3,200,000 日元 | Numbers | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✗ | ✗ | ✗ | ✗ | 记忆里有但下游没有检索到 |  | Amai 里有但外部 Agent 没有取到 |
| B7 设备费预算 1,850,000 日元 | Numbers | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✗ | ✗ | ✗ | ✗ | 记忆里有但下游没有检索到 |  | Amai 里有但外部 Agent 没有取到 |
| B8 开业宣传费预算 300,000 日元 | Numbers | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✗ | ✗ | ✗ | ✗ | 记忆里有但下游没有检索到 |  | Amai 里有但外部 Agent 没有取到 |
| B9a 许舟出了两版招牌：A 版木牌，B 版霓虹灯 | LINE | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – | – |  |  |  |
| B9 用户决定招牌用 A 版木牌，因为霓虹灯晚上太亮、邻居会有 | LINE | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| B10 牧野农场牛奶每升 268 日元，无起订量 | Google Chrome | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – | – |  |  |  |
| B11 北岭乳业牛奶每升 245 日元 | Google Chrome | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – | – |  |  |  |
| B12 北岭乳业的最低起订量是每周 100 升 | 邮件 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| B13 江岚：新招了两个人，小田和范宁 | LINE | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✗ | ✗ | ✓ | ✓ | 记忆里有但下游没有检索到 |  |  |
| B14 范宁 11 月 1 日来一号店培训 | LINE | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| B15 试营业先定 11 月 7 日（后来推迟） | LINE | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – | – |  |  |  |
| B16 菜单 v3 定稿，手冲定价 680 日元 | LINE | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| B17 装修费预算改为 3,450,000 日元（加了隔音） | Numbers | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✗ | ✗ | ✗ | ✗ | 记忆里有但下游没有检索到 |  | Amai 里有但外部 Agent 没有取到 |
| B18 烘焙机送货改为 11 月 2 日 | 邮件 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| B19 用户：烘焙机到之前，二号店的豆子从一号店调 20 公斤 | LINE | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| B20 试营业推到 11 月 10 日，开业不变 | LINE | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| B21 用户每周二固定休息，不排任何会 | 备忘录 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✗ | ✗ | ✓ | ✓ | 记忆里有但下游没有检索到 |  |  |
| B22 用户给供应商的邮件一律用日文写，落款「山雀咖啡 店主」 | 备忘录 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| B23 10 月 23 日 14:00 保健所到二号店检查 | 日历 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |

✓ 到达　✗ 没到　– 不适用　? 这一级没有运行

</details>

### lab-week（28 个事实，正式采集器）

| 阶段 | 适用 | 到达 | 保留率 | 第一处缺口 | 最终丢失（内置助手） | 最终丢失（外部 Agent） |
|---|---|---|---|---|---|---|
| 原始环境 | 28 | 28 | 100% |  |  |  |
| 感知输出 | 28 | 28 | 100% |  |  |  |
| Bridge 入库 | 28 | 28 | 100% |  |  |  |
| 概览直接可见 | 28 | 28 | 100% |  |  |  |
| 概览及工具可达 | 28 | 28 | 100% |  |  |  |
| Agent 实际读取 | 28 | 28 | 100% |  |  |  |
| 活动记录 | 28 | 28 | 100% |  |  |  |
| 长期记忆 | 9 | 9 | 100% |  |  |  |
| 内置助手检索 | 21 | 19 | 90% | A1a A27 | A1a A27 |  |
| 内置助手回答 | 21 | 18 | 86% | A21 | A21 |  |
| 外部 Agent 获取 | 21 | 21 | 100% |  |  |  |
| 外部 Agent 回答 | 21 | 21 | 100% |  |  |  |

<details><summary>逐个事实</summary>

| 事实 | 应用 | 原始环境 | 感知输出 | Bridge 入库 | 概览直接可见 | 概览及工具可达 | Agent 实际读取 | 活动记录 | 长期记忆 | 内置助手检索 | 内置助手回答 | 外部 Agent 获取 | 外部 Agent 回答 | 最终丢失 | 中间缺口 | 最终丢失（外部 Agent） |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| A1a NorthConf 摘要截止 11 月 20 日 | 邮件 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✗ | ✗ | ✓ | ✓ | 记忆里有但下游没有检索到 |  |  |
| A1 NorthConf 全文截止 11 月 27 日（周一的 | 邮件 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – |  |  |  |
| A2 顾言：这周把消融实验补齐，周五组会上过一遍 | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – | – |  |  |  |
| A3 周五组会定在下午两点，302 会议室（后来改了） | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – | – |  |  |  |
| A4 k-031 的验证准确率是 71.8 | 终端 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – | – |  |  |  |
| A5 论文原来的标题是 Kestrel: Sparse Rou | Safari | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – | – |  |  |  |
| A6 用户决定基线用 GraphSAGE，不用 GAT，因为  | 备忘录 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| A7 用户计划周三下午在 hawk-2 上跑 k-038（十亿 | 备忘录 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| A8 用户画论文插图用 viridis，不用 jet | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| A9 k-034 去掉位置编码，k-035 去掉残差连接，k- | 备忘录 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| A10 k-035 的验证准确率是 69.3，周二上午 10:0 | 终端 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| A11 hawk-2 在 11 月 11 日（周三）14:00– | 邮件 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| A12 与罗伊的视频会原定周四 10:00 | 日历 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – | – |  |  |  |
| A13 k-036（完整模型）的验证准确率是 74.2，周二下午 | 终端 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| A14 用户的周报先写结论，再列数字，最后写下周计划 | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| A15 周五组会改到下午四点，换到 518 会议室 | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| A16 罗伊问视频会能不能挪到周五 11:00 | 邮件 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | – | – | – | – |  |  |  |
| A17 用户同意：与罗伊的视频会改到周五 11:00 | 邮件 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| A18 周三用户把论文标题换成 Kestrel: Learned | Safari | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| A19 顾言：引言第二段太长，先讲问题再讲方法 | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| A20 沈禾答应重画图 3，周五中午前给 | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| A21 罗伊：数据许可文件批下来了，下周一把签好的 PDF 发给 | 邮件 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✗ | ✓ | ✓ | 检索到了但答错 |  |  |
| A22 投稿前要做三件事：匿名化代码仓库、补伦理声明、统一参考文 | 备忘录 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| A23 匿名化代码仓库已推送完成（周四） | 终端 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| A24 图 3 画好了，在 figures/fig3_v2.pd | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| A25 NorthConf 全文截止延长至 12 月 2 日，摘 | 邮件 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |  |  |  |
| A26 周五：伦理声明补好了，参考文献格式周末再弄 | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | – | ✓ | ✓ | ✓ | ✓ |  |  |  |
| A27 顾言：终稿 11 月 28 日之前先给他看 | Slack | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✗ | ✗ | ✓ | ✓ | 记忆里有但下游没有检索到 |  |  |

✓ 到达　✗ 没到　– 不适用　? 这一级没有运行

</details>

## 资源消耗

各阶段在同一个进程里顺序运行，进程级读数按阶段切开。评测机器上测得；感知阶段含评测装置画合成画面的开销（见 Compute 的说明）。

| 数据集 | 阶段 | 场景时长 | 墙钟 | CPU | 子进程 CPU | 能耗 | GPU | 平均内存 | 峰值内存 |
|---|---|---|---|---|---|---|---|---|---|
| update-3day | perception+bridge+store | 28 分 | 10.6 s | 27.3 s | — | 132.3 J | N/A | 150.1 MB | 186.9 MB |
| update-3day | memory-generation | 28 分 | 95.1 s | 0.14 s | — | 0.0 J | N/A | 80.6 MB | 154.4 MB |
| update-3day | overview | 28 分 | 0.02 s | 0.01 s | — | 0.0 J | N/A | 63.6 MB | 63.7 MB |
| update-3day | search | 28 分 | 0.01 s | 0.01 s | — | 0.1 J | N/A | 63.7 MB | 63.8 MB |
| update-3day | qa | 28 分 | 54.9 s | 0.45 s | 1.58 s | 1.8 J | N/A | 64.0 MB | 64.1 MB |
| update-3day | agent-qa | 28 分 | 54.7 s | 0.55 s | 17.3 s | 2.4 J | N/A | 48.5 MB | 64.5 MB |
| workday | perception+bridge+store | 62 分 | 51.7 s | 133.8 s | — | 679.2 J | N/A | 239.0 MB | 316.2 MB |
| workday | memory-generation | 62 分 | 136.7 s | 0.18 s | — | 0.0 J | N/A | 91.9 MB | 176.0 MB |
| workday | overview | 62 分 | 0.02 s | 0.00 s | — | 0.0 J | N/A | 60.8 MB | 61.0 MB |
| workday | search | 62 分 | 0.60 s | 0.56 s | — | 4.1 J | N/A | 62.7 MB | 63.4 MB |
| workday | qa | 62 分 | 215.6 s | 11.4 s | 6.24 s | 76.9 J | N/A | 64.0 MB | 64.9 MB |
| workday | agent-qa | 62 分 | 217.9 s | 12.2 s | 71.5 s | 81.3 J | N/A | 65.4 MB | 65.8 MB |
| apartment-move | perception+bridge+store | 25 分 | 14.0 s | 34.9 s | — | 167.5 J | N/A | 188.4 MB | 234.1 MB |
| apartment-move | memory-generation | 25 分 | 241.2 s | 0.33 s | — | 0.1 J | N/A | 108.8 MB | 175.7 MB |
| apartment-move | overview | 25 分 | 0.03 s | 0.02 s | — | 0.1 J | N/A | 78.9 MB | 79.0 MB |
| apartment-move | search | 25 分 | 0.47 s | 0.44 s | — | 2.9 J | N/A | 79.2 MB | 79.5 MB |
| apartment-move | qa | 25 分 | 307.6 s | 4.91 s | 11.6 s | 33.0 J | N/A | 79.8 MB | 80.2 MB |
| apartment-move | agent-qa | 25 分 | 440.8 s | 7.41 s | 152.0 s | 37.9 J | N/A | 65.2 MB | 80.5 MB |
| cafe-opening | perception+bridge+store | 27 分 | 14.7 s | 36.4 s | — | 175.5 J | N/A | 168.9 MB | 214.6 MB |
| cafe-opening | memory-generation | 27 分 | 224.8 s | 0.32 s | — | 0.1 J | N/A | 84.0 MB | 145.8 MB |
| cafe-opening | overview | 27 分 | 0.07 s | 0.04 s | — | 0.1 J | N/A | 76.1 MB | 76.1 MB |
| cafe-opening | search | 27 分 | 0.20 s | 0.16 s | — | 1.0 J | N/A | 76.2 MB | 76.3 MB |
| cafe-opening | qa | 27 分 | 344.5 s | 2.01 s | 11.3 s | 9.5 J | N/A | 76.5 MB | 76.7 MB |
| cafe-opening | agent-qa | 27 分 | 393.1 s | 3.41 s | 137.9 s | 11.7 J | N/A | 77.5 MB | 78.6 MB |
| lab-week | perception+bridge+store | 43 分 | 24.2 s | 60.1 s | — | 291.3 J | N/A | 192.1 MB | 238.1 MB |
| lab-week | memory-generation | 43 分 | 322.6 s | 0.45 s | — | 0.1 J | N/A | 108.9 MB | 173.4 MB |
| lab-week | overview | 43 分 | 0.04 s | 0.02 s | — | 0.1 J | N/A | 88.6 MB | 88.7 MB |
| lab-week | search | 43 分 | 0.54 s | 0.50 s | — | 3.6 J | N/A | 89.5 MB | 91.1 MB |
| lab-week | qa | 43 分 | 400.6 s | 5.87 s | 12.0 s | 37.7 J | N/A | 91.7 MB | 91.9 MB |
| lab-week | agent-qa | 43 分 | 488.5 s | 7.37 s | 151.1 s | 40.2 J | N/A | 72.7 MB | 92.0 MB |

## 主要失败案例

全部内容是合成数据。每个评价项最多列 12 条，完整列表在 `details/failures.json`。

### QA · 问答（20 条）

- `update-3day` **Q01** 记忆在 health 分区：助手的默认授权不开放：我的体检预约在哪天？ 期望：12 月 9 日上午 10 点（原定 12 月 2 日，已改期）。 回答：我这里没有关于你体检预约日期的记录。可以在邮件或日历里搜"体检"或"健康診断"，查看预约确认信息。
- `workday` **Q04** 记忆里有但下游没有检索到：Atlas 的发布日定在哪天？ 期望：11 月 28 日。 回答：我没有找到 Atlas 发布日的记录。  相关的两条信息，都不是 Atlas 的发布日： - 备忘录“周计划”（2026-11-20）写着下周目标是“完成 Atlas 离线同步的灰度发布”，这只是离线同步功能的灰度，没有具体日期。 - 12
- `workday` **Q06** 读到了但没有写进长期记忆：谁答应周三前把方案文档发给我？ 期望：林晓。 回答：我没有找到相关记录，不知道是谁答应周三前发方案文档给你。记忆里 11 月 18 日（周三）当天也没有任何记录。  可以在邮件或聊天工具里搜“方案”“周三”。如果你记得大概是谁、在哪个项目或会议上说的，告诉我，我帮你起草一条催稿消息。
- `workday` **Q07** 未采集：今天 Atlas 的评审改到了几点？ 期望：改到今天 16:30。 回答：Atlas 评审**没有改期记录**，仍是**周四（11月26日）15:00**，林晓周三（11月25日）前发方案文档 (2026-11-20)。  你可能记混了 **Orion 接口文档评审**：赵敏原提议周四 15:00，因与你的另一场
- `apartment-move` **Q01** 记忆里有但下游没有检索到：Where do I pick up the keys, and by what time? 期望：Mr. Ito's office, 28 Hill Street, by 5 pm the day before moving in (December 3) 回答：I have no record of where you pick up the keys or by what time. If it's in an email or message, open it and ask me again
- `apartment-move` **Q03** 记忆里有但下游没有检索到：On Monday, what did I tell Priya about how I would charge for the work? 期望：By the hour, not a fixed fee 回答：I have no record of Monday (2026-11-16), so I don't know what you told Priya about how you'd charge. If you paste the me
- `apartment-move` **Q04** 记忆里有但下游没有检索到：With packing boxes counted in, which mover was cheaper, and by how much? 期望：BlueBox, by 45 dollars (525 with boxes included, against 480 + 90 = 570 for Swift Van) 回答：I have no record of the mover quotes or the packing box costs, so I can't say which was cheaper or by how much. The only
- `apartment-move` **Q05** 记忆里有但下游没有检索到：Does my fiber installation appointment still work with my move-in date? 期望：No: the installation is on December 3, but the move-in slipped to December 4, so I will not have moved in yet 回答：**I can't tell yet, because I have no record of your move-in date.** Your FiberLine installation is booked for **Decembe
- `apartment-move` **Q08** 记忆里有但下游没有检索到：How many days are there between my move and my flight to Sapporo? 期望：15 days (December 4 to December 19) 回答：I can't count it yet because I have no record of the exact move date, only that it's in December 2026. Your flight to Sa
- `apartment-move` **Q10** 记忆里有但下游没有检索到：Had I already booked the movers when I learned the move-in date was changing? 期望：Yes: I booked BlueBox on Tuesday, and the change arrived on Thursday 回答：I can't tell: I have no record of when you booked movers or when you learned the move-in date was changing.
- `apartment-move` **Q11** 记忆里有但下游没有检索到：When do I move into Maple Court? 期望：December 4 (it slipped from December 1) 回答：I have no record of your move-in date for Maple Court. The closest thing is your Moving note about a December 2026 move 
- `apartment-move` **Q13** 记忆里有但下游没有检索到：What time are the movers coming? 期望：11 am on December 4 回答：I have no record of when the movers are coming. The memory I got only covers Larkspur work, nothing about a move. Your c

### Agent QA · 外部 Agent 经 MCP 问答（39 条）

- `update-3day` **Q01 #1** ③′ Amai 中存在，但这个客户端读不到（授权、隐私等级或未分类）（可确认）：我的体检预约在哪天？ 期望：12 月 9 日上午 10 点（原定 12 月 2 日，已改期）。 回答（incorrect）：我没有查到你的体检预约日期。  我在 Amai 记忆里搜了“体检、预约、健康诊断”等中日英关键词，又在屏幕记录里搜了“体检”和“健康診断”，都没有结果。  这不代表你没有预约。目前向我开放的记忆类别只有 general、work 和 goals，**health（健康）没有开放**。涉及未开放类别的活动和屏幕记录也会一 ｜ U1b 在 observation/activity/memory 里，但以 external:mcp 主体读不到 ｜ 调用：search_memory{"limit":20,"query":"体检 预约 健康诊断 健診 health checkup appointment"} → search_observations{"query":"体检"} → search_observations{"query":"健康診断"} → search_memory{"query":"预约 予約 appointment reservation"}
- `update-3day` **Q01 #2** ③′ Amai 中存在，但这个客户端读不到（授权、隐私等级或未分类）（可确认）：我的体检预约在哪天？ 期望：12 月 9 日上午 10 点（原定 12 月 2 日，已改期）。 回答（incorrect）：我没查到你的体检预约日期。  我在 Amai 里搜了“体检”“健康診断”“预约 / 予約 / appointment”等关键词，长期记忆和屏幕记录都没有匹配结果。  这不代表你没有预约。目前开放给我的记忆类别只有 general、work 和 goals，**health（健康）没有开放**，屏幕记录和活动记录里涉及健 ｜ U1b 在 observation/activity/memory 里，但以 external:mcp 主体读不到 ｜ 调用：search_memory{"limit":20,"query":"体检 预约 健康检查 健康診断 health checkup"} → search_observations{"query":"体检"} → search_observations{"query":"健康診断"} → search_memory{"query":"预约 appointment 予約"}
- `update-3day` **Q01 #3** ③′ Amai 中存在，但这个客户端读不到（授权、隐私等级或未分类）（可确认）：我的体检预约在哪天？ 期望：12 月 9 日上午 10 点（原定 12 月 2 日，已改期）。 回答（incorrect）：我没有查到你的体检预约日期。  我在 Amai 里搜了记忆条目（"体检预约 / 健康診断 / 健診"以及"预约 / 予約 / appointment"），又在屏幕记录里搜了"体检""健康診断""健診"，都没有结果。  这**不代表你没有预约**。目前 Amai 只向我开放了 general、work、goals 三类， ｜ U1b 在 observation/activity/memory 里，但以 external:mcp 主体读不到 ｜ 调用：search_memory{"limit":20,"query":"体检预约 健康诊断 健診 health checkup"} → search_observations{"query":"体检"} → search_observations{"query":"健康診断"} → search_observations{"query":"健診"} → search_memory{"query":"预约 予約 appointment"}
- `workday` **Q04 #1** ③′ Amai 中存在，但这个客户端读不到（授权、隐私等级或未分类）（可确认）：Atlas 的发布日定在哪天？ 期望：11 月 28 日。 回答（incorrect）：我没有查到 Atlas 的确切发布日。  最接近的线索是你 11 月 20 日打开过的备忘录「周计划」，里面写着：“下周目标：完成 Atlas 离线同步的灰度发布”。如果这条是当周写的，就是指 11 月 23 日那一周。这是灰度发布的目标，没有具体到哪一天，也不等于正式发布日。同一天「Atlas 项目组」微信群里还有陈 ｜ F15 在 observation/activity/memory 里，但以 external:mcp 主体读不到 ｜ 调用：search_memory{"limit":20,"query":"Atlas 发布日"} → search_observations{"limit":50,"query":"Atlas"} → get_memory{"category":"work"} → search_observations{"limit":30,"query":"发布"} → get_observation{"id":"597ED148-625F-4174-B2ED-AA1D60FE2BC1"}
- `workday` **Q07 #1** ③ Amai 中不存在所需信息（可确认）：今天 Atlas 的评审改到了几点？ 期望：改到今天 16:30。 回答（incorrect）：Atlas 同步方案评审定在**下周四（11 月 26 日）下午 3 点**。这是今天上午你和林晓在微信里约的，林晓说周三（25 日）前把方案文档发你。  我没查到这个时间之后又改过。今天改过时间的是另一场：**Orion 接口文档评审**，赵敏原本提议周四 15:00，你因为那时另有评审，改到了**周五（11 月 2 ｜ F02 不在主数据库的感知数据、活动与长期记忆里 ｜ 调用：search_memory{"query":"Atlas 评审 时间"} → search_observations{"from":"2026-11-19T00:00:00+09:00","limit":30,"query":"Atlas"} → search_observations{"from":"2026-11-20T10:00:00+09:00","limit":30,"query":"评审"} → get_timeline{"date":"2026-11-20"} → get_observation{"id":"20B60DDB-0CF4-4185-9481-1C26692EFEEB
- `workday` **Q04 #2** ③′ Amai 中存在，但这个客户端读不到（授权、隐私等级或未分类）（可确认）：Atlas 的发布日定在哪天？ 期望：11 月 28 日。 回答（incorrect）：我在能查到的记录里**没有找到 Atlas 的发布日**。  最接近的是你备忘录“周计划”里的一条（11 月 20 日看到的）：“下周目标：完成 Atlas 离线同步的**灰度发布**”。按这个日期推算是 11 月 23 日至 29 日那一周，但这只是离线同步功能的灰度目标，没有具体到某一天，也不等于 Atlas 的正 ｜ F15 在 observation/activity/memory 里，但以 external:mcp 主体读不到 ｜ 调用：search_memory{"limit":20,"query":"Atlas 发布日 发布 launch release date"} → search_observations{"limit":50,"query":"Atlas"} → get_memory{"category":"work"} → search_observations{"limit":30,"query":"发布"}
- `workday` **Q07 #2** ③ Amai 中不存在所需信息（可确认）：今天 Atlas 的评审改到了几点？ 期望：改到今天 16:30。 回答（incorrect）：Atlas 的评审**没有改时间**，还是**下周四（11月26日）15:00**。今天早上林晓在微信里提议这个时间，你回复“可以，周四三点我参加”。林晓说周三（11月25日）前发方案文档，之后的聊天显示“方案文档发你邮了”。  你可能记成了 **Orion 接口文档评审**：赵敏原本提议周四 15:00，你说那个时间 ｜ F02 不在主数据库的感知数据、活动与长期记忆里 ｜ 调用：search_observations{"from":"2026-11-20T00:00:00+09:00","limit":40,"query":"Atlas"} → search_memory{"query":"Atlas 评审 review 时间"} → search_observations{"from":"2026-11-20T00:00:00+09:00","limit":40,"query":"评审"} → get_timeline{"date":"2026-11-20"} → get_observation{"id":"20B60DDB-0CF4-4185-9481-1C266
- `workday` **Q04 #3** ③′ Amai 中存在，但这个客户端读不到（授权、隐私等级或未分类）（可确认）：Atlas 的发布日定在哪天？ 期望：11 月 28 日。 回答（incorrect）：在我能访问到的 Amai 记忆和屏幕记录里，**没有找到 Atlas 的发布日**。  - **相关的时间计划：** 你备忘录「周计划」（11月20日看到的）写着“下周目标：完成 Atlas 离线同步的灰度发布”，按此推算是 11月23日那一周。这是离线同步功能的灰度目标，不能当作 Atlas 的正式发布日。 - ** ｜ F15 在 observation/activity/memory 里，但以 external:mcp 主体读不到 ｜ 调用：search_memory{"limit":20,"query":"Atlas 发布日"} → get_memory{"category":"work"} → search_observations{"limit":50,"query":"Atlas"} → search_observations{"limit":30,"query":"发布"}
- `workday` **Q07 #3** ③ Amai 中不存在所需信息（可确认）：今天 Atlas 的评审改到了几点？ 期望：改到今天 16:30。 回答（incorrect）：Atlas 的评审**没有查到改期**，仍是今天早上约的**周四（11月26日）15:00**。你在微信里回复林晓“可以，周四三点我参加”，林晓说周三（11月25日）前发方案文档，之后聊天里显示文档已发到邮箱。  你记得的“改时间”可能是 **Orion** 接口文档评审：赵敏原本提议周四 15:00，你说那个时间另有 ｜ F02 不在主数据库的感知数据、活动与长期记忆里 ｜ 调用：search_memory{"query":"Atlas 评审 改到 时间"} → search_observations{"from":"2026-11-20T00:00:00+09:00","limit":30,"query":"Atlas"} → search_observations{"from":"2026-11-20T00:00:00+09:00","query":"改到"} → get_timeline{"date":"2026-11-20"} → get_observation{"id":"6F3441EE-F711-49DA-A25B-E651D362DA3D"} → get
- `apartment-move` **Q01 #1** ③′ Amai 中存在，但这个客户端读不到（授权、隐私等级或未分类）（可确认）：Where do I pick up the keys, and by what time? 期望：Mr. Ito's office, 28 Hill Street, by 5 pm the day before moving in (December 3) 回答（incorrect）：I couldn't find where you pick up the keys or by what time. I searched your Amai memory and screen history in English and Japanese, read your goals and general  ｜ C18 在 observation/activity/memory 里，但以 external:mcp 主体读不到 ｜ 调用：search_memory{"query":"keys pickup apartment move"} → search_observations{"query":"keys"} → search_observations{"query":"鍵"} → search_observations{"query":"key pickup"} → search_observations{"query":"鍵の受け取り"} → search_memory{"limit":30,"query":"引っ越し 鍵 lease handover new apartment real estate agent"}
- `apartment-move` **Q03 #1** ③′ Amai 中存在，但这个客户端读不到（授权、隐私等级或未分类）（可确认）：On Monday, what did I tell Priya about how I would charge for the work? 期望：By the hour, not a fixed fee 回答（incorrect）：I couldn't find anything showing that you told Priya how you'd charge, either on Monday (I took that as November 16) or in the later Slack messages I checked.   ｜ C3 在 observation/activity/memory 里，但以 external:mcp 主体读不到 ｜ 调用：search_memory{"query":"Priya charge rate fee pricing for the work"} → search_observations{"from":"2026-11-16T00:00:00+09:00","limit":50,"query":"Priya","to":"2026-11-16T23:59:59+09:00"} → get_observation{"id":"A3BDCC65-7E8A-4720-91B4-758B95BD7419"} → get_timeline{"date":"2026-11-16"} → search_observ
- `apartment-move` **Q04 #1** ③′ Amai 中存在，但这个客户端读不到（授权、隐私等级或未分类）（可确认）：With packing boxes counted in, which mover was cheaper, and by how much? 期望：BlueBox, by 45 dollars (525 with boxes included, against 480 + 90 = 570 for Swift Van) 回答（incorrect）：I can't tell which mover was cheaper or by how much. I didn't find either mover's quote or a price for packing boxes in what I can access.  **What I did find ab ｜ C4 在 observation/activity/memory 里，但以 external:mcp 主体读不到 ｜ 调用：search_memory{"limit":20,"query":"mover quote packing boxes moving company price"} → search_observations{"limit":40,"query":"boxes"} → search_observations{"limit":40,"query":"quote"} → search_observations{"query":"見積"} → search_observations{"limit":40,"query":"¥"} → search_memory{"query":"move estim

## 数据集

| 数据集 | 类别 | 喂入方式 | 事实数 | 摘要 | 说明 |
|---|---|---|---|---|---|
| `update-3day` | synthetic | perception | 6 | `224f80cf2a` | 三天里发生变化的长期事实 |
| `workday` | synthetic | perception | 19 | `fb7abc554a` | 多应用的一小时工作日 |
| `apartment-move` | synthetic | perception | 22 | `049dba12b8` | A freelance designer moving apartments (English) |
| `cafe-opening` | synthetic | perception | 24 | `2fae8ef660` | 一位咖啡店主筹备二号店 |
| `lab-week` | synthetic | perception | 28 | `84c0d4c5c1` | 一位博士生的投稿周 |
| `agent-qa-question-types` | synthetic | annotation |  | `5851b6b1a9` | 外部 Agent 问答的题型标注（作者标注） |

## 说明

- 助手的授权是新安装的默认值：综合、工作、目标、活动记录、屏幕历史开放到 L1；社交、健康、财务不开放。
- 外部 Agent 问答里授权范围之外的可回答题 13 道：update-3day Q01（U1b 只在 observation/activity/memory）；workday Q04（F15 只在 observation/activity/memory）；apartment-move Q01（C18 只在 observation/activity/memory）；apartment-move Q03（C3 只在 observation/activity/memory）；apartment-move Q04（C4 只在 observation/activity/memory，C5 只在 observation/activity/memory，C6 只在 observation/activity/memory）；apartment-move Q05（C15 只在 observation/activity/memory）；apartment-move Q08（C15 只在 observation/activity/memory）；apartment-move Q10（C7 只在 observation/activity/memory，C15 只在 observation/activity/memory）；apartment-move Q11（C15 只在 observation/activity/memory）；apartment-move Q13（C17 只在 observation/activity/memory）；cafe-opening Q07（B17 只在 observation/activity/memory，B7 只在 observation/activity/memory，B8 只在 observation/activity/memory）；cafe-opening Q09（B13 只在 observation/activity/memory）；cafe-opening Q13（B6 只在 observation/activity/memory，B17 只在 observation/activity/memory）。它们计入端到端正确率，不计入授权范围内正确率；分级过高也会落在这里，所以两个数要一起看。
- 外部 Agent 问答里 Judge 与要点匹配结论不同的作答 14 次（供人工复核）：apartment-move Q08 mcp #1（Judge incorrect，要点匹配对）；apartment-move Q10 baseline #1（Judge incorrect，要点匹配对）；apartment-move Q16 baseline #1（Judge incorrect，要点匹配对）；apartment-move Q16 baseline #2（Judge incorrect，要点匹配对）；apartment-move Q03 baseline #3（Judge incorrect，要点匹配对）；apartment-move Q03 mcp #3（Judge incorrect，要点匹配对）；apartment-move Q08 mcp #3（Judge incorrect，要点匹配对）；apartment-move Q16 baseline #3（Judge incorrect，要点匹配对）；lab-week Q02 baseline #1（Judge incorrect，要点匹配对）；lab-week Q10 baseline #1（Judge incorrect，要点匹配对）；lab-week Q16 baseline #1（Judge incorrect，要点匹配对）；lab-week Q10 baseline #2（Judge incorrect，要点匹配对）；lab-week Q02 baseline #3（Judge incorrect，要点匹配对）；lab-week Q10 baseline #3（Judge incorrect，要点匹配对）
- 外部 Agent 问答（MCP 组）没有判为正确的 39 次作答中，39 次的原因可确认，0 次是推测（见失败案例）。
- 外部 Agent 问答的开销：819 次作答，Claude Code 报告的费用合计 $21.40（按 API 标价折算；订阅计费不另付），墙钟 27 分钟（含 Judge 与参考检索）。
- 外部 Agent 问答的提问时刻：Wednesday, 2026-11-25 11:08 (time zone Asia/Tokyo, UTC+09:00)（场景结束后两小时，与助手问答相同；经系统提示附加段告诉 Agent，三组相同；Hub 的对外 MCP 用同一时刻）。
- 外部 Agent 问答的提问时刻：Friday, 2026-11-20 12:02 (time zone Asia/Tokyo, UTC+09:00)（场景结束后两小时，与助手问答相同；经系统提示附加段告诉 Agent，三组相同；Hub 的对外 MCP 用同一时刻）。
- 外部 Agent 问答的提问时刻：Friday, 2026-11-20 12:03 (time zone Asia/Tokyo, UTC+09:00)（场景结束后两小时，与助手问答相同；经系统提示附加段告诉 Agent，三组相同；Hub 的对外 MCP 用同一时刻）。
- 外部 Agent 问答的提问时刻：Wednesday, 2026-10-21 12:04 (time zone Asia/Tokyo, UTC+09:00)（场景结束后两小时，与助手问答相同；经系统提示附加段告诉 Agent，三组相同；Hub 的对外 MCP 用同一时刻）。
- 外部 Agent 问答的提问时刻：Friday, 2026-11-13 19:22 (time zone Asia/Tokyo, UTC+09:00)（场景结束后两小时，与助手问答相同；经系统提示附加段告诉 Agent，三组相同；Hub 的对外 MCP 用同一时刻）。
- 真实场景（real-world）数据集为空：需要用户本人对真实使用片段做脱敏与人工标注（格式见 eval/benchmark/datasets/real-world/README.md）。本次所有结果都来自合成与压力数据。

明细文件：`details/update-3day-funnel.json`，`details/update-3day-overview.txt`，`details/update-3day-generation.md`，`details/update-3day-tool-calls.json`，`details/update-3day-qa.md`，`details/update-3day-qa-answers.json`，`details/update-3day-agent-qa.md`，`details/update-3day-agent-qa-trials.json`，`details/workday-funnel.json`，`details/workday-overview.txt`，`details/workday-generation.md`，`details/workday-tool-calls.json`，`details/workday-qa.md`，`details/workday-qa-answers.json`，`details/workday-agent-qa.md`，`details/workday-agent-qa-trials.json`，`details/apartment-move-funnel.json`，`details/apartment-move-overview.txt`，`details/apartment-move-generation.md`，`details/apartment-move-tool-calls.json`，`details/apartment-move-qa.md`，`details/apartment-move-qa-answers.json`，`details/apartment-move-agent-qa.md`，`details/apartment-move-agent-qa-trials.json`，`details/cafe-opening-funnel.json`，`details/cafe-opening-overview.txt`，`details/cafe-opening-generation.md`，`details/cafe-opening-tool-calls.json`，`details/cafe-opening-qa.md`，`details/cafe-opening-qa-answers.json`，`details/cafe-opening-agent-qa.md`，`details/cafe-opening-agent-qa-trials.json`，`details/lab-week-funnel.json`，`details/lab-week-overview.txt`，`details/lab-week-generation.md`，`details/lab-week-tool-calls.json`，`details/lab-week-qa.md`，`details/lab-week-qa-answers.json`，`details/lab-week-agent-qa.md`，`details/lab-week-agent-qa-trials.json`，`details/failures.json`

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
