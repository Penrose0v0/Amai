#!/usr/bin/env bash
#
# 把 SwiftPM 可执行文件组装成 .app：
#   - LSUIElement 生效（无 Dock 图标，仅菜单栏）
#   - 稳定的代码签名让 TCC 记住权限授予
#   - 附带 Swift 运行库（包里的程序都不再链接 MLX，不再附带 mlx.metallib）
#   - 附带 Go Hub（amai-hub，scripts/build-hub.sh：正式构建、-trimpath、注入版本号），与 amai-mcp 一样放在 Contents/MacOS：
#     amai-mcp 在同一目录找 amai-hub。内置的本地推理服务（amai-inference）已经移除。
#     由 App 启动与监管（AmaiHubSupervisor）。
#   - 给出 AMAI_AGENT_SOURCE（amai-agent 仓库的检出）时附带 Amai Agent（scripts/build-agent.sh）。不给也能用：
#     那样的包不能在这台 Mac 上安装 Agent，只能连接别处的。发布时必须给出。
#
# 变体（docs/switch-to-host.md「实例隔离」）：
#   AMAI_VARIANT=dev（缺省）     开发变体 "Amai Dev"：包标识符 com.amai.app.dev，Info.plist 里写 AmaiInstanceVariant=dev。
#                                数据根 ~/Library/Application Support/Amai-Dev、记忆目录 ~/.amai-dev/memory、钥匙串前缀
#                                com.amai.app.dev / com.amai.host.dev、日志 subsystem com.amai.app.dev、快捷键缺省 ⌃⌥Space
#                               （都由 AmaiInstance 推导）。缺省输出 .build/dev/Amai Dev.app。
#   AMAI_VARIANT=official        正式变体 "Amai"（com.amai.app），与正式安装同一身份、同一份数据。缺省输出 .build/official/Amai.app。
#                                只用于发布（release.sh）与切换前打正式安装包（scripts/switch/build-official.sh）。
# 不再输出到 .build/Amai.app：那里曾经是日常实例运行的位置，覆盖它会替换正在运行的日常实例。确实要写那里时设 AMAI_ALLOW_LEGACY_APP_DIR=1。
#
# 用法：
#   ./scripts/bundle.sh            # debug，开发变体
#   ./scripts/bundle.sh release    # release，开发变体
#   AMAI_VARIANT=official ./scripts/bundle.sh release
#                                  # 正式变体
#   AMAI_APP_DIR=.build/preview/Amai.app ./scripts/bundle.sh
#                                  # 打到其他位置（开发预览）：不替换、也不退出正在运行的 Amai
#   AMAI_SWIFT_FLAGS="--build-system native" ./scripts/bundle.sh
#                                  # 给 swift build 传额外参数
#   AMAI_CODESIGN_FLAGS="--options runtime --timestamp" ./scripts/bundle.sh release
#                                  # 给每一次 codesign 加参数（公证需要 hardened runtime 与时间戳，见 docs/release.md）
#
set -euo pipefail

cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
# 可执行文件名两个变体相同（Contents/MacOS/Amai）；包名、显示名与标识符按变体。
APP_NAME="Amai"
VARIANT="${AMAI_VARIANT:-dev}"
case "${VARIANT}" in
    dev)
        BUNDLE_ID="com.amai.app.dev"
        DISPLAY_NAME="Amai Dev"
        DEFAULT_APP_DIR=".build/dev/Amai Dev.app"
        ;;
    official)
        BUNDLE_ID="com.amai.app"
        DISPLAY_NAME="Amai"
        DEFAULT_APP_DIR=".build/official/Amai.app"
        ;;
    *)
        echo "✗ AMAI_VARIANT must be dev or official (got \"${VARIANT}\")" >&2
        exit 2
        ;;
esac
APP_DIR="${AMAI_APP_DIR:-${DEFAULT_APP_DIR}}"
# 不覆盖旧的缺省位置 .build/Amai.app（日常实例曾经从那里运行；切换后保留作回滚）。
case "${APP_DIR%/}" in
    .build/Amai.app|./.build/Amai.app|"$(pwd)/.build/Amai.app")
        if [ "${AMAI_ALLOW_LEGACY_APP_DIR:-0}" != 1 ]; then
            echo "✗ refusing to write ${APP_DIR}: the daily instance may run from there (set AMAI_ALLOW_LEGACY_APP_DIR=1 to override)" >&2
            exit 2
        fi
        ;;
esac
echo "→ variant ${VARIANT} (${BUNDLE_ID}, \"${DISPLAY_NAME}\")"

# 额外的 swift build 参数，例如 AMAI_SWIFT_FLAGS="--build-system native" ./scripts/bundle.sh
read -r -a SWIFT_FLAGS <<< "${AMAI_SWIFT_FLAGS:-}"
# Swift 包在 src/node/macos；构建产物仍在仓库根目录的 .build（.build/dev、.build/Amai.app 等位置不变）。
NODE="src/node/macos"
SWIFT_FLAGS=(--package-path "${NODE}" --scratch-path .build ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"})

echo "→ swift build -c ${CONFIG} ${SWIFT_FLAGS[*]:-}"
swift build -c "${CONFIG}" ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"}

BIN_DIR="$(swift build -c "${CONFIG}" ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} --show-bin-path)"
EXEC_PATH="${BIN_DIR}/${APP_NAME}"

if [ ! -f "${EXEC_PATH}" ]; then
    echo "✗ Could not find built executable at ${EXEC_PATH}" >&2
    exit 1
fi

# Go Hub：先构建到暂存位置（下面会整个重建 App 目录），版本号与 App 相同。
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "${NODE}/Resources/Info.plist")"
HUB_STAGE=".build/hub-stage/${CONFIG}/amai-hub"
./scripts/build-hub.sh "${HUB_STAGE}" "${VERSION}"
HELPERS=(amai-mcp amai-hub)
AGENT_STAGE=".build/hub-stage/${CONFIG}/amai-agent"
if [ -n "${AMAI_AGENT_SOURCE:-}" ]; then
    ./scripts/build-agent.sh "${AGENT_STAGE}"
    HELPERS+=(amai-agent)
else
    echo "⚠︎ AMAI_AGENT_SOURCE is not set: this build cannot install Amai Agent on this Mac"
fi

# 先退出从这个位置运行的实例：替换 bundle 后旧进程的磁盘代码与签名不再一致，
# 它下一次截图时系统会按"未授权程序"弹出屏幕录制授权框。
# 只找可执行文件路径就是这个包里的进程（两个变体的进程名都是 Amai，按进程名会误伤另一个实例），按进程号退出。
APP_EXEC_ABS="$(mkdir -p "$(dirname "${APP_DIR}")" && cd "$(dirname "${APP_DIR}")" && pwd)/$(basename "${APP_DIR}")/Contents/MacOS/${APP_NAME}"
running_pids() {
    pgrep -x "${APP_NAME}" 2>/dev/null | while read -r pid; do
        [ "$(ps -o comm= -p "${pid}" 2>/dev/null)" = "${APP_EXEC_ABS}" ] && echo "${pid}"
    done
}
if [ "${APP_DIR}" = "${DEFAULT_APP_DIR}" ] && [ -n "$(running_pids)" ]; then
    echo "→ quitting ${DISPLAY_NAME} running from ${APP_DIR}"
    osascript -e "quit app id \"${BUNDLE_ID}\"" >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        [ -z "$(running_pids)" ] && break
        sleep 0.5
    done
    for pid in $(running_pids); do kill "${pid}" 2>/dev/null || true; done
fi

echo "→ assembling ${APP_DIR}"
rm -rf "${APP_DIR}"
mkdir -p "$(dirname "${APP_DIR}")"
mkdir -p "${APP_DIR}/Contents/MacOS"
mkdir -p "${APP_DIR}/Contents/Resources"

cp "${EXEC_PATH}" "${APP_DIR}/Contents/MacOS/${APP_NAME}"
# 只读 MCP Server（ADR-0008）：外部 Agent 以 stdio 启动它，路径固定在 App 内。
cp "${BIN_DIR}/amai-mcp" "${APP_DIR}/Contents/MacOS/amai-mcp"
# 一体形态（docs/host-client-architecture.md §5.10、§8.8）：Hub 由 App 以子进程启动。
cp "${HUB_STAGE}" "${APP_DIR}/Contents/MacOS/amai-hub"
if [ -n "${AMAI_AGENT_SOURCE:-}" ]; then cp "${AGENT_STAGE}" "${APP_DIR}/Contents/MacOS/amai-agent"; fi
cp "${NODE}/Resources/Info.plist" "${APP_DIR}/Contents/Info.plist"
# 变体的身份（AmaiInstance 从 AmaiInstanceVariant 推导全部路径与名字）。正式变体不写这个键，Info.plist 与仓库里的相同。
if [ "${VARIANT}" != official ]; then
    PLIST="${APP_DIR}/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier ${BUNDLE_ID}" "${PLIST}"
    /usr/libexec/PlistBuddy -c "Set :CFBundleName ${DISPLAY_NAME}" "${PLIST}"
    /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName ${DISPLAY_NAME}" "${PLIST}"
    /usr/libexec/PlistBuddy -c "Add :AmaiInstanceVariant string ${VARIANT}" "${PLIST}"
fi

if [ -f "${NODE}/Resources/AppIcon.icns" ]; then
    cp "${NODE}/Resources/AppIcon.icns" "${APP_DIR}/Contents/Resources/AppIcon.icns"
fi
# 菜单栏模板图标（记录中 / 已暂停 / 已停止），由 NSImage(named:) 从主 bundle 读取。
cp "${NODE}"/Resources/MenuBar/*.png "${APP_DIR}/Contents/Resources/"

# 界面文字：把 String Catalog 编译成各语言的 .lproj，放在 App 主 bundle 中（SwiftUI 默认从主 bundle 查找）。
# Info.plist 中的权限说明另有 InfoPlist.strings。
xcrun xcstringstool compile "${NODE}/Resources/Localizable.xcstrings" --output-directory "${APP_DIR}/Contents/Resources" >/dev/null
for lproj in "${NODE}"/Resources/InfoPlist/*.lproj; do
    mkdir -p "${APP_DIR}/Contents/Resources/$(basename "${lproj}")"
    cp "${lproj}/InfoPlist.strings" "${APP_DIR}/Contents/Resources/$(basename "${lproj}")/"
done

# SwiftPM 为声明了 resources 的 target 生成 *.bundle，必须放在 Contents/Resources
# 下（放在 bundle 根目录会破坏签名）。没有 Info.plist 的 bundle 在 macOS 26 上
# 会被 Bundle(url:) 拒绝，补一个最小 Info.plist。
for bundle in "${BIN_DIR}"/*.bundle; do
    [ -e "${bundle}" ] || continue
    name="$(basename "${bundle}")"
    echo "→ copying resource bundle ${name}"
    cp -R "${bundle}" "${APP_DIR}/Contents/Resources/"
    dest="${APP_DIR}/Contents/Resources/${name}"
    # 新版 SwiftPM 产出的是带 Contents/ 的标准结构：那时 Info.plist 在 Contents/ 里，根目录再放一份会破坏签名（unsealed contents）。
    if [ ! -e "${dest}/Contents/Info.plist" ] && ! /usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "${dest}/Info.plist" >/dev/null 2>&1; then
        base="${name%.bundle}"
        cat > "${dest}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>com.amai.resources.${base}</string>
    <key>CFBundleName</key><string>${base}</string>
    <key>CFBundlePackageType</key><string>BNDL</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
</dict>
</plist>
EOF
        echo "  + injected Info.plist into ${name}"
    fi
done

# 嵌入 Swift 运行库的 back-deployment 副本（Span 兼容库等只在 macOS 26+ 的
# /usr/lib/swift 中存在），并去掉指向 Xcode 工具链的 rpath。
mkdir -p "${APP_DIR}/Contents/Frameworks"
xcrun swift-stdlib-tool --copy \
    --scan-executable "${APP_DIR}/Contents/MacOS/${APP_NAME}" \
    --scan-executable "${APP_DIR}/Contents/MacOS/amai-mcp" \
    --platform macosx \
    --destination "${APP_DIR}/Contents/Frameworks"

# amai-hub 与 amai-agent 是纯 Go 的静态可执行文件，没有 Swift 运行库与 rpath，不在这里处理。
for exe in "${APP_NAME}" amai-mcp; do
    install_name_tool -add_rpath "@executable_path/../Frameworks" \
        "${APP_DIR}/Contents/MacOS/${exe}" 2>/dev/null || true
    otool -l "${APP_DIR}/Contents/MacOS/${exe}" \
        | awk '/LC_RPATH/{getline;getline; if ($2 ~ /Xcode|xctoolchain/) print $2}' \
        | while read -r rp; do
            echo "→ removing dev rpath ${rp} from ${exe}"
            install_name_tool -delete_rpath "${rp}" "${APP_DIR}/Contents/MacOS/${exe}" 2>/dev/null || true
        done
done

# 签名身份，按优先级：
#   1. 环境变量 AMAI_SIGN_IDENTITY；
#   2. 本机任意一张有效的 "Apple Development" 证书（Xcode 登录 Apple ID 即可获得，免费账号也可）；
#   3. 自签名 "Amai Local Dev"（scripts/setup-dev-cert.sh）；
#   4. ad-hoc。
# 为什么优先 Apple Development：钥匙串条目的分区列表（partition_id）对没有团队 ID 的签名只能记录
# cdhash，而 cdhash 每次重新打包都会变，导致每次构建后都弹出钥匙串授权框，"始终允许"也只对当次构建有效。
# 带团队 ID 的签名记录为 teamid:<ID>，跨构建稳定。
DEV_CERT_NAME="Amai Local Dev"
if [ -n "${AMAI_SIGN_IDENTITY:-}" ]; then
    SIGN_ARG="${AMAI_SIGN_IDENTITY}"
    echo "→ codesign with AMAI_SIGN_IDENTITY (inside-out)"
elif APPLE_DEV=$(security find-identity -p codesigning -v 2>/dev/null | awk -F'"' '/"Apple Development: /{print $2; exit}') && [ -n "${APPLE_DEV}" ]; then
    SIGN_ARG="${APPLE_DEV}"
    echo "→ codesign with Apple Development identity (inside-out; stable keychain & TCC identity)"
elif security find-identity -p codesigning 2>/dev/null | grep -q "\"${DEV_CERT_NAME}\""; then
    SIGN_ARG="${DEV_CERT_NAME}"
    echo "→ codesign with '${DEV_CERT_NAME}' (inside-out; keychain will re-prompt after each rebuild)"
else
    SIGN_ARG="-"
    echo "→ ad-hoc codesign (inside-out; run ./scripts/setup-dev-cert.sh or sign in to Xcode for a stable identity)"
fi
# 额外的 codesign 参数（公证用：--options runtime --timestamp）。
read -r -a CODESIGN_FLAGS <<< "${AMAI_CODESIGN_FLAGS:-}"
sign() { codesign --force ${CODESIGN_FLAGS[@]+"${CODESIGN_FLAGS[@]}"} --sign "${SIGN_ARG}" "$@"; }
# inside-out 签名：先签最深层的嵌套对象，最后签 app。不用 --deep（已弃用且会漏签嵌套 bundle）。
while IFS= read -r item; do
    sign "${item}"
done < <(find "${APP_DIR}" -depth \
    \( -name "*.bundle" -o -name "*.dylib" -o -name "*.framework" \))
# Contents/MacOS 里的每个辅助可执行文件单独签名（包括 Go 的：它们不是 Mach-O bundle 的一部分，--deep 也不会补签）。
for helper in "${HELPERS[@]}"; do
    sign "${APP_DIR}/Contents/MacOS/${helper}"
done
sign "${APP_DIR}"

echo "✓ Built ${APP_DIR}"
echo
echo "Run with:  open \"${APP_DIR}\""
