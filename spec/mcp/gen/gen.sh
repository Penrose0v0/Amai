#!/bin/sh
# 从 Swift 的 amai-mcp 取得对外 MCP 的工具清单，写成 spec/mcp/tools.json。
#
#   spec/mcp/gen/gen.sh <amai-mcp 可执行文件>
#   （例如 .build/arm64-apple-macosx/debug/amai-mcp；先 swift build --product amai-mcp）
#
# 做法：在临时目录里放一份只有 {"mcp":{"enabled":true},"consolidationModel":{"mode":"local"}} 的配置，
# 让 amai-mcp 以主数据库来源启动（--memory-source database，--store 指向不存在的目录：它不创建数据库、不读任何真实数据），
# 经 stdio 发 initialize 与 tools/list，把回复里的 serverInfo、instructions 与 tools 原样存下。
#
# 为什么不像 spec/agent/gen 那样用 swiftc 编译源码副本：工具定义（AmaiMCPServer.swift:106-181、
# AmaiMCPServer+Database.swift:28-45）的类型来自 MCP Swift SDK（Tool、Value），而 AmaiMCP 模块还依赖 GRDB、
# AmaiStore、AmaiPrivacy、AmaiCloud。把 SDK 与这些模块单独编译出来的工作量与出错面都比直接运行构建好的 amai-mcp 大，
# 而后者给出的正是外部 Agent 实际看到的 JSON（SDK 的编码也包括在内）。
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
binary="${1:?usage: gen.sh <amai-mcp>}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
printf '{"mcp":{"enabled":true},"consolidationModel":{"mode":"local"}}' > "$work/config.json"
{
  printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"spec-gen","version":"1"}}}'
  printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/initialized"}'
  printf '%s\n' '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
  sleep 2
} | "$binary" --config "$work/config.json" --store "$work/no-store" --client spec-gen --memory-source database > "$work/out.jsonl"
python3 -I - "$work/out.jsonl" "$here/../tools.json" <<'PY'
import json, sys
replies = {}
for line in open(sys.argv[1], encoding="utf-8"):
    line = line.strip()
    if line:
        message = json.loads(line)
        replies[message.get("id")] = message["result"]
init, tools = replies[1], replies[2]
spec = {
    "source": "Swift amai-mcp --memory-source database (spec/mcp/gen/gen.sh)",
    "serverInfo": {"name": init["serverInfo"]["name"], "title": init["serverInfo"].get("title")},
    "capabilities": init["capabilities"],
    "instructions": init["instructions"],
    "tools": tools["tools"],
}
with open(sys.argv[2], "w", encoding="utf-8") as out:
    json.dump(spec, out, ensure_ascii=False, indent=2, sort_keys=True)
    out.write("\n")
print("wrote", sys.argv[2], len(spec["tools"]), "tools")
PY
