#!/usr/bin/env bash
#
# 检查组装好的 Amai.app 是否完整、可分发（由 release.sh 调用，也可单独运行）：
#   - 可执行文件（Amai、amai-mcp、amai-agent-relay）、MLX metallib、界面翻译、SwiftPM 资源 bundle、Swift 运行库都在；
#   - 架构为 arm64，链接的动态库与 rpath 不指向本机开发路径；
#   - 代码签名完整有效；
#   - amai-mcp 能完成 MCP 握手并列出五个工具，版本号与 App 一致（使用临时的关闭状态配置，不读取任何记忆）；
#   - amai-agent-relay 缺参数时报用法、连不上套接字时以失败退出（不连接任何真实的运行）。
#   - amai-host 是正式构建（没有测试控制服务与故障注入）、版本号与 App 一致；在临时数据目录里启动，`Hello` 握手的协议版本
#     与这个 App 兼容（Host 与 Client 能握手，docs §7.10），然后正常停止；
#   - amai-inference 能启动到参数解析（--help），mlx.metallib 在它旁边（不加载模型、不做推理）。
#
# 用法：
#   ./scripts/verify-bundle.sh <Amai.app> [期望的版本号]
#
set -euo pipefail

APP="${1:?usage: verify-bundle.sh <Amai.app> [version]}"
EXPECTED_VERSION="${2:-}"
MACOS="${APP}/Contents/MacOS"
RES="${APP}/Contents/Resources"
failures=0

ok()   { echo "  ✓ $*"; }
fail() { echo "  ✗ $*"; failures=$((failures + 1)); }

echo "→ verifying ${APP}"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "${APP}/Contents/Info.plist")"
if [ -n "${EXPECTED_VERSION}" ] && [ "${VERSION}" != "${EXPECTED_VERSION}" ]; then
    fail "version ${VERSION}, expected ${EXPECTED_VERSION}"
else
    ok "version ${VERSION}"
fi

for exe in Amai amai-mcp amai-agent-relay amai-inference amai-host; do
    if [ -x "${MACOS}/${exe}" ]; then
        archs="$(lipo -archs "${MACOS}/${exe}")"
        [ "${archs}" = "arm64" ] && ok "${exe} (${archs})" || fail "${exe} architectures: ${archs}"
    else
        fail "missing executable ${exe}"
    fi
done

# MLX 在可执行文件旁边查找 metallib（见 bundle.sh）。
if [ -s "${MACOS}/mlx.metallib" ]; then
    ok "mlx.metallib ($(du -h "${MACOS}/mlx.metallib" | awk '{print $1}'))"
else
    fail "missing mlx.metallib"
fi

for lang in zh-Hans en ja; do
    if [ -d "${RES}/${lang}.lproj" ] && [ -f "${RES}/${lang}.lproj/InfoPlist.strings" ]; then
        ok "${lang}.lproj"
    else
        fail "missing ${lang}.lproj"
    fi
done
for lang in en ja; do
    [ -f "${RES}/${lang}.lproj/Localizable.strings" ] && ok "${lang} Localizable.strings" || fail "missing ${lang}.lproj/Localizable.strings"
done

bundles=0
for bundle in "${RES}"/*.bundle; do
    [ -e "${bundle}" ] || continue
    bundles=$((bundles + 1))
    /usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "${bundle}/Info.plist" >/dev/null 2>&1 \
        || fail "$(basename "${bundle}") has no Info.plist"
done
ok "${bundles} resource bundle(s)"

# 动态库：只允许系统路径、@rpath（指向 Contents/Frameworks）与可执行文件相对路径。
for exe in Amai amai-mcp amai-agent-relay amai-inference amai-host; do
    bad="$(otool -L "${MACOS}/${exe}" | tail -n +2 | awk '{print $1}' \
        | grep -vE '^(/usr/lib/|/System/Library/|@rpath/|@executable_path/)' || true)"
    [ -z "${bad}" ] && ok "${exe} links only system and bundled libraries" || fail "${exe} links outside the bundle: ${bad}"
    rpaths="$(otool -l "${MACOS}/${exe}" | awk '/LC_RPATH/{getline;getline;print $2}')"
    if echo "${rpaths}" | grep -qE 'Xcode|xctoolchain|/Users/'; then
        fail "${exe} has development rpaths: $(echo "${rpaths}" | tr '\n' ' ')"
    else
        ok "${exe} rpaths: $(echo "${rpaths}" | tr '\n' ' ')"
    fi
done
for lib in $(otool -L "${MACOS}/Amai" "${MACOS}/amai-mcp" "${MACOS}/amai-agent-relay" "${MACOS}/amai-inference" | awk '/@rpath\//{print $1}' | sort -u); do
    name="${lib#@rpath/}"
    if [ -e "${APP}/Contents/Frameworks/${name}" ] || [ -e "/usr/lib/swift/${name}" ]; then
        :
    else
        fail "${lib} is neither in Contents/Frameworks nor in /usr/lib/swift"
    fi
done
ok "@rpath libraries resolve"

if codesign --verify --strict --deep "${APP}" 2>/dev/null; then
    ok "code signature: $(codesign -dvv "${APP}" 2>&1 | awk -F= '/^Authority=/{print $2; exit}' | sed -E 's/: .*/: …/')"
else
    fail "code signature invalid"
fi
codesign --verify --strict "${MACOS}/amai-mcp" 2>/dev/null && ok "amai-mcp signed" || fail "amai-mcp signature invalid"
codesign --verify --strict "${MACOS}/amai-agent-relay" 2>/dev/null && ok "amai-agent-relay signed" || fail "amai-agent-relay signature invalid"
codesign --verify --strict "${MACOS}/amai-inference" 2>/dev/null && ok "amai-inference signed" || fail "amai-inference signature invalid"
codesign --verify --strict "${MACOS}/amai-host" 2>/dev/null && ok "amai-host signed" || fail "amai-host signature invalid"

# amai-host：正式构建、版本与 App 一致。
host_version="$("${MACOS}/amai-host" version 2>/dev/null || true)"
if echo "${host_version}" | grep -q "test build"; then
    fail "amai-host is a test build: ${host_version}"
elif [ "$(echo "${host_version}" | head -1)" = "amai-host ${VERSION}" ]; then
    ok "amai-host ${VERSION} (production build)"
else
    fail "amai-host reports \"$(echo "${host_version}" | head -1)\", expected amai-host ${VERSION}"
fi
host_tags="$(go version -m "${MACOS}/amai-host" 2>/dev/null | awk '$1 == "build" && $2 ~ /^-tags=/ {print $2}' || true)"
if echo "${host_tags}" | grep -qE 'amai_testcontrol|amai_faultinject' \
    || grep -aq -e 'TestControlService' -e 'internal/testcontrol' -e 'AMAI_ADOPT_KILL_AT' "${MACOS}/amai-host"; then
    fail "amai-host contains test-only code"
else
    ok "amai-host has no test control service or fault injection"
fi

# amai-inference：只到参数解析，不加载模型。metallib 在它旁边（它启动时检查，见 AmaiInferenceServer/main.swift）。
if "${MACOS}/amai-inference" --help 2>/dev/null | grep -q "usage: amai-inference"; then
    ok "amai-inference starts (usage)"
else
    fail "amai-inference does not start"
fi

# amai-agent-relay 冒烟测试：缺参数退出码 2；套接字不存在时退出码 1（不会挂住，也不碰任何真实的运行）。
relay_status=0
"${MACOS}/amai-agent-relay" >/dev/null 2>&1 </dev/null || relay_status=$?
missing_status=0
"${MACOS}/amai-agent-relay" "/nonexistent/amai-verify.sock" token >/dev/null 2>&1 </dev/null || missing_status=$?
if [ "${relay_status}" = 2 ] && [ "${missing_status}" = 1 ]; then
    ok "amai-agent-relay usage and connection failure exit codes"
else
    fail "amai-agent-relay exit codes ${relay_status} / ${missing_status}, expected 2 / 1"
fi

# amai-mcp 冒烟测试：临时配置为关闭状态，记忆目录为空的临时目录，主数据库目录也指到临时目录里
#（不指定的话它会去看本机正式安装的主数据库有没有真相标记：既碰了真实数据，工具列表也会随本机状态变化）。
TMP="$(mktemp -d -t amai-verify)"
trap 'rm -rf "${TMP}"' EXIT
mkdir -p "${TMP}/memory"
printf '{"memory":{"root":"%s"},"mcp":{"enabled":false}}' "${TMP}/memory" > "${TMP}/config.json"
# 逐条请求并等待响应：刚复制到新位置的可执行文件第一次运行时，系统扫描可能让启动慢几秒。
if python3 - "${MACOS}/amai-mcp" "${TMP}/config.json" "${VERSION}" "${TMP}/store" <<'EOF'
import json, selectors, subprocess, sys, time
exe, config, version, store = sys.argv[1:5]
# 这里测的是带 --store 的进程内路径。显式关掉 hostReadPath：否则本机偏好里已打开的开关（例如日常实例切换到
# Host 之后的 com.amai.app）会让包里的 amai-mcp 改走 Host 转发，检查结果取决于这台机器的状态。
import os
env = dict(os.environ, AMAI_HOST_READ_PATH="0")
proc = subprocess.Popen([exe, "--config", config, "--store", store], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                        stderr=subprocess.DEVNULL, text=True, bufsize=1, env=env)
sel = selectors.DefaultSelector()
sel.register(proc.stdout, selectors.EVENT_READ)

def send(message):
    proc.stdin.write(json.dumps(message) + "\n")
    proc.stdin.flush()

def wait(request_id, timeout=30):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if sel.select(timeout=deadline - time.monotonic()):
            line = proc.stdout.readline()
            if not line:
                break
            message = json.loads(line)
            if message.get("id") == request_id:
                return message["result"]
    raise SystemExit(f"no response to request {request_id}")

try:
    send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
        "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "verify", "version": "1"}}})
    info = wait(1)["serverInfo"]
    send({"jsonrpc": "2.0", "method": "notifications/initialized"})
    send({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
    tools = [t["name"] for t in wait(2)["tools"]]
    send({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "search_memory", "arguments": {"query": "x"}}})
    call = wait(3)
finally:
    proc.kill()
assert info["name"] == "amai" and info["version"] == version, info
assert tools == ["search_memory", "get_timeline", "get_memory", "search_observations", "get_observation"], tools
assert call["isError"] and "turned off" in call["content"][0]["text"], call
EOF
then
    ok "amai-mcp handshake, 5 tools, version ${VERSION}, disabled by default"
else
    fail "amai-mcp smoke test failed"
fi

# Host 与 Client 能握手：在临时数据目录里启动 amai-host（短的 socket 路径；凭据存文件、不做定时备份、不运行记忆生成），
# 用 Connect 的 JSON 编码调 SessionService.Hello，协议版本在这个 App 能接受的范围里；然后 SIGTERM，确认正常退出。
HOST_TMP="$(mktemp -d /tmp/amai-vb-XXXXXX)"
: > "${HOST_TMP}/host.toml"
AMAI_HOST_SECRETS=file AMAI_HOST_BACKUP_DIR=off "${MACOS}/amai-host" serve --config "${HOST_TMP}/host.toml" \
    --data-dir "${HOST_TMP}/data" --socket "${HOST_TMP}/h.sock" --listen off --memory-generation=off \
    >/dev/null 2>"${HOST_TMP}/host.log" &
host_pid=$!
for _ in $(seq 1 100); do
    [ -f "${HOST_TMP}/data/host.json" ] && break
    kill -0 "${host_pid}" 2>/dev/null || break
    sleep 0.1
done
hello="$(curl -s --max-time 5 --unix-socket "${HOST_TMP}/h.sock" -H 'Content-Type: application/json' -H 'Amai-Protocol-Version: 1' \
    -d '{"protocolVersion":1,"minHostProtocolVersion":1,"clientName":"verify-bundle","platform":"macos"}' \
    http://amai-host/amai.v1.SessionService/Hello || true)"
kill -TERM "${host_pid}" 2>/dev/null || true
host_exit=0
wait "${host_pid}" || host_exit=$?
if echo "${hello}" | python3 -c '
import json, sys
reply = json.load(sys.stdin)
assert reply["protocolVersion"] >= 1 and reply.get("minClientProtocolVersion", 0) <= 1, reply
assert reply["hostVersion"] == sys.argv[1], reply
' "${VERSION}" 2>/dev/null; then
    ok "amai-host handshake (protocol compatible, version ${VERSION})"
else
    fail "amai-host handshake failed: ${hello:-no reply} ($(tail -3 "${HOST_TMP}/host.log" | tr '\n' ' '))"
fi
[ "${host_exit}" = 0 ] && ok "amai-host stopped cleanly on SIGTERM" || fail "amai-host exit status ${host_exit} on SIGTERM"
rm -rf "${HOST_TMP}"

if [ "${failures}" -gt 0 ]; then
    echo "✗ ${failures} check(s) failed"
    exit 1
fi
echo "✓ bundle looks complete"
