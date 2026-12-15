# 隐私分类（L0–L3）的一致性向量

Go Host 的 `internal/privacy` 里，分类标准 p6、各种系统提示、对一批窗口构造出的用户消息，以及对模型回复的解析，都必须与 Swift 实现一致：前者逐字节（它们进入模型的上下文），后者逐值。这里的向量是**现有 Swift 实现**（`Sources/AmaiPrivacy/PrivacyStandard.swift`、`PrivacyClassifier.swift`，`Sources/AmaiCore/PrivacyTopicExamples.swift`）对一批固定输入的输出，Go 的测试（`host/internal/privacy/vectors_test.go`）读取并比较。全部是合成内容。

| 文件 | 内容 | 来源 |
|---|---|---|
| `strings.json` | 标准的版本与正文（`definitions`，一行一项）；六个主题 × L0–L3 × 中英日的例子；八种系统提示（直接四分类、分层二元的三步、编号格式的 p6 与 p3 各带 / 不带理由）；`--json-schema` 用的输出 schema；理由代码；错误种类；分类器标识的写法；派生数据的窗口名 | `PrivacyStandard`、`PrivacyTopicExamples`、`OrderedPrivacyClassifier`、`PrivacyClassificationPrompt`、`PrivacyReason`、`PrivacyClassificationError`；窗口名取自 `PrivacyClassificationService.swift` 的字面量 |
| `requests.jsonl` | 每行一批窗口：`{"in": {"windows", "maxCharacters"}, "out": {…}}`。`out` 里有按顺序输出的用户消息（全部条目、二元问题、只给一半条目三种）与条目对应的目标；编号格式的用户消息与编号表；以及用记录请求的假模型跑 `OrderedPrivacyClassifier`（直接、分层）与 `ChatModelPrivacyClassifier`（p3、p6 不带理由）得到的**完整请求**（system、消息、输出预算、温度、是否一次性）和分类结果。系统提示用 `@名字` 指代 `strings.json` 里的那一段 | 5 批手写（含 Swift 测试里的窗口、空批次、只有上下文的窗口、派生数据的窗口、45 个待评块的窗口）+ 70 批固定种子的随机拼接（应用名 / bundle id / 标题的有无、是否需要分类、整屏采集、含换行与回车的文字、超过截断长度的 CJK、emoji 序列、组合符号、印地语合字） |
| `parse.jsonl` | 第一行是编号表；之后每行 `{"in": {"output", "count"}, "out": {"leading", "ordered", "binary", "refs"}}`：取开头 JSON 对象的结果、四分类的解析、二元问题的解析、编号格式的解析（等级、理由、丢弃数），失败时是错误种类 | 66 种正文（合格、长度不符、等级越界、字符串 / 布尔 / 空值 / 小数 / 嵌套、缺字段、重复的键、括号不配对）各一条，50 种包装（前后有解释文字、代码块的各种写法、`<think>` 段、多出的文字、空白、BOM、紧跟组合符号）各配 7 种正文，再加条目数为 0、1、3、5 时的长度判断，共 440 条 |
| `clean.jsonl` | `{"in": {"text", "max"}, "out"}`：换行换成空格、按字符数截断 | `PrivacyClassificationPrompt.clean` |

假模型的回答规则（生成器与 Go 的测试相同）：直接四分类第 i 项（从 0 起）的等级是 `(i * 7 + N) % 4`；"是否敏感"是 `i % 3 == 1`；"是否 L1"是 `i % 2 == 0`；"是否 L3"是 `i % 2 == 1`。N 是用户消息里写明的条目数。

## 重新生成

```sh
spec/privacy/gen/build.sh /tmp/privacyref      # 用 swiftc 直接编译源码的副本，不经 SwiftPM，不改正式源码
/tmp/privacyref/privacyref spec/privacy        # 输入全在 gen/main.swift 里（手写 + 固定种子的随机），输出是确定的
```

`AmaiPrivacy` 整体依赖 `AmaiStore`（GRDB），不能单独编译。生成器只编译含提示词、请求构造与回复解析的两个文件，加上从 `AmaiStore` 里原样截出的 `PrivacyClassificationWindow` 结构体定义。`PrivacyClassificationService`、`PrivacyClassificationWorker`、`MemoryEngineClassifier` 不在其中：服务的行为由 Go 的测试对照 Swift 的测试用例移植，没有向量。

标准或提示词变化时（`PrivacyStandard.version` 变化）必须重新生成，并在同一次提交里更新 Go 实现。

## 已知的、被接受的差异

Go 的测试对它单独计数（只许减少），其余必须一致。

- **很长的数字字面量**（`parse.jsonl` 里 1 条）。`{"levels":[1,2,1,0.9999999999999999999]}`：`JSONSerialization` 对超过 17 位的字面量走 `NSDecimalNumber`，它的 `doubleValue` 是 1、`intValue` 却是 0，Swift 因此把这一项当成等级 0；Go 侧（`internal/agent` 的 JSON 解析，见 `spec/agent/README.md`）取最接近的浮点数，当成等级 1。模型的回复里不会出现这样的字面量。

另有两条不在向量里的差异：

- 字形簇的切分（截断位置）。Go 用 uniseg（Unicode 15.0）加上从 Swift 实测得到的 GB9c 码位表（与 `internal/agent` 相同）；Unicode 15.0 之后才分配的码位上两边仍可能不同。
- 派生数据按所在位置分组后的先后（多于一组时窗口的编号）：Swift 按 `String` 的 `<` 排序（规范等价的字符串视为相等），Go 按字节排序。位置串是 `memory · <分区> / <小节>` 这样的文字，只有小节名里有未规范化的组合字符时才可能不同。
