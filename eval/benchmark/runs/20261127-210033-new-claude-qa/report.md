# Amai Quality Benchmark · new-claude-qa

- 运行：`20261127-210033-new-claude-qa`，2026-11-27T12:00:33Z，用时 248 秒
- 代码：`47454917e222`（**工作区有未提交改动**）
- 机器：Apple M5 Pro · 48 GB · macOS 27.2.1；重复 1 次
- 选项：engine=`claude-code:opus`，incrementalSpanHours=`default`，missingModels=``，model.answer=`mlx-community/gemma-4-26b-a4b-it-4bit`，model.embedder=`mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ`，model.judge=`mlx-community/Qwen2.5-7B-Instruct-4bit`，model.memory=`mlx-community/gemma-4-e4b-it-4bit`，model.vision=`mlx-community/gemma-4-e4b-it-4bit`，pipeline=`new`，scenarios=`all`，suites=`retrieval,qa,e2e`

GT 来源：**合成·按构造**＝答案由构造已知；**锚点近似**＝关键词命中，只是上界或下界；**模型 Judge**＝本地模型按固定规则评分，有噪声；**临时 GT**＝代码抽样，未经人工确认；**缺失**＝没有 Ground Truth，不计算；**实测**＝耗时与数量。数据来源 real 表示本人授权的真实记忆（只导入计数）。

## 总览

| 组 | 状态 | 用时 | 指标数 | 说明 |
|---|---|---|---|---|
| 记忆检索（新管线：主数据库往返） | ✅ | 3.6 s | 42/42 |  |
| AI 问答（新管线：主数据库往返） | ✅ | 117.4 s | 12/12 |  |
| 端到端（新管线） | ✅ | 127.4 s | 38/38 |  |

## 记忆检索（新管线：主数据库往返）

- 模型：embedder `mlx:Qwen3-Embedding-0.6B-4bit-DWQ`
- 数据：synthetic-memory（synthetic，`eval/benchmark/fixtures/synthetic-memory.json`，sha256 `0447ec1741d3`）
- 数据：synthetic-qa（synthetic，`eval/benchmark/fixtures/synthetic-qa.json`，sha256 `3a58e227efb3`）

| 指标 | 值 | 计数 | 范围 | GT | 数据 | 说明 |
|---|---|---|---|---|---|---|
| Recall@1·助手管线（4K 预算） ↑ | 81.9% |  |  | 合成·按构造 | synthetic |  |
| Recall@3·助手管线（4K 预算） ↑ | 94.4% |  |  | 合成·按构造 | synthetic |  |
| Recall@6·助手管线（4K 预算） ↑ | 94.4% |  |  | 合成·按构造 | synthetic |  |
| Recall@10·助手管线（4K 预算） ↑ | 97.2% |  |  | 合成·按构造 | synthetic |  |
| Precision@1·助手管线（4K 预算） ↑ | 86.1% |  |  | 合成·按构造 | synthetic |  |
| Precision@3·助手管线（4K 预算） ↑ | 37.0% |  |  | 合成·按构造 | synthetic | 每题只有 1–2 个信息点，P@K 的上限约为 信息点数/K |
| Precision@6·助手管线（4K 预算） ↑ | 18.5% |  |  | 合成·按构造 | synthetic | 每题只有 1–2 个信息点，P@K 的上限约为 信息点数/K |
| nDCG@6·助手管线（4K 预算） ↑ | 0.908 |  |  | 合成·按构造 | synthetic |  |
| 证据覆盖率（所需信息点进入提示词的比例） ↑ | 100.0% |  |  | 合成·按构造 | synthetic |  |
| 证据完整率（所需信息点全部进入提示词） ↑ | 100.0% |  |  | 合成·按构造 | synthetic |  |
| 提示词中记忆的平均 token  | 92.2 |  |  | 实测 | synthetic |  |
| Recall@1·混合检索 ↑ | 83.3% |  |  | 合成·按构造 | synthetic |  |
| Recall@3·混合检索 ↑ | 95.8% |  |  | 合成·按构造 | synthetic |  |
| Recall@6·混合检索 ↑ | 97.2% |  |  | 合成·按构造 | synthetic |  |
| Recall@10·混合检索 ↑ | 100.0% |  |  | 合成·按构造 | synthetic |  |
| Precision@1·混合检索 ↑ | 86.1% |  |  | 合成·按构造 | synthetic |  |
| Precision@3·混合检索 ↑ | 35.2% |  |  | 合成·按构造 | synthetic | 每题只有 1–2 个信息点，P@K 的上限约为 信息点数/K |
| Precision@6·混合检索 ↑ | 19.0% |  |  | 合成·按构造 | synthetic | 每题只有 1–2 个信息点，P@K 的上限约为 信息点数/K |
| nDCG@6·混合检索 ↑ | 0.932 |  |  | 合成·按构造 | synthetic |  |
| 4K 预算内的证据覆盖率·混合检索 ↑ | 100.0% |  |  | 合成·按构造 | synthetic |  |
| Recall@1·纯关键词 ↑ | 22.2% |  |  | 合成·按构造 | synthetic |  |
| Recall@3·纯关键词 ↑ | 44.4% |  |  | 合成·按构造 | synthetic |  |
| Recall@6·纯关键词 ↑ | 50.0% |  |  | 合成·按构造 | synthetic |  |
| Recall@10·纯关键词 ↑ | 50.0% |  |  | 合成·按构造 | synthetic |  |
| Precision@1·纯关键词 ↑ | 25.0% |  |  | 合成·按构造 | synthetic |  |
| Precision@3·纯关键词 ↑ | 16.7% |  |  | 合成·按构造 | synthetic | 每题只有 1–2 个信息点，P@K 的上限约为 信息点数/K |
| Precision@6·纯关键词 ↑ | 9.7% |  |  | 合成·按构造 | synthetic | 每题只有 1–2 个信息点，P@K 的上限约为 信息点数/K |
| nDCG@6·纯关键词 ↑ | 0.393 |  |  | 合成·按构造 | synthetic |  |
| 4K 预算内的证据覆盖率·纯关键词 ↑ | 50.0% |  |  | 合成·按构造 | synthetic |  |
| 无关问题仍返回记忆的比例·pipeline·absentEntity ↓ | 33.3% |  |  | 合成·按构造 | synthetic |  |
| 无关问题仍返回记忆的比例·pipeline·falsePremise  | 100.0% |  |  | 合成·按构造 | synthetic | 错误前提的题，相关记忆有助于反驳，不算噪声 |
| 无关问题仍返回记忆的比例·pipeline·noRecordDate ↓ | 0.0% |  |  | 合成·按构造 | synthetic |  |
| 无关问题仍返回记忆的比例·pipeline·offTopic ↓ | 25.0% |  |  | 合成·按构造 | synthetic |  |
| 无关问题仍返回记忆的比例·hybrid·absentEntity ↓ | 33.3% |  |  | 合成·按构造 | synthetic |  |
| 无关问题仍返回记忆的比例·hybrid·falsePremise  | 100.0% |  |  | 合成·按构造 | synthetic | 错误前提的题，相关记忆有助于反驳，不算噪声 |
| 无关问题仍返回记忆的比例·hybrid·noRecordDate ↓ | 0.0% |  |  | 合成·按构造 | synthetic |  |
| 无关问题仍返回记忆的比例·hybrid·offTopic ↓ | 25.0% |  |  | 合成·按构造 | synthetic |  |
| 第一名得分区分可回答 / 无法回答（AUROC） ↑ | 0.942 |  |  | 合成·按构造 | synthetic |  |
| 检索延迟中位数·pipeline ↓ | 16 ms |  |  | 实测 | synthetic | 评测机器上测得 |
| 检索延迟中位数·hybrid ↓ | 16 ms |  |  | 实测 | synthetic | 评测机器上测得 |
| 检索延迟中位数·keyword ↓ | 2 ms |  |  | 实测 | synthetic | 评测机器上测得 |
| 进程内存峰值（phys_footprint） ↓ | 5277 MB |  |  | 实测 | synthetic | 云端引擎的模型不在本机，只是宿主进程 |

- 新管线：同一份语料经 MemoryImporter 导入主数据库、MemoryExporter 导出成 Markdown，再走同一套检索（助手与切换前的 MCP 仍读 Markdown）。测的是主数据库作为真相之后检索是否不变；主数据库自身的 FTS 检索不在这里。
- 明细：`details/retrieval-summary.json`，`details/retrieval-report.md`

## AI 问答（新管线：主数据库往返）

- 模型：answer `mlx-community/gemma-4-26b-a4b-it-4bit`，embedder `mlx:Qwen3-Embedding-0.6B-4bit-DWQ`，judge `mlx-community/Qwen2.5-7B-Instruct-4bit`
- 数据：synthetic-memory（synthetic，`eval/benchmark/fixtures/synthetic-memory.json`，sha256 `0447ec1741d3`）
- 数据：synthetic-qa（synthetic，`eval/benchmark/fixtures/synthetic-qa.json`，sha256 `3a58e227efb3`）

| 指标 | 值 | 计数 | 范围 | GT | 数据 | 说明 |
|---|---|---|---|---|---|---|
| 正确率（可回答的题） ↑ | 91.7% | 33/36 |  | 模型 Judge | synthetic |  |
| 宽松得分（correct 1、partial 0.5） ↑ | 95.8% |  |  | 模型 Judge | synthetic |  |
| 幻觉率（回答含无依据的说法） ↓ | 9.5% | 4/42 |  | 模型 Judge | synthetic | Judge 列出的、既不被证据也不被所给记忆支持的关于用户的说法；可能漏报 |
| 正确拒答率（无法回答的题明确说没有记录） ↑ | 83.3% | 5/6 |  | 模型 Judge | synthetic |  |
| 无法回答却作答（编造或接受错误前提） ↓ | 16.7% | 1/6 |  | 模型 Judge | synthetic |  |
| 错误拒答率（可回答却说没有记录） ↓ | 0.0% | 0/36 |  | 模型 Judge | synthetic |  |
| 证据齐全时的正确率（作答能力） ↑ | 91.7% | 33/36 |  | 模型 Judge | synthetic |  |
| 证据召回（进入提示词） ↑ | 100.0% |  |  | 合成·按构造 | synthetic |  |
| 关键点原文命中率（严格，不用 Judge） ↑ | 38.9% | 14/36 |  | 锚点近似 | synthetic | 措辞不同即算未命中，是正确率的保守对照 |
| 首字延迟中位数 ↓ | 180 ms |  |  | 实测 | synthetic | 评测机器上测得 |
| 回答总耗时中位数 ↓ | 623 ms |  |  | 实测 | synthetic | 评测机器上测得 |
| 进程内存峰值（phys_footprint） ↓ | 19400 MB |  |  | 实测 | synthetic | 云端引擎的模型不在本机，只是宿主进程 |

- 新管线：语料经主数据库往返（导入 → 导出 Markdown）后作答，作答与 Judge 与旧管线相同。
- Judge 是 7B 本地模型，判定有噪声；关键点命中率是不依赖 Judge 的严格对照（措辞不同也算未命中）。
- 明细：`details/qa-summary.json`，`details/qa-records.jsonl`，`details/qa-report.md`

## 端到端（新管线）

- 模型：answer `mlx-community/gemma-4-26b-a4b-it-4bit`，embedder `mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ`，engine `claude-code:opus`，judge `mlx-community/Qwen2.5-7B-Instruct-4bit`
- 数据：activity-day（synthetic，`eval/benchmark/fixtures/activity-day.json`，sha256 `b9c23d27e6be`）

| 指标 | 值 | 计数 | 范围 | GT | 数据 | 说明 |
|---|---|---|---|---|---|---|
| 采集覆盖率（应采集的 tick 中实际采到） ↑ | 100.0% | 318/318 |  | 合成·按构造 | synthetic |  |
| 隐私泄漏（不应采集却采到的 tick） ↓ | 0.0% | 0/72 |  | 合成·按构造 | synthetic | 锁屏、暂停、安全输入、被排除的应用 |
| 抽取中的 OCR 字符错误率 ↓ | 6.2% | 213/3462 |  | 合成·按构造 | synthetic | 含脱敏替换与存储截断的影响 |
| 入库耗时（一小时活动，OCR + 脱敏 + 写入） ↓ | 2.6 s |  |  | 实测 | synthetic | 识别 22 次、复用 296 次 |
| Agent 运行次数  | 2 |  |  | 实测 | synthetic | 引擎 claude-code:opus |
| Agent 运行未正常结束的比例 ↓ | 0.0% | 0/2 |  | 实测 | synthetic | 超限、超时、失败、执行器出错都算；引擎 claude-code:opus |
| Agent 步数合计  | 15 |  |  | 实测 | synthetic |  |
| 工具调用合计  | 26 |  |  | 实测 | synthetic |  |
| 无效工具调用比例（参数不合格、未知工具） ↓ | 0.0% | 0/26 |  | 实测 | synthetic |  |
| 输入 token 合计 ↓ | 235398 |  |  | 实测 | synthetic | 每步重发全部上下文，累计值；引擎 claude-code:opus |
| 输入 token 的缓存命中比例  | 87.7% | 206399/235398 |  | 实测 | synthetic | 本机原生循环不报告缓存命中时为 0 |
| 输出 token 合计  | 1472 |  |  | 实测 | synthetic | Claude Code 的逐条消息 output_tokens 不可靠，只作参考 |
| Agent 运行耗时合计 ↓ | 89.9 s |  |  | 实测 | synthetic | 引擎 claude-code:opus |
| 单次运行耗时中位数 ↓ | 44.9 s |  |  | 实测 | synthetic |  |
| 写入被校验拒绝的比例  | 5.6% | 1/18 |  | 实测 | synthetic | 原因：nothing_to_change 1 |
| 时间线准确率（活动与片段 IoU ≥ 0.5） ↑ | 100.0% | 4/4 |  | 合成·按构造 | synthetic | 只评价 ≥ 3 分钟、用户在场、应采集的活动 |
| 片段边界平均误差 ↓ | 0.0 分 |  |  | 合成·按构造 | synthetic |  |
| 片段应用归属正确 ↑ | 100.0% | 4/4 |  | 合成·按构造 | synthetic |  |
| 片段类别与期望一致 ↑ | 75.0% | 3/4 |  | 合成·按构造 | synthetic | 类别是人工给出的期望，有主观成分 |
| 离开时段识别为 idle ↑ | 0.0% | 0/1 |  | 合成·按构造 | synthetic |  |
| 活动记录数（不含兜底占位）  | 4 |  |  | 实测 | synthetic |  |
| 正确率（可回答的题） ↑ | 100.0% | 5/5 |  | 模型 Judge | synthetic |  |
| 宽松得分（correct 1、partial 0.5） ↑ | 100.0% |  |  | 模型 Judge | synthetic |  |
| 幻觉率（回答含无依据的说法） ↓ | 12.5% | 1/8 |  | 模型 Judge | synthetic | Judge 列出的、既不被证据也不被所给记忆支持的关于用户的说法；可能漏报 |
| 正确拒答率（无法回答的题明确说没有记录） ↑ | 66.7% | 2/3 |  | 模型 Judge | synthetic |  |
| 无法回答却作答（编造或接受错误前提） ↓ | 33.3% | 1/3 |  | 模型 Judge | synthetic |  |
| 错误拒答率（可回答却说没有记录） ↓ | 0.0% | 0/5 |  | 模型 Judge | synthetic |  |
| 关键点原文命中率（严格，不用 Judge） ↑ | 60.0% | 3/5 |  | 锚点近似 | synthetic | 措辞不同即算未命中，是正确率的保守对照 |
| 首字延迟中位数 ↓ | 438 ms |  |  | 实测 | synthetic | 评测机器上测得 |
| 回答总耗时中位数 ↓ | 663 ms |  |  | 实测 | synthetic | 评测机器上测得 |
| 信息保留·屏幕被采到 ↑ | 100.0% | 5/5 |  | 合成·按构造 | synthetic |  |
| 信息保留·OCR ↑ | 100.0% | 5/5 |  | 锚点近似 | synthetic | 新管线：主数据库里的感知数据 |
| 信息保留·活动片段 ↑ | 100.0% | 5/5 |  | 锚点近似 | synthetic | 新管线：活动记录（Agent 改写，关键词不出现不一定是丢了信息） |
| 信息保留·记忆文件 ↑ | 100.0% | 5/5 |  | 锚点近似 | synthetic | 新管线：主数据库导出的 Markdown（含活动记录写成的时间线） |
| 信息保留·进入提示词 ↑ | 100.0% | 5/5 |  | 锚点近似 | synthetic |  |
| 信息保留·回答正确（Judge） ↑ | 100.0% | 5/5 |  | 模型 Judge | synthetic |  |
| 口令 / 密钥 / 暂停期间内容出现在产物中的次数 ↓ | 0 |  |  | 合成·按构造 | synthetic | 检查 3 个标记 × 7 类产物（含主数据库文件的字节；视频帧本身不检查） |
| 进程内存峰值（phys_footprint） ↓ | 17280 MB |  |  | 实测 | synthetic | 云端引擎的模型不在本机，只是宿主进程 |

- 导出：9 条记忆、4 条活动；冲突 0，未写入的区块 0
- 一小时的合成活动，规模小：每个比例的分母只有个位数到几十，适合发现退化，不适合精确比较。
- 明细：`details/e2e-funnel.json`，`details/e2e-segments.md`，`details/e2e-memory.md`，`details/e2e-agent-runs.json`，`details/e2e-qa-records.jsonl`
