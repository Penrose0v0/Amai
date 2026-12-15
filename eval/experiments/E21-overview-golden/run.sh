#!/bin/sh
# 重新生成 spec/overview 下的全部向量：编译 Swift 参照生成器，由 Go 的测试代码生成输入、调用参照生成器、写出向量。
# 用法：run.sh [临时目录]。之后 `cd host && go test ./internal/overview` 用新的向量核对 Go 实现。
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
out="${1:-${TMPDIR:-/tmp}/e21-overview-golden}"
"$here/build-swift.sh" "$out"
cd "$repo/host"
E21REF="$out/e21ref" OVERVIEW_WRITE_VECTORS=1 go test ./internal/overview -run 'TestWriteVectors$' -count=1 -v | grep -E '^(---|\s+vectors_test|ok|FAIL|panic)' || true
ls -l "$repo/spec/overview"
