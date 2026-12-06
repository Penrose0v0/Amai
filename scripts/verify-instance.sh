#!/usr/bin/env bash
#
# 发布前在隔离环境里验证安装与升级（docs/release.md「安装与升级的验证」）。
#
# 正式安装的偏好设置（com.amai.app）、屏幕录制授权与钥匙串条目都按包标识符归属。只换主目录不够：
# 偏好设置不跟着主目录走，隔离实例会读到正式安装的"已完成引导、正在记录"，直接开始录真实的屏幕。
# 所以验证用的包另取一个标识符（com.amai.app.verify）：偏好设置、TCC 授权、钥匙串前缀都与正式安装分开；
# 没有屏幕录制授权，也就录不到任何真实内容。数据目录与记忆目录用替身主目录（CFFIXED_USER_HOME）隔开。
#
# 用法：
#   ./scripts/verify-instance.sh build [源 App]            # 复制成 .build/verify/Amai.app 并改标识符（缺省取 .build/preview/Amai.app）
#   ./scripts/verify-instance.sh fixture <替身主目录> [zh|en|ja]   # 写入一份 v0.2.1 格式的合成数据（记忆、抽取结果、配置）
#   ./scripts/verify-instance.sh run <替身主目录> [App 参数…]      # 在替身主目录里启动（前台，Ctrl-C 或退出 App 结束）
#   ./scripts/verify-instance.sh defaults write <键> <值> | read | reset   # 隔离实例自己的偏好设置
#   ./scripts/verify-instance.sh state <替身主目录>         # 只打印数量：标记、各表行数、记忆文件数
#
# 注意：从终端直接启动的进程会沿用终端自己的屏幕录制授权。验证时不要给隔离实例设置"正在记录"的状态
#（amai.captureIntent），也不要在它的引导里点「开始记录」：没有这个状态它不会开始采集。
# 应用内的 --verify-report / --verify-migrate / --verify-finish-later 参数见 Sources/Amai/VerifyRun.swift。
#
set -euo pipefail

cd "$(dirname "$0")/.."

APP=".build/verify/Amai.app"
BUNDLE_ID="com.amai.app.verify"

usage() { sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

case "${1:-}" in
build)
    SRC="${2:-.build/preview/Amai.app}"
    [ -d "${SRC}" ] || { echo "找不到 ${SRC}：先用 AMAI_APP_DIR=.build/preview/Amai.app ./scripts/bundle.sh 打包"; exit 1; }
    rm -rf "${APP}"
    mkdir -p "$(dirname "${APP}")"
    ditto "${SRC}" "${APP}"
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier ${BUNDLE_ID}" "${APP}/Contents/Info.plist"
    # 改了 Info.plist 之后外层签名失效：重新做 ad-hoc 签名（只在本机运行，不分发）。
    codesign --force --sign - "${APP}/Contents/MacOS/amai-mcp" "${APP}/Contents/MacOS/amai-agent-relay" 2>/dev/null || true
    codesign --force --sign - "${APP}"
    echo "✓ ${APP}（${BUNDLE_ID}，版本 $(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "${APP}/Contents/Info.plist")）"
    ;;
fixture)
    HOME_DIR="${2:?缺少替身主目录}"
    LANG_CODE="${3:-zh}"
    case "${LANG_CODE}" in
        zh) MEMORY="samples/memory-preview"; TIMELINE="samples/timeline-preview" ;;
        en) MEMORY="samples/memory-preview-en"; TIMELINE="samples/timeline-preview-en" ;;
        ja) MEMORY="samples/memory-preview-ja"; TIMELINE="samples/timeline-preview-ja" ;;
        *) usage ;;
    esac
    SUPPORT="${HOME_DIR}/Library/Application Support/Amai"
    [ ! -e "${SUPPORT}" ] && [ ! -e "${HOME_DIR}/.amai" ] || { echo "${HOME_DIR} 里已经有数据，换一个空目录"; exit 1; }
    mkdir -p "${SUPPORT}/extracted" "${SUPPORT}/raw" "${SUPPORT}/index" "${SUPPORT}/logs" "${HOME_DIR}/.amai/memory"
    cp -R "${MEMORY}/." "${HOME_DIR}/.amai/memory/"
    cp -R "${TIMELINE}/." "${SUPPORT}/extracted/"
    # v0.2.1 的配置文件没有 observations / memoryGeneration 两段；其余字段缺省时由应用补默认值。
    cat > "${SUPPORT}/config.json" <<JSON
{
  "consolidationModel" : { "mode" : "local" },
  "extraction" : { "enabled" : true, "maxFramesPerBatch" : 15, "modelTag" : "mlx-community/gemma-4-e4b-it-4bit" },
  "mcp" : { "enabled" : false },
  "memory" : { "root" : "~/.amai/memory" }
}
JSON
    echo "✓ v0.2.1 格式的合成数据：${HOME_DIR}（$(find "${HOME_DIR}/.amai/memory" -name '*.md' | wc -l | tr -d ' ') 个记忆文件，$(ls "${SUPPORT}/extracted" | wc -l | tr -d ' ') 天的抽取结果）"
    ;;
run)
    HOME_DIR="${2:?缺少替身主目录}"
    shift 2
    [ -d "${APP}" ] || { echo "先运行 $0 build"; exit 1; }
    mkdir -p "${HOME_DIR}"
    HOME_DIR="$(cd "${HOME_DIR}" && pwd)"
    echo "→ ${APP}，主目录 ${HOME_DIR}"
    CFFIXED_USER_HOME="${HOME_DIR}" "${APP}/Contents/MacOS/Amai" "$@"
    ;;
defaults)
    case "${2:-}" in
        write) defaults write "${BUNDLE_ID}" "${3:?键}" "${4:?值}" ;;
        read) defaults read "${BUNDLE_ID}" 2>/dev/null || echo "（空）" ;;
        reset) defaults delete "${BUNDLE_ID}" 2>/dev/null || true; echo "✓ 已清空 ${BUNDLE_ID} 的偏好设置" ;;
        *) usage ;;
    esac
    ;;
state)
    HOME_DIR="${2:?缺少替身主目录}"
    SUPPORT="${HOME_DIR}/Library/Application Support/Amai"
    DB="${SUPPORT}/store/amai.sqlite"
    echo "记忆文件：$(find "${HOME_DIR}/.amai/memory" -name '*.md' -not -path '*/.archive/*' -not -path '*/.conflicts/*' 2>/dev/null | wc -l | tr -d ' ') 个；抽取结果：$(find "${SUPPORT}/extracted" -name segments.json 2>/dev/null | wc -l | tr -d ' ') 天"
    echo "备份：$(ls -d "${SUPPORT}"/upgrade-backup-* 2>/dev/null | wc -l | tr -d ' ') 个；迁移日志：$([ -f "${SUPPORT}/upgrade-journal.json" ] && echo 有 || echo 无)"
    if [ -f "${DB}" ]; then
        echo "主数据库：有"
        sqlite3 -readonly "${DB}" \
            "SELECT '  标记（数据库是真相）：' || CASE WHEN EXISTS (SELECT 1 FROM cursor WHERE name = 'memory.truth.database') THEN '已写' ELSE '没有' END;" \
            "SELECT '  记忆 ' || (SELECT COUNT(*) FROM memory) || ' 条，活动 ' || (SELECT COUNT(*) FROM activity) || ' 条，笔记 ' || (SELECT COUNT(*) FROM note) || ' 段，感知数据 ' || (SELECT COUNT(*) FROM capture) || ' 条';" 2>/dev/null \
            || echo "  （读不出表：schema 与预期不同）"
    else
        echo "主数据库：没有"
    fi
    ;;
*) usage ;;
esac
