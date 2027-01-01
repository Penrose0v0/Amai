#!/usr/bin/env bash
#
# 构建可分发的 Amai.app，打包成 zip，生成 Homebrew cask，并打印发布命令（参考 Eira 的 release.sh）。
#
# 不会发布或推送任何东西：只在本地产出 dist/ 下的文件，并打印接下来要执行的命令。
#
#   - 版本号以 src/node/macos/Resources/Info.plist 的 CFBundleShortVersionString 为准；升级版本用 ./scripts/set-version.sh；
#   - App 组装在 .build/ 里：不退出、不替换正在运行的 Amai，不读写任何用户数据；
#   - zip 发布到 Amai 仓库自己的 GitHub Releases（仓库公开，brew 可直接下载）；
#     cask 放在公开的 Penrose0v0/homebrew-tap（与 Eira 共用）。
#
# 用法：
#   ./scripts/release.sh                    # Swift 版。要求工作区干净
#   ./scripts/release.sh --cross-platform   # 跨平台 Node（src/node/app）的 macOS 应用。Windows 的安装包在 Windows 上打，命令在最后打印
#   ./scripts/release.sh … --allow-dirty    # 本地试打包
# 两种都要用 AMAI_AGENT_SOURCE 给出要附带的 Amai Agent 的检出（例如 AMAI_AGENT_SOURCE=../amai-agent），也要求干净。
#
set -euo pipefail

cd "$(dirname "$0")/.."

APP_NAME="Amai"
RELEASE_REPO="Penrose0v0/Amai"
TAP_REPO="Penrose0v0/homebrew-tap"
DIST="dist"

ALLOW_DIRTY=0
CROSS_PLATFORM=0
for argument in "$@"; do
    case "${argument}" in
        --allow-dirty) ALLOW_DIRTY=1 ;;
        --cross-platform) CROSS_PLATFORM=1 ;;
        *) echo "usage: release.sh [--cross-platform] [--allow-dirty]" >&2; exit 2 ;;
    esac
done

VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' src/node/macos/Resources/Info.plist)"
if ! [[ "${VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "✗ CFBundleShortVersionString \"${VERSION}\" is not X.Y.Z" >&2
    exit 1
fi
NODE_VERSION="$(sed -nE 's/^version = "([^"]+)"$/\1/p' src/node/Cargo.toml | head -1)"
if [ "${CROSS_PLATFORM}" = 1 ] && [ "${NODE_VERSION}" != "${VERSION}" ]; then
    echo "✗ src/node/Cargo.toml says ${NODE_VERSION}, Info.plist says ${VERSION}: set both with ./scripts/set-version.sh" >&2
    exit 1
fi
TAG="v${VERSION}"
ZIP="${DIST}/${APP_NAME}-${VERSION}.zip"

if [ -n "$(git status --porcelain)" ]; then
    if [ "${ALLOW_DIRTY}" = 1 ]; then
        echo "⚠︎ working tree has uncommitted changes (--allow-dirty): do not publish this build"
    else
        echo "✗ working tree has uncommitted changes; commit first, or pass --allow-dirty for a local test build" >&2
        exit 1
    fi
fi
if [ -n "$(git -C "${AMAI_AGENT_SOURCE:?AMAI_AGENT_SOURCE must point to the checkout of amai-agent to ship}" status --porcelain)" ] && [ "${ALLOW_DIRTY}" = 0 ]; then
    echo "✗ ${AMAI_AGENT_SOURCE} has uncommitted changes" >&2
    exit 1
fi
if git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null; then
    echo "⚠︎ tag ${TAG} already exists locally; bump the version with ./scripts/set-version.sh before publishing"
fi

# 正式变体（com.amai.app）：两个打包脚本的缺省都是开发变体。
if [ "${CROSS_PLATFORM}" = 1 ]; then
    APP_DIR=".build/node-official/${APP_NAME}.app"
    echo "→ release build + bundle ${APP_DIR}"
    AMAI_VARIANT=official ./scripts/node/bundle-macos.sh release
    ./scripts/node/verify-bundle-macos.sh "${APP_DIR}"
else
    APP_DIR=".build/dist/${APP_NAME}.app"
    echo "→ release build + bundle ${APP_DIR}"
    AMAI_VARIANT=official AMAI_APP_DIR="${APP_DIR}" ./scripts/bundle.sh release
    ./scripts/verify-bundle.sh "${APP_DIR}" "${VERSION}"
fi

echo "→ zipping → ${ZIP}"
mkdir -p "${DIST}"
rm -f "${ZIP}"
# ditto 保留代码签名与扩展属性；普通 zip 会破坏签名。
ditto -c -k --keepParent "${APP_DIR}" "${ZIP}"

SHA="$(shasum -a 256 "${ZIP}" | awk '{print $1}')"
SIZE="$(du -h "${ZIP}" | awk '{print $1}')"

CASK="${DIST}/amai.rb"
sed -e "s/__VERSION__/${VERSION}/" -e "s/__SHA256__/${SHA}/" scripts/packaging/homebrew/amai.rb.template > "${CASK}"

NOTES="${DIST}/RELEASE_NOTES-${VERSION}.md"
WRITTEN_NOTES="docs/releases/${TAG}.md"
if [ -f "${WRITTEN_NOTES}" ]; then
    # 手写的发布说明（大版本：提交记录太长，也不是给用户看的）。
    cp "${WRITTEN_NOTES}" "${NOTES}"
else
PREVIOUS_TAG="$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)"
{
    echo "## Amai ${TAG}"
    echo
    if [ -n "${PREVIOUS_TAG}" ] && [ "${PREVIOUS_TAG}" != "${TAG}" ]; then
        git log --pretty='- %s' "${PREVIOUS_TAG}..HEAD"
    else
        echo "First release."
    fi
    echo
    echo "### Install"
    echo
    echo '```bash'
    echo "brew install --cask ${TAP_REPO%/*}/tap/amai"
    echo '```'
    echo
    echo "Requires an Apple Silicon Mac with macOS 15 or newer. The app is signed but not notarized; the Homebrew cask removes the quarantine flag after install. If you download the zip manually, run \`xattr -dr com.apple.quarantine /Applications/Amai.app\` before the first launch."
} > "${NOTES}"
fi

# Windows 的安装包与它的升级说明要放进同一个 Release：已经装好的应用从最新的 Release 里找 latest.json，少了它就看不到新版本。
FILES="\"${ZIP}\""
WINDOWS=""
if [ "${CROSS_PLATFORM}" = 1 ]; then
    SETUP="${APP_NAME}_${VERSION}_x64-setup.exe"
    FILES="${FILES} \"${DIST}/${SETUP}\" ${DIST}/latest.json"
    WINDOWS="
     On Windows, from the tagged commit (the variables for signing are explained in the script):
       \$env:AMAI_VARIANT = \"official\"; node scripts\\node\\bundle-windows.mjs release
     Copy ${SETUP} and latest.json from .build\\node-official to ${DIST}/ here.
"
fi

cat <<EOF

────────────────────────────────────────────────────────────
✓ ${ZIP}  (${SIZE})
  sha256 ${SHA}
✓ ${CASK}
✓ ${NOTES}

Nothing has been published. To release ${TAG}:

  1. Tag and push the source:
       git tag ${TAG} && git push origin ${TAG}
${WINDOWS}
  2. Create the GitHub release:
       gh release create ${TAG} ${FILES} --repo ${RELEASE_REPO} \\
         --title "Amai ${TAG}" --notes-file "${NOTES}"

  3. Copy ${CASK} to ${TAP_REPO} as Casks/amai.rb, commit and push.

Users then install with:
  brew install --cask ${TAP_REPO%/*}/tap/amai
────────────────────────────────────────────────────────────
EOF
