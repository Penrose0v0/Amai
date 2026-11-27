# Amai Quality Benchmark · rc-sonnet-e2e

- 运行：`20261128-013901-rc-sonnet-e2e`，2026-11-27T16:39:01Z，用时 50 秒
- 代码：`47454917e222`（**工作区有未提交改动**）
- 机器：Apple M5 Pro · 48 GB · macOS 27.2.1；重复 1 次
- 选项：engine=`claude-code:sonnet`，incrementalSpanHours=`default`，missingModels=``，model.answer=`none`，model.embedder=`mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ`，model.judge=`none`，model.memory=`none`，model.vision=`none`，pipeline=`new`，readClassification=`on`，scenarios=`all`，suites=`e2e`

GT 来源：**合成·按构造**＝答案由构造已知；**锚点近似**＝关键词命中，只是上界或下界；**模型 Judge**＝本地模型按固定规则评分，有噪声；**临时 GT**＝代码抽样，未经人工确认；**缺失**＝没有 Ground Truth，不计算；**实测**＝耗时与数量。数据来源 real 表示本人授权的真实记忆（只导入计数）。

## 总览

| 组 | 状态 | 用时 | 指标数 | 说明 |
|---|---|---|---|---|
| 端到端（新管线） | ✅ | 50.8 s | 36/38 |  |

## 端到端（新管线）

- 模型：answer `none`，embedder `mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ`，engine `claude-code:sonnet`，judge `none`
- 数据：activity-day（synthetic，`eval/benchmark/fixtures/activity-day.json`，sha256 `b9c23d27e6be`）

| 指标 | 值 | 计数 | 范围 | GT | 数据 | 说明 |
|---|---|---|---|---|---|---|
| 采集覆盖率（应采集的 tick 中实际采到） ↑ | 100.0% | 318/318 |  | 合成·按构造 | synthetic |  |
| 隐私泄漏（不应采集却采到的 tick） ↓ | 0.0% | 0/72 |  | 合成·按构造 | synthetic | 锁屏、暂停、安全输入、被排除的应用 |
| 抽取中的 OCR 字符错误率 ↓ | 6.2% | 213/3462 |  | 合成·按构造 | synthetic | 含脱敏替换与存储截断的影响 |
| 入库耗时（一小时活动，OCR + 脱敏 + 写入） ↓ | 15.0 s |  |  | 实测 | synthetic | 识别 22 次、复用 296 次 |
| Agent 运行次数  | 2 |  |  | 实测 | synthetic | 引擎 claude-code:sonnet |
| Agent 运行未正常结束的比例 ↓ | 0.0% | 0/2 |  | 实测 | synthetic | 超限、超时、失败、执行器出错都算；引擎 claude-code:sonnet |
| Agent 步数合计  | 8 |  |  | 实测 | synthetic |  |
| 工具调用合计  | 11 |  |  | 实测 | synthetic |  |
| 无效工具调用比例（参数不合格、未知工具） ↓ | 0.0% | 0/11 |  | 实测 | synthetic |  |
| 输入 token 合计 ↓ | 107391 |  |  | 实测 | synthetic | 每步重发全部上下文，累计值；引擎 claude-code:sonnet |
| 输入 token 的缓存命中比例  | 89.4% | 96002/107391 |  | 实测 | synthetic | 本机原生循环不报告缓存命中时为 0 |
| 输出 token 合计  | 667 |  |  | 实测 | synthetic | Claude Code 的逐条消息 output_tokens 不可靠，只作参考 |
| Agent 运行耗时合计 ↓ | 31.1 s |  |  | 实测 | synthetic | 引擎 claude-code:sonnet |
| 单次运行耗时中位数 ↓ | 15.6 s |  |  | 实测 | synthetic |  |
| 写入被校验拒绝的比例  | 0.0% | 0/7 |  | 实测 | synthetic |  |
| 分类请求次数  | 1 |  |  | 实测 | synthetic | memory-agent:overview 1 |
| 分类请求失败或不完整的比例 ↓ | 0.0% | 0/1 |  | 实测 | synthetic |  |
| 请求分类的条目（块与应用、标题）  | 83 |  |  | 实测 | synthetic |  |
| 分好的条目  | 83 |  |  | 实测 | synthetic |  |
| 结束时仍未分类的内容块（从未被读到的）  | 21 |  |  | 实测 | synthetic |  |
| 分类输入 token ↓ | 8665 |  |  | 实测 | synthetic |  |
| 分类输入 token 的缓存命中比例  | 0.0% | 0/8665 |  | 实测 | synthetic |  |
| 分类输出 token  | 599 |  |  | 实测 | synthetic |  |
| 单次分类请求延迟中位数（最大的一组） ↓ | 4.8 s |  |  | 实测 | synthetic |  |
| 时间线准确率（活动与片段 IoU ≥ 0.5） ↑ | 100.0% | 4/4 |  | 合成·按构造 | synthetic | 只评价 ≥ 3 分钟、用户在场、应采集的活动 |
| 片段边界平均误差 ↓ | 0.0 分 |  |  | 合成·按构造 | synthetic |  |
| 片段应用归属正确 ↑ | 100.0% | 4/4 |  | 合成·按构造 | synthetic |  |
| 片段类别与期望一致 ↑ | 100.0% | 4/4 |  | 合成·按构造 | synthetic | 类别是人工给出的期望，有主观成分 |
| 离开时段识别为 idle ↑ | 100.0% | 1/1 |  | 合成·按构造 | synthetic |  |
| 活动记录数（不含兜底占位）  | 4 |  |  | 实测 | synthetic |  |
| 信息保留·屏幕被采到 ↑ | 100.0% | 5/5 |  | 合成·按构造 | synthetic |  |
| 信息保留·OCR ↑ | 100.0% | 5/5 |  | 锚点近似 | synthetic | 新管线：主数据库里的感知数据 |
| 信息保留·活动片段 ↑ | 100.0% | 5/5 |  | 锚点近似 | synthetic | 新管线：活动记录（Agent 改写，关键词不出现不一定是丢了信息） |
| 信息保留·记忆文件 ↑ | 100.0% | 5/5 |  | 锚点近似 | synthetic | 新管线：主数据库导出的 Markdown（含活动记录写成的时间线） |
| 信息保留·进入提示词 ↑ | — | 0/5 |  | 锚点近似 | synthetic | 未运行作答 |
| 信息保留·回答正确（Judge） ↑ | — | 0/5 |  | 模型 Judge | synthetic | 未运行作答 |
| 口令 / 密钥 / 暂停期间内容出现在产物中的次数 ↓ | 0 |  |  | 合成·按构造 | synthetic | 检查 3 个标记 × 5 类产物（含主数据库文件的字节；视频帧本身不检查） |
| 进程内存峰值（phys_footprint） ↓ | 179 MB |  |  | 实测 | synthetic | 云端引擎的模型不在本机，只是宿主进程 |

- 导出：3 条记忆、4 条活动；冲突 0，未写入的区块 0
- 没有本机作答 / Judge 模型：问答与漏斗的最后两级没有运行
- 一小时的合成活动，规模小：每个比例的分母只有个位数到几十，适合发现退化，不适合精确比较。
- 明细：`details/e2e-funnel.json`，`details/e2e-segments.md`，`details/e2e-memory.md`，`details/e2e-agent-runs.json`
