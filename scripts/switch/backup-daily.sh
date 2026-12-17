#!/usr/bin/env bash
#
# 切换日常实例之前的在线备份（docs/switch-to-host.md「备份」）。日常实例在运行时也可以执行：
#
#   - 主数据库与 index/ 里的 SQLite（记忆索引、助手对话记录与检索索引）、发件箱：`sqlite3 .backup`（在线一致的快照），
#     之后在副本上做 quick_check，并记下几张表的行数（只读副本，不打开原库之外的任何东西）；
#   - 其余文件（图像 store/blobs、原始缓冲 raw/、config.json、旧版 extracted/ 等）：APFS clone（cp -c，写时复制，几乎不占空间）；
#     不是 APFS 时退回普通复制；
#   - 记忆目录（config.json 的 memory.root，缺省 ~/.amai/memory）：clone；
#   - App 的偏好设置（defaults export，含 hostReadPath 等开关）；
#   - 外部 MCP 配置的副本：tunnel-client 的 profile（~/.config/tunnel-client/<profile>.yaml）与 Claude Code 里本仓库 local 作用域的
#     MCP 条目（~/.claude.json 的 .projects[<仓库>].mcpServers.<名字>，只取这一条）；
#   - 钥匙串：**不导出任何值**。只用 `security find-generic-password -s <服务名>`（不带 -g / -w，不读密码、不弹授权框）记下
#     哪些服务名存在、账户名是什么，切换后用 `--keychain-only` 再跑一次核对；
#   - 正在用的 App（缺省 .build/Amai.app）：clone 一份，记下版本与签名身份；
#   - 清单：每个文件的 SHA-256（SHA256SUMS）与 manifest.txt。
#
# 备份目录 <dest-root>/<label>-<时间>/，权限 0700（里面有凭据之外的全部个人数据，tunnel-client 的 profile 也可能含密钥）。
# 脚本不改动、不删除源数据；不打开源数据库之外的任何数据库（.backup 经 SQLite 自己的锁读取，不阻塞写入方）。
#
# 用法：
#   scripts/switch/backup-daily.sh [选项]
#     --support <目录>        App 的数据根目录（缺省 ~/Library/Application Support/Amai）
#     --memory <目录>         记忆目录（缺省读 config.json 的 memory.root，没有时 ~/.amai/memory）
#     --dest-root <目录>      备份放在哪里（缺省 ~/Library/Application Support/Amai-backups）
#     --label <名字>          备份目录名的前缀（缺省 pre-host-switch）
#     --app <App>             正在用的 App（缺省 <仓库>/.build/Amai.app；none 表示不备份 App）
#     --defaults-domain <域>  偏好域（缺省 com.amai.app；none 表示跳过）
#     --home <目录>           找 ~/.config/tunnel-client 与 ~/.claude.json 用的主目录（缺省 $HOME）
#     --tunnel-profile <名字> tunnel-client 的 profile（缺省 amai；none 表示跳过）
#     --claude-project <路径> Claude Code 里 MCP 条目所属的项目（缺省 <仓库>）；--claude-server <名字>（缺省 amai）
#     --keychain-prefixes "<前缀> …"  要核对的钥匙串服务名前缀（缺省 "com.amai.app com.amai.host"；none 表示跳过）
#     --keychain-only <文件>  只做钥匙串核对，写到这个文件（切换后核对用），不备份数据
#     --dry-run               只打印将要做的事
#
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
SUPPORT="${HOME}/Library/Application Support/Amai"
MEMORY=""
DEST_ROOT="${HOME}/Library/Application Support/Amai-backups"
LABEL="pre-host-switch"
APP="${REPO}/.build/Amai.app"
DOMAIN="com.amai.app"
HOME_DIR="${HOME}"
TUNNEL_PROFILE="amai"
CLAUDE_PROJECT="${REPO}"
CLAUDE_SERVER="amai"
KEYCHAIN_PREFIXES="com.amai.app com.amai.host"
KEYCHAIN_ONLY=""
DRY_RUN=0

usage() { sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
while [ $# -gt 0 ]; do
    case "$1" in
        --support) SUPPORT="$2"; shift 2 ;;
        --memory) MEMORY="$2"; shift 2 ;;
        --dest-root) DEST_ROOT="$2"; shift 2 ;;
        --label) LABEL="$2"; shift 2 ;;
        --app) APP="$2"; shift 2 ;;
        --defaults-domain) DOMAIN="$2"; shift 2 ;;
        --home) HOME_DIR="$2"; shift 2 ;;
        --tunnel-profile) TUNNEL_PROFILE="$2"; shift 2 ;;
        --claude-project) CLAUDE_PROJECT="$2"; shift 2 ;;
        --claude-server) CLAUDE_SERVER="$2"; shift 2 ;;
        --keychain-prefixes) KEYCHAIN_PREFIXES="$2"; shift 2 ;;
        --keychain-only) KEYCHAIN_ONLY="$2"; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage ;;
        *) echo "unknown argument $1" >&2; usage ;;
    esac
done

log() { printf '%s\n' "$*"; }
run() { if [ "${DRY_RUN}" = 1 ]; then log "  (dry-run) $*"; else "$@"; fi; }

# App 与 Host 写入的钥匙串条目名（AmaiCloud.KeychainStore、host/internal/secrets）。账户：API Key 是 api-key，ChatGPT 是 credential。
KEYCHAIN_NAMES="anthropic openai chatgpt.credential chatgpt.host-id"

# 只记服务名与账户是否存在：不带 -g / -w，security 不读取密码，也就不会弹出授权框。
keychain_inventory() {
    local out="$1"
    : > "${out}"
    [ "${KEYCHAIN_PREFIXES}" = none ] && { echo "skipped" >> "${out}"; return; }
    for prefix in ${KEYCHAIN_PREFIXES}; do
        for name in ${KEYCHAIN_NAMES}; do
            local service="${prefix}.${name}"
            if attrs="$(security find-generic-password -s "${service}" 2>/dev/null)"; then
                account="$(printf '%s\n' "${attrs}" | sed -n 's/.*"acct"<blob>="\(.*\)"/\1/p' | head -1)"
                printf 'present\t%s\t%s\n' "${service}" "${account}" >> "${out}"
            else
                printf 'absent\t%s\t-\n' "${service}" >> "${out}"
            fi
        done
    done
    # 设备密钥（HostReadPathSetting）：服务名固定、账户是 socket 路径。
    for service in "Amai Host Client"; do
        if security find-generic-password -s "${service}" >/dev/null 2>&1; then
            printf 'present\t%s\t(socket path)\n' "${service}" >> "${out}"
        else
            printf 'absent\t%s\t-\n' "${service}" >> "${out}"
        fi
    done
}

if [ -n "${KEYCHAIN_ONLY}" ]; then
    keychain_inventory "${KEYCHAIN_ONLY}"
    cat "${KEYCHAIN_ONLY}"
    exit 0
fi

[ -d "${SUPPORT}" ] || { echo "✗ ${SUPPORT} does not exist" >&2; exit 1; }
DB="${SUPPORT}/store/amai.sqlite"

if [ -z "${MEMORY}" ]; then
    MEMORY="$(/usr/bin/plutil -extract memory.root raw -o - "${SUPPORT}/config.json" 2>/dev/null || true)"
    [ -n "${MEMORY}" ] || MEMORY="~/.amai/memory"
fi
case "${MEMORY}" in "~"*) MEMORY="${HOME_DIR}${MEMORY#\~}" ;; esac

STAMP="$(date +%Y%m%d-%H%M%S)"
DEST="${DEST_ROOT}/${LABEL}-${STAMP}"
[ ! -e "${DEST}" ] || { echo "✗ ${DEST} already exists" >&2; exit 1; }

log "→ backup of ${SUPPORT}"
log "  memory:  ${MEMORY}"
log "  into:    ${DEST}"

# 空间：数据库按文件大小算（.backup 是真复制），其余是 clone（APFS 上几乎不占空间）。
need_kb=$(( $(find "${SUPPORT}" -name '*.sqlite' -type f -exec du -k {} + 2>/dev/null | awk '{s+=$1} END {print s+0}') * 2 + 102400 ))
mkdir -p "${DEST_ROOT}"
free_kb=$(df -k "${DEST_ROOT}" | awk 'NR==2 {print $4}')
if [ "${free_kb}" -lt "${need_kb}" ]; then
    echo "✗ not enough free space in ${DEST_ROOT}: need about ${need_kb} KB, have ${free_kb} KB" >&2
    exit 1
fi

run mkdir -m 700 "${DEST}"

# clone_tree <源> <目标>：APFS clone，不行时普通复制。保留时间戳与权限。
clone_tree() {
    local src="$1" dst="$2"
    if [ "${DRY_RUN}" = 1 ]; then log "  (dry-run) clone ${src} → ${dst}"; return; fi
    mkdir -p "$(dirname "${dst}")"
    if ! cp -c -R -p "${src}" "${dst}" 2>/dev/null; then
        rm -rf "${dst}"
        log "  (no APFS clone for ${src}; copying)"
        cp -R -p "${src}" "${dst}"
    fi
}

# 1. 数据根目录：先整个 clone，再把 SQLite 文件换成 .backup 的一致快照（clone 到的是运行中的库与 WAL，可能不一致）。
log "→ support directory (clone)"
clone_tree "${SUPPORT}" "${DEST}/support"
if [ "${DRY_RUN}" = 0 ]; then
    find "${DEST}/support" \( -name '*.sqlite' -o -name '*.sqlite-wal' -o -name '*.sqlite-shm' -o -name '*.sqlite-journal' \) -type f -delete
fi
log "→ SQLite databases (sqlite3 .backup)"
DB_LIST="$(cd "${SUPPORT}" && find . -name '*.sqlite' -type f | sed 's|^\./||' | sort)"
while IFS= read -r rel; do
    [ -n "${rel}" ] || continue
    src="${SUPPORT}/${rel}"
    dst="${DEST}/support/${rel}"
    if [ "${DRY_RUN}" = 1 ]; then log "  (dry-run) sqlite3 ${rel} .backup"; continue; fi
    mkdir -p "$(dirname "${dst}")"
    # .timeout：写入方持有锁时等一会儿再拷（备份按页进行，期间不阻塞写入方太久）。
    sqlite3 "${src}" ".timeout 10000" ".backup '${dst//\'/\'\'}'" < /dev/null
    # 副本是 WAL 模式的库：只读打开需要 -shm，所以按读写打开副本（只读查询；关闭时 SQLite 自己删掉 -wal / -shm）。
    check="$(sqlite3 "${dst}" "PRAGMA quick_check;" < /dev/null 2>&1 | head -1)"
    log "  ${rel}: quick_check ${check}"
    [ "${check}" = ok ] || { echo "✗ the backup of ${rel} failed quick_check" >&2; exit 1; }
done <<< "${DB_LIST}"

# 2. 记忆目录（Markdown）。
if [ -d "${MEMORY}" ]; then
    log "→ memory directory (clone)"
    clone_tree "${MEMORY}" "${DEST}/memory"
else
    log "  (no memory directory at ${MEMORY})"
fi

# 3. 偏好设置。
if [ "${DOMAIN}" != none ]; then
    log "→ preferences ${DOMAIN}"
    run mkdir -p "${DEST}/preferences"
    if [ "${DRY_RUN}" = 0 ]; then
        defaults export "${DOMAIN}" "${DEST}/preferences/${DOMAIN}.plist" 2>/dev/null || log "  (no preferences for ${DOMAIN})"
    fi
fi

# 4. 外部 MCP 配置（只取与 Amai 有关的部分）。
run mkdir -p "${DEST}/external"
if [ "${TUNNEL_PROFILE}" != none ]; then
    profile="${HOME_DIR}/.config/tunnel-client/${TUNNEL_PROFILE}.yaml"
    if [ -f "${profile}" ]; then
        log "→ tunnel-client profile ${TUNNEL_PROFILE}"
        run cp -p "${profile}" "${DEST}/external/tunnel-client-${TUNNEL_PROFILE}.yaml"
    else
        log "  (no tunnel-client profile at ${profile})"
    fi
fi
claude_json="${HOME_DIR}/.claude.json"
if [ -f "${claude_json}" ]; then
    entry="$(jq --arg p "${CLAUDE_PROJECT}" --arg s "${CLAUDE_SERVER}" '.projects[$p].mcpServers[$s] // empty' "${claude_json}")"
    if [ -n "${entry}" ]; then
        log "→ Claude Code MCP entry \"${CLAUDE_SERVER}\" (local scope of ${CLAUDE_PROJECT})"
        if [ "${DRY_RUN}" = 0 ]; then
            jq -n --arg p "${CLAUDE_PROJECT}" --arg s "${CLAUDE_SERVER}" --argjson e "${entry}" \
                '{project: $p, name: $s, scope: "local", server: $e}' > "${DEST}/external/claude-code-${CLAUDE_SERVER}.json"
        fi
    else
        log "  (no Claude Code MCP entry \"${CLAUDE_SERVER}\" for ${CLAUDE_PROJECT})"
    fi
fi

# 5. 钥匙串：只有名字。
log "→ keychain inventory (service names only, no values)"
[ "${DRY_RUN}" = 1 ] || keychain_inventory "${DEST}/keychain-inventory.tsv"

# 6. 正在用的 App。
if [ "${APP}" != none ] && [ -d "${APP}" ]; then
    log "→ app ${APP} (clone)"
    clone_tree "${APP}" "${DEST}/app/$(basename "${APP}")"
fi

[ "${DRY_RUN}" = 1 ] && { log "✓ dry run finished"; exit 0; }

# 7. 清单。
log "→ manifest"
{
    echo "created: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "support: ${SUPPORT}"
    echo "memory: ${MEMORY}"
    echo "defaults domain: ${DOMAIN}"
    if [ "${APP}" != none ] && [ -d "${APP}" ]; then
        echo "app: ${APP}"
        echo "app version: $(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "${APP}/Contents/Info.plist" 2>/dev/null || echo '?')"
        echo "app bundle id: $(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "${APP}/Contents/Info.plist" 2>/dev/null || echo '?')"
        echo "app signature: $(codesign -dv "${APP}" 2>&1 | grep -E '^(Authority|TeamIdentifier)=' | head -2 | tr '\n' ' ')"
    fi
    if [ -f "${DEST}/support/store/amai.sqlite" ]; then
        echo "database counts (from the backup copy):"
        for table in capture observation activity memory note; do
            n="$(sqlite3 "${DEST}/support/store/amai.sqlite" "SELECT COUNT(*) FROM ${table};" < /dev/null 2>/dev/null || echo '-')"
            echo "  ${table}: ${n}"
        done
        echo "  migrations: $(sqlite3 "${DEST}/support/store/amai.sqlite" "SELECT group_concat(identifier, ',') FROM grdb_migrations;" < /dev/null 2>/dev/null || echo '-')"
    fi
    echo "files: $(find "${DEST}" -type f | wc -l | tr -d ' ')"
    echo "logical size: $(du -sh "${DEST}" | awk '{print $1}') (APFS clones share blocks with the originals)"
} > "${DEST}/manifest.txt"
(cd "${DEST}" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 shasum -a 256 > SHA256SUMS)
chmod -R go-rwx "${DEST}"

cat "${DEST}/manifest.txt"
log "✓ backup at ${DEST}"
log "  verify later with: (cd \"${DEST}\" && shasum -a 256 -c SHA256SUMS --quiet)"
