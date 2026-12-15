# E21 · 感知概览的黄金向量（Swift 参照输出）

日期：2026-12-15。对应 `docs/host-client-architecture.md` §7 的迁移：感知概览（记忆生成的上下文构建）的纯算法部分从 Swift 移植到 Go（`host/internal/overview`），这里生成证明两边输出逐字节一致的向量。

概览是记忆生成模型每次运行看到的主要输入。Go 的输出如果与 Swift 不同，迁移前后的记忆质量就不可比。

环境：macOS 27.2（Apple M5 Pro），Swift 6.4.2，Go 1.27.5。

## 做法

与 E18 相同：不改正式源码，不经过 SwiftPM，不链接 GRDB。`build-swift.sh` 把概览算法的纯逻辑源文件**复制**到临时目录，用 `swiftc` 直接编译成一个小工具 `e21ref`。

| 复制的文件 | 处理 |
|---|---|
| `Sources/AmaiCore/*.swift` | 原样（只删掉 `import AmaiCore` 一行） |
| `Sources/AmaiStore/PerceptionOverview.swift`、`PerceptionOverviewBuilder.swift`、`PerceptionOverviewCues.swift`、`DraftGeometry.swift`、`ElementLabels.swift` | 原样（只删掉 `import AmaiCore` 一行） |
| `Sources/AmaiStore/StoreModels.swift` | 只取 `public struct ObservationBlock { … }` 一个类型 |
| `Sources/AmaiStore/AmaiDatabase+Overview.swift`（取数，依赖 GRDB） | 只取两段纯函数：`static func fingerprint(_:)`（包进空的 `enum AmaiDatabase`）与 `extension OverviewText { static func measure … }` |

`swift/main.swift` 里自己写的只有三样，其余全部调用正式源码：

1. JSON 的读写；
2. `assemble`：`AmaiDatabase.overviewTimeline` 第 2–5 步与 `overviewAnnotations` 里 **SQL 之外**的逻辑的转写（上下文按可见部分去重、每个块的指纹 / 开销 / 线索、每份内容里同一行文字只留第一次、逐次采集是否存在、后台窗口、草稿与标签）。那个文件不能直接编译，这是唯一一处"转写而不是原件"的地方；其中每一步的计算（指纹、`measure`、`OverviewCues.count`、`DraftGeometry`、`ElementLabels.labels`）仍然是正式函数；
3. `canonical`：时间线的规范文本，取 SHA-256，用来确认两边组装出的时间线逐字节相同。

转写这一段的正确性由移植过来的 44 个 Swift 测试间接约束：它们的断言（包括 `textFormatIsStable` 里逐字节给定的输出）在同样的输入上成立。它没有对着真实数据库的取数直接验证过（见"没有验证的事项"）。

输入由 Go 的测试代码生成（`host/internal/overview/*_test.go`），所以向量的输入与 Go 测试里跑的情形是同一份代码；随机数用固定种子的 PCG。

## 重新生成

```sh
eval/experiments/E21-overview-golden/run.sh          # 编译参照生成器，写出 spec/overview/*.jsonl
cd host && go test -race ./internal/overview         # 用向量核对 Go 实现
```

范围更大、不落盘的差分（直接对着参照生成器跑）：

```sh
eval/experiments/E21-overview-golden/build-swift.sh /tmp/e21
cd host && E21REF=/tmp/e21/e21ref OVERVIEW_LIVE_CASES=5000 go test ./internal/overview -run TestLive -v
```

## 向量（`spec/overview/`，共 23,243 条，约 22 MB）

| 文件 | 条数 | 内容 |
|---|---|---|
| `sources.jsonl` | 662 份输入 | 构建用例按名字引用的输入（取数层交给算法层的行，格式即 Go 的 `overview.Source`） |
| `build.jsonl` | 1,115 | 一次完整的构建：时间线摘要、结构化的概览、各时区的渲染文本（共 2,355 段） |
| `primitives.jsonl` | 14,107 | 每个字符串的指纹、线索分、估算 token、截断（24 / 40 / 64 个标量）、开销、标签规则用的规范化 |
| `time.jsonl` | 3,463 | 时间的写法：概览开头几行（日期、UTC 偏移）与 `HH:mm` / `MM-dd HH:mm` |
| `duration.jsonl` | 3,044 | 时长的写法 |
| `annotate.jsonl` | 1,514 | 一条感知数据的草稿与标签（`DraftGeometry`、`ElementLabels`） |

构建用例的来源：

- **移植的 Swift 测试**（95 条用例，44 份输入）：44 个测试里经由概览入口的 38 个，每一次调用一条用例。其余 6 个里，3 个是规则的单元测试（输入在 `annotate.jsonl` 开头）、2 个是基础函数的测试（输入在 `primitives.jsonl` 里）、1 个验证"没有授权的外部主体被拒绝"——那是取数层的行为，没有算法输入。`draftsAreMarked` 直接构造时间线，向量里是它经由几何判定的等价情形。
- **补充情形**（115 条）：多窗口多屏、内容集合相似度恰在阈值上、各种并列、中日英混排 / emoji / 组合字符 / 超长行 / 截断、绕过下限的极小与极大预算、逐项改动的参数、时区（半小时与 45 分钟的偏移、纽约 / 伦敦 / 豪勋爵岛的夏令时切换、跨午夜、恰好一天与超过一天的范围）、2001 年与 1970 年之前及带小数的时间、短标识、取不回文字的块、输入框草稿。
- **随机时间线**（905 条用例；生成 600 条小的加 8 条大的时间线，去重后 600 份输入）：窗口来回切换、滚动与整屏更替、空档（含恰好等于阈值的间隔）、空闲、隐私跳过、后台窗口、辅助功能内容、各种隐私等级与访问主体、随机的预算 / 参数 / 时区 / 短标识 / 取不回的文字；其中约八分之一再把行改成不常见的样子（没有上下文或内容的面、没有面的采集、带着面的跳过、乱序的行、缺掉的块）。

## 结果

提交的向量：**23,243 条全部一致**（渲染文本逐字节比较，结构化结果逐字段比较，浮点数比较位模式）。

不落盘的差分（2026-12-15 的一次运行）：

| 项 | 输入 | 不一致 |
|---|---|---|
| 随机时间线（另外的种子） | 5,050 条时间线，7,534 条用例 | 0 |
| `WeightExponent` 取 0.3 / 0.7 / 1.3（权重由各自平台的 `pow` 算出） | 1,353 条用例 | 0 |
| 每一个 Unicode 标量上的基础函数 | 1,112,064 个 | 2（U+113C2、U+1611E，见下） |
| 兼容等价归一 | 1,056,333 条 | 逐字节一致 1,056,268；只是结合用标量的先后不同 54；标量数或等价类不同 11（全部含非基本平面的标量） |
| 标签规则里的"包含" | 232,260 条 | 1,502（印度系文字 1,160，Unicode 15.1 之后新增的结合用标量等 342） |

后两行的测试在有不一致时会失败：这是有意的，它们描述的是已知的、还没有消除的差别。

### 对着参照实现才发现的 Swift 行为

- `Unicode.Scalar.properties.isAlphabetic` 在 Apple 平台上对私用区的 35 个码位为真（U+F882、F89A–F89E、F8A2–F8A7、F8B8、F8C1–F8D6）。Go 实现照做。E18 的分词也遇到过同一批码位。
- `precomposedStringWithCompatibilityMapping` **不是标准的 NFKC**：它逐个"基字符 + 紧跟其后的结合用标量"处理，各段之间不再组合。半角片假名加半角浊点 `ｶﾞ` 得到 `カ` + U+3099（两个标量）而不是 `ガ`；兼容谚文字母不组合成音节；组合用谚文字母的范围判断各多含一个码位。直接用标准 NFKC 时，上面那 1,056,333 条输入里有 16,264 条与参照实现不同。Go 实现（`foundationNFKC`）模仿了这些行为，基本平面内没有发现差别。
- `String.contains(String)` 按字符（扩展字形簇）比较：`"abcq"` 不在 `"abcq\u{301}"` 里。Go 实现用 `rivo/uniseg` 切分之后逐簇比较。
- `String.lowercased()` 逐个标量套用完整的小写映射、不看上下文；与 Go 的 `unicode.ToLower` 只在 U+0130 上不同。

### 已知的不一致

都在标签规则（`ElementLabels`）里，都来自 Unicode 数据的版本（Swift 标准库用的版本不低于 Unicode 16，`rivo/uniseg` v0.4.7 与 `golang.org/x/text` 用 Unicode 15.0）：

1. **字形簇的切分**。印度系文字的连写（辅音 + 连接符 + 辅音是一个字符，Unicode 15.1 新增的 GB9c 规则）与 Unicode 15.1 之后新增的结合用标量。只有识别行的开头或结尾恰好落在元素文字的这种字符中间时才有差别。最小复现：行 `abcक्`、元素 `zz:abcक्क`——Swift 不认这个标签，Go 认。
2. **兼容等价归一**。非基本平面的基字符后面紧跟结合用标量时，CoreFoundation 把基字符截成 16 位再去组合（U+11F40 U+0300 得到 U+1F42）；Unicode 16 新增的 U+113C2、U+1611E 等有类似的问题。没有模仿，标量数因此可能差 1。

对中文、英文、日文的界面文字，这两类都不会出现。要消除第 1 类，需要 Unicode 16 的字形簇数据（更新 `uniseg`，或在它之上补 GB9c）。

### Swift 实现里的不确定性来源

逐处核对过，**没有发现输出依赖字典或集合遍历顺序的地方**：

- 对字典条目的三处排序（段里的窗口、跳过原因、应用统计）比较的是 `(秒数, 采集数, -第一次出现的那一步)`；最后一项在同一个字典里互不相同，是全序。
- 段内窗口、后台窗口候选的排序各带一个互不相同的下标作最后一项。
- 其余的字典与集合只用来查找，或者遍历之后只写进另一个字典 / 集合。
- "取最大 / 最小"都是从前往后扫、严格比较，并列取最靠前的。

依赖平台的有两处：段的权重用 `pow`（默认指数 0.5，Go 这边等于开平方；对 2,000 万个随机值核对过 Apple 的 `pow(x, 0.5)` 与 `sqrt(x)` 相等，不是证明），以及时区的偏移（Swift 经 ICU，Go 经系统的 zoneinfo；`time.jsonl` 里 17 个时区的 3,463 组时刻没有差别；1970 年之前只测了 UTC、东京、加尔各答）。

## 没有验证的事项

- **对着真实数据库的取数**。Go 这边还没有存储层的取数；Swift 这边的取数（SQL、访问主体）没有被编译进参照生成器。向量从"取数层交给算法层的行"开始。
- 非法 UTF-8 的输入（Swift 的 `String` 不可能含有；Go 的字符串可以）。
- 参数的极端取值只覆盖了向量里出现的那些；`ReferenceEvery` 为 0 会除零（Swift 同样）。
- 很大的时间线上的性能。Go 实现在复制"还没覆盖的内容"集合时是整份复制（Swift 是写时复制），没有做过测量。
- 向量是 2026-12-15 这份 Swift 实现的输出。算法或参数变了要重新生成，并在同一次提交里更新 Go 实现。
