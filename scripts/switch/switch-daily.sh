#!/usr/bin/env bash
#
# 日常实例的切换与升级，以及各自的回滚。步骤与需要人手操作的点见 docs/switch-to-host.md。
#
#   切换（一次性，2026-12-19 已完成）：从 <仓库>/.build/Amai.app（进程内的 v0.3 架构）换到 /Applications/Amai.app 并打开
#   Hub–Node 架构（hostReadPath）。
#   升级：/Applications/Amai.app 已是 Hub 模式时，换成更新的安装包（upgrade、upgrade-rollback）。数据库不动：新包的 Hub 照常
#   打开已接管的库；回滚换回原来的包即可，前提是新包没有新增数据库迁移（preflight 不检查这一点，发布前要确认）。
#
# 每一步是一个子命令，按顺序执行；会改东西的步骤先打印要做的事，要求输入 yes（或带 --yes）。--dry-run 只打印。
#
#   plan          打印全部步骤（缺省）
#   preflight     只读检查：安装包是正式变体、签名身份与日常实例相同、/Applications 里还没有 Amai.app、空间
#   quit          退出日常实例（只退出可执行文件在旧位置的那个进程），并列出还开着主数据库的 amai-mcp（需要你结束它们）
#   backup        scripts/switch/backup-daily.sh（在线备份；日常实例已退出时也一样）
#   install <App> 把安装包复制到 /Applications/Amai.app（ditto，保留签名）。已存在时拒绝
#   enable-host   在正式变体的偏好域（com.amai.app）里写 hostReadPath = YES
#   launch        打开 /Applications/Amai.app，等 Host 接管并就绪（host.json 出现、doctor 能连上）
#   tokens        给外部 MCP 客户端签发 Host 的令牌（claude-code 与 tunnel-client profile 里 --client 的名字）
#   mcp-config    把外部 MCP 配置里的 amai-mcp 路径改到 /Applications/Amai.app（tunnel-client profile；Claude Code 的 local 条目）
#   verify        只读验证：Host 状态、数量与备份时的对照、钥匙串条目名、经 amai-mcp 的一次 MCP 调用
#   rollback      退出新实例 → adoption rollback（reverse）→ 关闭 hostReadPath → 新包移出 /Applications → 恢复 MCP 配置 → 启动旧 App
#
#   upgrade-preflight <App>  只读检查：安装包是正式变体、带 amai-hub 与 amai-mcp、签名身份与已安装的 /Applications/Amai.app 相同
#   upgrade <App>  退出 /Applications/Amai.app → 备份（标签 pre-upgrade）→ 旧包移进备份目录（replaced-Amai.app）→ 安装新包；
#                  之后 launch、verify --backup <备份>
#   upgrade-rollback  退出新包 → 新包移进备份目录 → 放回 replaced-Amai.app → 启动。数据库、偏好与 MCP 配置都不动
#
# 选项（测试与非缺省布局用）：
#   --legacy-app <App>     旧的日常实例（缺省 <仓库>/.build/Amai.app）
#   --apps-dir <目录>      安装位置（缺省 /Applications）
#   --support <目录>       数据根目录（缺省 ~/Library/Application Support/Amai）
#   --domain <域>          偏好域（缺省 com.amai.app）
#   --home <目录>          找 ~/.config/tunnel-client 与 ~/.claude.json 的主目录（缺省 $HOME）
#   --tunnel-profile <名>  （缺省 amai）   --claude-project <路径>（缺省 <仓库>）   --claude-server <名>（缺省 amai）
#   --claude-bin <路径>    claude 命令（缺省 PATH 里的 claude）
#   --backup <目录>        rollback / verify / upgrade-rollback 用的备份（缺省：Amai-backups 下最新的 pre-host-switch-*，
#                          upgrade-rollback 是最新的 pre-upgrade-*）
#   --no-launch            rollback 结束时不启动旧 App
#   --yes                  不逐步确认      --dry-run  只打印
#
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
LEGACY_APP="${REPO}/.build/Amai.app"
APPS_DIR="/Applications"
SUPPORT="${HOME}/Library/Application Support/Amai"
DOMAIN="com.amai.app"
HOME_DIR="${HOME}"
TUNNEL_PROFILE="amai"
CLAUDE_PROJECT="${REPO}"
CLAUDE_SERVER="amai"
CLAUDE_BIN="$(command -v claude || true)"
BACKUP=""
LAUNCH_AFTER_ROLLBACK=1
YES=0
DRY_RUN=0

STEP="${1:-plan}"
[ $# -gt 0 ] && shift
ARG=""
case "${STEP}" in
    install|preflight|upgrade|upgrade-preflight)
        if [ $# -gt 0 ] && [ "${1#--}" = "$1" ]; then ARG="$1"; shift; fi
        ;;
esac
while [ $# -gt 0 ]; do
    case "$1" in
        --legacy-app) LEGACY_APP="$2"; shift 2 ;;
        --apps-dir) APPS_DIR="$2"; shift 2 ;;
        --support) SUPPORT="$2"; shift 2 ;;
        --domain) DOMAIN="$2"; shift 2 ;;
        --home) HOME_DIR="$2"; shift 2 ;;
        --tunnel-profile) TUNNEL_PROFILE="$2"; shift 2 ;;
        --claude-project) CLAUDE_PROJECT="$2"; shift 2 ;;
        --claude-server) CLAUDE_SERVER="$2"; shift 2 ;;
        --claude-bin) CLAUDE_BIN="$2"; shift 2 ;;
        --backup) BACKUP="$2"; shift 2 ;;
        --no-launch) LAUNCH_AFTER_ROLLBACK=0; shift ;;
        --yes) YES=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        *) echo "unknown argument $1" >&2; exit 2 ;;
    esac
done

NEW_APP="${APPS_DIR%/}/Amai.app"
STORE="${SUPPORT}/store"
LEGACY_MCP="${LEGACY_APP}/Contents/MacOS/amai-mcp"
NEW_MCP="${NEW_APP}/Contents/MacOS/amai-mcp"
# Hub 的程序名：amai-hub（项目结构重构阶段 5 改名；之前的包里是 amai-host）。
hub_of() { if [ -x "$1/Contents/MacOS/amai-hub" ]; then echo "$1/Contents/MacOS/amai-hub"; else echo "$1/Contents/MacOS/amai-host"; fi; }
NEW_HOST="$(hub_of "${NEW_APP}")"
TUNNEL_YAML="${HOME_DIR}/.config/tunnel-client/${TUNNEL_PROFILE}.yaml"
CLAUDE_JSON="${HOME_DIR}/.claude.json"

say() { printf '%s\n' "$*"; }
manual() { printf '\n  ▶ 需要你操作：%s\n\n' "$*"; }
run() { if [ "${DRY_RUN}" = 1 ]; then say "  (dry-run) $*"; else "$@"; fi; }
confirm() {
    say "$1"
    [ "${DRY_RUN}" = 1 ] && return 0
    [ "${YES}" = 1 ] && return 0
    printf '  继续？输入 yes：'
    read -r answer
    [ "${answer}" = yes ] || { say "  已取消"; exit 1; }
}

# 可执行文件路径正好是 <App>/Contents/MacOS/<name> 的进程。按路径找，不按进程名（两个 Amai 进程同名）。
pids_of() {
    local exe="$1" name
    name="$(basename "${exe}")"
    pgrep -x "${name}" 2>/dev/null | while read -r pid; do
        [ "$(ps -o comm= -p "${pid}" 2>/dev/null)" = "${exe}" ] && echo "${pid}"
    done
    return 0
}

# quit_app <App>：发 quit，等 30 秒；还在时报告，不强杀（强杀会让 Host 来不及优雅关闭）。
quit_app() {
    local app="$1" exe pids
    exe="${app}/Contents/MacOS/Amai"
    pids="$(pids_of "${exe}")"
    [ -n "${pids}" ] || { say "  ${app} 没有在运行"; return 0; }
    say "  退出 ${app}（pid ${pids//$'\n'/ }）"
    if [ "${DRY_RUN}" = 1 ]; then say "  (dry-run) osascript quit"; return 0; fi
    # 按路径退出：两个包的标识符相同（com.amai.app），按标识符退出可能退错。
    osascript -e "tell application \"${app}\" to quit" >/dev/null 2>&1 || true
    for _ in $(seq 60); do
        [ -z "$(pids_of "${exe}")" ] && break
        sleep 0.5
    done
    if [ -n "$(pids_of "${exe}")" ]; then
        say "✗ ${app} 30 秒内没有退出；请从菜单栏退出它，然后重新执行这一步" >&2
        exit 1
    fi
    # Hub（以及改名之前的包里的推理服务）随 App 退出（SIGTERM，宽限 25 秒）。
    for helper in amai-hub amai-host amai-inference; do
        for _ in $(seq 60); do
            [ -z "$(pids_of "${app}/Contents/MacOS/${helper}")" ] && break
            sleep 0.5
        done
    done
}

# 外部客户端启动的 amai-mcp（进程内模式会打开主数据库，接管的预检会因此拒绝）。
report_mcp_processes() {
    local exe="$1" pids
    pids="$(pids_of "${exe}")"
    if [ -n "${pids}" ]; then
        say "  还在运行的 ${exe}："
        for pid in ${pids}; do
            say "    pid ${pid}，父进程 $(ps -o ppid= -p "${pid}" | tr -d ' ')（$(ps -o comm= -p "$(ps -o ppid= -p "${pid}" | tr -d ' ')" 2>/dev/null)）"
        done
        manual "停止 tunnel-client（在你运行 tunnel-client run --profile ${TUNNEL_PROFILE} 的终端里 Ctrl-C），并退出正在使用 amai 这个 MCP 的 Claude Code 会话。之后重新执行这一步，直到这里没有进程。"
        return 1
    fi
    say "  没有正在运行的 ${exe}"
}

# latest_backup [标签]：Amai-backups 下这个标签最新的备份（缺省 pre-host-switch）。
latest_backup() {
    ls -1d "${SUPPORT%/Amai}/Amai-backups/${1:-pre-host-switch}-"* 2>/dev/null | sort | tail -1
}

# check_package <App>：正式变体、带 Hub 与 amai-mcp、签名有效。不通过时 ok=0。
check_package() {
    local pkg="$1" id variant
    [ -d "${pkg}" ] || { say "✗ ${pkg} 不存在"; exit 1; }
    id="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "${pkg}/Contents/Info.plist")"
    variant="$(/usr/libexec/PlistBuddy -c 'Print AmaiInstanceVariant' "${pkg}/Contents/Info.plist" 2>/dev/null || echo none)"
    say "  安装包：${id}，变体键 ${variant}，版本 $(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "${pkg}/Contents/Info.plist")"
    [ "${id}" = com.amai.app ] && [ "${variant}" = none ] || { say "✗ 安装包不是正式变体"; ok=0; }
    [ -x "$(hub_of "${pkg}")" ] || { say "✗ 安装包里没有 amai-hub"; ok=0; }
    [ -x "${pkg}/Contents/MacOS/amai-mcp" ] || { say "✗ 安装包里没有 amai-mcp"; ok=0; }
    codesign --verify --strict "${pkg}" 2>/dev/null || { say "✗ 安装包的签名无效"; ok=0; }
}

# compare_signing <正在用的 App> <安装包>：TCC 与钥匙串的授权按签名身份判断。
compare_signing() {
    local a b
    a="$(codesign -dv "$1" 2>&1 | grep -E '^(Authority|TeamIdentifier)=' | head -2 | tr '\n' ' ')"
    b="$(codesign -dv "$2" 2>&1 | grep -E '^(Authority|TeamIdentifier)=' | head -2 | tr '\n' ' ')"
    say "  日常实例的签名：${a}"
    say "  安装包的签名：  ${b}"
    if [ "${a}" = "${b}" ] && ! printf '%s' "${a}" | grep -q 'TeamIdentifier=not set'; then
        say "  ✓ 签名身份相同：屏幕录制、辅助功能与钥匙串的授权预计沿用"
    else
        say "  ⚠︎ 签名身份不同（或没有团队 ID）：换包后需要重新授权屏幕录制与辅助功能，钥匙串可能弹框"
    fi
}

# 外部客户端经 amai-mcp 拉起的转发进程（`amai-hub mcp` / `amai-host mcp`）。Hub 模式下它们不打开数据库，换包时不必结束：
# 已在运行的照常用旧文件（mv 不改 inode），新开的会话用新包。App 不在的那段时间里，它们可能按需启动一个 Hub，
# 新 App 的监管进程启动时会结束它（改名之前的 amai-host 也认）。
list_forwarders() {
    local app="$1" found=0
    for name in amai-hub amai-host; do
        for pid in $(pids_of "${app}/Contents/MacOS/${name}"); do
            case " $(ps -o args= -p "${pid}") " in *" mcp "*) found=1; say "  转发进程 pid ${pid}（${name} mcp，父进程 $(ps -o ppid= -p "${pid}" | tr -d ' ')）" ;; esac
        done
    done
    [ "${found}" = 1 ] && say "  （它们不需要结束；新开的 MCP 会话才会用新包）" || true
}

# tunnel-client profile 里经 amai-mcp 启动的客户端名（--client <名>）。
tunnel_clients() {
    [ -f "${TUNNEL_YAML}" ] || return 0
    grep -o 'amai-mcp[^"]*--client[ =][A-Za-z0-9._-]*' "${TUNNEL_YAML}" | sed 's/.*--client[ =]//' | sort -u
}
claude_client() {
    [ -f "${CLAUDE_JSON}" ] || return 0
    jq -r --arg p "${CLAUDE_PROJECT}" --arg s "${CLAUDE_SERVER}" \
        '(.projects[$p].mcpServers[$s].args // []) as $a | ($a | index("--client")) as $i | if $i == null then empty else $a[$i + 1] end' \
        "${CLAUDE_JSON}"
}

step_plan() {
    cat <<EOF
按顺序执行（每一步可以单独重跑）：
  0. scripts/switch/build-official.sh                 # 打正式变体的安装包（不安装）
  1. $0 preflight <安装包>
  2. $0 quit
  3. $0 backup
  4. $0 install <安装包>
  5. $0 enable-host
  6. $0 launch                                         # 首次启动时 Host 接管主数据库；可能出现钥匙串授权框
  7. $0 tokens
  8. $0 mcp-config                                     # 之后重启 tunnel-client
  9. $0 verify
回滚：$0 rollback

升级（/Applications/Amai.app 已是 Hub 模式）：
  0. scripts/switch/build-official.sh
  1. $0 upgrade-preflight <安装包>
  2. $0 upgrade <安装包>                                # 退出、备份、换包
  3. $0 launch
  4. $0 verify --backup <第 2 步的备份>
回滚：$0 upgrade-rollback
EOF
}

step_preflight() {
    local pkg="${ARG:-}" ok=1
    say "→ preflight"
    if [ -n "${pkg}" ]; then
        check_package "${pkg}"
        [ -d "${LEGACY_APP}" ] && compare_signing "${LEGACY_APP}" "${pkg}"
    else
        say "  （没有给出安装包：preflight <安装包> 会核对它）"
    fi
    [ -d "${LEGACY_APP}" ] && say "  旧 App：${LEGACY_APP}（$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "${LEGACY_APP}/Contents/Info.plist" 2>/dev/null)）" \
        || say "  ⚠︎ 没有找到旧 App ${LEGACY_APP}"
    [ ! -e "${NEW_APP}" ] || { say "✗ ${NEW_APP} 已经存在"; ok=0; }
    [ -d "${SUPPORT}" ] || { say "✗ ${SUPPORT} 不存在"; ok=0; }
    say "  偏好 ${DOMAIN} hostReadPath = $(defaults read "${DOMAIN}" hostReadPath 2>/dev/null || echo '（未设置）')"
    [ -f "${TUNNEL_YAML}" ] && say "  tunnel-client profile：${TUNNEL_YAML}（客户端：$(tunnel_clients | tr '\n' ' ')）" || say "  （没有 tunnel-client profile ${TUNNEL_YAML}）"
    local cc; cc="$(claude_client)"
    [ -n "${cc}" ] && say "  Claude Code MCP 条目 ${CLAUDE_SERVER}：客户端 ${cc}" || say "  （没有 Claude Code MCP 条目 ${CLAUDE_SERVER}）"
    [ "${ok}" = 1 ] || exit 1
    say "✓ preflight"
}

step_quit() {
    confirm "→ 退出日常实例 ${LEGACY_APP}"
    quit_app "${LEGACY_APP}"
    report_mcp_processes "${LEGACY_MCP}" || exit 1
    say "✓ 日常实例已退出"
}

step_backup() {
    say "→ backup"
    local args=(--support "${SUPPORT}" --app "${LEGACY_APP}" --defaults-domain "${DOMAIN}" --home "${HOME_DIR}"
        --tunnel-profile "${TUNNEL_PROFILE}" --claude-project "${CLAUDE_PROJECT}" --claude-server "${CLAUDE_SERVER}"
        --dest-root "${SUPPORT%/Amai}/Amai-backups")
    [ "${DRY_RUN}" = 1 ] && args+=(--dry-run)
    "${HERE}/backup-daily.sh" "${args[@]}"
}

step_install() {
    local pkg="${ARG:?install needs the package (.app)}"
    [ ! -e "${NEW_APP}" ] || { say "✗ ${NEW_APP} 已经存在；先把它移走"; exit 1; }
    [ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "${pkg}/Contents/Info.plist")" = com.amai.app ] || { say "✗ 不是正式变体"; exit 1; }
    confirm "→ 安装 ${pkg} → ${NEW_APP}"
    run ditto "${pkg}" "${NEW_APP}"
    [ "${DRY_RUN}" = 1 ] || codesign --verify --strict "${NEW_APP}"
    say "✓ 已安装（旧的 ${LEGACY_APP} 保留，回滚用）"
}

step_enable_host() {
    confirm "→ ${DOMAIN}: hostReadPath = YES"
    run defaults write "${DOMAIN}" hostReadPath -bool true
    say "✓ hostReadPath = $(defaults read "${DOMAIN}" hostReadPath 2>/dev/null || echo '?')"
}

step_launch() {
    [ -d "${NEW_APP}" ] || { say "✗ ${NEW_APP} 不存在"; exit 1; }
    [ -z "$(pids_of "${LEGACY_APP}/Contents/MacOS/Amai")" ] || { say "✗ 旧的日常实例还在运行"; exit 1; }
    confirm "→ 启动 ${NEW_APP}（首次启动时 Host 接管主数据库：先备份、演练、核对，数据量大时需要几分钟）"
    manual "如果出现钥匙串授权框（\"Amai 想要使用钥匙串中的机密信息\"或 security 想要访问 com.amai.host.*），选「始终允许」。如果系统要求屏幕录制或辅助功能授权，在系统设置里给 /Applications/Amai.app 打开。"
    run open "${NEW_APP}"
    [ "${DRY_RUN}" = 1 ] && return 0
    say "  等待 Host 就绪（最多 15 分钟）…"
    for _ in $(seq 900); do
        if [ -f "${STORE}/host.json" ] && "${NEW_HOST}" doctor --data-dir "${STORE}" >/dev/null 2>&1; then
            say "✓ Host 已就绪"
            "${NEW_HOST}" adoption status --data-dir "${STORE}" 2>/dev/null || true
            return 0
        fi
        sleep 1
    done
    say "✗ 15 分钟内 Host 没有就绪；查看 ${SUPPORT}/logs/host.log 与菜单栏里的状态" >&2
    exit 1
}

step_tokens() {
    say "→ 外部 MCP 客户端的令牌（Host 上每个客户端一个，写在 ${STORE}/mcp-tokens/<名>.token）"
    local clients
    clients="$( { claude_client; tunnel_clients; } | sort -u)"
    [ -n "${clients}" ] || { say "  没有找到外部客户端"; return 0; }
    for client in ${clients}; do
        local out="${STORE}/mcp-tokens/${client}.token"
        if [ -f "${out}" ]; then say "  ${client}：已有令牌"; continue; fi
        confirm "  签发 ${client} 的令牌"
        run "${NEW_HOST}" mcp-token issue --data-dir "${STORE}" --client "${client}" --out "${out}"
    done
    say "  授权范围（访问主体 external:mcp:<名>）随主数据库一起接管，不变"
}

step_mcp_config() {
    say "→ 外部 MCP 配置：${LEGACY_MCP} → ${NEW_MCP}"
    local bk="${BACKUP:-$(latest_backup)}"
    if [ -f "${TUNNEL_YAML}" ]; then
        if grep -qF "${LEGACY_MCP}" "${TUNNEL_YAML}"; then
            [ -n "${bk}" ] && [ -f "${bk}/external/tunnel-client-${TUNNEL_PROFILE}.yaml" ] || say "  ⚠︎ 备份里没有这个 profile 的副本"
            confirm "  改写 ${TUNNEL_YAML}"
            if [ "${DRY_RUN}" = 0 ]; then
                local tmp="${TUNNEL_YAML}.switch-tmp"
                # 只替换 amai-mcp 的路径，其余原样；文件权限不变（cp -p 之后再写内容）。
                cp -p "${TUNNEL_YAML}" "${tmp}"
                LEGACY="${LEGACY_MCP}" NEW="${NEW_MCP}" perl -pe 's/\Q$ENV{LEGACY}\E/$ENV{NEW}/g' "${TUNNEL_YAML}" > "${tmp}"
                mv "${tmp}" "${TUNNEL_YAML}"
            fi
            say "  ✓ tunnel-client profile ${TUNNEL_PROFILE}"
            manual "重启 tunnel-client（在它的终端里 Ctrl-C，再 tunnel-client run --profile ${TUNNEL_PROFILE}）：它只在启动时读 profile。"
        else
            say "  tunnel-client profile 里没有 ${LEGACY_MCP}（已经改过，或指向别处），不动"
        fi
    fi
    local entry
    entry="$( [ -f "${CLAUDE_JSON}" ] && jq -c --arg p "${CLAUDE_PROJECT}" --arg s "${CLAUDE_SERVER}" '.projects[$p].mcpServers[$s] // empty' "${CLAUDE_JSON}" || true)"
    if [ -n "${entry}" ]; then
        if [ "$(printf '%s' "${entry}" | jq -r '.command')" = "${LEGACY_MCP}" ]; then
            local updated
            updated="$(printf '%s' "${entry}" | jq -c --arg c "${NEW_MCP}" '.command = $c')"
            confirm "  Claude Code：${CLAUDE_SERVER}（local，${CLAUDE_PROJECT}）→ ${updated}"
            [ -n "${CLAUDE_BIN}" ] || { say "✗ 找不到 claude 命令"; exit 1; }
            if [ "${DRY_RUN}" = 0 ]; then
                (cd "${CLAUDE_PROJECT}" && "${CLAUDE_BIN}" mcp remove "${CLAUDE_SERVER}" -s local >/dev/null \
                    && "${CLAUDE_BIN}" mcp add-json "${CLAUDE_SERVER}" "${updated}" -s local >/dev/null)
            fi
            say "  ✓ Claude Code MCP 条目 ${CLAUDE_SERVER}（新开的会话生效）"
        else
            say "  Claude Code 的 ${CLAUDE_SERVER} 不指向 ${LEGACY_MCP}，不动"
        fi
    fi
}

step_verify() {
    say "→ verify（只读）"
    local bk="${BACKUP:-$(latest_backup)}" fail=0
    say "  App：$(pids_of "${NEW_APP}/Contents/MacOS/Amai" | head -1 | sed 's/^/pid /')"
    local serve=""
    for pid in $(pids_of "${NEW_HOST}"); do
        case " $(ps -o args= -p "${pid}") " in *" serve "*) serve="${pid}" ;; esac
    done
    if [ -n "${serve}" ]; then say "  Hub：pid ${serve}（${NEW_HOST} serve）"; else say "  ✗ 没有从 ${NEW_HOST} 运行的 Hub"; fail=1; fi
    "${NEW_HOST}" adoption status --data-dir "${STORE}" 2>/dev/null | sed 's/^/  /' || true
    local status
    if status="$("${NEW_HOST}" doctor --json --data-dir "${STORE}" 2>/dev/null)"; then
        say "  Host $(printf '%s' "${status}" | jq -r '.version')：感知 $(printf '%s' "${status}" | jq -r '.store.captures') 次，感知数据 $(printf '%s' "${status}" | jq -r '.store.observations') 条，图像 $(printf '%s' "${status}" | jq -r '.store.images') 张，完整性问题 $(printf '%s' "${status}" | jq -r '.integrity_problems | length') 个"
        if [ -n "${bk}" ] && [ -f "${bk}/manifest.txt" ]; then
            local before after
            before="$(sed -n 's/^  capture: //p' "${bk}/manifest.txt")"
            after="$(printf '%s' "${status}" | jq -r '.store.captures')"
            say "  感知次数：备份时 ${before}，现在 ${after}（现在应 ≥ 备份时，除非期间删除过时间段或过了保留期）"
            [ -z "${before}" ] || [ "${before}" = - ] || [ "${after}" -ge "${before}" ] || { say "  ✗ 感知次数比备份时少"; fail=1; }
        fi
        printf '%s' "${status}" | jq -r '.jobs[] | "  任务 \(.name)：\(.runs) 次，失败 \(.failures)，最近 \(.last_result // "-")"'
    else
        say "  ✗ $(basename "${NEW_HOST}") doctor 连不上 Hub"; fail=1
    fi
    if [ -n "${bk}" ] && [ -f "${bk}/keychain-inventory.tsv" ]; then
        local now; now="$(mktemp)"
        "${HERE}/backup-daily.sh" --keychain-only "${now}" >/dev/null
        if diff <(grep '^present' "${bk}/keychain-inventory.tsv" | cut -f2) <(grep '^present' "${now}" | cut -f2) | grep '^<' >/dev/null; then
            say "  ✗ 切换前存在的钥匙串条目现在不见了："; diff <(grep '^present' "${bk}/keychain-inventory.tsv" | cut -f2) <(grep '^present' "${now}" | cut -f2) | grep '^<' | sed 's/^/    /'; fail=1
        else
            say "  ✓ 切换前的钥匙串条目都还在（新增：$(diff <(grep '^present' "${bk}/keychain-inventory.tsv" | cut -f2) <(grep '^present' "${now}" | cut -f2) | grep -c '^>' || true) 个）"
        fi
        rm -f "${now}"
    fi
    # 一次真实的 MCP 调用：initialize + tools/list（只读），经新包里的 amai-mcp 转发给 Hub。
    # 非交互的 bash 把后台命令的标准输入换成 /dev/null，所以要显式写 0<&0，请求才能经管道到达 amai-mcp。
    local client; client="$(claude_client)"; client="${client:-claude-code}"
    if [ -x "${NEW_MCP}" ]; then
        local reply
        reply="$(printf '%s\n%s\n%s\n' \
            '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"amai-switch-verify","version":"1"}}}' \
            '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
            '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | ( "${NEW_MCP}" --client "${client}" 0<&0 2>/dev/null & pid=$!; sleep 8; kill "${pid}" 2>/dev/null ) || true)"
        local tools; tools="$(printf '%s\n' "${reply}" | jq -r 'select(.id == 2) | .result.tools | length' 2>/dev/null | head -1)"
        if [ -n "${tools}" ] && [ "${tools}" -gt 0 ] 2>/dev/null; then
            say "  ✓ amai-mcp --client ${client}：tools/list 返回 ${tools} 个工具"
        else
            say "  ✗ amai-mcp --client ${client} 没有返回工具列表（令牌？Host？）"; fail=1
        fi
    fi
    manual "在 App 里看：活动页最近的活动、记忆页最近的记忆、助手问一个问题、菜单栏的状态；删除一段测试时间段（例如刚才 1 分钟）后确认它从活动与屏幕记录里消失。"
    [ "${fail}" = 0 ] && say "✓ verify" || { say "✗ verify 有失败项"; exit 1; }
}

step_rollback() {
    local bk="${BACKUP:-$(latest_backup)}"
    say "→ rollback（备份：${bk:-没有找到}）"
    confirm "  将：退出 ${NEW_APP} → amai-host adoption rollback --mode reverse → hostReadPath = NO → ${NEW_APP} 移进备份目录 → 恢复外部 MCP 配置 → 启动 ${LEGACY_APP}"
    quit_app "${NEW_APP}"
    report_mcp_processes "${NEW_MCP}" || exit 1
    # Host 停下之后才能回滚（拿不到数据目录的锁时以退出码 3 拒绝）。
    if [ -x "${NEW_HOST}" ] && [ -f "${STORE}/host-adoption.json" ]; then
        run "${NEW_HOST}" adoption rollback --data-dir "${STORE}" --mode reverse
    else
        say "  没有已提交的接管（或新包不在），跳过 adoption rollback"
    fi
    run defaults write "${DOMAIN}" hostReadPath -bool false
    if [ -d "${NEW_APP}" ]; then
        local aside="${bk:-${SUPPORT%/Amai}/Amai-backups}/rolled-back-$(date +%Y%m%d-%H%M%S)-Amai.app"
        run mv "${NEW_APP}" "${aside}"
        say "  新包移到 ${aside}"
    fi
    # 外部 MCP 配置：用备份里的副本。
    if [ -n "${bk}" ] && [ -f "${bk}/external/tunnel-client-${TUNNEL_PROFILE}.yaml" ]; then
        run cp -p "${bk}/external/tunnel-client-${TUNNEL_PROFILE}.yaml" "${TUNNEL_YAML}"
        say "  ✓ tunnel-client profile 已恢复"
        manual "重启 tunnel-client。"
    fi
    if [ -n "${bk}" ] && [ -f "${bk}/external/claude-code-${CLAUDE_SERVER}.json" ]; then
        local server; server="$(jq -c '.server' "${bk}/external/claude-code-${CLAUDE_SERVER}.json")"
        if [ "${DRY_RUN}" = 0 ]; then
            (cd "${CLAUDE_PROJECT}" && { "${CLAUDE_BIN}" mcp remove "${CLAUDE_SERVER}" -s local >/dev/null 2>&1 || true; } \
                && "${CLAUDE_BIN}" mcp add-json "${CLAUDE_SERVER}" "${server}" -s local >/dev/null)
        else
            say "  (dry-run) claude mcp add-json ${CLAUDE_SERVER} ${server} -s local"
        fi
        say "  ✓ Claude Code MCP 条目已恢复"
    fi
    local legacy="${LEGACY_APP}"
    if [ ! -d "${legacy}" ] && [ -n "${bk}" ] && [ -d "${bk}/app/Amai.app" ]; then
        say "  ${LEGACY_APP} 不在了，用备份里的副本 ${bk}/app/Amai.app"
        legacy="${bk}/app/Amai.app"
    fi
    if [ "${LAUNCH_AFTER_ROLLBACK}" = 1 ]; then
        run open "${legacy}"
        say "✓ 已回滚并启动 ${legacy}"
    else
        say "✓ 已回滚（没有启动旧 App）"
    fi
}

agent_version() {
    local agent="$1/Contents/MacOS/amai-agent"
    if [ -x "${agent}" ]; then "${agent}" --version 2>/dev/null | awk '{print $NF}'; else echo "没有"; fi
}

step_upgrade_preflight() {
    local pkg="${ARG:?upgrade-preflight needs the package (.app)}" ok=1
    say "→ upgrade-preflight"
    check_package "${pkg}"
    [ -d "${NEW_APP}" ] || { say "✗ ${NEW_APP} 不存在（第一次切换用 preflight / install）"; exit 1; }
    say "  已安装：${NEW_APP}（$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "${NEW_APP}/Contents/Info.plist")，Hub：$(basename "${NEW_HOST}")）"
    # 附带的 Amai Agent 的版本号决定装在本机的那一份要不要更新：包里的较旧时照样能换，但要让人看见。
    say "  附带的 Amai Agent：安装包 $(agent_version "${pkg}")，已安装 $(agent_version "${NEW_APP}")"
    compare_signing "${NEW_APP}" "${pkg}"
    [ -f "${STORE}/host-adoption.json" ] || [ -f "${STORE}/host.json" ] || say "  ⚠︎ ${STORE} 里没有 Hub 的运行文件：已安装的 App 可能还不是 Hub 模式"
    list_forwarders "${NEW_APP}"
    [ "${ok}" = 1 ] || exit 1
    say "✓ upgrade-preflight"
}

step_upgrade() {
    local pkg="${ARG:?upgrade needs the package (.app)}" ok=1
    check_package "${pkg}"
    [ "${ok}" = 1 ] || exit 1
    [ -d "${NEW_APP}" ] || { say "✗ ${NEW_APP} 不存在"; exit 1; }
    confirm "→ 退出 ${NEW_APP} → 备份（pre-upgrade）→ 旧包移进备份目录 → 安装 ${pkg}"
    quit_app "${NEW_APP}"
    list_forwarders "${NEW_APP}"
    local args=(--support "${SUPPORT}" --app "${NEW_APP}" --defaults-domain "${DOMAIN}" --home "${HOME_DIR}" --label pre-upgrade
        --tunnel-profile "${TUNNEL_PROFILE}" --claude-project "${CLAUDE_PROJECT}" --claude-server "${CLAUDE_SERVER}"
        --dest-root "${SUPPORT%/Amai}/Amai-backups")
    [ "${DRY_RUN}" = 1 ] && args+=(--dry-run)
    "${HERE}/backup-daily.sh" "${args[@]}"
    local bk; bk="$(latest_backup pre-upgrade)"
    if [ "${DRY_RUN}" = 1 ]; then say "  (dry-run) mv ${NEW_APP} <备份>/replaced-Amai.app；ditto ${pkg} ${NEW_APP}"; return 0; fi
    [ -n "${bk}" ] && [ -d "${bk}" ] || { say "✗ 没有找到刚才的备份"; exit 1; }
    # 原样移走（同一个卷上 mv 不复制），回滚时放回的就是原来的包。
    mv "${NEW_APP}" "${bk}/replaced-Amai.app"
    ditto "${pkg}" "${NEW_APP}"
    codesign --verify --strict "${NEW_APP}"
    say "✓ 已换包；原来的包在 ${bk}/replaced-Amai.app"
    say "  下一步：$0 launch，然后 $0 verify --backup \"${bk}\""
}

step_upgrade_rollback() {
    local bk="${BACKUP:-$(latest_backup pre-upgrade)}"
    [ -n "${bk}" ] && [ -d "${bk}/replaced-Amai.app" ] || { say "✗ 备份 ${bk:-（没有找到）} 里没有 replaced-Amai.app"; exit 1; }
    confirm "→ upgrade-rollback：退出 ${NEW_APP} → 移进 ${bk} → 放回 ${bk}/replaced-Amai.app → 启动（数据库、偏好与 MCP 配置不动）"
    quit_app "${NEW_APP}"
    if [ -d "${NEW_APP}" ]; then
        run mv "${NEW_APP}" "${bk}/rolled-back-$(date +%Y%m%d-%H%M%S)-Amai.app"
    fi
    run mv "${bk}/replaced-Amai.app" "${NEW_APP}"
    [ "${DRY_RUN}" = 1 ] || codesign --verify --strict "${NEW_APP}"
    if [ "${LAUNCH_AFTER_ROLLBACK}" = 1 ]; then
        run open "${NEW_APP}"
        say "✓ 已换回原来的包并启动"
    else
        say "✓ 已换回原来的包（没有启动）"
    fi
}

case "${STEP}" in
    plan) step_plan ;;
    preflight) step_preflight ;;
    quit) step_quit ;;
    backup) step_backup ;;
    install) step_install ;;
    enable-host) step_enable_host ;;
    launch) step_launch ;;
    tokens) step_tokens ;;
    mcp-config) step_mcp_config ;;
    verify) step_verify ;;
    rollback) step_rollback ;;
    upgrade-preflight) step_upgrade_preflight ;;
    upgrade) step_upgrade ;;
    upgrade-rollback) step_upgrade_rollback ;;
    *) echo "unknown step ${STEP}" >&2; sed -n '2,42p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
