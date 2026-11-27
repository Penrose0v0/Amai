# Amai Quality Benchmark · offline-new

- 运行：`20261127-180513-offline-new`，2026-11-27T09:05:14Z，用时 18 秒
- 代码：`未知`
- 机器：Apple M5 Pro · 48 GB · macOS 27.2.1；重复 1 次
- 选项：engine=`none`，incrementalSpanHours=`default`，missingModels=``，model.answer=`none`，model.embedder=`none`，model.judge=`none`，model.memory=`none`，model.vision=`none`，pipeline=`new`，scenarios=`all`，suites=`perception,retrieval`

GT 来源：**合成·按构造**＝答案由构造已知；**锚点近似**＝关键词命中，只是上界或下界；**模型 Judge**＝本地模型按固定规则评分，有噪声；**临时 GT**＝代码抽样，未经人工确认；**缺失**＝没有 Ground Truth，不计算；**实测**＝耗时与数量。数据来源 real 表示本人授权的真实记忆（只导入计数）。

## 总览

| 组 | 状态 | 用时 | 指标数 | 说明 |
|---|---|---|---|---|
| 感知 | ✅ | 18.0 s | 37/37 |  |
| 记忆检索（新管线：主数据库往返） | ✅ | 0.7 s | 42/42 |  |

## 感知

- 模型：ocr `apple-vision (VNRecognizeTextRequest .accurate)`
- 数据：activity-day（synthetic，`eval/benchmark/fixtures/activity-day.json`，sha256 `b9c23d27e6be`）
- 数据：ocr-samples（synthetic，`eval/benchmark/fixtures/ocr-samples.json`，sha256 `5c06043be9a3`）

| 指标 | 值 | 计数 | 范围 | GT | 数据 | 说明 |
|---|---|---|---|---|---|---|
| 采集覆盖率（应采集的 tick 中实际采到） ↑ | 100.0% | 318/318 |  | 合成·按构造 | synthetic |  |
| 屏幕状态覆盖率（持续 ≥ 1 个间隔的内容版本） ↑ | 100.0% | 18/18 |  | 合成·按构造 | synthetic |  |
| 短暂状态覆盖率（持续 < 1 个间隔）  | 0.0% | 0/1 |  | 合成·按构造 | synthetic | 定时截图的固有限制，仅供参考 |
| 内容出现到首次采到的平均延迟 ↓ | 0.1 s |  |  | 合成·按构造 | synthetic | 采集间隔 10 秒 |
| 隐私泄漏（不应采集却采到的 tick） ↓ | 0.0% | 0/72 |  | 合成·按构造 | synthetic | 锁屏、暂停、安全输入、被排除的应用 |
| 跳过原因正确率 ↑ | 100.0% | 42/42 |  | 合成·按构造 | synthetic |  |
| 锁屏时停止采集 ↑ | 100.0% | 30/30 |  | 合成·按构造 | synthetic |  |
| 单次 tick 耗时中位数（含编码写入） ↓ | 14 ms |  |  | 实测 | synthetic | 评测机器上测得，仅作数量级参考 |
| 采集流·误合并率（内容变了却标为重复） ↓ | 0.0% | 0/14 |  | 合成·按构造 | synthetic | 被标为重复的帧不再送去描述，等于丢信息 |
| 采集流·误拆分率（内容没变却没标为重复） ↓ | 0.3% | 1/300 |  | 合成·按构造 | synthetic | 多做无用的识别与推理 |
| 感知完整性·脚本信息行留在保存的感知内容中（全部应采集的行） ↑ | 92.9% | 39/42 |  | 合成·按构造 | synthetic | 每个屏幕版本新出现的行（不含空行与含口令的行）；与保存的某条文字近似匹配（编辑距离 ≤ 行长 10%） |
| 感知完整性·原样留下的行（不容许识别错误） ↑ | 69.0% | 29/42 |  | 合成·按构造 | synthetic | 严格对照：一个字符识别错误即算未留下 |
| 感知完整性·被采到的屏幕版本里的行 ↑ | 97.5% | 39/40 |  | 合成·按构造 | synthetic | 排除采集本身错过的版本：只看采到之后在存储这一步丢了多少 |
| 感知完整性·短暂出现（< 1 个采集间隔）的行 ↑ | 0.0% | 0/2 |  | 合成·按构造 | synthetic | 定时采集的固有限制；事件触发的采集（P2）接入之后应当改善 |
| 屏幕版本的新信息全部留下 ↑ | 88.9% | 16/18 |  | 合成·按构造 | synthetic |  |
| 问答所需关键词留在保存的感知内容中 ↑ | 100.0% | 5/5 |  | 锚点近似 | synthetic | 端到端题目的锚点 |
| 口令 / 密钥 / 暂停期间内容出现在感知存储中的次数 ↓ | 0 |  |  | 合成·按构造 | synthetic | 检查 3 个标记 × （保存的文字、存储文件的字节） |
| 感知存储占用（KB）  | 3981 |  |  | 实测 | synthetic | 旧管线：抽取目录；新管线：主数据库目录（不含原始缓冲，两边相同） |
| 文字识别次数  | 22 |  |  | 实测 | synthetic |  |
| 从原始缓冲到保存的耗时（一小时活动） ↓ | 2.9 s |  |  | 实测 | synthetic | 评测机器上测得；旧管线不含视觉模型（存根） |
| 成对去重准确率·画面指纹（采集器使用） ↑ | 93.1% | 27/29 |  | 合成·按构造 | synthetic |  |
| 误合并率·画面指纹（采集器使用） ↓ | 11.8% | 2/17 |  | 合成·按构造 | synthetic |  |
| 误拆分率·画面指纹（采集器使用） ↓ | 0.0% | 0/12 |  | 合成·按构造 | synthetic |  |
| 成对去重准确率·画面指纹 + OCR 文字 ↑ | 75.9% | 22/29 |  | 合成·按构造 | synthetic |  |
| 误合并率·画面指纹 + OCR 文字 ↓ | 23.5% | 4/17 |  | 合成·按构造 | synthetic |  |
| 误拆分率·画面指纹 + OCR 文字 ↓ | 25.0% | 3/12 |  | 合成·按构造 | synthetic |  |
| OCR 字符错误率·正式路径（视频分段解码） ↓ | 5.5% | 61/1118 |  | 合成·按构造 | synthetic |  |
| OCR 整行识别率·正式路径（视频分段解码） ↑ | 78.3% | 36/46 |  | 合成·按构造 | synthetic | 归一化后整行作为子串出现 |
| OCR 字符错误率·直接 JPEG ↓ | 5.4% | 60/1118 |  | 合成·按构造 | synthetic |  |
| OCR 整行识别率·直接 JPEG ↑ | 82.6% | 38/46 |  | 合成·按构造 | synthetic | 归一化后整行作为子串出现 |
| OCR 字符错误率·code ↓ | 10.3% | 20/195 |  | 合成·按构造 | synthetic |  |
| OCR 字符错误率·en ↓ | 2.3% | 11/472 |  | 合成·按构造 | synthetic |  |
| OCR 字符错误率·ja ↓ | 6.7% | 5/75 |  | 合成·按构造 | synthetic |  |
| OCR 字符错误率·mixed ↓ | 5.8% | 6/104 |  | 合成·按构造 | synthetic |  |
| OCR 字符错误率·zh ↓ | 7.0% | 19/272 |  | 合成·按构造 | synthetic |  |
| OCR 单帧耗时中位数 ↓ | 90 ms |  |  | 实测 | synthetic | 评测机器上测得 |
| 进程内存峰值（phys_footprint） ↓ | 200 MB |  |  | 实测 | synthetic | 含本机模型的权重与缓存 |

- 新管线：LegacySpoolFeeder 处理 360 批，识别 22 次、复用 296 次；主数据库 318 条感知数据、100 个内容块
- 去重判错的样本：text：文档 16px·光标+时钟 应为同一屏；image：文档 16px·改一个数字 应为不同画面；text：文档 16px·改一个数字 应为不同画面；text：英文 12px·改一行 应为不同画面；image：英文 12px·改一个数字 应为不同画面；text：英文 12px·改一个数字 应为不同画面；text：英文 12px·追加一行 应为不同画面；text：代码深色 13px·光标闪烁 应为同一屏；text：代码深色 13px·光标+时钟 应为同一屏
- OCR 错误率最高的样本：code-dark-14 10.3%，zh-chat-dark-16 8.6%，zh-small-12 7.5%
- 合成画面没有图片、阴影与复杂背景，OCR 与去重结果偏乐观，应视为上界。
- 明细：`details/perception-retention.json`，`details/perception-ocr.json`

## 记忆检索（新管线：主数据库往返）

- 模型：embedder `none (keyword only)`
- 数据：synthetic-memory（synthetic，`eval/benchmark/fixtures/synthetic-memory.json`，sha256 `0447ec1741d3`）
- 数据：synthetic-qa（synthetic，`eval/benchmark/fixtures/synthetic-qa.json`，sha256 `3a58e227efb3`）

| 指标 | 值 | 计数 | 范围 | GT | 数据 | 说明 |
|---|---|---|---|---|---|---|
| Recall@1·助手管线（4K 预算） ↑ | 41.7% |  |  | 合成·按构造 | synthetic |  |
| Recall@3·助手管线（4K 预算） ↑ | 50.0% |  |  | 合成·按构造 | synthetic |  |
| Recall@6·助手管线（4K 预算） ↑ | 50.0% |  |  | 合成·按构造 | synthetic |  |
| Recall@10·助手管线（4K 预算） ↑ | 50.0% |  |  | 合成·按构造 | synthetic |  |
| Precision@1·助手管线（4K 预算） ↑ | 44.4% |  |  | 合成·按构造 | synthetic |  |
| Precision@3·助手管线（4K 预算） ↑ | 19.4% |  |  | 合成·按构造 | synthetic | 每题只有 1–2 个信息点，P@K 的上限约为 信息点数/K |
| Precision@6·助手管线（4K 预算） ↑ | 10.6% |  |  | 合成·按构造 | synthetic | 每题只有 1–2 个信息点，P@K 的上限约为 信息点数/K |
| nDCG@6·助手管线（4K 预算） ↑ | 0.476 |  |  | 合成·按构造 | synthetic |  |
| 证据覆盖率（所需信息点进入提示词的比例） ↑ | 55.6% |  |  | 合成·按构造 | synthetic |  |
| 证据完整率（所需信息点全部进入提示词） ↑ | 55.6% |  |  | 合成·按构造 | synthetic |  |
| 提示词中记忆的平均 token  | 81.9 |  |  | 实测 | synthetic |  |
| Recall@1·混合检索 ↑ | 22.2% |  |  | 合成·按构造 | synthetic |  |
| Recall@3·混合检索 ↑ | 44.4% |  |  | 合成·按构造 | synthetic |  |
| Recall@6·混合检索 ↑ | 50.0% |  |  | 合成·按构造 | synthetic |  |
| Recall@10·混合检索 ↑ | 50.0% |  |  | 合成·按构造 | synthetic |  |
| Precision@1·混合检索 ↑ | 25.0% |  |  | 合成·按构造 | synthetic |  |
| Precision@3·混合检索 ↑ | 16.7% |  |  | 合成·按构造 | synthetic | 每题只有 1–2 个信息点，P@K 的上限约为 信息点数/K |
| Precision@6·混合检索 ↑ | 9.7% |  |  | 合成·按构造 | synthetic | 每题只有 1–2 个信息点，P@K 的上限约为 信息点数/K |
| nDCG@6·混合检索 ↑ | 0.393 |  |  | 合成·按构造 | synthetic |  |
| 4K 预算内的证据覆盖率·混合检索 ↑ | 50.0% |  |  | 合成·按构造 | synthetic |  |
| Recall@1·纯关键词 ↑ | 22.2% |  |  | 合成·按构造 | synthetic |  |
| Recall@3·纯关键词 ↑ | 44.4% |  |  | 合成·按构造 | synthetic |  |
| Recall@6·纯关键词 ↑ | 50.0% |  |  | 合成·按构造 | synthetic |  |
| Recall@10·纯关键词 ↑ | 50.0% |  |  | 合成·按构造 | synthetic |  |
| Precision@1·纯关键词 ↑ | 25.0% |  |  | 合成·按构造 | synthetic |  |
| Precision@3·纯关键词 ↑ | 16.7% |  |  | 合成·按构造 | synthetic | 每题只有 1–2 个信息点，P@K 的上限约为 信息点数/K |
| Precision@6·纯关键词 ↑ | 9.7% |  |  | 合成·按构造 | synthetic | 每题只有 1–2 个信息点，P@K 的上限约为 信息点数/K |
| nDCG@6·纯关键词 ↑ | 0.393 |  |  | 合成·按构造 | synthetic |  |
| 4K 预算内的证据覆盖率·纯关键词 ↑ | 50.0% |  |  | 合成·按构造 | synthetic |  |
| 无关问题仍返回记忆的比例·pipeline·absentEntity ↓ | 0.0% |  |  | 合成·按构造 | synthetic |  |
| 无关问题仍返回记忆的比例·pipeline·falsePremise  | 100.0% |  |  | 合成·按构造 | synthetic | 错误前提的题，相关记忆有助于反驳，不算噪声 |
| 无关问题仍返回记忆的比例·pipeline·noRecordDate ↓ | 0.0% |  |  | 合成·按构造 | synthetic |  |
| 无关问题仍返回记忆的比例·pipeline·offTopic ↓ | 37.5% |  |  | 合成·按构造 | synthetic |  |
| 无关问题仍返回记忆的比例·hybrid·absentEntity ↓ | 0.0% |  |  | 合成·按构造 | synthetic |  |
| 无关问题仍返回记忆的比例·hybrid·falsePremise  | 100.0% |  |  | 合成·按构造 | synthetic | 错误前提的题，相关记忆有助于反驳，不算噪声 |
| 无关问题仍返回记忆的比例·hybrid·noRecordDate ↓ | 0.0% |  |  | 合成·按构造 | synthetic |  |
| 无关问题仍返回记忆的比例·hybrid·offTopic ↓ | 37.5% |  |  | 合成·按构造 | synthetic |  |
| 第一名得分区分可回答 / 无法回答（AUROC） ↑ | 0.762 |  |  | 合成·按构造 | synthetic |  |
| 检索延迟中位数·pipeline ↓ | 1 ms |  |  | 实测 | synthetic | 评测机器上测得 |
| 检索延迟中位数·hybrid ↓ | 2 ms |  |  | 实测 | synthetic | 评测机器上测得 |
| 检索延迟中位数·keyword ↓ | 2 ms |  |  | 实测 | synthetic | 评测机器上测得 |
| 进程内存峰值（phys_footprint） ↓ | 158 MB |  |  | 实测 | synthetic | 含本机模型的权重与缓存 |

- 没有向量模型：hybrid 与 pipeline 退回纯关键词检索，与 keyword 相同
- 新管线：同一份语料经 MemoryImporter 导入主数据库、MemoryExporter 导出成 Markdown，再走同一套检索（助手与切换前的 MCP 仍读 Markdown）。测的是主数据库作为真相之后检索是否不变；主数据库自身的 FTS 检索不在这里。
- 明细：`details/retrieval-summary.json`，`details/retrieval-report.md`
