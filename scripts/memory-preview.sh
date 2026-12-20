#!/usr/bin/env bash
#
# 用合成示例数据打开主窗口（隔离预览，开发用）。
#
# - 主窗口（活动 / 记忆 / 屏幕记录 / 人物）读内存里的合成数据（PreviewFixture，启动时由 PreviewSeed 生成），
#   不打开任何数据库；合成数据的语言跟随界面语言（-AppleLanguages '(ja)'）；
# - 在预览里做的修改（新建、编辑、删除、调整等级……）只在这次启动里有效，退出后不保留，下次启动又是同一份合成数据；
# - 每次都用一个新的临时目录（走查的输出等放在里面）；
# - 预览版打在 .build/preview/Amai.app，不替换、不退出正在运行的 Amai；
# - 预览模式不读写真实记忆、配置与钥匙串，不连接 Host（不看开关 hostReadPath），不启动采集、记忆生成或任何模型调用。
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
echo "→ 预览目录：${DIR}"

open -n "${APP}" --args --memory-preview "${DIR}" ${EXTRA[@]+"${EXTRA[@]}"}
