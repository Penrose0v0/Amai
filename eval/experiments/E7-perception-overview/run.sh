#!/bin/zsh
# E7 感知概览算法对照：构建并运行全部实验。
# 用法：./run.sh <输出目录>      （输出目录放在仓库之外，实验用的数据库也建在里面）
# 数据全部由 Generator.swift 合成，不读取任何真实数据。
set -euo pipefail

HERE=${0:A:h}
REPO=${HERE:h:h:h}
OUT=${1:?用法：run.sh <输出目录>}
mkdir -p "$OUT"

# 实验 target（E7Overview）用 @testable 读 AmaiStore 的内部接口，release 构建要打开 -enable-testing。
cd "$REPO"
swift build --build-system native -c release -Xswiftc -enable-testing --product E7Overview
BIN="$REPO/.build/release/E7Overview"

# 1. 结果表：七种情形 × 8 个种子，加两份一整天的数据。
"$BIN" --work "$OUT" > "$OUT/report.md"

# 1b. 复核：换一批调整参数时没有用过的种子，只看七种情形的总表。
echo "\n# 复核：种子 100–115（调整参数时没有用过）\n" >> "$OUT/report.md"
"$BIN" --quick --first-seed 100 --seeds 16 | sed -n '/^## 总表/,/^## D 的参数敏感性/p' | sed '$d' >> "$OUT/report.md"

# 2. 输出是否确定：两个进程各跑一遍，全部输出逐字比较（进程之间哈希种子不同）。
"$BIN" --emit "$OUT/emit-1.txt"
"$BIN" --emit "$OUT/emit-2.txt"
if cmp -s "$OUT/emit-1.txt" "$OUT/emit-2.txt"; then
    echo "\n两个进程的全部输出逐字一致（$(wc -c < "$OUT/emit-1.txt" | tr -d ' ') 字节）。" >> "$OUT/report.md"
else
    echo "\n**两个进程的输出不一致。**" >> "$OUT/report.md"
fi

# 3. 更重的压力数据：生成与计算分在两个进程里，耗时与内存只算概览本身。
"$BIN" --stress-build "$OUT/stress"
echo "\n## 重压数据上 D 的耗时与内存\n" >> "$OUT/report.md"
"$BIN" --stress-run "$OUT/stress" >> "$OUT/report.md"
rm -rf "$OUT/stress"

echo "结果：$OUT/report.md"
