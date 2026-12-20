# 冻结的参照值

这些测试原来把同一份输入分别交给进程内的实现（Swift 的存储层、Bridge、进程内驱动）与 Go Host，逐项比较。删除 Swift 后端之前，
进程内一侧的输出录成了这里的 JSON；录制时核对过 Host 一侧与它逐项相同。之后测试只跑 Host 一侧，与这里的值比较（`Golden.swift`）。

| 文件 | 测试 | 录自 |
|---|---|---|
| `readpath-reads.json` | `HostReadPathTests.reads` | 冻结的 v0.3 库（`../frozen-v0.3-store`）经 `MemoryManagementEnvironment.database` 等进程内界面接口的读取 |
| `readpath-writes.json` | `HostReadPathTests.writes` | 同上，进程内界面接口做同样的写入之后读回（写入时刻不在其中） |
| `readpath-exports.json` | `HostReadPathTests.exports` | 同上，进程内的 Markdown 与 JSON 导出 |
| `host-sut-tiny.json` | `HostSUTTests.sameReadsAsInProcess` | 小场景经进程内驱动（`run(nil)`）入库后的取数（感知数据按时间、窗口、应用对上） |
| `host-sut-access-matrix.json` | `HostSUTTests.accessMatrix` | 访问矩阵经进程内驱动的检查数与"允许却没读到"的组合数 |
| `host-model-items.json` | `HostModelItemsTests.generationAndQA` | 进程内驱动 + 脚本化执行器（`ScriptedExecutor`，与 Go 的 BenchScript 相同的脚本）的记忆生成、问答、用量、提示词摘要 |
| `host-model-items-classification.json` | `HostModelItemsTests.classification` | 进程内驱动 + 脚本化分类器的 E11 跑空 |

`StressWorkerTests` 与已有的 `../harness-reference/stress-direct.json`（进程内的产出）比较：Host 驱动在子进程里的产出与它逐字相同。

录制：提交 `171ff95` 之后的工作区（进程内实现仍在），2026-12-20，macOS 27.2.1，时区 Asia/Tokyo。导出的 Markdown 带本地时间：
接管冻结库的 Host 固定用 Asia/Tokyo（`AdoptedHost.frozen`）。录制用的进程内一侧已随 Swift 后端删除。

有意改变了 Host 的行为（改了提示词、工具目录、渲染或检索）时，从 Host 一侧重录，审阅 JSON 的差异之后提交：

```bash
AMAI_RECORD_GOLDEN=1 swift test --build-system native --skip-build --filter <测试>
```
