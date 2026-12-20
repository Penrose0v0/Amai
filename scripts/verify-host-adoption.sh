#!/usr/bin/env bash
#
# 阶段 5 的验收 ①（docs/host-client-architecture.md §8.3）：三种安装情形在隔离实例上各走一遍，只用合成数据。
#
#   1. 全新安装：没有 Swift 的主数据库。接管什么都不做，Host 新建数据库并能握手；回滚之后是 v7 布局的库（完整、迁移记录到 v7）。
#   2. 从 v0.3.x 升级：冻结的 v0.3 合成库（src/node/macos/Tests/AmaiBenchmarkTests/Fixtures/frozen-v0.3-store，GRDB 创建，v1–v7）
#      摆成 Swift 应用的布局。接管之后与接管前逐表等价、全文索引重建后检索结果一致；Host 经协议读到的数量与原库相同；
#        2a. 接管之后删除一段时间再按快照回滚：已删除的数据不回来（墓碑日志重放）；
#        2b. 接管之后不写入、按 reverse 回滚：逐表回到接管前的原状（完整、迁移记录到 v7、各表行数与原库相同）。
#   3. 升级中途被杀：故障注入的构建（-tags amai_faultinject）在接管的每个检查点 kill -9 自己。之后 serve 拒绝启动、
#      包里的 amai-host 重新接管（先恢复再接管）、与接管前逐表等价；回滚之后回到原状。
#
# 全部在 /tmp 下的临时目录里（HOME 也指过去）；凭据存文件、不做定时备份、不运行记忆生成、不启动推理服务、不调用任何模型。
# 不读写 ~/Library/Application Support/Amai，不碰正在运行的 Amai。
#
# 用法：
#   AMAI_VARIANT=official AMAI_APP_DIR=.build/host-client-bundle/Amai.app ./scripts/bundle.sh release   # 先打包（不覆盖 .build/Amai.app）
#   ./scripts/verify-host-adoption.sh [--app <Amai.app>] [--keep]
#
set -euo pipefail

cd "$(dirname "$0")/.."
REPO="$(pwd)"

APP=".build/host-client-bundle/Amai.app"
KEEP=0
while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP="$2"; shift 2 ;;
        --keep) KEEP=1; shift ;;
        *) echo "unknown argument $1" >&2; exit 2 ;;
    esac
done
HOST="${REPO}/${APP#./}/Contents/MacOS/amai-host"
case "${APP}" in /*) HOST="${APP}/Contents/MacOS/amai-host" ;; esac
[ -x "${HOST}" ] || { echo "✗ ${HOST} not found; bundle first (see the header of this script)" >&2; exit 2; }

# 与 adopt.Checkpoints 相同的顺序（src/hub/internal/adopt/adopt.go）。
CHECKPOINTS="preflight journal.started backup.database backup.blobs backup.memory backup.done rehearsal.done journal.adopting adopt.migrated adopt.settings adopt.chat verify.done commit.done"

WORK="$(mktemp -d /tmp/amai-vha-XXXXXX)"
cleanup() {
    [ -n "${SERVE_PID:-}" ] && kill "${SERVE_PID}" 2>/dev/null || true
    if [ "${KEEP}" = 1 ]; then echo "work directory kept: ${WORK}"; else rm -rf "${WORK}"; fi
}
trap cleanup EXIT

echo "→ tools"
# 冻结的 v0.3 合成库（Swift 的存储层写的；生成它的代码已随 Swift 后端删除，见同目录的 README）。
FROZEN="${REPO}/src/node/macos/Tests/AmaiBenchmarkTests/Fixtures/frozen-v0.3-store/amai.sqlite.gz"
[ -f "${FROZEN}" ] || { echo "✗ ${FROZEN} not found" >&2; exit 2; }
# Swift 的存储层按迁移记录判断库的版本：v0.3.x 的库是这七条。
SWIFT_MIGRATIONS="v1-observations v2-derived v3-images v4-classification-cache v5-run-diagnostics v6-people v7-p6-recheck-l0"
FAULT="${WORK}/amai-host-faultinject"
(cd src/hub && CGO_ENABLED=0 go build -tags amai_faultinject -o "${FAULT}" ./cmd/amai-host)
"${FAULT}" version | grep -q "fault injection" || { echo "✗ the fault-injection build does not report itself" >&2; exit 1; }

# 隔离：子进程看不到真实的主目录与 Host 的环境变量。
export HOME="${WORK}/home"
mkdir -p "${HOME}"
for v in $(env | awk -F= '/^AMAI_HOST_/{print $1}'); do unset "${v}"; done
export AMAI_HOST_SECRETS=file AMAI_HOST_BACKUP_DIR=off

failures=0
pass() { echo "  ✓ $*"; }
fail() { echo "  ✗ $*"; failures=$((failures + 1)); }
json() { python3 -c "import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {'d': d}))" "$1"; }
# no_host_residue <根目录>：回滚之后 Swift 的 store/ 里没有 Host 的对话记录副本与 TLS 身份。
no_host_residue() {
    [ ! -e "$1/store/index" ] && [ ! -e "$1/store/identity" ] && pass "no Host files left in store/ (index/, identity/)" \
        || fail "Host files left after the rollback: $(ls "$1/store")"
}
# adoption_backups <根目录>：接管备份的个数。
adoption_backups() { find "$1/store-adoption-backups" -mindepth 1 -maxdepth 1 -type d -name 'adoption-*' 2>/dev/null | wc -l | tr -d ' '; }

# install <名字> [synth]：<WORK>/<名字>/Amai 是 Swift 应用的根目录（config.json、store/、index/），记忆目录在旁边。
# 全新安装的记忆目录是空的：有记忆文件、没有主数据库是 v0.2.x 的数据，Host 拒绝接管（要先在 v0.3.x 里迁移）。
install() {
    local root="${WORK}/$1/Amai"
    mkdir -p "${root}" "${WORK}/$1/memory/daily"
    if [ "${2:-}" = synth ]; then
        printf '# Work\n\n- synthetic\n' > "${WORK}/$1/memory/work.md"
        printf '# 2026-10-19\n' > "${WORK}/$1/memory/daily/2026-10-19.md"
    fi
    cat > "${root}/config.json" <<EOF
{"memory":{"root":"${WORK}/$1/memory","language":"en"},"extraction":{"modelTag":"synthetic-local-model"},
 "memoryGeneration":{"enabled":false,"initialBackfillHours":12},"observations":{"textRetentionDays":365,"storesImages":true},
 "assistant":{"cloudAcknowledged":false,"screenUserInput":true}}
EOF
    if [ "${2:-}" = synth ]; then
        mkdir -p "${root}/store"
        gunzip -c "${FROZEN}" > "${root}/store/amai.sqlite"
        # v0.3.x 的应用建库时写下"记忆以数据库为准"的标记（AmaiDatabase.markMemoryTruthDatabaseIfUnset）；冻结的库只有存储层写的内容，
        # 这里补上。没有它时，旁边的记忆文件会被当成没有迁移的 v0.2.x 数据，接管拒绝。
        sqlite3 "${root}/store/amai.sqlite" \
            "INSERT INTO cursor (name, position, updated_at) VALUES ('memory.truth.database', 1797465600, 1797465600) ON CONFLICT(name) DO NOTHING"
        sqlite3 "${root}/store/amai.sqlite" ".backup '${WORK}/$1/original.sqlite'"
    fi
    echo "${root}"
}

adopt_args() { echo "--data-dir $1/store --swift-root $1 --memory-dir $(dirname "$1")/memory"; }

# same_tables <原库> <库> [<不比较的表>...]：基线表逐表相同（行数与摘要）。
same_tables() {
    python3 - "$("${HOST}" adoption fingerprint --file "$1")" "$("${HOST}" adoption fingerprint --file "$2")" "${@:3}" <<'EOF'
import json, sys
a, b = json.loads(sys.argv[1]), json.loads(sys.argv[2])
diff = sorted(t for t in a["tables"] if a["tables"][t] != b["tables"].get(t) and t not in sys.argv[3:])
assert b["schema_matches_v7"], b["schema_difference"]
assert not diff, diff
EOF
}

# serve_check <根目录> <期望的感知数据条数>：启动 Host、握手、经协议读统计、SIGTERM 正常退出。
serve_check() {
    local root="$1" want="$2" sock="${WORK}/h.sock"
    : > "${WORK}/host.toml"
    "${HOST}" serve --config "${WORK}/host.toml" --data-dir "${root}/store" --socket "${sock}" --listen off \
        --memory-generation=off 2>"${WORK}/serve.log" &
    SERVE_PID=$!
    for _ in $(seq 1 200); do [ -f "${root}/store/host.json" ] && break; kill -0 "${SERVE_PID}" 2>/dev/null || break; sleep 0.1; done
    local hello stats
    hello="$(curl -s --max-time 5 --unix-socket "${sock}" -H 'Content-Type: application/json' -H 'Amai-Protocol-Version: 1' \
        -d '{"protocolVersion":1,"minHostProtocolVersion":1}' http://h/amai.v1.SessionService/Hello || true)"
    stats="$(curl -s --max-time 5 --unix-socket "${sock}" -H 'Content-Type: application/json' -H 'Amai-Protocol-Version: 1' \
        -H "Authorization: Bearer $(cat "${root}/store/local-token" 2>/dev/null)" -d '{}' http://h/amai.v1.PrivacyService/GetStatistics || true)"
    [ "$(echo "${hello}" | json 'd["protocolVersion"]' 2>/dev/null)" = 1 ] && pass "Hello: protocol 1" || fail "Hello failed: ${hello}"
    local got
    got="$(echo "${stats}" | json 'int(d.get("statistics", d).get("observations", 0))' 2>/dev/null || echo "?")"
    [ "${got}" = "${want}" ] && pass "Host reads ${got} observations over the protocol" || fail "Host reads ${got} observations, expected ${want} (${stats})"
}

serve_stop() {
    kill -TERM "${SERVE_PID}" 2>/dev/null || true
    local status=0
    wait "${SERVE_PID}" || status=$?
    SERVE_PID=""
    [ "${status}" = 0 ] && pass "Host stopped cleanly" || fail "Host exit status ${status} on SIGTERM"
}

count() { sqlite3 "$1" "SELECT COUNT(*) FROM $2"; }

# swift_layout <库> [<原库>]：回滚之后是 Swift 应用能用的 v7 库：完整性检查通过、迁移记录正好是 v1–v7；
# 给了原库时，各基线表的行数与原库相同。
swift_layout() {
    local db="$1" original="${2:-}" problems="" t
    [ "$(sqlite3 "${db}" 'PRAGMA integrity_check')" = ok ] || problems="${problems} integrity"
    [ "$(sqlite3 "${db}" "SELECT group_concat(identifier, ' ') FROM (SELECT identifier FROM grdb_migrations ORDER BY identifier)")" = "${SWIFT_MIGRATIONS}" ] \
        || problems="${problems} migrations"
    if [ -n "${original}" ]; then
        for t in capture context block content observation activity memory memory_revision note person link access_grant; do
            [ "$(count "${db}" "${t}")" = "$(count "${original}" "${t}")" ] || problems="${problems} ${t}($(count "${original}" "${t}")→$(count "${db}" "${t}"))"
        done
    fi
    [ -z "${problems}" ] && pass "a v7 Swift layout: integrity ok, migrations v1–v7${original:+, row counts as before}" || fail "not a usable v7 Swift layout:${problems}"
}

echo
echo "== 1. fresh install"
R="$(install fresh)"
out="$("${HOST}" adoption run $(adopt_args "${R}") --json)"
[ "$(echo "${out}" | json 'd["outcome"]')" = fresh ] && pass "adoption: nothing to adopt (fresh)" || fail "adoption: ${out}"
[ ! -e "${R}/store-adoption-backups" ] && pass "no backup for a fresh install" || fail "a fresh install made a backup"
serve_check "${R}" 0
serve_stop
[ "$("${HOST}" adoption status --data-dir "${R}/store" --json | json 'd["lineage"]')" = host ] && pass "database created by the Host" || fail "lineage"
"${HOST}" adoption rollback --data-dir "${R}/store" --swift-root "${R}" --json >/dev/null && pass "rollback (reverse)" || fail "rollback"
[ "$("${HOST}" adoption fingerprint --file "${R}/store/amai.sqlite" | json 'd["schema_matches_v7"]')" = True ] \
    && pass "rolled back to the v7 schema" || fail "schema after rollback"
swift_layout "${R}/store/amai.sqlite"
no_host_residue "${R}"

echo
echo "== 2. upgrade from a v0.3.x library (the frozen synthetic library)"
R="$(install upgrade synth)"
ORIG="${WORK}/upgrade/original.sqlite"
OBS="$(count "${ORIG}" observation)"
echo "  (synthetic library: $(count "${ORIG}" capture) captures, ${OBS} observations, $(count "${ORIG}" block) blocks)"
out="$("${HOST}" adoption run $(adopt_args "${R}") --json)"
if [ "$(echo "${out}" | json 'd["outcome"]')" = adopted ] && [ "$(echo "${out}" | json 'd["verification"]["probes"] > 0 and not d["verification"].get("mismatched")')" = True ]; then
    pass "adopted: $(echo "${out}" | json '"%d tables, %d rows, %d search probes" % (d["verification"]["tables"], d["verification"]["rows"], d["verification"]["probes"])')"
else
    fail "adoption: ${out}"
fi
[ "$(echo "${out}" | json 'd.get("settings_imported", False) and d["memory_files"] == 2')" = True ] && pass "settings imported, memory directory backed up" || fail "settings/memory: ${out}"
"${HOST}" adoption compare --before "${ORIG}" --after "${R}/store/amai.sqlite" >"${WORK}/compare.json" \
    && pass "table-by-table equal to the original; full-text results equal after the rebuild" || fail "compare: $(cat "${WORK}/compare.json")"
serve_check "${R}" "${OBS}"
# 2a：接管之后删除一段时间（合成数据的前 20 分钟：2026-12-17 01:00Z 起的两条感知数据），然后按快照回滚。
sock="${WORK}/h.sock"
erase="$(curl -s --max-time 10 --unix-socket "${sock}" -H 'Content-Type: application/json' -H 'Amai-Protocol-Version: 1' \
    -H "Authorization: Bearer $(cat "${R}/store/local-token")" \
    -d '{"fromTime":"2026-12-17T00:00:00Z","toTime":"2026-12-17T01:20:00Z"}' http://h/amai.v1.ObservationService/EraseRange || true)"
serve_stop
AFTER_ERASE="$(sqlite3 "${R}/store/amai.sqlite" 'SELECT COUNT(*) FROM observation')"
[ "${AFTER_ERASE}" -lt "${OBS}" ] && pass "erased after the commit: ${OBS} → ${AFTER_ERASE} observations" || fail "erase did nothing: ${erase}"
"${HOST}" adoption rollback --mode snapshot --data-dir "${R}/store" --swift-root "${R}" --json >"${WORK}/rb.json" \
    && pass "rollback (snapshot): $(json '"replayed %d deletion(s)" % d["tombstones_replayed"]' <"${WORK}/rb.json")" || fail "rollback: $(cat "${WORK}/rb.json")"
NOW_OBS="$(count "${R}/store/amai.sqlite" observation)"
[ "${NOW_OBS}" = "${AFTER_ERASE}" ] && pass "deleted data did not come back (${NOW_OBS} observations)" || fail "after the snapshot rollback: ${NOW_OBS} observations, ${AFTER_ERASE} after the erase"
[ "$("${HOST}" adoption fingerprint --file "${R}/store/amai.sqlite" | json 'd["schema_matches_v7"]')" = True ] && pass "v7 schema" || fail "schema"
swift_layout "${R}/store/amai.sqlite"
no_host_residue "${R}"

# 2b：接管之后不写入，按 reverse 回滚：逐表回到原状。
R="$(install reverse synth)"
"${HOST}" adoption run $(adopt_args "${R}") --json >/dev/null
serve_check "${R}" "$(count "${WORK}/reverse/original.sqlite" observation)"
serve_stop
"${HOST}" adoption rollback --data-dir "${R}/store" --swift-root "${R}" --json >/dev/null && pass "rollback (reverse)" || fail "rollback"
# export_file 除外：serve_check 期间 Host 的定时导出把合成库里的记忆写进了记忆目录，并记下导出的文件（接管之后的正常写入，回滚保留它）。
same_tables "${WORK}/reverse/original.sqlite" "${R}/store/amai.sqlite" export_file 2>"${WORK}/same.err" \
    && pass "back to the original, table by table (except the Host's export ledger)" || fail "differs from the original: $(cat "${WORK}/same.err" | tail -1)"
swift_layout "${R}/store/amai.sqlite" "${WORK}/reverse/original.sqlite"
no_host_residue "${R}"

echo
echo "== 3. upgrade killed at every checkpoint"
for cp in ${CHECKPOINTS}; do
    R="$(install "kill-${cp}" synth)"
    ORIG="${WORK}/kill-${cp}/original.sqlite"
    status=0
    AMAI_ADOPT_KILL_AT="${cp}" "${FAULT}" adoption run $(adopt_args "${R}") --json >/dev/null 2>&1 || status=$?
    problems=""
    [ "${status}" = 137 ] || problems="${problems} not-killed(${status})"
    if [ "${cp}" != preflight ] && [ "${cp}" != commit.done ]; then
        s=0
        "${HOST}" serve --config /dev/null --data-dir "${R}/store" --socket "${WORK}/k.sock" --listen off >/dev/null 2>&1 || s=$?
        [ "${s}" = 2 ] || problems="${problems} serve-did-not-refuse(${s})"
    fi
    out="$("${HOST}" adoption run $(adopt_args "${R}") --json 2>/dev/null || true)"
    outcome="$(echo "${out}" | json 'd.get("outcome")' 2>/dev/null || echo error)"
    if [ "${cp}" = commit.done ]; then
        [ "${outcome}" = already_host ] || problems="${problems} outcome=${outcome}"
    else
        [ "${outcome}" = adopted ] || problems="${problems} outcome=${outcome}"
    fi
    "${HOST}" adoption compare --before "${ORIG}" --after "${R}/store/amai.sqlite" >/dev/null 2>&1 || problems="${problems} not-equal"
    # 被杀的那一次的备份在恢复之后删掉，只剩已提交的一份。
    [ "$(adoption_backups "${R}")" = 1 ] || problems="${problems} backups=$(adoption_backups "${R}")"
    "${HOST}" adoption rollback --data-dir "${R}/store" --swift-root "${R}" --json >/dev/null 2>&1 || problems="${problems} rollback"
    same_tables "${ORIG}" "${R}/store/amai.sqlite" 2>/dev/null || problems="${problems} not-original-after-rollback"
    [ -z "${problems}" ] && pass "${cp}: killed, refused, recovered, adopted, equal, one backup, rolled back" || fail "${cp}:${problems}"
    rm -rf "${WORK}/kill-${cp}"
done

echo
if [ "${failures}" -gt 0 ]; then
    echo "✗ ${failures} check(s) failed"
    exit 1
fi
echo "✓ all three installation scenarios passed"
