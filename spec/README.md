# 跨语言规范与一致性向量

Host（Go）与各平台 Client 必须行为一致的确定性逻辑，以"规范 + 向量"的形式放在这里。每种语言各自实现，用同一份向量测试。向量由**现有的 Swift 实现**生成（它是参照），生成方法见 `eval/experiments/E18-host-client-phase0/`。

| 文件 | 内容 | 来源 |
|---|---|---|
| `textrules/redaction.jsonl` | 每行 `{"in": 文本, "out": {"text": 脱敏后的文本, "count": 替换次数, "l4": 对脱敏后的文本做 L4 规则判定的结果, "mask": 图像遮挡要涂的行号}}` | `SecretRedactor.redact`、`RuleCloudProhibitionDetector`（`rules-2`，不带应用上下文）、`SecretRedactor.linesToMask`。输入是 Benchmark 数据集里的字符串、测试源码里的字符串字面量（共 12,153 条），加按规则片段随机拼接的 400,000 条里每 50 条取 1 条 |
| `textrules/searchterms.jsonl` | 每行 `{"in": 文本, "out": {"index": 写入索引的词, "phrases": 查询短语, "query": 查询词}}` | `SearchTerms`。输入是 Unicode 标量的抽样（每 101 个取 1 个，外加 U+F800–U+F900 全部）、数据集字符串、随机混排的抽样 |
| `hashes/dedup.jsonl` | 上下文、内容块、一次提取三种去重哈希的输入与期望值 | 由 `amai-agent synth` 生成的合成数据库里读出 |
| `schema/v7-grdb.sql` | 主数据库在迁移 `v7-p6-recheck-l0` 之后的完整 DDL | 由 GRDB 创建的合成数据库 `.schema` 导出，供 Go Host 的基线迁移逐字对照 |

已知的、被接受的差异（见 E18 的 README）：

- 分词：私用区里的 39 个码点（抽样范围内是 U+F882、F89A–F89E、F8A2–F8A7、F8B8、F8C1–F8D6）在 Swift 里被当作字母或数字，其他实现把私用区一律当作分隔符；Unicode 16 新增的约 60 个组合字符在"词是否短于两个字符"的判断上依赖字形簇数据的版本。向量里包含这些码点，实现的测试对它们单独豁免并计数。
- `mask` 一项只有设备上的实现需要（图像永久脱敏的定位）。

向量是参照实现在某一时刻的输出。规则变化时（版本号变化）必须重新生成，并在同一次提交里更新所有实现。
