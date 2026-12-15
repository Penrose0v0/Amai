#!/bin/sh
# 生成与 Swift amai-mcp 的差分数据（diff_test.go）：
#   diff-<fixture>.sqlite.gz     合成数据库（Go 的存储层写下或接管，带授权）
#   swift-mcp-golden.jsonl       Swift amai-mcp 对每个调用的返回（每行 fixture、client、name、args、isError、text）
#
# 用法（在 host/ 目录）：internal/mcpserver/testdata/swift-diff.sh <amai-mcp 可执行文件>
# 只读写临时目录里的合成数据；Swift 进程的 --config 与 --store 都指向临时目录，绝不碰真实的数据目录。
# 配置里的记忆模型是本地模型：Swift 不做按需分类，也不调用任何模型或网络。
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
binary="${1:?usage: swift-diff.sh <amai-mcp>}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
AMAI_MCP_DIFF_OUT="$work/fixtures" go test -count=1 -run 'TestDifferential_WriteFixtures' "$here/.."
printf '{"mcp":{"enabled":true},"consolidationModel":{"mode":"local"}}' > "$work/config.json"
python3 -I - "$binary" "$work" "$here/swift-mcp-golden.jsonl" <<'PY'
import json, os, shutil, subprocess, sys
binary, work, out_path = sys.argv[1], sys.argv[2], sys.argv[3]
lines = []
for fixture in ["derived", "people"]:
    base = os.path.join(work, "fixtures", fixture)
    calls = json.load(open(os.path.join(base, "calls.json"), encoding="utf-8"))
    clients = []
    for c in calls:
        if c["client"] not in clients:
            clients.append(c["client"])
    for client in clients:
        # 每个客户端一份数据库副本（Swift 可能写入按需分类的事件记录）。
        store = os.path.join(work, "run", fixture, client)
        shutil.copytree(os.path.join(base, "store"), store)
        mine = [(i, c) for i, c in enumerate(calls) if c["client"] == client]
        frames = [{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {
            "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "diff", "version": "1"}}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"}]
        for i, c in mine:
            frames.append({"jsonrpc": "2.0", "id": i + 1, "method": "tools/call", "params": {"name": c["name"], "arguments": c["args"]}})
        env = dict(os.environ, TZ="Asia/Tokyo")
        process = subprocess.Popen(
            [binary, "--config", os.path.join(work, "config.json"), "--store", store, "--client", client, "--memory-source", "database"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env)
        replies = {}
        # 一次写一条，等它的回复（Swift 的 stdio 服务端并发处理请求，顺序写入后按 id 收集）。
        for frame in frames:
            process.stdin.write((json.dumps(frame, ensure_ascii=False) + "\n").encode())
            process.stdin.flush()
            if "id" not in frame:
                continue
            while frame["id"] not in replies:
                line = process.stdout.readline()
                if not line:
                    raise SystemExit("amai-mcp exited early")
                message = json.loads(line)
                if "id" in message:
                    replies[message["id"]] = message
        process.stdin.close()
        process.wait(timeout=30)
        for i, c in mine:
            result = replies[i + 1]["result"]
            text = "".join(part.get("text", "") for part in result["content"])
            lines.append({"fixture": fixture, "client": client, "name": c["name"], "args": c["args"],
                          "isError": bool(result.get("isError")), "text": text})
with open(out_path, "w", encoding="utf-8") as out:
    for line in lines:
        out.write(json.dumps(line, ensure_ascii=False) + "\n")
print("wrote", out_path, len(lines), "calls")
PY
for fixture in derived people; do
  gzip -9 -n -c "$work/fixtures/$fixture/store/amai.sqlite" > "$here/diff-$fixture.sqlite.gz"
done
