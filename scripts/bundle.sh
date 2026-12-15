#!/usr/bin/env bash
#
# 把 SwiftPM 可执行文件组装成 .app：
#   - LSUIElement 生效（无 Dock 图标，仅菜单栏）
#   - 稳定的代码签名让 TCC 记住权限授予
#   - 附带 MLX metallib 与 Swift 运行库
#   - 附带 Go Host（amai-host，scripts/build-host.sh：正式构建、-trimpath、注入版本号）与本地推理服务（amai-inference）。
#     两者与 amai-mcp 一样放在 Contents/MacOS：amai-inference 在可执行文件旁边找 mlx.metallib，amai-mcp 在同一目录找 amai-host。
#     开关 hostReadPath 打开时由 App 启动与监管（AmaiHostSupervisor）。
#
# 用法：
#   ./scripts/bundle.sh            # debug
#   ./scripts/bundle.sh release    # release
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
APP_NAME="Amai"
DEFAULT_APP_DIR=".build/${APP_NAME}.app"
APP_DIR="${AMAI_APP_DIR:-${DEFAULT_APP_DIR}}"

# 额外的 swift build 参数。没有安装 Metal 工具链时，Swift 6.4 默认的构建系统会在 mlx 的 .metal 文件上失败，
# 这时用：AMAI_SWIFT_FLAGS="--build-system native" ./scripts/bundle.sh
read -r -a SWIFT_FLAGS <<< "${AMAI_SWIFT_FLAGS:-}"

echo "→ swift build -c ${CONFIG} ${SWIFT_FLAGS[*]:-}"
swift build -c "${CONFIG}" ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"}

BIN_DIR="$(swift build -c "${CONFIG}" ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} --show-bin-path)"
EXEC_PATH="${BIN_DIR}/${APP_NAME}"

if [ ! -f "${EXEC_PATH}" ]; then
    echo "✗ Could not find built executable at ${EXEC_PATH}" >&2
    exit 1
fi

# Go Host：先构建到暂存位置（下面会整个重建 App 目录），版本号与 App 相同。
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Resources/Info.plist)"
HOST_STAGE=".build/host-stage/${CONFIG}/amai-host"
./scripts/build-host.sh "${HOST_STAGE}" "${VERSION}"

# 先退出正在运行的 Amai：替换 bundle 后旧进程的磁盘代码与签名不再一致，
# 它下一次截图时系统会按"未授权程序"弹出屏幕录制授权框。
if [ "${APP_DIR}" = "${DEFAULT_APP_DIR}" ] && pgrep -x "${APP_NAME}" >/dev/null; then
    echo "→ quitting running ${APP_NAME}"
    osascript -e "quit app \"${APP_NAME}\"" >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        pgrep -x "${APP_NAME}" >/dev/null || break
        sleep 0.5
    done
    pkill -x "${APP_NAME}" 2>/dev/null || true
fi

echo "→ assembling ${APP_DIR}"
rm -rf "${APP_DIR}"
mkdir -p "$(dirname "${APP_DIR}")"
mkdir -p "${APP_DIR}/Contents/MacOS"
mkdir -p "${APP_DIR}/Contents/Resources"

cp "${EXEC_PATH}" "${APP_DIR}/Contents/MacOS/${APP_NAME}"
# 只读 MCP Server（ADR-0008）：外部 Agent 以 stdio 启动它，路径固定在 App 内。
cp "${BIN_DIR}/amai-mcp" "${APP_DIR}/Contents/MacOS/amai-mcp"
# 记忆生成以 Claude Code 为引擎时的内部 MCP 转接进程（只在一次运行期间由 claude -p 启动，不出现在任何用户可见的 MCP 配置里）。
cp "${BIN_DIR}/amai-agent-relay" "${APP_DIR}/Contents/MacOS/amai-agent-relay"
# 一体形态（docs/host-client-architecture.md §5.10、§8.8）：Host 与本地推理服务，由 App 以子进程启动。
cp "${HOST_STAGE}" "${APP_DIR}/Contents/MacOS/amai-host"
cp "${BIN_DIR}/amai-inference" "${APP_DIR}/Contents/MacOS/amai-inference"
cp Resources/Info.plist "${APP_DIR}/Contents/Info.plist"

if [ -f Resources/AppIcon.icns ]; then
    cp Resources/AppIcon.icns "${APP_DIR}/Contents/Resources/AppIcon.icns"
fi
# 菜单栏模板图标（记录中 / 已暂停 / 已停止），由 NSImage(named:) 从主 bundle 读取。
cp Resources/MenuBar/*.png "${APP_DIR}/Contents/Resources/"

# 界面文字：把 String Catalog 编译成各语言的 .lproj，放在 App 主 bundle 中（SwiftUI 默认从主 bundle 查找）。
# Info.plist 中的权限说明另有 InfoPlist.strings。
xcrun xcstringstool compile Resources/Localizable.xcstrings --output-directory "${APP_DIR}/Contents/Resources" >/dev/null
for lproj in Resources/InfoPlist/*.lproj; do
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

# MLX Metal kernel：SwiftPM 不编译 .metal，这里单独编译。输出放在二进制旁边，
# 因为 MLX 首先在那里查找（mlx/backend/metal/device.cpp:load_default_library）。
./scripts/build-mlx-metallib.sh "${APP_DIR}/Contents/MacOS/mlx.metallib"

# 嵌入 Swift 运行库的 back-deployment 副本（Span 兼容库等只在 macOS 26+ 的
# /usr/lib/swift 中存在），并去掉指向 Xcode 工具链的 rpath。
mkdir -p "${APP_DIR}/Contents/Frameworks"
xcrun swift-stdlib-tool --copy \
    --scan-executable "${APP_DIR}/Contents/MacOS/${APP_NAME}" \
    --scan-executable "${APP_DIR}/Contents/MacOS/amai-mcp" \
    --scan-executable "${APP_DIR}/Contents/MacOS/amai-agent-relay" \
    --scan-executable "${APP_DIR}/Contents/MacOS/amai-inference" \
    --platform macosx \
    --destination "${APP_DIR}/Contents/Frameworks"

# amai-host 是纯 Go 的静态可执行文件，没有 Swift 运行库与 rpath，不在这里处理。
for exe in "${APP_NAME}" amai-mcp amai-agent-relay amai-inference; do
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
    \( -name "*.bundle" -o -name "*.dylib" -o -name "*.framework" -o -name "*.metallib" \))
# Contents/MacOS 里的每个辅助可执行文件单独签名（包括 Go 的 amai-host：它不是 Mach-O bundle 的一部分，--deep 也不会补签）。
for helper in amai-mcp amai-agent-relay amai-inference amai-host; do
    sign "${APP_DIR}/Contents/MacOS/${helper}"
done
sign "${APP_DIR}"

echo "✓ Built ${APP_DIR}"
echo
echo "Run with:  open ${APP_DIR}"
