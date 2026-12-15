#!/bin/sh
# 把 Sources/AmaiCore 与 Sources/AmaiAgent 复制到临时目录，用 swiftc 直接编译参照输出生成器。
# 不改动正式源码，不经过 SwiftPM（做法同 eval/experiments/E18-host-client-phase0/build-swift.sh）。
#
#   spec/agent/gen/build.sh <构建目录>      # 生成 <构建目录>/agentref
#   <构建目录>/agentref spec/agent          # 重新生成 spec/agent 下的全部向量（其中几秒是真实等待的超时场景）
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
out="${1:?usage: build.sh <构建目录>}"
rm -rf "$out/src"
mkdir -p "$out/src"
cp "$repo"/Sources/AmaiCore/*.swift "$out/src/"
for f in "$repo"/Sources/AmaiAgent/*.swift; do cp "$f" "$out/src/Agent_$(basename "$f")"; done
# 单模块直接编译：去掉对 AmaiCore 的导入（AmaiCore 目录里也有文件自引用）。
sed -i '' '/^import AmaiCore$/d' "$out"/src/*.swift
cp "$here/main.swift" "$out/src/main.swift"
swiftc -O -package-name amai "$out"/src/*.swift -o "$out/agentref"
echo "built $out/agentref"
