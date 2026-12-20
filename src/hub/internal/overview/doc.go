// Package overview 是感知概览（记忆生成的上下文构建）的纯算法部分：把一段时间里屏幕活动的时间线切成段、
// 按预算合并、给每段分配摘录与可继续读取的标识，并渲染成给模型看的文本。
//
// 它是 Swift 实现的逐行移植，目标是输出与 Swift **逐字节相同**：
//
//	Sources/AmaiStore/PerceptionOverview.swift         类型、预算、渲染      → types.go、budget.go、text.go
//	Sources/AmaiStore/PerceptionOverviewBuilder.swift  切分、合并、摘录分配  → timeline.go、builder.go
//	Sources/AmaiStore/PerceptionOverviewCues.swift     时间 / 请求线索       → cues.go
//	Sources/AmaiStore/DraftGeometry.swift              输入框草稿            → elements.go
//	Sources/AmaiStore/ElementLabels.swift              界面元素标签          → elements.go
//	Sources/AmaiStore/AmaiDatabase+Overview.swift      取数（不在本包）；其中 SQL 之外的逻辑在 Assemble、Annotate、Fingerprint、Measure
//
// 本包是纯逻辑：不访问数据库，不依赖其他内部包，没有随机性，同样的输入永远得到同样的输出。不做任何算法改进，参数取值照抄。
// 一致性由 testdata/spec/overview 下的向量保证（Swift 参照实现的输出，生成方法见 eval/experiments/E21-overview-golden）。
//
// # 用法
//
//	timeline := overview.Assemble(&source, budget, parameters)  // 取数层读出来的行 → 时间线
//	result, err := overview.Build(timeline, from, to, budget, isFiltered, parameters, shortID, texts)
//	text := result.Render(location)                              // 给模型的文本
//
// result 是结构化的结果（段、窗口分组、摘录及其感知数据标识、后台窗口、统计），Benchmark 直接用它。
// 预算与参数在 Assemble 与 Build 两处必须相同：每个内容块写出来的开销在 Assemble 里按预算的单位算好。
//
// # 取数层要填的输入（Source）
//
// Source 对应 `AmaiDatabase.overviewTimeline`（AmaiDatabase+Overview.swift:87-295）里几条查询的结果。
// **访问可见性由取数层决定**，本包不知道隐私等级：取数层只把访问主体看得到的东西交进来，并给出几个判定结果。
// 记 allows(level) 为 Swift 的 `Visibility.allows`（用户本人：全部；Amai 的引擎：NULL 或 ≤ L3；下游 Agent：非 NULL 且 ≤ 授权上限）。
//
//   - Captures：`capture` 表里 wall_time ∈ [from, to) 的每一行，按 (wall_time, id) 排序。from ≥ to 时不查，交空的 Source。
//     Time = wall_time，IdleSeconds = idle_seconds，SkipReason = skip_reason。
//     Primary 是这次采集的面（observation）里按 `is_focused DESC, CASE scope WHEN 'window' THEN 0 WHEN 'display' THEN 1 ELSE 2 END, id`
//     排在最前的一个（没有面时为 nil）：Observation = observation.id，Context = context_id，Content = text_content_id。
//     Background 是其余的面里 scope = 'window'、is_focused = 0、context_id 与 text_content_id 都不为 NULL 的那些，按同样的顺序
//     （Parameters.BackgroundShare 为 0 时可以不给）。
//     **不要**在这里按可见性删掉采集：一次采集对访问主体是否存在由 Assemble 按 Swift 的规则判断（见下）。
//   - Contexts：上面引用到的 `context` 行，按 id 升序。AppVisible = allows(app_level)，TitleVisible = allows(title_level)。
//     看不到的字段置为 nil（AppVisible 为假时 AppName、BundleID 为 nil；TitleVisible 为假时 WindowTitle 为 nil）；Assemble 也会再置一次。
//   - Contents：上面引用到的文字内容（text_content_id），按 id 升序；Blocks 是 `content_block` 里它的 block_id，按 ordinal 排序，可以含看不到的块。
//   - Blocks：这些内容里 allows(privacy_level) 为真的 `block` 行（id 与 text），按 id 升序。**看不到的块不要放进来**。
//   - Annotations：出现在 Captures 里的感知数据中 ax_content_id 不为 NULL 的，按 (ax_content_id, text_content_id) 分组，每组一项：
//     Observations 是这一组的 observation.id；Ax 是辅助功能内容里可见的块，Text 是文字内容里可见的块（都按 ordinal 排序），
//     每个块给 id、text、role（识别文字为 nil）与位置：库里存的是万分之一为单位的整数，这里要的是 float64(整数) / 10000
//     （与 Swift 读出 `ObservationBlock.box` 的算法相同，AmaiDatabase+Observations.swift:487-491）；四个值有一个为 NULL 就没有位置（nil）。
//     草稿（DraftGeometry）与标签（ElementLabels）由它算出。
//   - UnclassifiedVisible = allows(NULL)：被隐私策略跳过的采集、没有任何面的采集没有等级，按它决定是否存在。
//
// Assemble 对每次采集的判断（与 Swift 相同）：有 SkipReason 的，UnclassifiedVisible 为真才存在（只带原因）；
// 有 Primary 且它的上下文在 Contexts 里的，只要有可见的内容块、或应用可见、或标题可见就存在；其余的（没有面）按 UnclassifiedVisible。
// 不存在的采集连同它的后台窗口一起消失，它占的时间落在空档里。
//
// 主数据库的取数层（store 包的 PerceptionOverview）不经过 Source：它用同样的查询流式地直接填 Timeline，
// 块的文字与辅助功能内容不常驻内存（Measure、Fingerprint、CueCount、Annotate 就是为此导出的）。
// 两种填法的结果相同，由 store 包的测试逐字段核对；Source + Assemble 仍然是这份约定的参照写法。
//
// Build 的 from、to 是 Unix 秒；isFiltered 是"访问主体不是用户本人"；label 给出感知数据的短标识（Swift 的 `ObservationLabelCache`）；
// texts 按内容块标识取回要写出来的文字（取数层在这里应当再带一次访问条件；标签用到的辅助功能块也经它取）。
//
// # 与 Swift 逐字节一致所依赖的语义
//
//   - 长度、截断、开销一律按 Unicode 标量计（Swift 的 `unicodeScalars`，Go 的 rune），不是字形簇也不是 UTF-16。
//   - 指纹是 UTF-8 字节上的 FNV-1a 64 位。
//   - 时间：Swift 的 `Date` 以 2001-01-01 为参照存一个 Double，结构里的时间都是"经过 Date 再读出来"的值（swiftDate）；
//     时长的写法四舍五入、半数远离零；年月日时分用同一套整数换算，时区偏移取自 time.Location。
//   - 排序与并列：Swift 里对字典条目的排序都带着"第一次出现的那一步"作最后一个比较键，是全序，结果不依赖字典的遍历顺序；
//     其余"取最大 / 最小"都是从前往后扫、严格比较，并列取最靠前的。这里照做（需要稳定的地方用稳定排序）。
//   - 浮点：加减乘除、开平方两边逐位相同；段的权重 pow(x, WeightExponent) 在默认值 0.5 时 Go 的 math.Pow 就是开平方，
//     Swift 用系统 libm 的 pow——对 2000 万个随机值核对过 pow(x, 0.5) 与 sqrt(x) 相等，但这不是证明。
//     本包里没有会被 Go 在 arm64 上的融合乘加（FMA）改变结果的式子。
//   - 线索里的"是不是字母"是 Unicode 的 Alphabetic 属性，外加 Apple 平台特有的 35 个私用区码位（见 isAlphabetic）。
//   - 标签规则里的文字归一用 Foundation 的 `precomposedStringWithCompatibilityMapping`，它不是标准的 NFKC（见 foundationNFKC）；
//     "包含"按字符（扩展字形簇）比较（见 containsCharacters）。
//
// # 已知的不一致（全部在标签规则 ElementLabels 里，其余部分没有发现不一致）
//
// 下面两类输入上，Go 与 Swift 对"这个界面元素是不是这一行的标签"的判定可能不同，进而摘录写的是标签还是识别行不同。
// 它们都来自 Unicode 数据的版本：Swift 标准库用的版本不低于 Unicode 16，Go 这边 rivo/uniseg 与 golang.org/x/text 用 Unicode 15.0。
//
//   - 字形簇的切分：印度系文字的连写（辅音 + 连接符 + 辅音是一个字符，Unicode 15.1 的 GB9c 规则），以及 Unicode 15.1 之后新增的
//     结合用标量（如 U+0897、U+1ACF–U+1AEA）。只有当识别行的开头或结尾恰好落在元素文字的这种字符中间时才有差别。
//     最小复现：行 "abcक्"、元素 "zz:abcक्क"——Swift 不认（"क्क" 是一个字符），Go 认。
//   - 兼容等价归一：非基本平面的基字符后面紧跟结合用标量时，CoreFoundation 把基字符截成 16 位再去组合
//     （如 U+11F40 U+0300 得到 U+1F42）；Unicode 16 新增的 U+113C2、U+1611E 等有类似的问题。这里没有模仿，标量数因此可能差 1。
//
// 另外：时区规则取自各自平台的时区数据库（Swift 经 ICU，Go 经系统的 zoneinfo 或内置的 tzdata），版本不同时个别时刻的偏移可能不同；
// 输入里的字符串假定是合法的 UTF-8（Swift 的 String 不可能含非法序列）。
package overview
