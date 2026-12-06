#!/usr/bin/env bash
#
# 用合成示例数据打开主窗口（隔离预览，开发用）。
#
# - 主窗口（活动 / 记忆 / 屏幕记录）读预览目录里一个独立的主数据库，启动时写入合成数据（PreviewDatabaseSeed）；
#   合成数据的语言跟随界面语言（-AppleLanguages '(ja)'）；
# - samples/memory-preview/（Markdown 记忆）仍复制进去，供助手检查（--assistant-check）使用；
#   每次都是新的临时目录，预览中的修改不影响样本；
# - 预览版打在 .build/preview/Amai.app，不替换、不退出正在运行的 Amai；
# - 预览模式不读写真实记忆、配置与钥匙串，不启动采集、记忆生成或任何模型调用。
#
# 用法：
#   ./scripts/memory-preview.sh            # 已有预览版时直接启动
#   ./scripts/memory-preview.sh --rebuild  # 先重新打包预览版
#   其余参数原样传给 App，例如：
#   ./scripts/memory-preview.sh --memory-preview-tour /tmp/shots --tour-appearance dark
#   没有安装 Metal 工具链时打包要加：AMAI_SWIFT_FLAGS="--build-system native"
#
set -euo pipefail

cd "$(dirname "$0")/.."

APP=".build/preview/Amai.app"
REBUILD=0
EXTRA=()
for arg in "$@"; do
    case "${arg}" in
        --rebuild) REBUILD=1 ;;
        *) EXTRA+=("${arg}") ;;
    esac
done
if [ "${REBUILD}" = 1 ] || [ ! -d "${APP}" ]; then
    AMAI_APP_DIR="${APP}" ./scripts/bundle.sh
fi

DIR="$(mktemp -d -t amai-memory-preview)"
mkdir -p "${DIR}/memory"
cp -R samples/memory-preview/. "${DIR}/memory/"
echo "→ 预览目录：${DIR}"

open -n "${APP}" --args --memory-preview "${DIR}" ${EXTRA[@]+"${EXTRA[@]}"}
