#!/bin/zsh
# E12：在合成数据库上按"切在草稿中途"的增量边界跑三次增量 + 一次日终（Claude Code 执行器）。
# 用法：run.sh <amai-agent> <输出目录> <variant: ocr|window> <重复编号> [Claude 模型，缺省 opus]
# 只用合成数据（amai-agent synth --scenario attribution）；amai-agent 拒绝在真实数据上使用云端执行器。
set -eu
agent=$1; out=$2; variant=$3; rep=$4; model=${5:-opus}
store=$out/$variant-$rep
rm -rf $store
$agent synth --store $store --scenario attribution --variant $variant > /dev/null
day=2026-10-20T
# 边界故意落在输入框里还有草稿、尚未发出的时刻（14:03:30、14:10:30），与真实运行里出错的条件相同。
bounds=(14:00:00 14:03:30 14:10:30 15:00:00)
for i in 1 2 3; do
  $agent shadow --store $store --from ${day}${bounds[$i]}+09:00 --to ${day}${bounds[$((i+1))]}+09:00 \
    --executor claude --model $model --trace > $out/$variant-$rep.inc$i.txt 2>&1
done
$agent shadow --store $store --from ${day}00:00:00+09:00 --to 2026-10-21T00:00:00+09:00 --mode day_close \
  --executor claude --model $model --trace > $out/$variant-$rep.day.txt 2>&1
