#!/usr/bin/env bash
#
# 由 proto/amai/v1 生成 Swift 代码：
#   - 正式契约 → src/node/macos/Sources/AmaiProtocol/Generated（src/proto/buf.gen.swift.yaml）
#   - 测试控制服务 → src/node/macos/Sources/AmaiBenchmark/SUT/Generated（src/proto/buf.gen.swift-testcontrol.yaml；只给 amai-bench 的 Host 驱动用）
#
# 插件 protoc-gen-swift 从本包依赖的 swift-protobuf（Package.swift 里锁定的版本）构建，生成代码与运行库版本一致。
# buf 在 $HOME/go/bin（与 Go 一侧的 buf generate 相同）。
#
# 用法：./scripts/generate-swift-protos.sh

set -euo pipefail

ROOT="$(cd -- "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

BUF="${BUF:-$(command -v buf || echo "$HOME/go/bin/buf")}"
[ -x "$BUF" ] || { echo "找不到 buf（go install github.com/bufbuild/buf/cmd/buf@latest）" >&2; exit 1; }

echo "→ building protoc-gen-swift from the pinned swift-protobuf"
NODE="src/node/macos"
SWIFTPM=(--build-system native --package-path "${NODE}" --scratch-path .build)
swift build "${SWIFTPM[@]}" -c release --product protoc-gen-swift >/dev/null
BIN="$(swift build "${SWIFTPM[@]}" -c release --show-bin-path)"
[ -x "$BIN/protoc-gen-swift" ] || { echo "protoc-gen-swift was not built in $BIN" >&2; exit 1; }

rm -f "${NODE}"/Sources/AmaiProtocol/Generated/*.pb.swift "${NODE}"/Sources/AmaiBenchmark/SUT/Generated/*.pb.swift
PATH="$BIN:$PATH" "$BUF" generate --template src/proto/buf.gen.swift.yaml
PATH="$BIN:$PATH" "$BUF" generate --template src/proto/buf.gen.swift-testcontrol.yaml
echo "→ generated:"
ls "${NODE}/Sources/AmaiProtocol/Generated" "${NODE}/Sources/AmaiBenchmark/SUT/Generated"
