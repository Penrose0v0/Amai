#!/bin/zsh
# E13 短暂但重要的信息：构建并运行不需要模型的部分（概览可达性、耗时）。
# 用法：./run.sh <输出目录>      （输出目录放在仓库之外）
# 需要在 Package.swift 里临时加上 E13Transient 这个可执行 target（见 README）。数据全部由 Scenario.swift 合成。
set -euo pipefail
HERE=${0:A:h}
REPO=${HERE:h:h:h}
OUT=${1:?用法：run.sh <输出目录>}
mkdir -p "$OUT"
cd "$REPO"
swift build --build-system native -c release -Xswiftc -enable-testing --product E13Transient
BIN="$REPO/.build/release/E13Transient"
"$BIN" reach --seeds 20 > "$OUT/reach.md"
"$BIN" perf > "$OUT/perf.txt"
echo "结果：$OUT/reach.md、$OUT/perf.txt"
# 端到端（Claude Code，只在合成数据上；走用户的订阅，适度使用）：
#   "$BIN" run --seed 1 --mode display|window --variant baseline|full --out <新目录>
