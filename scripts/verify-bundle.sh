#!/usr/bin/env bash
#
# 检查组装好的 Amai.app 是否完整、可分发（由 release.sh 调用，也可单独运行）：
#   - 可执行文件（Amai、amai-mcp、amai-host）、界面翻译、SwiftPM 资源 bundle、Swift 运行库都在，没有已移除的 mlx.metallib、
#     amai-inference 与 amai-agent-relay；
#   - 架构为 arm64，链接的动态库与 rpath 不指向本机开发路径；
#   - 代码签名完整有效；
#   - amai-host 是正式构建（没有测试控制服务与故障注入）、版本号与 App 一致；在临时数据目录里启动，`Hello` 握手的协议版本
#     与这个 App 兼容（Host 与 Client 能握手，docs §7.10）；
#   - amai-mcp 经这个临时 Hub 完成 MCP 握手并列出只读工具（转发链：amai-mcp → amai-host mcp → Hub），然后 Hub 正常停止。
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

for exe in Amai amai-mcp amai-host; do
    if [ -x "${MACOS}/${exe}" ]; then
        archs="$(lipo -archs "${MACOS}/${exe}")"
        [ "${archs}" = "arm64" ] && ok "${exe} (${archs})" || fail "${exe} architectures: ${archs}"
    else
        fail "missing executable ${exe}"
    fi
done

# 内置推理已经移除，包里没有程序再用 MLX。
if [ -e "${MACOS}/mlx.metallib" ]; then
    fail "mlx.metallib is still bundled"
else
    ok "no mlx.metallib"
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
for exe in Amai amai-mcp amai-host; do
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
for lib in $(otool -L "${MACOS}/Amai" "${MACOS}/amai-mcp" | awk '/@rpath\//{print $1}' | sort -u); do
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

# 内置的推理服务与记忆生成的内部转接进程已经移除：包里不应再有它们。
[ -e "${MACOS}/amai-inference" ] && fail "amai-inference is still bundled" || ok "no amai-inference"
[ -e "${MACOS}/amai-agent-relay" ] && fail "amai-agent-relay is still bundled" || ok "no amai-agent-relay"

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

# amai-mcp 冒烟测试：经这个临时 Hub 转发（签发一个只给这次检查用的客户端令牌；不碰本机任何真实的 Hub 与数据）。
# 逐条请求并等待响应：刚复制到新位置的可执行文件第一次运行时，系统扫描可能让启动慢几秒。
mcp_ok=0
if AMAI_HOST_DATA_DIR="${HOST_TMP}/data" AMAI_HOST_SOCKET="${HOST_TMP}/h.sock" \
    "${MACOS}/amai-host" mcp-token issue --client verify --out "${HOST_TMP}/verify.token" >/dev/null 2>"${HOST_TMP}/token.log" \
    && AMAI_HOST_DATA_DIR="${HOST_TMP}/data" AMAI_HOST_SOCKET="${HOST_TMP}/h.sock" AMAI_HOST_LAUNCH=external \
    python3 - "${MACOS}/amai-mcp" "${MACOS}/amai-host" "${HOST_TMP}/verify.token" "${VERSION}" <<'PYEOF'
import json, selectors, subprocess, sys, time
exe, host, token, version = sys.argv[1:5]
proc = subprocess.Popen([exe, "--client", "verify", "--token-file", token, "--host-binary", host],
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1)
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
finally:
    proc.kill()
assert info["name"] == "amai" and info["version"] == version, info
assert {"search_memory", "get_timeline", "get_memory", "search_observations", "get_observation"} <= set(tools), tools
PYEOF
then
    mcp_ok=1
fi
[ "${mcp_ok}" = 1 ] && ok "amai-mcp → Hub handshake, read-only tools, version ${VERSION}" \
    || fail "amai-mcp smoke test failed ($(tail -2 "${HOST_TMP}/token.log" 2>/dev/null | tr '\n' ' '))"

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
