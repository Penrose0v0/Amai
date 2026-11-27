#!/bin/zsh
# E4（图像部分）：按顺序运行全部实验。
#
#   ./run.sh <临时目录> [原始缓冲的只读快照]
#
# - 需要先在包根目录用裁剪后的清单构建（见 README.md §2）：
#     swift build --build-system native -c release
# - <临时目录> 必须在仓库之外。实验写出的分段、单张图像都放在这里，每个实验结束时自行删除；
#   全部结束后请再确认一次目录已清空。
# - 第二个参数省略时只跑合成数据的实验（可公开复现）。给出时必须是原始缓冲的**副本**：
#   实验不会写入它，但也不要把正在使用的 ~/Library/Application Support/Amai/raw 直接传进来。
# - 计时类实验（timing-*、deletion）要单独跑，不要与其他负载并行。
# - 结果（只有数量、字节数、耗时、比例）写到本目录的 results/。
set -euo pipefail

here=${0:A:h}
root=${here:h:h:h}
bin=$root/.build/release/E4ImageFormats
tmp=${1:?usage: run.sh <tmp-dir> [raw-snapshot]}
raw=${2:-}
out=$here/results

mkdir -p $tmp $out

$bin canary $tmp $out
$bin synthetic $tmp $out
$bin timing-synthetic $tmp $out

if [[ -n $raw ]]; then
  $bin real-storage $raw $tmp $out --concurrency 5
  $bin real-ocr $raw $tmp $out --samples 60
  $bin timing-real $raw $tmp $out
  $bin deletion $raw $tmp $out
  $bin gap-probe $raw $tmp $out
fi
