#!/usr/bin/env bash
#
# 观察期的一次采样（docs/switch-to-host.md「观察期」）。只读：不打开任何数据库文件，Hub 的数字经它自己的状态接口取。
#
# 每次运行往 <输出目录>/samples.jsonl 追加一行 JSON：
#   - 进程：App、Hub（`amai-hub serve`）、amai-inference（只有改名之前的包有）（按 /Applications/Amai.app 里的可执行文件路径找）的 phys_footprint（footprint，
#     取不到时 vmmap --summary）、RSS、累计 CPU 时间、能耗（top 的 POWER 列，两次采样取第二次）；
#   - 磁盘：数据根目录、store/、图像、发件箱、logs/、记忆目录、Amai-backups、接管备份与 Hub 定时备份的占用（du）；
#   - Hub：StatusService.GetStatus（记忆生成：是否运行、最近一次的结论与错误类别、本进程的运行次数、连续失败数、待补做；
#     隐私分类队列；设备与墓碑）与 `amai-hub doctor --json`（各后台任务的运行与失败次数、存储计数、发件流积压、缺口、备份）。
#     doctor 每次会做一次 quick_check（耗时随库的大小增长，记在 doctor_ms 里）；--no-doctor 跳过；
#   - 电源：pmset -g batt 的电量与电源。
# Hub 不在时只记进程与磁盘。凭据：读 <store>/local-token（Hub 给本机命令行用的 owner 令牌）连本机 socket，与 amai-hub doctor 相同。
#
# 用法：
#   scripts/switch/observe.sh [--app /Applications/Amai.app] [--support <目录>] [--out <目录>] [--no-doctor] [--home <目录>]
#     --out 缺省 ~/Library/Application Support/Amai-observation
#   scripts/switch/observe-report.sh [--out <目录>]     # 汇总成观察期报告的表格
#   每小时一次：scripts/switch/com.amai.observe.plist（launchd 运行复制到输出目录的副本，安装方法见它的文件头）
#
set -euo pipefail

APP="/Applications/Amai.app"
SUPPORT="${HOME}/Library/Application Support/Amai"
OUT="${HOME}/Library/Application Support/Amai-observation"
DOCTOR=1
HOME_DIR="${HOME}"
while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP="$2"; shift 2 ;;
        --support) SUPPORT="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        --no-doctor) DOCTOR=0; shift ;;
        --home) HOME_DIR="$2"; shift 2 ;;
        -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument $1" >&2; exit 2 ;;
    esac
done
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:${PATH}"
STORE="${SUPPORT}/store"
# 项目结构重构（docs/project-structure-plan.md 阶段 5）把 amai-host 改名为 amai-hub；改名之前的包里仍是 amai-host。
# 样本里的角色名保持 amai-host，前后的样本可以接着比。
HOST_BIN="${APP}/Contents/MacOS/amai-hub"
[ -x "${HOST_BIN}" ] || HOST_BIN="${APP}/Contents/MacOS/amai-host"
mkdir -p -m 700 "${OUT}"

# 第二个参数是子命令：同一个可执行文件还以 `mcp` 子命令跑外部 MCP 客户端的转发进程，Hub 本身是 `serve`。
pid_of() {
    local exe="$1" sub="${2:-}" name
    name="$(basename "${exe}")"
    for pid in $(pgrep -x "${name}" 2>/dev/null); do
        [ "$(ps -o comm= -p "${pid}" 2>/dev/null)" = "${exe}" ] || continue
        if [ -n "${sub}" ]; then
            case " $(ps -o args= -p "${pid}" 2>/dev/null | cut -c $(( ${#exe} + 1 ))-) " in *" ${sub} "*) ;; *) continue ;; esac
        fi
        echo "${pid}"; return
    done
    return 0
}

# phys_footprint（字节）：footprint 对自己的进程不需要 sudo；不行时用 vmmap 的摘要。
footprint_bytes() {
    local pid="$1" line
    if line="$(footprint -p "${pid}" 2>/dev/null | grep -m1 -E 'phys_footprint:|Footprint:')"; then
        :
    else
        line="$(vmmap --summary "${pid}" 2>/dev/null | grep -m1 'Physical footprint:' || true)"
    fi
    # 形如 "123 MB" / "1.2 GB" / "456 KB"。
    printf '%s\n' "${line}" | grep -oE '[0-9.]+ ?[KMG]B' | head -1 | awk '{
        v=$1; u=$2; if (u=="") { u=substr(v, length(v)-1); v=substr(v, 1, length(v)-2) }
        m = (u=="KB") ? 1024 : (u=="MB") ? 1048576 : (u=="GB") ? 1073741824 : 1
        printf "%d", v * m }'
}

# ps 的 TIME 列（[[dd-]hh:]mm:ss.cc）→ 秒。
cpu_seconds() {
    ps -o time= -p "$1" 2>/dev/null | awk '{
        n = split($1, p, ":"); s = 0
        for (i = 1; i <= n; i++) { f = p[i]; if (i == 1 && index(f, "-")) { split(f, d, "-"); s = d[1] * 86400; f = d[2] } s = s * 60 + f }
        printf "%.2f", s }'
}

power() {
    top -l 2 -s 1 -pid "$1" -stats pid,power 2>/dev/null | awk -v p="$1" '$1 == p { v = $2 } END { print (v == "" ? "null" : v) }'
}

process_json() {
    local role="$1" exe="$2" sub="${3:-}" pid
    pid="$(pid_of "${exe}" "${sub}")"
    if [ -z "${pid}" ]; then
        jq -n --arg r "${role}" '{role: $r, running: false}'
        return
    fi
    jq -n --arg r "${role}" --argjson pid "${pid}" --arg fp "$(footprint_bytes "${pid}")" \
        --arg rss "$(ps -o rss= -p "${pid}" | tr -d ' ')" --arg cpu "$(cpu_seconds "${pid}")" --arg pw "$(power "${pid}")" \
        --arg started "$(ps -o lstart= -p "${pid}")" \
        '{role: $r, running: true, pid: $pid, phys_footprint: ($fp | tonumber? // null), rss_kb: ($rss | tonumber? // null),
          cpu_seconds: ($cpu | tonumber? // null), power: ($pw | tonumber? // null), started: $started}'
}

du_kb() { if [ -e "$1" ]; then du -sk "$1" 2>/dev/null | awk '{print $1}'; else echo null; fi; }

memory_dir="$(/usr/bin/plutil -extract memory.root raw -o - "${SUPPORT}/config.json" 2>/dev/null || echo "~/.amai/memory")"
case "${memory_dir}" in "~"*) memory_dir="${HOME_DIR}${memory_dir#\~}" ;; esac

disk="$(jq -n \
    --arg support "$(du_kb "${SUPPORT}")" --arg store "$(du_kb "${STORE}")" --arg blobs "$(du_kb "${STORE}/blobs")" \
    --arg db "$(du_kb "${STORE}/amai.sqlite")" --arg wal "$(du_kb "${STORE}/amai.sqlite-wal")" \
    --arg outbox "$(du_kb "${SUPPORT}/outbox")" --arg logs "$(du_kb "${SUPPORT}/logs")" --arg memory "$(du_kb "${memory_dir}")" \
    --arg backups "$(du_kb "${SUPPORT%/Amai}/Amai-backups")" --arg adoption "$(du_kb "${STORE}-adoption-backups")" \
    --arg scheduled "$(du_kb "${STORE}-backups")" \
    '{support_kb: ($support|tonumber? // null), store_kb: ($store|tonumber? // null), blobs_kb: ($blobs|tonumber? // null),
      database_kb: ($db|tonumber? // null), wal_kb: ($wal|tonumber? // null), outbox_kb: ($outbox|tonumber? // null),
      logs_kb: ($logs|tonumber? // null), memory_kb: ($memory|tonumber? // null), backups_kb: ($backups|tonumber? // null),
      adoption_backups_kb: ($adoption|tonumber? // null), scheduled_backups_kb: ($scheduled|tonumber? // null)}')"

# Host 的状态（经本机 socket；不打开数据库文件）。
host_status="null"
doctor="null"
doctor_ms="null"
if [ -f "${STORE}/host.json" ] && [ -f "${STORE}/local-token" ]; then
    socket="$(jq -r '.socket // empty' "${STORE}/host.json" 2>/dev/null)"
    socket="${socket:-${STORE}/host.sock}"
    token="$(tr -d '[:space:]' < "${STORE}/local-token")"
    if reply="$(curl -s --max-time 20 --unix-socket "${socket}" -H 'Content-Type: application/json' -H 'Amai-Protocol-Version: 1' \
        -H "Authorization: Bearer ${token}" -d '{}' http://amai-host/amai.v1.StatusService/GetStatus 2>/dev/null)" \
        && printf '%s' "${reply}" | jq -e '.memoryGeneration or .hostTime' >/dev/null 2>&1; then
        host_status="$(printf '%s' "${reply}" | jq -c '{memory_generation: .memoryGeneration, privacy_classification: .privacyClassification,
            deferred_recognitions: .deferredRecognitions, latest_tombstone_seq: .latestTombstoneSeq,
            devices: [(.devices // [])[] | {platform, last_seen_time: .lastSeenTime, behind_tombstones: .behindTombstones, gaps}]}')"
    fi
    unset token
    if [ "${DOCTOR}" = 1 ] && [ -x "${HOST_BIN}" ]; then
        t0="$(python3 -c 'import time; print(int(time.time()*1000))')"
        if d="$("${HOST_BIN}" doctor --json --data-dir "${STORE}" 2>/dev/null)"; then
            doctor="$(printf '%s' "${d}" | jq -c '{version, started_at, integrity_problems: (.integrity_problems | length), store, counters,
                gaps, pending_regenerations, memory_generation_running,
                jobs: [.jobs[] | {name, runs, failures, last_result, last_error_category}],
                streams: [(.devices // [])[] | .streams[]? | {id, backlog, holes}],
                backup: {count: .backup.count, latest: .backup.latest}}')"
        fi
        doctor_ms="$(( $(python3 -c 'import time; print(int(time.time()*1000))') - t0 ))"
    fi
fi

battery="$(pmset -g batt 2>/dev/null | awk 'NR==1 { gsub(/^Now drawing from /, ""); gsub(/\x27/, ""); src=$0 }
    NR==2 { match($0, /[0-9]+%/); pct=substr($0, RSTART, RLENGTH-1) } END { printf "{\"source\": \"%s\", \"percent\": %s}", src, (pct == "" ? "null" : pct) }')"

jq -nc \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson app "$(process_json app "${APP}/Contents/MacOS/Amai")" \
    --argjson host "$(process_json amai-host "${HOST_BIN}" serve)" \
    --argjson inference "$(process_json amai-inference "${APP}/Contents/MacOS/amai-inference")" \
    --argjson disk "${disk}" --argjson status "${host_status}" --argjson doctor "${doctor}" --argjson doctor_ms "${doctor_ms}" \
    --argjson battery "${battery}" \
    '{at: $at, processes: [$app, $host, $inference], disk: $disk, host_status: $status, doctor: $doctor, doctor_ms: $doctor_ms, battery: $battery}' \
    >> "${OUT}/samples.jsonl"
tail -1 "${OUT}/samples.jsonl"
