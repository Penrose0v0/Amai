#!/usr/bin/env bash
#
# 契约给 Rust Node 与共享界面用的部分（src/node）：
#   - src/node/contract/contract.binpb：amai.v1 与 amai.node.v1 的描述符集。Rust 代码在 cargo 构建时由它生成
#    （src/node/contract/build.rs），所以构建 Node 不需要 buf 或 protoc；
#   - src/node/ui/src/gen：TypeScript 类型与服务描述（装好 src/node/ui 的依赖之后）。
#
# 改了 src/proto 之后运行，把结果一起提交。`--check` 只检查有没有过期（scripts/test.sh rust 会做）。
#
set -euo pipefail

ROOT="$(cd -- "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

BUF="${BUF:-$(command -v buf || echo "$HOME/go/bin/buf")}"
[ -x "$BUF" ] || { echo "找不到 buf（go install github.com/bufbuild/buf/cmd/buf@latest）" >&2; exit 1; }

DESCRIPTORS="src/node/contract/contract.binpb"

# 不带源码信息：改注释不需要重新生成。
build_descriptors() {
    "$BUF" build src/proto --exclude-path src/proto/amai/v1/testcontrol.proto \
        --as-file-descriptor-set --exclude-source-info -o "$1#format=binpb"
}

if [ "${1:-}" = "--check" ]; then
    fresh="$(mktemp)"
    trap 'rm -f "$fresh"' EXIT
    build_descriptors "$fresh"
    cmp -s "$fresh" "$DESCRIPTORS" || { echo "$DESCRIPTORS 过期了：运行 scripts/generate-node-protos.sh" >&2; exit 1; }
    exit 0
fi

build_descriptors "$DESCRIPTORS"
echo "→ $DESCRIPTORS"

PLUGIN="src/node/ui/node_modules/.bin/protoc-gen-es"
if [ -x "$PLUGIN" ]; then
    rm -rf src/node/ui/src/gen
    "$BUF" generate --template src/proto/buf.gen.ts.yaml
    echo "→ src/node/ui/src/gen"
else
    echo "→ 跳过 TypeScript：先在 src/node/ui 里 npm ci" >&2
fi
