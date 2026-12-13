#!/bin/zsh
# 需要本机 GPU 的一批评测（2026-11-27 用户排定的优先级）。会占满 GPU 约 1 小时，只在用户同意后运行。
#
#   1. E11：本地隐私分类器的模型对比（p3 提示词 + 新金标准，合成数据集）
#   2. 旧管线的完整基线（同一代码版本，全部本机模型）
#   3. 新管线的检索与问答（记忆生成用 Claude Code 处理合成数据，作答与 Judge 用本机模型）
#
# 本机模型生成记忆的长时间评测（E8）暂缓，不在这里。
#
# 用法：eval/benchmark/run-gpu-batch.sh [输出目录] [步骤…]
#   步骤：e11 legacy newqa（缺省全部，按这个顺序）。
# 先构建（只用 CPU）：
#   swift build --build-system native -c release --product amai-agent --scratch-path .build/bench
#   swift build --build-system native -c release --product amai-bench --scratch-path .build/bench
#   cp .build/Amai.app/Contents/MacOS/mlx.metallib .build/bench/release/
# 能耗（可选，需要 root，由用户在另一个终端运行）：
#   sudo powermetrics --samplers gpu_power,cpu_power,ane_power -i 1000 > <输出目录>/powermetrics.txt
set -euo pipefail
cd "${0:A:h}/../.."

B=.build/bench/release
OUT=${1:-$HOME/amai-gpu-batch-$(date +%Y%m%d-%H%M)}
shift $(( $# > 0 ? 1 : 0 ))
if (( $# == 0 )); then STEPS=(e11 legacy newqa); else STEPS=("$@"); fi
mkdir -p "$OUT"

[[ -f $B/mlx.metallib ]] || { print -u2 "缺少 $B/mlx.metallib（见文件头）"; exit 1 }

# /usr/bin/time -l 给出进程的峰值内存占用（peak memory footprint，含 Metal 的统一内存分配），
# 用来判断 16 GB 机器上能否与日常使用共存。
timed() { /usr/bin/time -l "$@" }

if (( ${STEPS[(Ie)e11]} )); then
  # 候选：16 GB 机器上可以常驻的小模型（本机已下载）。26B 级别的模型超出最低硬件要求，不列。
  # 每个模型先用 1 窗口 × 40 块（小模型的上下文短、漏项风险低）；批次扫描在选出最好的一两个之后再做。
  for spec in \
    "gemma-4-e2b|mlx-community/gemma-4-e2b-it-4bit|" \
    "gemma-4-e4b|mlx-community/gemma-4-e4b-it-4bit|" \
    "qwen2.5-7b|mlx-community/Qwen2.5-7B-Instruct-4bit|--text-model" \
    "gemma-3-12b-qat|mlx-community/gemma-3-12b-it-qat-4bit|"; do
    IFS='|' read -r name tag extra <<< "$spec"
    print "== E11 $name"
    timed $B/amai-agent privacy-class-eval --model "$tag" ${=extra} --windows-per-batch 1 --blocks-per-batch 40 \
      --json "$OUT/e11-$name.json" > "$OUT/e11-$name.txt" 2> "$OUT/e11-$name.time" || print -u2 "E11 $name 失败，继续"
  done
fi

if (( ${STEPS[(Ie)legacy]} )); then
  print "== 旧管线完整基线"
  timed $B/amai-bench legacy run --suites perception,memory,retrieval,qa,e2e --label legacy-full \
    > "$OUT/legacy-full.txt" 2> "$OUT/legacy-full.time" || print -u2 "旧管线基线失败，继续"
fi

if (( ${STEPS[(Ie)newqa]} )); then
  print "== 新管线检索与问答（Claude Code 生成，合成数据）"
  timed $B/amai-bench legacy run --suites retrieval,qa,e2e --pipeline new --engine claude --label new-claude-qa \
    > "$OUT/new-claude-qa.txt" 2> "$OUT/new-claude-qa.time" || print -u2 "新管线问答失败"
fi

print "输出：$OUT（amai-bench 的结果另在 eval/benchmark/runs/）"
