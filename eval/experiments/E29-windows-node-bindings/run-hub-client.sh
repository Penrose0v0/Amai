#!/bin/zsh
# 起一个隔离的 amai-hub（临时 HOME、文件凭据、只监听回环），让 Rust 客户端配对、登录并提交，再用 Hub 的命令核对。
# 用法：run-hub-client.sh <amai-hub> <hub-client>
set -euo pipefail
hub=$1 client=$2 root=$(mktemp -d /tmp/amai-e29.XXXXXX) port=$((20000 + RANDOM % 20000))
mkdir $root/home; : > $root/hub.toml
export HOME=$root/home AMAI_HUB_SECRETS=file AMAI_HUB_BACKUP_DIR=off
common=(--config $root/hub.toml --data-dir $root/hub --socket $root/h.sock)
$hub serve $common --listen 127.0.0.1:$port --memory-generation=off --mcp-listen off > $root/hub.log 2>&1 &
pid=$!
trap 'kill $pid 2>/dev/null; wait $pid 2>/dev/null; rm -rf $root' EXIT
for _ in {1..100}; do [[ -S $root/h.sock ]] && break; sleep 0.1; done
invitation=$($hub pair --roles sensor --json $common)
fingerprint=$(print -r -- $invitation | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["fingerprint"])')
code=$(print -r -- $invitation | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["pairing_code"])')
$client 127.0.0.1:$port $fingerprint $code
print -- "--- 主数据库"
sqlite3 -readonly $(ls $root/hub/*.sqlite | head -1) \
  "select c.bundle_id, c.window_title, count(*) from observation o join context c on c.id = o.context_id group by 1, 2" || { ls -R $root/hub; sqlite3 -readonly $(ls $root/hub/*.sqlite | head -1) .schema | grep -i "create table" ; }
