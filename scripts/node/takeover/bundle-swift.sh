#!/usr/bin/env bash
#
# 给 ../verify-takeover.mjs 打一份 Swift 版：用测试身份（com.amai.app.test-takeover），多一个从外面驱动它的入口，其余与仓库里的
# 相同。Swift 版没有测试实例，也不为了这个检查改它的源码：把已经提交的内容导出成副本，打上 swift.patch 再打包。副本留在
# .build/node-takeover，再次运行时只编译变化的部分。
#
# 用法：
#   scripts/node/takeover/bundle-swift.sh [debug|release]        # 缺省 debug
#   AMAI_SWIFT_REVISION=<提交> …                                 # 不用当前的提交：正在用的、已经发布的那一版
#   AMAI_AGENT_SOURCE=<amai-agent 的检出> …                      # 附带 Amai Agent（0.6 起），同 scripts/bundle.sh
#   AMAI_SWIFT_FLAGS="--build-system native" …                   # 另外给 swift build 的参数，同 scripts/bundle.sh
#
# 输出：.build/node-test/swift/Amai Test takeover.app
#
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
cd "${HERE}/../../.."

COPY=".build/node-takeover"
STAGE="$(mktemp -d)"
trap 'rm -rf "${STAGE}"' EXIT

REVISION="${AMAI_SWIFT_REVISION:-HEAD}"
echo "→ copying the Swift app of $(git log -1 --format='%h %s' "${REVISION}")"
git archive "${REVISION}" scripts src/hub src/node/macos src/proto | tar -x -C "${STAGE}"
SOURCES="${STAGE}/src/node/macos/Sources"
cp "${SOURCES}/AmaiNodeProbe/SyntheticCapture.swift" "${SOURCES}/Amai/"
patch --quiet --directory "${STAGE}" --strip 1 < "${HERE}/swift.patch"
# 0.6 起才有 Amai Agent：测试身份用自己的那一份，不碰开发变体的。
if [ -f "${SOURCES}/Amai/Agent/AgentModel.swift" ]; then
    patch --quiet --directory "${STAGE}" --strip 1 < "${HERE}/swift-agent.patch"
fi
mkdir -p "${COPY}"
# 内容没有变的文件不动，不会因为时间变了重新编译。
rsync --recursive --links --perms --checksum --delete --exclude /.build "${STAGE}/" "${COPY}/"

APP_DIR="$(pwd)/.build/node-test/swift/Amai Test takeover.app"
cd "${COPY}"
AMAI_VARIANT=test-takeover AMAI_APP_DIR="${APP_DIR}" scripts/bundle.sh "${1:-debug}"
