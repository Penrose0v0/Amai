# 导出差分测试的数据

全部是合成内容，不含任何真实用户数据。

| 路径 | 内容 | 由谁生成 |
|---|---|---|
| `stores/<名称>.sqlite.gz` | 输入库（主数据库文件的压缩副本） | `regen.sh`（已移除，见下） |
| `golden/<名称>/<zh-Hans\|en\|ja>/` | Swift 的 `MemoryExporter` 对该库导出的 Markdown | `regen.sh`（`amai-store export`） |
| `golden/<名称>/json/` | Swift 的 `MemoryJSONExporter` 对该库导出的 JSON | 同上（`--json`） |
| `swift-json-format.json` | Swift 的 `JSONEncoder` 对一组键、字符串、浮点数、时间的输出 | `swift_json_format.swift`（已移除，见下） |
| `make_hard_input.py` | 写出覆盖边界情况的合成 Markdown 记忆目录与旧片段目录 | 手写 |
| `mutate/` | 对 `hard` 库的副本做一组"导入之后"的改动（经 Host 的存储层） | 手写 |

输入库：

- `preview-zh` / `preview-en` / `preview-ja`：仓库 `eval/samples/` 下三种语言的示例记忆目录，经 `amai-store memory-migrate-dry-run` 导入。
- `hard`：`make_hard_input.py` 的难例（CRLF、BOM、行尾空白、代码块里的标记、缺结束标记、不规范的条目、三种语言的小节名、
  没有区块的文件、只有片段 / 只有摘要 / 只有手写内容的日子、跨午夜的活动、标题里有注释符号与换行的活动）。
- `hard-edited`：`hard` 再经 `mutate`：导入过的文件里新增 / 撤下 / 合并的记忆，没有区块的文件后来有了记忆（加不上区块的两种情况），
  新增与删除的笔记，新增与删除的活动，之后才有的日终摘要，没有导入过的日期。
- `people`：`amai-agent synth --scenario people`（没有导入过任何文件的库：记忆、人物、来源关联）。

导出时区固定为 `Asia/Tokyo`，导出时间固定为 `1800000000`。`go test ./internal/export/` 的差分测试逐文件逐字节比较 Go 的输出与这些文件。

生成它们的 Swift 实现（`amai-store`、`amai-agent synth`）与 `regen.sh`、`swift_json_format.swift` 已在项目结构重构的阶段 3 移除，最后一个还能重新生成的提交是 `171ff95`。这些文件现在是**冻结的参照**：导出格式有意改变时，在同一次提交里更新相应的文件，并在提交说明里写明原因。
