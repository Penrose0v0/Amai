#!/usr/bin/env bash
#
# 检查组装好的 Amai.app 是否完整、可分发（由 release.sh 调用，也可单独运行）：
#   - 可执行文件（Amai、amai-mcp、amai-hub、amai-agent）、界面翻译、SwiftPM 资源 bundle、Swift 运行库都在，没有已移除的 mlx.metallib、
#     amai-inference 与 amai-agent-relay；
#   - 架构为 arm64，链接的动态库与 rpath 不指向本机开发路径；
#   - 代码签名完整有效；
#   - amai-hub 是正式构建（没有测试控制服务与故障注入）、版本号与 App 一致；在临时数据目录里启动，`Hello` 握手的协议版本
#     与这个 App 兼容（Hub 与 Node 能握手，docs §7.10）；
#   - amai-mcp 经这个临时 Hub 完成 MCP 握手并列出只读工具（转发链：amai-mcp → amai-hub mcp → Hub），然后 Hub 正常停止；
#   - amai-agent 能在临时数据目录里启动、回答它的设置，然后正常停止。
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

for exe in Amai amai-mcp amai-hub amai-agent; do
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
for exe in Amai amai-mcp amai-hub amai-agent; do
    [ -x "${MACOS}/${exe}" ] || continue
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
for helper in amai-mcp amai-hub amai-agent; do
    codesign --verify --strict "${MACOS}/${helper}" 2>/dev/null && ok "${helper} signed" || fail "${helper} signature invalid"
done

# amai-hub：正式构建、版本与 App 一致。
host_version="$("${MACOS}/amai-hub" version 2>/dev/null || true)"
if echo "${host_version}" | grep -q "test build"; then
    fail "amai-hub is a test build: ${host_version}"
elif [ "$(echo "${host_version}" | head -1)" = "amai-hub ${VERSION}" ]; then
    ok "amai-hub ${VERSION} (production build)"
else
    fail "amai-hub reports \"$(echo "${host_version}" | head -1)\", expected amai-hub ${VERSION}"
fi
host_tags="$(go version -m "${MACOS}/amai-hub" 2>/dev/null | awk '$1 == "build" && $2 ~ /^-tags=/ {print $2}' || true)"
if echo "${host_tags}" | grep -qE 'amai_testcontrol|amai_faultinject' \
    || grep -aq -e 'TestControlService' -e 'internal/testcontrol' -e 'AMAI_ADOPT_KILL_AT' "${MACOS}/amai-hub"; then
    fail "amai-hub contains test-only code"
else
    ok "amai-hub has no test control service or fault injection"
fi

# 内置的推理服务与记忆生成的内部转接进程已经移除：包里不应再有它们。
[ -e "${MACOS}/amai-inference" ] && fail "amai-inference is still bundled" || ok "no amai-inference"
[ -e "${MACOS}/amai-agent-relay" ] && fail "amai-agent-relay is still bundled" || ok "no amai-agent-relay"

# Hub 与 Node 能握手：在临时数据目录里启动 amai-hub（短的 socket 路径；凭据存文件、不做定时备份、不运行记忆生成），
# 用 Connect 的 JSON 编码调 SessionService.Hello，协议版本在这个 App 能接受的范围里；然后 SIGTERM，确认正常退出。
HUB_TMP="$(mktemp -d /tmp/amai-vb-XXXXXX)"
: > "${HUB_TMP}/host.toml"
AMAI_HUB_SECRETS=file AMAI_HUB_BACKUP_DIR=off "${MACOS}/amai-hub" serve --config "${HUB_TMP}/host.toml" \
    --data-dir "${HUB_TMP}/data" --socket "${HUB_TMP}/h.sock" --listen off --memory-generation=off \
    >/dev/null 2>"${HUB_TMP}/host.log" &
hub_pid=$!
for _ in $(seq 1 100); do
    [ -f "${HUB_TMP}/data/host.json" ] && break
    kill -0 "${hub_pid}" 2>/dev/null || break
    sleep 0.1
done
hello="$(curl -s --max-time 5 --unix-socket "${HUB_TMP}/h.sock" -H 'Content-Type: application/json' -H 'Amai-Protocol-Version: 1' \
    -d '{"protocolVersion":1,"minHostProtocolVersion":1,"clientName":"verify-bundle","platform":"macos"}' \
    http://amai-host/amai.v1.SessionService/Hello || true)"

# amai-mcp 冒烟测试：经这个临时 Hub 转发（签发一个只给这次检查用的客户端令牌；不碰本机任何真实的 Hub 与数据）。
# 逐条请求并等待响应：刚复制到新位置的可执行文件第一次运行时，系统扫描可能让启动慢几秒。
mcp_ok=0
if AMAI_HUB_DATA_DIR="${HUB_TMP}/data" AMAI_HUB_SOCKET="${HUB_TMP}/h.sock" \
    "${MACOS}/amai-hub" mcp-token issue --client verify --out "${HUB_TMP}/verify.token" >/dev/null 2>"${HUB_TMP}/token.log" \
    && AMAI_HUB_DATA_DIR="${HUB_TMP}/data" AMAI_HUB_SOCKET="${HUB_TMP}/h.sock" AMAI_HUB_LAUNCH=external \
    python3 - "${MACOS}/amai-mcp" "${MACOS}/amai-hub" "${HUB_TMP}/verify.token" "${VERSION}" <<'PYEOF'
import json, selectors, subprocess, sys, time
exe, hub, token, version = sys.argv[1:5]
proc = subprocess.Popen([exe, "--client", "verify", "--token-file", token, "--hub-binary", hub],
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
assert {"search_memory", "get_timeline", "get_memory", "get_evidence", "search_observations", "get_observation"} <= set(tools), tools
PYEOF
then
    mcp_ok=1
fi
[ "${mcp_ok}" = 1 ] && ok "amai-mcp → Hub handshake, read-only tools, version ${VERSION}" \
    || fail "amai-mcp smoke test failed ($(tail -2 "${HUB_TMP}/token.log" 2>/dev/null | tr '\n' ' '))"

kill -TERM "${hub_pid}" 2>/dev/null || true
hub_exit=0
wait "${hub_pid}" || hub_exit=$?
if echo "${hello}" | python3 -c '
import json, sys
reply = json.load(sys.stdin)
assert reply["protocolVersion"] >= 1 and reply.get("minClientProtocolVersion", 0) <= 1, reply
assert reply["hostVersion"] == sys.argv[1], reply
' "${VERSION}" 2>/dev/null; then
    ok "amai-hub handshake (protocol compatible, version ${VERSION})"
else
    fail "amai-hub handshake failed: ${hello:-no reply} ($(tail -3 "${HUB_TMP}/host.log" | tr '\n' ' '))"
fi
[ "${hub_exit}" = 0 ] && ok "amai-hub stopped cleanly on SIGTERM" || fail "amai-hub exit status ${hub_exit} on SIGTERM"
rm -rf "${HUB_TMP}"

# amai-agent：在临时数据目录里启动，不装执行层、不登记后台服务。
AGENT_TMP="$(mktemp -d /tmp/amai-vb-XXXXXX)"
agent_port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
printf '[server]\nlisten = "127.0.0.1:%s"\n' "${agent_port}" > "${AGENT_TMP}/config.toml"
"${MACOS}/amai-agent" --home "${AGENT_TMP}" serve >/dev/null 2>"${AGENT_TMP}/agent.log" &
agent_pid=$!
agent_version="$("${MACOS}/amai-agent" --version 2>/dev/null | awk '{print $NF}' || true)"
agent_reply=""
for _ in $(seq 1 100); do
    kill -0 "${agent_pid}" 2>/dev/null || break
    # -f：令牌刚写好之前的 401 不算回答。
    agent_reply="$(curl -sf --max-time 5 -H "Authorization: Bearer $(cat "${AGENT_TMP}/credentials/api-token" 2>/dev/null)" "http://127.0.0.1:${agent_port}/v1/settings" || true)"
    [ -n "${agent_reply}" ] && break
    sleep 0.1
done
if echo "${agent_reply}" | python3 -c 'import json, sys; assert json.load(sys.stdin)["version"] == sys.argv[1]' "${agent_version}" 2>/dev/null; then
    ok "amai-agent ${agent_version} answers"
else
    fail "amai-agent ${agent_version:-?} did not answer: $(tail -1 "${AGENT_TMP}/agent.log")"
fi
kill -TERM "${agent_pid}" 2>/dev/null || true
agent_exit=0
wait "${agent_pid}" || agent_exit=$?
[ "${agent_exit}" = 0 ] && ok "amai-agent stopped cleanly on SIGTERM" || fail "amai-agent exit status ${agent_exit} on SIGTERM"
rm -rf "${AGENT_TMP}"

if [ "${failures}" -gt 0 ]; then
    echo "✗ ${failures} check(s) failed"
    exit 1
fi
echo "✓ bundle looks complete"
