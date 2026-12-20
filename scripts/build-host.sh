#!/usr/bin/env bash
#
# 构建随 Amai.app 分发的 Go Host（amai-host，src/hub/cmd/amai-host）：
#   - macOS arm64，纯 Go（CGO_ENABLED=0：SQLite 驱动是 modernc，不需要 C 工具链），-trimpath（二进制里没有本机路径）；
#   - 版本号注入 internal/app.Version，与 App 相同（唯一来源是 src/node/macos/Resources/Info.plist）；
#   - **正式构建**：不带 amai_testcontrol（测试控制服务能绕过访问控制直接写内容，docs §11.1 第 7 条）
#     与 amai_faultinject（接管的故障注入）标签。构建之后从三个方向检查：
#       1. `go version -m` 记录的构建标签；
#       2. 二进制里没有测试控制服务（TestControlService、internal/testcontrol 包路径）与故障注入的环境变量名；
#       3. `amai-host version` 不报告测试构建。
#
# 用法：
#   ./scripts/build-host.sh <输出路径> [版本号]     # 版本号缺省取 src/node/macos/Resources/Info.plist 的 CFBundleShortVersionString
#
set -euo pipefail

cd "$(dirname "$0")/.."

OUT="${1:?usage: build-host.sh <output> [version]}"
VERSION="${2:-$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' src/node/macos/Resources/Info.plist)}"
case "${OUT}" in /*) ;; *) OUT="$(pwd)/${OUT}" ;; esac
mkdir -p "$(dirname "${OUT}")"

if ! command -v go >/dev/null 2>&1; then
    echo "✗ go is not on PATH (brew install go)" >&2
    exit 1
fi

echo "→ go build amai-host ${VERSION} (darwin/arm64, -trimpath, production tags)"
(
    cd src/hub
    GOOS=darwin GOARCH=arm64 CGO_ENABLED=0 GOFLAGS= go build -trimpath \
        -ldflags "-s -w -X github.com/Penrose0v0/Amai/src/hub/internal/app.Version=${VERSION}" \
        -o "${OUT}" ./cmd/amai-host
)

fail() { echo "✗ $*" >&2; rm -f "${OUT}"; exit 1; }

tags="$(go version -m "${OUT}" | awk '$1 == "build" && $2 ~ /^-tags=/ {sub(/^-tags=/, "", $2); print $2}')"
case ",${tags}," in
    *,amai_testcontrol,*|*,amai_faultinject,*) fail "amai-host was built with test tags: ${tags}" ;;
esac
if grep -aq -e 'TestControlService' -e 'internal/testcontrol' -e 'AMAI_ADOPT_KILL_AT' "${OUT}"; then
    fail "amai-host contains test-only code (test control service or adoption fault injection)"
fi
reported="$("${OUT}" version)"
if echo "${reported}" | grep -q "test build"; then
    fail "amai-host reports a test build: ${reported}"
fi
if ! echo "${reported}" | head -1 | grep -qx "amai-host ${VERSION}"; then
    fail "amai-host reports \"$(echo "${reported}" | head -1)\", expected amai-host ${VERSION}"
fi
[ "$(lipo -archs "${OUT}")" = "arm64" ] || fail "amai-host is not arm64"
echo "✓ ${OUT}: $(echo "${reported}" | head -2 | tr '\n' ' ')"
