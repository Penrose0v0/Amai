# eval/benchmark

Amai 统一 Benchmark 的数据与结果。设计、指标与用法见 [docs/benchmark.md](../../docs/benchmark.md)（运行命令在 §8）。被测系统是 Hub（`amai-hub` 的测试构建），评测进程里跑 Node 的采集与封装。

| 目录 | 内容 |
|---|---|
| `datasets/synthetic/` | 共享合成场景（`workday.json`、`update-3day.json`）、误脱敏样本（`redaction-benign.json`）；`legacy/` 是旧版评测的数据：`ocr-samples.json` 仍是 Recognition 的渲染样本，其余三份（`activity-day.json`、`synthetic-memory.json`、`synthetic-qa.json`）2026-12-20 起没有代码使用，`runs/` 的历史结果按路径与摘要引用它们，暂时保留 |
| `datasets/stress/` | 压力实验的参数（场景由程序按参数生成）。结果里压力数据集的 `sha256` 是参数文件的摘要 |
| `datasets/stress/snapshots/` | 8 份参数的每一档生成出来的场景内容（36 个）。测试断言生成器的输出与它逐值相等；改生成器要有意地重新生成（`AMAI_BENCH_RECORD_STRESS=1 scripts/test.sh swift StressSnapshot`） |
| `datasets/privacy/` | 访问矩阵（`access-matrix.json`：各等级的内容、授权、每个主体允许看到的等级）与 E11 隐私分类开发集（`e11-privacy-dev.json`）。原来写在 Swift 代码里，摘要为空；现在与其他数据集一样把文件的 SHA-256 写进结果。E11 的 Swift 定义已删除，JSON 文件是唯一的定义 |
| `datasets/real-world/` | 真实场景：目前为空，需要用户本人脱敏与标注 |
| `results/` | 新版（`amai-bench/2`）的运行结果；`baseline.json` 指向当前基线（仍是 2026-12-16 进程内驱动的 `20261216-035007-baseline-hc-inprocess-r3`，见 docs/benchmark.md §10）。`details/` 不提交 |
| `runs/` | 旧版（`amai-bench/1`）的历史结果，原样保留。读取它们的 `amai-bench legacy` 2026-12-20 已删除（最后一个能运行它的提交是 `171ff95`）；各运行的 `report.md` 可以直接读 |
| `run-gpu-batch.sh` | 重构期间的本机模型批量脚本（E11 与旧版评测），保留作记录。它用到的 `amai-agent`、`amai-bench legacy` 与 `mlx.metallib` 都已删除，现在不能运行 |
