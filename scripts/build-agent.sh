#!/usr/bin/env bash
#
# 构建随 Amai.app 附带的 Amai Agent（amai-agent，另一个仓库，ADR-0030）：App 的「安装」把它放进用户的数据目录，由 launchd 运行。
# 纯 Go，-trimpath；版本号取自那个仓库的 git 描述，App 更新之后据此决定要不要换掉已经装好的（LocalAgent.update）。
#
# 用法：
#   AMAI_AGENT_SOURCE=<amai-agent 的检出> ./scripts/build-agent.sh <输出路径>
#
set -euo pipefail

cd "$(dirname "$0")/.."

OUT="${1:?usage: build-agent.sh <output>}"
SOURCE="${AMAI_AGENT_SOURCE:?AMAI_AGENT_SOURCE must point to a checkout of amai-agent}"
case "${OUT}" in /*) ;; *) OUT="$(pwd)/${OUT}" ;; esac
mkdir -p "$(dirname "${OUT}")"

VERSION="$(git -C "${SOURCE}" describe --tags --always --dirty)"
echo "→ go build amai-agent ${VERSION} (darwin/arm64, -trimpath)"
(
    cd "${SOURCE}"
    GOOS=darwin GOARCH=arm64 CGO_ENABLED=0 GOFLAGS= go build -trimpath -ldflags "-s -w -X main.version=${VERSION}" -o "${OUT}" ./cmd/amai-agent
)
[ "$("${OUT}" --version | awk '{print $NF}')" = "${VERSION}" ] || { echo "✗ amai-agent reports \"$("${OUT}" --version)\", expected ${VERSION}" >&2; rm -f "${OUT}"; exit 1; }
echo "✓ ${OUT}: ${VERSION}"
