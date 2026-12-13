# eval/benchmark

Amai 统一 Benchmark 的数据与结果。设计、指标与用法见 [docs/benchmark.md](../../docs/benchmark.md)。

| 目录 | 内容 |
|---|---|
| `datasets/synthetic/` | 共享合成场景（`workday.json`、`update-3day.json`）、误脱敏样本（`redaction-benign.json`）；`legacy/` 是旧版评测的数据 |
| `datasets/stress/` | 压力实验的参数（场景由程序按参数生成） |
| `datasets/real-world/` | 真实场景：目前为空，需要用户本人脱敏与标注 |
| `results/` | 新版（`amai-bench/2`）的运行结果；`baseline.json` 指向当前基线。`details/` 不提交 |
| `runs/` | 旧版（`amai-bench/1`）的历史结果，原样保留；用 `amai-bench legacy report|compare` 读取 |
| `run-gpu-batch.sh` | 重构期间的本机模型批量脚本（E11 与旧版评测），保留作记录 |
