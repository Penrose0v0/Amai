#!/usr/bin/env bash
#
# 把 Rust 的 Node（src/node/app）打成 macOS 的 .app。包标识、可执行文件名、Info.plist 与签名身份都与 scripts/bundle.sh 打出的
# 同一变体相同，所以装在同一个位置时，系统的授权（屏幕录制、辅助功能）、钥匙串条目、偏好与数据都原地接上。
#
# 包里有：
#   Contents/MacOS/Amai        外壳与核心；界面（src/node/ui/dist）编在里面
#   Contents/MacOS/amai-hub    Go Hub（scripts/build-hub.sh），由应用启动与监管
#   Contents/MacOS/amai-mcp    外部 Agent 以 stdio 启动的只读入口，在同一个目录里找 amai-hub
#   Contents/MacOS/amai-agent  Amai Agent（scripts/build-agent.sh，另一个仓库），应用把它装进用户的数据目录。给出 AMAI_AGENT_SOURCE
#                              时才有；没有的包不能在这台 Mac 上安装 Agent，只能连接别处的。发布时必须给出
#   Contents/Resources         图标、Info.plist 里各项说明的三种语言、第三方软件的许可
#
# 变体（AMAI_VARIANT）：
#   dev（缺省）      "Amai Dev"，com.amai.app.dev，写 AmaiInstanceVariant=dev → .build/node-dev/Amai Dev.app
#   official         "Amai"，com.amai.app，不写这个键                        → .build/node-official/Amai.app
#   test-<名字>      "Amai Test <名字>"，自己的标识、数据与凭据，用来验证      → .build/node-test/Amai Test <名字>.app
#
# 用法：
#   scripts/node/bundle-macos.sh [debug|release]            缺省 debug
#   AMAI_VARIANT=official scripts/node/bundle-macos.sh release
#
# 其他环境变量：
#   AMAI_APP_DIR          输出位置。旧应用用着的几个位置（.build/Amai.app、.build/dev、/Applications）一律拒绝。
#   AMAI_AGENT_SOURCE     amai-agent 仓库的检出
#   AMAI_SIGN_IDENTITY    签名身份；不写时依次找 "Apple Development"、"Amai Local Dev"，都没有时 ad-hoc
#   AMAI_CODESIGN_FLAGS   每一次 codesign 的附加参数，例如公证需要的 "--options runtime --timestamp"
#   CARGO_TARGET_DIR、CARGO_BUILD_JOBS  照 cargo 的含义
#
set -euo pipefail

cd "$(dirname "$0")/../.."
REPO="$(pwd)"

CONFIG="${1:-debug}"
case "${CONFIG}" in debug|release) ;; *) echo "usage: bundle-macos.sh [debug|release]" >&2; exit 2 ;; esac
[ "$(uname -s)-$(uname -m)" = "Darwin-arm64" ] || { echo "✗ build on an Apple Silicon Mac" >&2; exit 2; }

VARIANT="${AMAI_VARIANT:-dev}"
case "${VARIANT}" in
    dev) BUNDLE_ID="com.amai.app.dev" DISPLAY_NAME="Amai Dev" DEFAULT_APP_DIR=".build/node-dev/Amai Dev.app" ;;
    official) BUNDLE_ID="com.amai.app" DISPLAY_NAME="Amai" DEFAULT_APP_DIR=".build/node-official/Amai.app" ;;
    *)
        # 与 src/node/core/src/instance.rs 认得的写法相同。
        if ! [[ "${VARIANT}" =~ ^test-[a-z0-9-]{1,24}$ ]]; then
            echo "✗ AMAI_VARIANT must be dev, official or test-<name> (got \"${VARIANT}\")" >&2
            exit 2
        fi
        BUNDLE_ID="com.amai.app.${VARIANT}" DISPLAY_NAME="Amai Test ${VARIANT#test-}"
        DEFAULT_APP_DIR=".build/node-test/${DISPLAY_NAME}.app"
        ;;
esac
APP_DIR="${AMAI_APP_DIR:-${DEFAULT_APP_DIR}}"
APP_DIR="${APP_DIR%/}"
case "${APP_DIR}" in /*) ;; *) APP_DIR="${REPO}/${APP_DIR#./}" ;; esac
case "${APP_DIR}" in
    /Applications/*|*/.build/Amai.app|*/.build/dev/*|*/.build/dist/*)
        echo "✗ refusing to write ${APP_DIR}: another copy of Amai lives there" >&2
        exit 2
        ;;
    *.app) ;;
    *) echo "✗ ${APP_DIR} must end in .app" >&2; exit 2 ;;
esac

VERSION="$(sed -nE 's/^version = "([^"]+)"$/\1/p' src/node/Cargo.toml | head -1)"
echo "→ ${DISPLAY_NAME} ${VERSION} (${VARIANT}, ${BUNDLE_ID}, ${CONFIG})"

echo "→ building the interface"
(
    cd src/node/ui
    [ -d node_modules ] || npm ci --no-audit --no-fund
    npm run --silent build
) </dev/null >/dev/null
[ -f src/node/ui/dist/index.html ] || { echo "✗ the interface was not built" >&2; exit 1; }

echo "→ building the programs"
# 与 Info.plist 的 LSMinimumSystemVersion 相同；不写时程序会声称支持 macOS 11，C 的部分又是按本机的版本编译的。
# 外壳自己的那一份由 tauri.conf.json 的 minimumSystemVersion 决定，两处要一致（verify 会核对）。
export MACOSX_DEPLOYMENT_TARGET=15.0
CARGO_FLAGS=(--locked --manifest-path src/node/Cargo.toml -p amai-node-app -p amai-mcp --bin amai --bin amai-mcp)
if [ "${CONFIG}" = release ]; then
    CARGO_FLAGS+=(--release)
    # 二进制里（panic 的位置）不留下构建机器的用户名与目录。
    export CARGO_PROFILE_RELEASE_TRIM_PATHS=all
fi
cargo build "${CARGO_FLAGS[@]}" </dev/null
BIN_DIR="${CARGO_TARGET_DIR:-src/node/target}/${CONFIG}"
HUB=".build/node-hub/amai-hub"
./scripts/build-hub.sh "${HUB}" "${VERSION}"

HELPERS=(amai-mcp amai-hub)
GO_PROGRAMS=(--go "${HUB}")
AGENT=".build/node-hub/amai-agent"
if [ -n "${AMAI_AGENT_SOURCE:-}" ]; then
    ./scripts/build-agent.sh "${AGENT}"
    HELPERS+=(amai-agent)
    GO_PROGRAMS+=(--go "${AGENT}")
else
    echo "⚠︎ AMAI_AGENT_SOURCE is not set: this build cannot install Amai Agent on this Mac"
fi

# 先在旁边组装、签名好，最后才替换：中途失败时原来的那份还在。
STAGE="$(dirname "${APP_DIR}")/.new/$(basename "${APP_DIR}")"
echo "→ assembling"
rm -rf "$(dirname "${STAGE}")"
mkdir -p "${STAGE}/Contents/MacOS" "${STAGE}/Contents/Resources"
trap 'rm -rf "$(dirname "${STAGE}")"' EXIT
cp "${BIN_DIR}/amai" "${STAGE}/Contents/MacOS/Amai"
cp "${BIN_DIR}/amai-mcp" "${HUB}" "${STAGE}/Contents/MacOS/"
if [ -n "${AMAI_AGENT_SOURCE:-}" ]; then cp "${AGENT}" "${STAGE}/Contents/MacOS/"; fi
cp src/node/app/icons/icon.icns "${STAGE}/Contents/Resources/AppIcon.icns"
cp -R src/node/app/bundle/macos/*.lproj "${STAGE}/Contents/Resources/"
node scripts/node/third-party-licenses.mjs --target aarch64-apple-darwin "${GO_PROGRAMS[@]}" \
    --out "${STAGE}/Contents/Resources/ThirdPartyLicenses.txt" </dev/null

PLIST="${STAGE}/Contents/Info.plist"
cp src/node/app/bundle/macos/Info.plist "${PLIST}"
plist() { /usr/libexec/PlistBuddy -c "$1" "${PLIST}"; }
plist "Set :CFBundleShortVersionString ${VERSION}"
if [ "${VARIANT}" != official ]; then
    plist "Set :CFBundleIdentifier ${BUNDLE_ID}"
    plist "Set :CFBundleName ${DISPLAY_NAME}"
    plist "Set :CFBundleDisplayName ${DISPLAY_NAME}"
    plist "Add :AmaiInstanceVariant string ${VARIANT}"
fi

# 签名身份的次序与 scripts/bundle.sh 相同：带团队标识的签名在每次重新打包之后，系统授权与钥匙串条目仍然认得。
if [ -n "${AMAI_SIGN_IDENTITY:-}" ]; then
    IDENTITY="${AMAI_SIGN_IDENTITY}"
elif IDENTITY="$(security find-identity -p codesigning -v 2>/dev/null | awk -F'"' '/"Apple Development: /{print $2; exit}')" && [ -n "${IDENTITY}" ]; then
    :
elif security find-identity -p codesigning 2>/dev/null | grep -q '"Amai Local Dev"'; then
    IDENTITY="Amai Local Dev"
else
    IDENTITY="-"
    echo "⚠︎ no signing identity: ad-hoc signature, the system will ask for its permissions again after each build" >&2
fi
echo "→ signing (${IDENTITY%%:*})"
read -r -a CODESIGN_FLAGS <<< "${AMAI_CODESIGN_FLAGS:-}"
# 先签里面的程序，最后签整个包。
for item in "${HELPERS[@]/#/${STAGE}/Contents/MacOS/}" "${STAGE}"; do
    codesign --force ${CODESIGN_FLAGS[@]+"${CODESIGN_FLAGS[@]}"} --sign "${IDENTITY}" "${item}"
done

# 从这个位置运行着的那一份要先退出：文件换掉之后，旧进程的签名与磁盘上的不再一致，系统会把它当成没有授权的程序。
# 按可执行文件的路径找（各变体的进程名都是 Amai）。SIGTERM 是正常退出，它会先收尾（最多 30 秒）；第二次立即结束。
running_pids() {
    pgrep -x Amai 2>/dev/null | while read -r pid; do
        [ "$(ps -o comm= -p "${pid}" 2>/dev/null)" = "${APP_DIR}/Contents/MacOS/Amai" ] && echo "${pid}"
    done || true
}
for _ in 1 2; do
    pids="$(running_pids)"
    [ -z "${pids}" ] && break
    echo "→ quitting the copy that runs from there"
    # shellcheck disable=SC2086
    kill -TERM ${pids} 2>/dev/null || true
    for _ in $(seq 1 70); do
        [ -z "$(running_pids)" ] && break
        sleep 0.5
    done
done

rm -rf "${APP_DIR}"
mv "${STAGE}" "${APP_DIR}"
echo "✓ ${APP_DIR}"
echo "  check it with: scripts/node/verify-bundle-macos.sh \"${APP_DIR}\""
