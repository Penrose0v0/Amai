#!/bin/sh
# 把 Sources/AmaiCore 与 Sources/AmaiCloud 复制到临时目录，用 swiftc 直接编译参照输出生成器。
# 不改动正式源码，不经过 SwiftPM（做法同 spec/agent/gen/build.sh）。AmaiCloud 只依赖 AmaiCore；
# 另带上推理服务的线上格式（AmaiInferenceWire/InferenceWire.swift，同样只依赖 AmaiCore）。
#
#   spec/llm/gen/build.sh <构建目录>      # 生成 <构建目录>/llmref
#   <构建目录>/llmref spec/llm            # 重新生成 spec/llm 下的全部向量（不发任何网络请求）
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
out="${1:?usage: build.sh <构建目录>}"
rm -rf "$out/src"
mkdir -p "$out/src"
cp "$repo"/Sources/AmaiCore/*.swift "$out/src/"
for f in "$repo"/Sources/AmaiCloud/*.swift; do cp "$f" "$out/src/Cloud_$(basename "$f")"; done
cp "$repo"/Sources/AmaiInferenceWire/InferenceWire.swift "$out/src/Wire_InferenceWire.swift"
# 单模块直接编译：去掉对 AmaiCore 的导入（AmaiCore 目录里也有文件自引用）。
sed -i '' '/^import AmaiCore$/d' "$out"/src/*.swift
cp "$here/main.swift" "$out/src/main.swift"
swiftc -O -package-name amai "$out"/src/*.swift -o "$out/llmref"
echo "built $out/llmref"
