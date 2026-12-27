#!/usr/bin/env bash
#
# 跨平台 Node 在 macOS 上要用真的桌面才能做的检查：截图、换应用、按键与点击、选区、面板的焦点、输入法、全屏。
# 全部用自己打开的合成窗口（Chrome 与 VS Code 用临时的配置目录另开一份），不启动 Amai，不读写任何 Amai 的数据。
#
# 要做的准备（权限算在运行这个脚本的终端头上）：
#   系统设置 → 隐私与安全性 → 「屏幕录制」与「辅助功能」里打开这个终端；屏幕解锁；运行期间（约四分钟）不要动鼠标与键盘。
#   输入法一项要在系统设置里加过简体拼音与日文罗马字，没有的那种跳过；检查完换回原来的输入法。
#
# 用法：
#   scripts/node/check-desktop-macos.sh [--wait] [--out <目录>] [名字…]
#     --wait  等到权限都有了、屏幕解了锁、一分钟没有人动鼠标与键盘，再开始
#     --out   每一项的输出与要用眼睛看的图放在哪里（缺省 .build/desktop-check）
#     名字    只做这几项：screen control desktop accessibility shell input-methods
#
set -euo pipefail

cd "$(dirname "$0")/../.."
WAIT=0
OUT=".build/desktop-check"
NAMES=()
while [ $# -gt 0 ]; do
    case "$1" in
        --wait) WAIT=1; shift ;;
        --out) OUT="$2"; shift 2 ;;
        -h|--help) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "unknown argument $1" >&2; exit 2 ;;
        *) NAMES+=("$1"); shift ;;
    esac
done
[ ${#NAMES[@]} -gt 0 ] || NAMES=(screen control desktop accessibility shell input-methods)
mkdir -p "${OUT}"
OUT="$(cd "${OUT}" && pwd)"

echo "→ building"
cd src/node
cargo build --quiet -p amai-node-platform --examples
cargo build --quiet -p amai-node-app --features demo --bin amai-shell-demo
SCREEN_TEST="$(cargo test --quiet -p amai-node-platform --test mac_screen_live --no-run --message-format=json \
    | sed -n 's/.*"executable":"\([^"]*mac_screen_live[^"]*\)".*/\1/p' | tail -1)"
BUILT="$(cd "${CARGO_TARGET_DIR:-target}/debug" && pwd)"
CHECK="${BUILT}/examples/mac_desktop_check"

idle_seconds() { ioreg -c IOHIDSystem -r -d 1 | awk '/"HIDIdleTime"/ { print int($NF / 1000000000); exit }'; }

if [ "${WAIT}" = 1 ]; then
    echo "→ waiting for the permissions, an unlocked screen and nobody at the keyboard"
    until "${CHECK}" --ready >/dev/null 2>&1 && [ "$(idle_seconds)" -ge 60 ]; do sleep 10; done
fi
"${CHECK}" --ready

# 图与临时的状态都写在这里。
cd "${OUT}"
FAILED=0
# 睡着的显示器什么也截不到。
caffeinate -d -w $$ &

one() {
    local name="$1" limit="$2"
    shift 2
    local started=${SECONDS} code=0
    perl -e 'alarm shift; exec @ARGV' "${limit}" "$@" > "${name}.txt" 2> "${name}.err" < /dev/null || code=$?
    local bad
    bad="$(grep -cE '^(FAIL|FAILED|\[FAILED\]|\[SKIPPED\]) |^test .*FAILED|^skipped|^ +skipping' "${name}.txt" || true)"
    if [ "${code}" = 0 ] && [ "${bad}" = 0 ]; then
        echo "✓ ${name} ($((SECONDS - started)) s)"
    else
        FAILED=1
        echo "✗ ${name} (exit ${code}, $((SECONDS - started)) s)"
        grep -E '^(FAIL|FAILED|\[FAILED\]|\[SKIPPED\]) |^test .*FAILED|panicked|skip' "${name}.txt" "${name}.err" | head -20 | sed 's/^/    /' || true
    fi
}

for name in "${NAMES[@]}"; do
    case "${name}" in
        # 要熄屏才做的那一项不在内。
        screen) one screen 120 "${SCREEN_TEST}" --ignored --test-threads=1 --skip a_sleeping_display ;;
        control) one control 60 "${BUILT}/examples/mac_control_stage" ;;
        desktop) one desktop 180 "${CHECK}" --out "${OUT}" ;;
        accessibility) one accessibility 120 "${BUILT}/examples/mac_system_ax" --front ;;
        shell)
            one shell 180 "${BUILT}/amai-shell-demo" --state "${OUT}/state" \
                --check bridge windows tray hot-key panel full-screen approvals pairing folders
            ;;
        input-methods) one input-methods 120 "${BUILT}/amai-shell-demo" --state "${OUT}/state" --check ime ;;
        *) echo "unknown check ${name}" >&2; exit 2 ;;
    esac
done
echo "→ look at the pictures in ${OUT}: $(ls "${OUT}" | grep -E '\.(png|jpg)$' | tr '\n' ' ')"
[ "${FAILED}" = 0 ] && echo "✓ the desktop checks passed" || { echo "✗ some desktop checks failed"; exit 1; }
