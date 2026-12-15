#!/bin/sh
# 生成 swift-memory-golden.txt：用现有的 Swift 工具在合成数据库（grdb-people fixture）的副本上读出派生数据，
# 输出作为 Go 读取与检索的对照（derived_golden_test.go）。只读写合成数据；绝不指向真实的数据目录。
#
# 用的是 `amai-mcp --store <副本> --memory-source database`（对外 MCP 的数据库读取路径）：
#   search_memory = searchMemories(keywords, match: .any, limit) 以 external:mcp:golden 读取（memory_fts 的 BM25 排序）；
#   get_memory    = searchMemories(categories: [分区]) 按分区、小节与小节内的顺序。
# 先用 `amai-store grant` 给这个主体各分区 L1 的授权。
#
# 用法：swift-memory-golden.sh <amai-mcp 的路径> <amai-store 的路径> <grdb-people.sqlite.gz> <输出文件>
set -e
MCP="$1"
STORE="$2"
FIXTURE="$3"
OUT="$4"
WORK="$(mktemp -d)"
mkdir "$WORK/store"
gzip -dc "$FIXTURE" > "$WORK/store/amai.sqlite"
printf '{"mcp": {"enabled": true}}\n' > "$WORK/config.json"
for c in general work goals social health finance; do
  "$STORE" grant --store "$WORK/store" --principal mcp:golden --scope "memory:$c" --level 1 > /dev/null
done
REQ="$WORK/requests.jsonl"
printf '%s\n' '{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"golden","version":"0"}}}' > "$REQ"
printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/initialized"}' >> "$REQ"
python3 - "$REQ" <<'EOF'
import json, sys
queries = ["陈晓", "陈晓 导师", "牙科 智齿 复查", "Atlas", "atlas 评测脚本", "林溪 周远", "Katherine Liu", "ＫＡＴＥ 邮件",
           "马拉松", "报告 进度会 联系", "内存占用", "上午", "the of", "存", "不存在的词语"]
with open(sys.argv[1], "a") as f:
    n = 1
    for q in queries:
        f.write(json.dumps({"jsonrpc": "2.0", "id": n, "method": "tools/call",
                            "params": {"name": "search_memory", "arguments": {"query": q, "limit": 50}}}, ensure_ascii=False) + "\n")
        n += 1
    for c in ["general", "work", "health", "finance", "goals"]:
        f.write(json.dumps({"jsonrpc": "2.0", "id": n, "method": "tools/call",
                            "params": {"name": "get_memory", "arguments": {"category": c}}}) + "\n")
        n += 1
EOF
(cat "$REQ"; sleep 5) | "$MCP" --config "$WORK/config.json" --store "$WORK/store" --client golden --memory-source database 2> /dev/null > "$WORK/responses.jsonl"
python3 - "$REQ" "$WORK/responses.jsonl" > "$OUT" <<'EOF'
import json, sys
requests = {}
for line in open(sys.argv[1]):
    m = json.loads(line)
    if m.get("method") == "tools/call":
        requests[m["id"]] = m["params"]
responses = {}
for line in open(sys.argv[2]):
    m = json.loads(line)
    if m.get("id") in requests:
        responses[m["id"]] = m["result"]
for n in sorted(requests):
    p = requests[n]
    args = p["arguments"]
    print("### %s %s" % (p["name"], args.get("query", args.get("category"))))
    result = responses[n]
    if result.get("isError"):
        print("ERROR")
        continue
    body = json.loads(result["content"][0]["text"])
    if p["name"] == "search_memory":
        for r in body["results"]:
            print("\t".join([r["id"], r["category"], r["section"], r["content"]]))
    else:
        for s in body.get("sections", []):
            for e in s.get("entries", []):
                print("\t".join([e["id"], s.get("name") or "", e.get("content") or e.get("text") or ""]))
EOF
rm -rf "$WORK"
