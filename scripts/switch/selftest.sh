#!/usr/bin/env bash
#
# 切换脚本的自测：全部在一个临时的替身主目录里，只用合成数据（docs/switch-to-host.md「脚本的自测」）。
#
#   - backup-daily.sh：WAL 模式的合成主数据库在"写入方开着"时做 .backup、图像与记忆目录 clone、偏好、外部 MCP 配置的副本、
#     钥匙串核对（用一个不存在的前缀，不查询任何真实条目）、SHA256SUMS 可校验、源数据没有被改动；
#   - switch-daily.sh：plan、preflight、enable-host（临时的偏好域）、mcp-config（claude 命令换成记录参数的替身）、rollback；
#     upgrade-preflight、upgrade、upgrade-rollback（ad-hoc 签名的假包）；
#   - observe.sh / observe-report.sh：没有 Hub 的状态接口时也能写出一行并汇总；同一个可执行文件的 `mcp` 转发进程不被当成 Hub。
#
# 不读写 ~/Library/Application Support/Amai、真实的 ~/.claude.json 与 ~/.config/tunnel-client，不启动任何 Amai。
#
#   scripts/switch/selftest.sh [--keep]
#
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
KEEP=0
[ "${1:-}" = "--keep" ] && KEEP=1
# macOS 的 TMPDIR 以 / 结尾：去掉它，免得路径里出现 //（子进程看到的 $PWD 是规范化之后的路径，比较会对不上）。
TMP_BASE="${TMPDIR:-/tmp}"
SANDBOX="$(mktemp -d "${TMP_BASE%/}/amai-switch-selftest-XXXXXX")"
DOMAIN="com.amai.switch-selftest.$$"
cleanup() {
    defaults delete "${DOMAIN}" >/dev/null 2>&1 || true
    [ -n "${WRITER_PID:-}" ] && kill "${WRITER_PID}" 2>/dev/null || true
    if [ "${KEEP}" = 1 ]; then echo "sandbox kept: ${SANDBOX}"; else rm -rf "${SANDBOX}"; fi
}
trap cleanup EXIT

fail() { echo "✗ $*" >&2; exit 1; }
pass() { echo "✓ $*"; }

H="${SANDBOX}/home"
SUP="${H}/Library/Application Support/Amai"
REPO_FAKE="${SANDBOX}/repo"
LEGACY="${REPO_FAKE}/.build/Amai.app"
APPS="${SANDBOX}/Applications"
mkdir -p "${SUP}/store/blobs/ab" "${SUP}/index" "${SUP}/raw" "${H}/.amai/memory/daily" "${H}/.config/tunnel-client" \
    "${LEGACY}/Contents/MacOS" "${APPS}"

# 合成数据。
sqlite3 "${SUP}/store/amai.sqlite" "PRAGMA journal_mode=WAL;
    CREATE TABLE capture(id INTEGER PRIMARY KEY, t TEXT); CREATE TABLE observation(id); CREATE TABLE activity(id);
    CREATE TABLE memory(id); CREATE TABLE note(id); CREATE TABLE grdb_migrations(identifier);
    INSERT INTO grdb_migrations VALUES('v1'),('v7-p6-recheck-l0'); INSERT INTO memory VALUES(1),(2);" >/dev/null
for i in $(seq 200); do echo "INSERT INTO capture(t) VALUES('synthetic $i');"; done | sqlite3 "${SUP}/store/amai.sqlite"
sqlite3 "${SUP}/index/assistant.sqlite" "CREATE TABLE session(x); INSERT INTO session VALUES('synthetic');"
printf 'synthetic image' > "${SUP}/store/blobs/ab/abcdef"
printf 'synthetic raw' > "${SUP}/raw/chunk-1"
printf '{\n  "memory" : { "root" : "~/.amai/memory" }\n}\n' > "${SUP}/config.json"
printf '# 2026-12-01\n\n合成的记忆。\n' > "${H}/.amai/memory/daily/2026-12-01.md"
printf '# synthetic\n' > "${H}/.amai/memory/work.md"
cat > "${H}/.config/tunnel-client/amai.yaml" <<YAML
config_version: 1
control_plane:
  tunnel_id: "tunnel_synthetic"
  api_key: "env:CONTROL_PLANE_API_KEY"
mcp:
  commands:
    - channel: main
      command: "${LEGACY}/Contents/MacOS/amai-mcp --client chatgpt-business"
YAML
chmod 600 "${H}/.config/tunnel-client/amai.yaml"
jq -n --arg p "${REPO_FAKE}" --arg c "${LEGACY}/Contents/MacOS/amai-mcp" \
    '{numStartups: 1, projects: {($p): {mcpServers: {amai: {type: "stdio", command: $c, args: ["--client", "claude-code"], env: {}}}}}}' \
    > "${H}/.claude.json"
cp "${HERE}/../../src/node/macos/Resources/Info.plist" "${LEGACY}/Contents/Info.plist"
defaults write "${DOMAIN}" hostReadPath -bool false

# 写入方一直开着主数据库并在写（模拟运行中的日常实例）。
( while true; do sqlite3 "${SUP}/store/amai.sqlite" "INSERT INTO capture(t) VALUES('live');" 2>/dev/null; sleep 0.05; done ) &
WRITER_PID=$!

src_sums() { (cd "${SUP}" && find . -type f ! -name '*.sqlite*' -print0 | sort -z | xargs -0 shasum -a 256); }
before_src="$(src_sums)"

# 1. 备份
"${HERE}/backup-daily.sh" --support "${SUP}" --home "${H}" --dest-root "${H}/Library/Application Support/Amai-backups" \
    --app "${LEGACY}" --defaults-domain "${DOMAIN}" --claude-project "${REPO_FAKE}" \
    --keychain-prefixes "com.amai.selftest.nonexistent" >/dev/null
kill "${WRITER_PID}" 2>/dev/null || true; wait "${WRITER_PID}" 2>/dev/null || true; WRITER_PID=""
B="$(ls -1d "${H}/Library/Application Support/Amai-backups/pre-host-switch-"* | tail -1)"
[ -d "${B}" ] || fail "no backup directory"
[ "$(stat -f '%Lp' "${B}")" = 700 ] || fail "backup directory is not 0700"
(cd "${B}" && shasum -a 256 -c SHA256SUMS --quiet) || fail "SHA256SUMS does not verify"
for f in support/store/amai.sqlite support/index/assistant.sqlite support/store/blobs/ab/abcdef support/raw/chunk-1 support/config.json \
    memory/daily/2026-12-01.md memory/work.md "preferences/${DOMAIN}.plist" external/tunnel-client-amai.yaml external/claude-code-amai.json \
    keychain-inventory.tsv manifest.txt app/Amai.app/Contents/Info.plist; do
    [ -f "${B}/${f}" ] || fail "backup is missing ${f}"
done
[ "$(sqlite3 "${B}/support/store/amai.sqlite" 'PRAGMA quick_check;' </dev/null)" = ok ] || fail "backup database fails quick_check"
n="$(sqlite3 "${B}/support/store/amai.sqlite" 'SELECT COUNT(*) FROM capture;' </dev/null)"
[ "${n}" -ge 200 ] || fail "backup database has ${n} captures"
grep -q "capture: ${n}" "${B}/manifest.txt" || fail "manifest does not record the capture count"
# 只看这个不存在的前缀：设备密钥的固定服务名（"Amai Host Client"）在装过 Hub 模式 App 的机器上本来就存在。
! grep -qE '^present[[:space:]]com\.amai\.selftest\.' "${B}/keychain-inventory.tsv" || fail "keychain inventory found entries for a nonexistent prefix"
[ "$(jq -r '.server.command' "${B}/external/claude-code-amai.json")" = "${LEGACY}/Contents/MacOS/amai-mcp" ] || fail "claude entry copy"
[ "$(jq -r 'keys | join(",")' "${B}/external/claude-code-amai.json")" = "name,project,scope,server" ] || fail "claude entry copy has extra keys"
[ "$(src_sums)" = "${before_src}" ] || fail "the source files changed during the backup"
pass "backup-daily.sh: online backup with a live writer (${n} captures), clones, preferences, MCP config copies, SHA256SUMS"

SW=("${HERE}/switch-daily.sh")
COMMON=(--legacy-app "${LEGACY}" --apps-dir "${APPS}" --support "${SUP}" --domain "${DOMAIN}" --home "${H}" --claude-project "${REPO_FAKE}")

# 2. plan / preflight
"${SW[@]}" plan >/dev/null || fail "plan"
preflight="$("${SW[@]}" preflight "${COMMON[@]}")"
grep -q "客户端：chatgpt-business" <<< "${preflight}" || fail "preflight does not find the tunnel client"
grep -q "客户端 claude-code" <<< "${preflight}" || fail "preflight does not find the Claude Code client"
pass "switch-daily.sh plan / preflight"

# 3. enable-host
"${SW[@]}" enable-host "${COMMON[@]}" --yes >/dev/null
[ "$(defaults read "${DOMAIN}" hostReadPath)" = 1 ] || fail "enable-host"
pass "switch-daily.sh enable-host writes hostReadPath into the given domain"

# 4. mcp-config：claude 命令的替身记下参数。
STUB="${SANDBOX}/claude-stub"
printf '#!/bin/sh\necho "$PWD|$*" >> "%s/claude-calls"\n' "${SANDBOX}" > "${STUB}"; chmod +x "${STUB}"
mkdir -p "${APPS}/Amai.app/Contents/MacOS"
NEW_MCP="${APPS}/Amai.app/Contents/MacOS/amai-mcp"
"${SW[@]}" mcp-config "${COMMON[@]}" --claude-bin "${STUB}" --yes >/dev/null
grep -qF "${NEW_MCP} --client chatgpt-business" "${H}/.config/tunnel-client/amai.yaml" || fail "tunnel profile not rewritten"
grep -qF "${LEGACY}/Contents/MacOS/amai-mcp" "${H}/.config/tunnel-client/amai.yaml" && fail "tunnel profile still has the old path"
[ "$(stat -f '%Lp' "${H}/.config/tunnel-client/amai.yaml")" = 600 ] || fail "tunnel profile lost its permissions"
grep -q "^${REPO_FAKE}|mcp remove amai -s local$" "${SANDBOX}/claude-calls" || fail "claude mcp remove not called in the project"
grep -qF "mcp add-json amai {\"type\":\"stdio\",\"command\":\"${NEW_MCP}\",\"args\":[\"--client\",\"claude-code\"],\"env\":{}} -s local" "${SANDBOX}/claude-calls" \
    || fail "claude mcp add-json not called with the new path"
pass "switch-daily.sh mcp-config rewrites the tunnel profile and re-adds the Claude Code entry"

# 5. rollback（新包是空壳、没有接管日志：跳过 adoption rollback）
: > "${SANDBOX}/claude-calls"
"${SW[@]}" rollback "${COMMON[@]}" --claude-bin "${STUB}" --backup "${B}" --no-launch --yes >/dev/null
[ "$(defaults read "${DOMAIN}" hostReadPath)" = 0 ] || fail "rollback did not turn hostReadPath off"
[ ! -e "${APPS}/Amai.app" ] || fail "rollback left the new app in place"
ls -d "${B}"/rolled-back-*-Amai.app >/dev/null || fail "rollback did not move the new app into the backup"
cmp -s "${H}/.config/tunnel-client/amai.yaml" "${B}/external/tunnel-client-amai.yaml" || fail "tunnel profile not restored"
grep -qF "mcp add-json amai {\"type\":\"stdio\",\"command\":\"${LEGACY}/Contents/MacOS/amai-mcp\"" "${SANDBOX}/claude-calls" || fail "claude entry not restored"
pass "switch-daily.sh rollback turns the switch off, moves the new app aside and restores the MCP configuration"

# 6. 升级：已安装的是改名之前的 Hub 模式包（amai-host），换成带 amai-hub 的新包，再换回来。
fake_app() {
    local app="$1"; shift
    mkdir -p "${app}/Contents/MacOS"
    cp "${HERE}/../../src/node/macos/Resources/Info.plist" "${app}/Contents/Info.plist"
    for exe in Amai "$@"; do printf '#!/bin/sh\nexit 0\n' > "${app}/Contents/MacOS/${exe}"; chmod +x "${app}/Contents/MacOS/${exe}"; done
    codesign --force --deep --sign - "${app}" 2>/dev/null
}
fake_app "${APPS}/Amai.app" amai-host amai-mcp amai-inference
fake_app "${SANDBOX}/package/Amai.app" amai-hub amai-mcp
"${SW[@]}" upgrade-preflight "${SANDBOX}/package/Amai.app" "${COMMON[@]}" >/dev/null || fail "upgrade-preflight"
fake_app "${SANDBOX}/bad/Amai.app" amai-mcp
"${SW[@]}" upgrade-preflight "${SANDBOX}/bad/Amai.app" "${COMMON[@]}" >/dev/null 2>&1 && fail "upgrade-preflight accepted a package without a Hub"
"${SW[@]}" upgrade "${SANDBOX}/package/Amai.app" "${COMMON[@]}" --yes >/dev/null
U="$(ls -1d "${H}/Library/Application Support/Amai-backups/pre-upgrade-"* | tail -1)"
[ -x "${APPS}/Amai.app/Contents/MacOS/amai-hub" ] || fail "upgrade did not install the new package"
[ -x "${U}/replaced-Amai.app/Contents/MacOS/amai-host" ] || fail "upgrade did not keep the replaced package in the backup"
[ -f "${U}/support/store/amai.sqlite" ] && (cd "${U}" && shasum -a 256 -c SHA256SUMS --quiet) || fail "upgrade backup"
codesign --verify --strict "${APPS}/Amai.app" || fail "installed package does not verify"
"${SW[@]}" upgrade-rollback "${COMMON[@]}" --no-launch --yes >/dev/null
[ -x "${APPS}/Amai.app/Contents/MacOS/amai-host" ] && [ ! -e "${APPS}/Amai.app/Contents/MacOS/amai-hub" ] || fail "upgrade-rollback did not put the replaced package back"
ls -d "${U}"/rolled-back-*-Amai.app >/dev/null || fail "upgrade-rollback did not move the new package into the backup"
pass "switch-daily.sh upgrade-preflight / upgrade / upgrade-rollback"

# 7. 观察
# 冒充 Hub 的进程（/bin/bash 的副本，放在假的包里，`-c` 后面跟非 exec 的命令，进程一直是这个副本）：
# 一个是 `amai-hub mcp`（外部客户端的转发进程），一个是 `amai-hub serve`；只有后者算 Hub，按路径与子命令找到它、量出内存与 CPU。
OBS="${SANDBOX}/observation"
OBS_APP="${SANDBOX}/ObservedApps/Amai.app"
mkdir -p "${OBS_APP}/Contents/MacOS"
cp /bin/bash "${OBS_APP}/Contents/MacOS/amai-hub"
# 复制出来的系统程序要重新签名（ad-hoc）才能启动。
codesign --force --sign - "${OBS_APP}/Contents/MacOS/amai-hub" 2>/dev/null
"${OBS_APP}/Contents/MacOS/amai-hub" -c 'sleep 30; :' mcp &
FAKE_FORWARDER=$!
sleep 0.5
"${OBS_APP}/Contents/MacOS/amai-hub" -c 'sleep 30; :' serve &
FAKE_HOST=$!
"${HERE}/observe.sh" --app "${OBS_APP}" --support "${SUP}" --home "${H}" --out "${OBS}" >/dev/null
"${HERE}/observe.sh" --app "${OBS_APP}" --support "${SUP}" --home "${H}" --out "${OBS}" >/dev/null
kill "${FAKE_HOST}" "${FAKE_FORWARDER}" 2>/dev/null || true; wait "${FAKE_HOST}" "${FAKE_FORWARDER}" 2>/dev/null || true
[ "$(wc -l < "${OBS}/samples.jsonl" | tr -d ' ')" = 2 ] || fail "observe.sh did not append"
jq -e '.disk.store_kb > 0 and .disk.memory_kb != null and (.processes | length) == 3 and .host_status == null' "${OBS}/samples.jsonl" >/dev/null || fail "observe.sh sample"
jq -e --argjson pid "${FAKE_HOST}" '.processes[] | select(.role == "amai-host") | .running and .pid == $pid and .phys_footprint > 0 and .cpu_seconds != null' \
    "${OBS}/samples.jsonl" >/dev/null || fail "observe.sh did not measure the process"
report="$("${HERE}/observe-report.sh" --out "${OBS}")"
grep -q '^| amai-host |' <<< "${report}" || fail "observe-report.sh"
pass "observe.sh / observe-report.sh"

echo "✓ all switch script checks passed"
