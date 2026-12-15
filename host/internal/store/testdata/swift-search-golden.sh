#!/bin/sh
# 生成 swift-search-golden.txt：用现有的 Swift 工具 `amai-store search` 在合成数据库的副本上跑一组查询，
# 输出作为 Go 检索的对照（golden_test.go）。只读写合成数据；绝不指向真实的数据目录。
#
# 用法：swift-search-golden.sh <amai-store 的路径> <amai-agent synth --scenario attribution --variant window 生成的目录> <输出文件>
set -e
B="$1"
SYNTH="$2"
OUT="$3"
WORK="$(mktemp -d)"
cp -R "$SYNTH" "$WORK/store"
: > "$OUT"
run() {
  printf '### %s\n' "$*" >> "$OUT"
  "$B" search --store "$WORK/store" --limit 100 "$@" >> "$OUT"
}
run
run 重构讨论
run --any P2 内存压力
run 内存占用
run --app terminal
run vm_stat
run 影子运行 上下文管理
run 私信
run ＡＭＡＩ 5.71
run 物理内存
run --bundle com.tinyspeck.slackmacgap
run --any 陈晨 WindowServer
run 影子运行 WindowServer
run the of
run 存
rm -rf "$WORK"
