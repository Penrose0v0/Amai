# Agent 运行时与外发闸门的一致性向量

Go Host 的 `internal/toolloop` 与 `internal/llm` 里，凡是会进入模型上下文的字符串（工具结果的封装、参数校验的错误说明、宿主的拒绝说明、系统提示里的固定规则）都必须与 Swift 实现逐字节一致。这里的向量是**当时的 Swift 实现**（`src/node/macos/Sources/AmaiAgent`、`src/node/macos/Sources/AmaiCore`）对一批固定输入的输出，Go 的测试读取并逐字节比较。

| 文件 | 内容 | 来源 |
|---|---|---|
| `strings.json` | 固定的字符串：`toolResultRules`、空响应的占位与提醒、封装标记、闸门的两句占位说明 | `AgentPrompts`、`NativeLoopExecutor`、`ToolResultEnvelope`、`EgressGate`、`GatedChatModel` |
| `envelope.jsonl` | 每行 `{"in": 文本, "out": {"escape", "wrap"}}` | `ToolResultEnvelope.escape` / `wrap`。手写用例、每个字符类别区间的两端、3,000 条随机拼接 |
| `render.jsonl` | 每行 `{"in": {工具名, 各部分, isError, 预算, 是否允许图像}, "out": {"text", "images", "truncated", "characters"}}` | `ToolResultRenderer.render`。`characters` 是结果文本按 `Character` 计的长度 |
| `schema.jsonl` | 工具定义（`{"in": {"schema"}}`、`{"in": {"name"}}`）的错误说明；参数（`{"in": {"schema", "arguments"}}`）的解析结果：通过时是放宽之后的参数的规范 JSON，否则是给模型看的问题说明 | `AgentTool.init`、`ToolDefinitionError.description`、`AgentRunHost.parseArguments` |
| `json.jsonl` | 每行 `{"in": JSON 文本, "out": {"ok", "canonical", "type"}}` | `JSONValue(parsing:)`、`canonicalJSON`（建在 `JSONSerialization` 上） |
| `digest.jsonl` | 工具目录的摘要 | `ToolCatalog.digest` |
| `host-messages.jsonl` | 宿主自己生成的工具结果（运行已停止的各种原因、没有这个工具、参数不合格、工具出错、超时、取消），每行一个场景 | 在真实的 `AgentRunHost` 上跑出来；Go 的测试在自己的宿主上重演同名场景 |
| `egress.jsonl` | 每行 `{"in": {"text", "bundleId"?}, "out": {"screen", "data"}}` | `EgressGate.screen` / `screenData` |
| `charclasses.json` | 码位的区间表：不可见字符、`White_Space`、`CharacterSet.whitespacesAndNewlines`，以及字形簇规则 GB9c 用到的三类码位 | Swift 运行时的 Unicode 属性与 `String` 的切分行为（后者是反推的） |

## 来源与更新

生成它们的 Swift 实现已在项目结构重构的阶段 3 移除，最后一个还能重新生成的提交是 `171ff95`（生成器在该提交的 `src/hub/testdata/spec/agent/gen/`）。这些文件现在是**冻结的参照**：Go 的行为有意改变时，在同一次提交里手工更新相应的条目，并在提交说明里写明原因。

`charclasses.json` 改动之后，Go 的字符表仍由脚本生成：

```sh
python3 src/hub/testdata/spec/agent/gen/tables.py src/hub/testdata/spec/agent/charclasses.json > src/hub/internal/toolloop/chartables.go
gofmt -w src/hub/internal/toolloop/chartables.go
```

## 已知的、被接受的差异

Go 的测试对下面两类单独计数（只许减少），其余必须逐字节一致。

- **很长的数字字面量**（`json.jsonl`，370 条里 150 条不同）。指数之前的部分超过 17 个字符、又不是 64 位整数的字面量，`JSONSerialization` 走 `NSDecimalNumber`，结果不成章法：`12345678901234567.5` 被当成整数 `12345678901234567`，`9007199254740993.0` 变成 `9007199254740992`，转成 `Double` 时可能差一个 ulp，十进制指数超出 −128…127 时解析失败。Go 侧做精确的十进制判断（整数且在 int64 范围内才是整数，否则取最接近的 float64），只保留"指数超范围时失败"这一条。工具参数里的标识都是字符串，这样的字面量实际不会出现。
- **含非 ASCII 字符或控制字符的对象键**（`json.jsonl`，11 条里 7 条不同）。`sortedKeys` 用的是本地化的比较（排序规则表），Go 侧只对 ASCII 的键照实测结果实现（数字串按数值、不分大小写、标点的先后），其余按码位排在字母之后；Swift 的字典按规范等价合并键时留下哪一个值也没有照搬。受影响的只有 `canonicalJSON` 的键顺序（工具目录的摘要、`enum` 里对象取值的显示）；工具定义里的键都是 ASCII 标识符。

另有一条不在向量里的差异：字形簇的切分。Go 用 uniseg（Unicode 15.0）加上从 Swift 实测得到的 GB9c 码位表；Unicode 15.0 之后才分配的码位上两边仍可能不同，影响的是截断位置与"全文 N 个字符"里的数字。
