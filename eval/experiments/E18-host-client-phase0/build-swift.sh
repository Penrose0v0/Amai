#!/bin/sh
# 把 Sources/AmaiCore 复制到临时目录后用 swiftc 直接编译参考输出生成器。不改动正式源码，不经过 SwiftPM。
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
out="${1:?usage: build-swift.sh <输出目录>}"
mkdir -p "$out/src"
cp "$repo"/Sources/AmaiCore/*.swift "$out/src/"
# AmaiCore 目录里有文件写了 `import AmaiCore`（自引用）；单模块直接编译时去掉。
sed -i '' '/^import AmaiCore$/d' "$out"/src/*.swift
cp "$here/swift/main.swift" "$out/src/main.swift"
swiftc -O -package-name amai "$out"/src/*.swift -o "$out/e18ref"
echo "built $out/e18ref"
