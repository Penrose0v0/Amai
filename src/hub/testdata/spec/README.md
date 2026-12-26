# 跨语言规范与一致性向量

Hub（Go，原称 Host）与各平台 Node（原称 Client）必须行为一致的确定性逻辑，以"规范 + 向量"的形式放在这里。每种语言各自实现，用同一份向量测试。向量由当时的 Swift 实现生成（它是参照）。`textrules/` 的生成器（`eval/experiments/E18-host-client-phase0/`）只编译 `src/node/macos/Sources/AmaiCore`，仍可重跑；其余（`hashes/`、`llm/`、`schema/`）依赖的 Swift 后端已在项目结构重构的阶段 3 移除，最后一个还能重新生成的提交是 `171ff95`，它们现在是冻结的参照：Go 的行为有意改变时，在同一次提交里手工更新相应的条目，并写明原因。

| 文件 | 内容 | 来源 |
|---|---|---|
| `textrules/redaction.jsonl` | 每行 `{"in": 文本, "out": {"text": 脱敏后的文本, "count": 替换次数, "l4": 对脱敏后的文本做 L4 规则判定的结果, "mask": 图像遮挡要涂的行号}}` | `SecretRedactor.redact`、`RuleCloudProhibitionDetector`（`rules-2` 时生成；`rules-3` 只增加了应用，对文字的判定相同；不带应用上下文）、`SecretRedactor.linesToMask`。输入是 Benchmark 数据集里的字符串、测试源码里的字符串字面量（共 12,153 条），加按规则片段随机拼接的 400,000 条里每 50 条取 1 条 |
| `textrules/l4apps.json` | `{"version", "apps", "cases"}`：L4 规则的版本、内容一律按 L4 处理的应用（各平台共用一张表，顺序固定）、应用标识到判定的例子 | 手写（不是由某个实现生成）。Windows 的标识取自各应用的安装包与 winget 清单。改名单时升级规则版本，同时更新 Go、Swift、Rust 三个实现 |
| `textrules/searchterms.jsonl` | 每行 `{"in": 文本, "out": {"index": 写入索引的词, "phrases": 查询短语, "query": 查询词}}` | `SearchTerms`。输入是 Unicode 标量的抽样（每 101 个取 1 个，外加 U+F800–U+F900 全部）、数据集字符串、随机混排的抽样 |
| `hashes/dedup.jsonl` | 上下文、内容块、一次提取三种去重哈希的输入与期望值 | 由 `amai-agent synth` 生成的合成数据库里读出 |
| `llm/bodies.jsonl` | 每行一个 `ChatRequest`（多轮、工具、工具结果、图像、providerState、ephemeral、各推理强度）与 Swift 为 Anthropic、OpenAI 兼容接口、ChatGPT 订阅（Responses）各自构造的请求体。Go 的测试断言自己发出的请求体与之在 JSON 语义上相等（键顺序无关，值逐一相等） | `AnthropicClient.chatBody`、`OpenAIClient.chatBody`、`ChatGPTPlanClient.chatBody`。原由 `llm/gen/` 生成（已随 Swift 后端移除，见上） |
| `llm/streams.jsonl` | 每行一串流式事件（SSE 的 data 内容）与解析的结局：事件（工具调用的参数、providerState 逐字节）、错误的类别、是否瞬时、失败之前已报告的用量 | `AnthropicStreamParser`、`OpenAIStreamParser`、`ResponsesStreamParser`，按各客户端 `stream` 里的方式驱动 |
| `llm/status.jsonl`、`llm/retry-after.jsonl` | HTTP 状态码到错误类别的映射；`Retry-After` 头的解析 | `HTTPTransport.standardError`、`ChatGPTPlanClient.mapError`、`RetryAfter.seconds` |
| `llm/siwc.json` | Sign in with ChatGPT：PKCE、授权页地址的参数、表单编码、令牌记录的 JSON、令牌端点的错误归类、配置常量 | `PKCE`、`SIWCEndpoints`、`ChatGPTCredential`、`SIWCConfiguration` |
| `llm/model-config.jsonl` | 模型配置的容错解码、重新编码，以及 API Key 模式下客户端的参数（`local` 等读作未配置：已按 Hub 改过，不再由 Swift 重新生成） | `ConsolidationModelConfiguration`、`apiKeyClient` |
| `schema/v7-grdb.sql` | 主数据库在迁移 `v7-p6-recheck-l0` 之后的完整 DDL | 由 GRDB 创建的合成数据库 `.schema` 导出，供 Go Host 的基线迁移逐字对照 |

已知的、被接受的差异（见 E18 的 README）：

- 分词：私用区里的 39 个码点（抽样范围内是 U+F882、F89A–F89E、F8A2–F8A7、F8B8、F8C1–F8D6）在 Swift 里被当作字母或数字，其他实现把私用区一律当作分隔符；Unicode 16 新增的约 60 个组合字符在"词是否短于两个字符"的判断上依赖字形簇数据的版本。向量里包含这些码点，实现的测试对它们单独豁免并计数。
- `mask` 一项只有设备上的实现需要（图像永久脱敏的定位）。

向量是参照实现在某一时刻的输出。规则变化时（版本号变化）必须重新生成，并在同一次提交里更新所有实现。
