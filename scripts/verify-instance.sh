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
#   ./scripts/verify-instance.sh build [源 App]            # 复制成 .build/verify/Amai.app 并改标识符（缺省取 .build/preview/Amai.app，
#                                                        # 用 AMAI_VARIANT=official AMAI_APP_DIR=.build/preview/Amai.app ./scripts/bundle.sh 打包）
#   ./scripts/verify-instance.sh fixture <替身主目录> [zh|en|ja]   # 写入一份 v0.2.1 格式的合成数据（记忆、抽取结果、配置）。
#                                                        # 这个版本不再迁移它：Hub 拒绝接管、菜单说明要先装 v0.3.x
#   ./scripts/verify-instance.sh fixture <替身主目录> large [天数]  # 同上，另加很多天的合成时间线（缺省 400 天）。在 v0.3.x 的包上
#                                                                 # 验证迁移途中被杀掉之后的恢复用
#   ./scripts/verify-instance.sh run <替身主目录> [App 参数…]      # 在替身主目录里启动（前台，Ctrl-C 或退出 App 结束）
#   ./scripts/verify-instance.sh defaults write <键> <值> | read | reset   # 隔离实例自己的偏好设置
#   ./scripts/verify-instance.sh state <替身主目录>         # 只打印数量：标记、各表行数、记忆文件数
#
# 注意：从终端直接启动的进程会沿用终端自己的屏幕录制授权。验证时不要给隔离实例设置"正在记录"的状态
#（amai.captureIntent），也不要在它的引导里点「开始记录」：没有这个状态它不会开始采集。
# 应用内的 --verify-report / --verify-open-settings 等参数见 src/node/macos/Sources/Amai/VerifyRun.swift。
#
set -euo pipefail

cd "$(dirname "$0")/.."

APP=".build/verify/Amai.app"
# 另取一个：以前的验证在这个标识符下登录过模型来源时，钥匙串里的条目会让重新签名的包弹出授权框、停在那里。
BUNDLE_ID="${AMAI_VERIFY_BUNDLE_ID:-com.amai.app.verify}"

usage() { sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

case "${1:-}" in
build)
    SRC="${2:-.build/preview/Amai.app}"
    [ -d "${SRC}" ] || { echo "找不到 ${SRC}：先用 AMAI_VARIANT=official AMAI_APP_DIR=.build/preview/Amai.app ./scripts/bundle.sh 打包"; exit 1; }
    rm -rf "${APP}"
    mkdir -p "$(dirname "${APP}")"
    ditto "${SRC}" "${APP}"
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier ${BUNDLE_ID}" "${APP}/Contents/Info.plist"
    # 验证实例沿用正式变体的目录布局（Application Support/Amai，在替身主目录里）：源包是开发变体时去掉变体键。
    /usr/libexec/PlistBuddy -c "Delete :AmaiInstanceVariant" "${APP}/Contents/Info.plist" 2>/dev/null || true
    # 改了 Info.plist 之后外层签名失效：重新做 ad-hoc 签名（只在本机运行，不分发）。
    codesign --force --sign - "${APP}/Contents/MacOS/amai-mcp" 2>/dev/null || true
    codesign --force --sign - "${APP}"
    echo "✓ ${APP}（${BUNDLE_ID}，版本 $(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "${APP}/Contents/Info.plist")）"
    ;;
fixture)
    HOME_DIR="${2:?缺少替身主目录}"
    LANG_CODE="${3:-zh}"
    DAYS=0
    if [ "${LANG_CODE}" = "large" ]; then LANG_CODE="zh"; DAYS="${4:-400}"; fi
    case "${LANG_CODE}" in
        zh) MEMORY="eval/samples/memory-preview"; TIMELINE="eval/samples/timeline-preview" ;;
        en) MEMORY="eval/samples/memory-preview-en"; TIMELINE="eval/samples/timeline-preview-en" ;;
        ja) MEMORY="eval/samples/memory-preview-ja"; TIMELINE="eval/samples/timeline-preview-ja" ;;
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
    if [ "${DAYS}" -gt 0 ]; then
        # 很多天的合成时间线：每天一个 daily 文件（时间线区块）与对应的 segments.json，内容是占位文字。
        python3 - "${HOME_DIR}/.amai/memory/daily" "${SUPPORT}/extracted" "${DAYS}" <<'PY'
import datetime, json, os, sys, uuid
daily, extracted, days = sys.argv[1], sys.argv[2], int(sys.argv[3])
start = datetime.date(2025, 1, 1)
for n in range(days):
    day = (start + datetime.timedelta(days=n)).isoformat()
    lines, segments = [], []
    for k in range(20):
        sid = str(uuid.uuid5(uuid.NAMESPACE_DNS, f"amai-verify-{day}-{k}")).upper()
        a, b = 9 * 60 + k * 24, 9 * 60 + k * 24 + 20
        t = lambda m: f"{m // 60:02d}:{m % 60:02d}"
        title = f"合成活动 {n}-{k}"
        lines.append(f"- {t(a)}–{t(b)} {title} <!-- seg:{sid[:8]} conf:0.80 src:sample -->")
        segments.append({
            "id": sid, "timeRange": {"start": f"{day}T{t(a)}:00+09:00", "end": f"{day}T{t(b)}:00+09:00"},
            "title": title, "summary": f"第 {n} 天第 {k} 段的占位摘要（合成数据）。", "category": "work",
            "apps": ["com.example.app"], "observations": [], "evidence": [], "confidence": 0.8,
            "provider": "sample", "updatedAt": f"{day}T{t(b)}:00+09:00",
        })
    with open(os.path.join(daily, f"{day}.md"), "w", encoding="utf-8") as f:
        f.write(f"# {day}\n\n## 时间线\n\n<!-- amai:timeline:begin · x -->\n" + "\n".join(lines) + "\n<!-- amai:timeline:end -->\n")
    os.makedirs(os.path.join(extracted, day), exist_ok=True)
    with open(os.path.join(extracted, day, "segments.json"), "w", encoding="utf-8") as f:
        json.dump(segments, f, ensure_ascii=False)
PY
    fi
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
