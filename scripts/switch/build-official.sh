#!/usr/bin/env bash
#
# 切换用的正式安装包（docs/switch-to-host.md「正式安装包」）：在一个干净的独立检出里打正式变体（com.amai.app）的 release 包。
#
# 仓库的工作区里可能有与切换无关的未提交改动（例如 src/node/ios-poc/），release.sh 会拒绝；这里改用
# `git worktree add --detach` 在 <工作目录>/amai-official-<短哈希> 建一个干净的检出，在里面：
#   AMAI_VARIANT=official AMAI_APP_DIR=.build/official/Amai.app ./scripts/bundle.sh release
#   ./scripts/verify-bundle.sh .build/official/Amai.app <版本>
# 再把包（ditto 保留签名）与 zip 拷到输出目录，写下签名身份、版本与 SHA-256。不安装、不碰 /Applications 与正在运行的 Amai。
#
# 签名身份与 bundle.sh 相同的选择顺序（AMAI_SIGN_IDENTITY → 本机的 Apple Development → "Amai Local Dev" → ad-hoc）。
# 日常实例由同一台 Mac 上的 bundle.sh 打包，所以缺省会选到同一个 Apple Development 身份；
# 切换脚本的 preflight 会再核对一次两者的 TeamIdentifier 与签名身份（TCC 与钥匙串的授权按它们判断）。
#
# 附带的 Amai Agent 从 AMAI_AGENT_SOURCE（它的检出）构建，见 bundle.sh。
#
# --cross-platform 打跨平台 Node（src/node/app）的应用，用 scripts/node/ 里的打包与检查脚本；不写时打 Swift 版。
#
# 用法：
#   scripts/switch/build-official.sh [--cross-platform] [--ref <提交>] [--out <目录>] [--work <目录>] [--keep-worktree]
#     --ref   要打包的提交（缺省 HEAD）
#     --out   输出目录（缺省 <仓库>/dist/switch）
#     --work  放临时检出的目录（缺省 $TMPDIR）
#
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
REF="HEAD"
OUT="${REPO}/dist/switch"
WORK="${TMPDIR:-/tmp}"
KEEP=0
CROSS_PLATFORM=0
while [ $# -gt 0 ]; do
    case "$1" in
        --ref) REF="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        --work) WORK="$2"; shift 2 ;;
        --keep-worktree) KEEP=1; shift ;;
        --cross-platform) CROSS_PLATFORM=1; shift ;;
        -h|--help) sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument $1" >&2; exit 2 ;;
    esac
done

COMMIT="$(git -C "${REPO}" rev-parse --verify "${REF}^{commit}")"
SHORT="$(git -C "${REPO}" rev-parse --short "${COMMIT}")"
WT="${WORK%/}/amai-official-${SHORT}"
if [ -e "${WT}" ]; then
    echo "✗ ${WT} already exists (remove it with: git -C \"${REPO}\" worktree remove --force \"${WT}\")" >&2
    exit 1
fi

cleanup() {
    if [ "${KEEP}" = 0 ] && [ -d "${WT}" ]; then
        git -C "${REPO}" worktree remove --force "${WT}" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

echo "→ clean checkout of ${SHORT} at ${WT}"
git -C "${REPO}" worktree add --detach "${WT}" "${COMMIT}" >/dev/null
[ -z "$(git -C "${WT}" status --porcelain)" ] || { echo "✗ the new checkout is not clean" >&2; exit 1; }

# 仓库布局：src/node/macos（项目结构重构的阶段 4 起）或更早提交的根目录。
PLIST="${WT}/src/node/macos/Resources/Info.plist"
[ -f "${PLIST}" ] || PLIST="${WT}/Resources/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "${PLIST}")"
# 新版的版本号在它自己的工作区里，与仓库里的 Swift 版（退路）可以不同。
[ "${CROSS_PLATFORM}" = 0 ] || VERSION="$(sed -nE 's/^version = "([^"]+)"$/\1/p' "${WT}/src/node/Cargo.toml" | head -1)"
APP_REL=".build/official/Amai.app"
(
    cd "${WT}"
    export AMAI_VARIANT=official AMAI_APP_DIR="${APP_REL}"
    if [ "${CROSS_PLATFORM}" = 1 ]; then
        ./scripts/node/bundle-macos.sh release
        LIKE=()
        [ ! -d /Applications/Amai.app ] || LIKE=(--like /Applications/Amai.app)
        ./scripts/node/verify-bundle-macos.sh "${APP_REL}" ${LIKE[@]+"${LIKE[@]}"}
        exit
    fi
    AMAI_SWIFT_FLAGS="${AMAI_SWIFT_FLAGS:---build-system native}" ./scripts/bundle.sh release
    ./scripts/verify-bundle.sh "${APP_REL}" "${VERSION}"
)
APP="${WT}/${APP_REL}"

# 正式变体：标识符是 com.amai.app、没有变体键。
[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "${APP}/Contents/Info.plist")" = com.amai.app ] \
    || { echo "✗ the package is not the official variant" >&2; exit 1; }
if /usr/libexec/PlistBuddy -c 'Print AmaiInstanceVariant' "${APP}/Contents/Info.plist" >/dev/null 2>&1; then
    echo "✗ the official package carries AmaiInstanceVariant" >&2
    exit 1
fi
# Hub 的程序名：amai-hub（改名之前的提交里是 amai-host）。
HUB_NAME=amai-hub
[ -x "${APP}/Contents/MacOS/${HUB_NAME}" ] || HUB_NAME=amai-host
for helper in "${HUB_NAME}" amai-mcp; do
    [ -x "${APP}/Contents/MacOS/${helper}" ] || { echo "✗ ${helper} is missing from the package" >&2; exit 1; }
done

NAME="Amai-${VERSION}-${SHORT}"
[ "${CROSS_PLATFORM}" = 0 ] || NAME="Amai-node-${VERSION}-${SHORT}"
mkdir -p "${OUT}"
rm -rf "${OUT:?}/${NAME}" "${OUT}/${NAME}.zip"
mkdir -p "${OUT}/${NAME}"
ditto "${APP}" "${OUT}/${NAME}/Amai.app"
ditto -c -k --keepParent "${APP}" "${OUT}/${NAME}.zip"
{
    echo "commit: ${COMMIT}"
    echo "version: ${VERSION}"
    echo "bundle id: com.amai.app"
    codesign -dv "${APP}" 2>&1 | grep -E '^(Authority|TeamIdentifier|Identifier)=' | head -4
    echo "${HUB_NAME}: $("${APP}/Contents/MacOS/${HUB_NAME}" version | head -1)"
    [ ! -x "${APP}/Contents/MacOS/amai-agent" ] || echo "amai-agent: $("${APP}/Contents/MacOS/amai-agent" --version)"
    echo "zip sha256: $(shasum -a 256 "${OUT}/${NAME}.zip" | awk '{print $1}')"
} > "${OUT}/${NAME}/BUILD-INFO.txt"
cat "${OUT}/${NAME}/BUILD-INFO.txt"
echo "✓ ${OUT}/${NAME}/Amai.app"
echo "  install it with: scripts/switch/switch-daily.sh upgrade \"${OUT}/${NAME}/Amai.app\""
