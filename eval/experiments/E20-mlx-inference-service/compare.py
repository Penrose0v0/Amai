#!/usr/bin/env python3
"""E20：把进程内与服务方式的两份结果并排成 Markdown 表。

    compare.py results/<前缀>-inprocess.json results/<前缀>-remote.json [results/<前缀>-remote-tcp.json]
"""
import base64
import json
import statistics
import struct
import sys


def load(path):
    with open(path) as handle:
        return json.load(handle)


def ms(value):
    return "—" if value is None else f"{value:.0f}"


def same(a, b):
    return "一致" if a == b else "**不一致**"


def turn_table(title, local, remote):
    print(f"\n### {title}\n")
    print("| 轮 | input（内/服） | cached（内/服） | output（内/服） | 首个事件 ms（内/服） | 总耗时 ms（内/服） | 文字 | 工具调用 |")
    print("|---|---|---|---|---|---|---|---|")
    for a, b in zip(local, remote):
        calls_a = [(c["name"], c["argumentsJSON"]) for c in a["toolCalls"]]
        calls_b = [(c["name"], c["argumentsJSON"]) for c in b["toolCalls"]]
        print(
            f"| {a['label']} | {a['inputTokens']} / {b['inputTokens']} | {a['cachedInputTokens']} / {b['cachedInputTokens']} "
            f"| {a['outputTokens']} / {b['outputTokens']} | {ms(a.get('firstEventMs'))} / {ms(b.get('firstEventMs'))} "
            f"| {ms(a['totalMs'])} / {ms(b['totalMs'])} | {same(a['text'], b['text'])} | {same(calls_a, calls_b)} |"
        )
    if len(local) != len(remote):
        print(f"\n**轮数不一致**：进程内 {len(local)}，服务 {len(remote)}。")


def vectors(summary, name):
    raw = base64.b64decode(summary[f"{name}.float32le.base64"])
    return struct.unpack(f"<{len(raw) // 4}f", raw)


def main():
    local, remote = load(sys.argv[1]), load(sys.argv[2])
    tcp = load(sys.argv[3]) if len(sys.argv) > 3 else None
    print(f"模型：`{local['model']}`。进程内：{local['startedAt']}；服务（{remote['transport']}）：{remote['startedAt']}。")

    if local.get("plain"):
        turn_table("前缀缓存：纯文字多轮对话", local["plain"], remote["plain"])
    if local.get("tools"):
        turn_table("前缀缓存与工具调用：带工具的多轮调用（后台优先级）", local["tools"], remote["tools"])
        print("\n工具调用（服务方式）：\n")
        for turn in remote["tools"]:
            for call in turn["toolCalls"]:
                print(f"- {turn['label']}：`{call['name']}` `{call['argumentsJSON']}`")
        if local.get("toolsCold"):
            turn_table("最后一轮从头算一遍（不带缓存）", [local["toolsCold"]], [remote["toolsCold"]])
            for name, report in (("进程内", local), ("服务", remote)):
                print(f"\n- {name}：从头算的回答与带缓存的最后一轮{same(report['toolsCold']['text'], report['tools'][-1]['text'])}。")
    if local.get("prepare"):
        turn_table("prepare（预填充）", local["prepare"], remote["prepare"])
    if local.get("image"):
        turn_table("图片与一次性请求（会话路径）", local["image"], remote["image"])

    if local.get("streaming"):
        print("\n### 流式输出\n")
        print("| 方式 | 增量个数 | 首个增量 ms | 最后一个增量 ms | 跨度 ms | 相邻增量间隔的中位数 ms | 文字 |")
        print("|---|---|---|---|---|---|---|")
        rows = [("进程内", local), (f"服务（{remote['transport']}）", remote)]
        if tcp and tcp.get("streaming"):
            rows.append((f"服务（{tcp['transport']}）", tcp))
        for name, report in rows:
            turn, offsets = report["streaming"], report["streamingDeltaOffsetsMs"]
            gaps = [b - a for a, b in zip(offsets, offsets[1:])]
            print(
                f"| {name} | {turn['textDeltas']} | {ms(turn['firstDeltaMs'])} | {ms(turn['lastDeltaMs'])} "
                f"| {ms(turn['lastDeltaMs'] - turn['firstDeltaMs'])} | {statistics.median(gaps):.1f} | {same(turn['text'], local['streaming']['text'])} |"
            )

    if local.get("concurrency"):
        print("\n### 并发控制\n")
        print("| 请求 | 方式 | 发出 ms | 首个事件 ms | 结束 ms | 结果 |")
        print("|---|---|---|---|---|---|")
        for name, report in (("进程内", local), ("服务", remote)):
            for request in report["concurrency"]:
                print(
                    f"| {request['label']} | {name} | {ms(request['sentMs'])} | {ms(request.get('firstEventMs'))} "
                    f"| {ms(request['endedMs'])} | {request['outcome']}，{request['outputTokens']} token |"
                )
        for name, report in (("进程内", local), ("服务", remote)):
            order = [r["label"][0] for r in sorted(report["concurrency"], key=lambda r: r.get("firstEventMs") or 0)]
            print(f"\n- {name}：开始生成的顺序 {' → '.join(order)}。")

    if local.get("cancel"):
        print("\n### 取消\n")
        print("| 项 | 进程内 | 服务 |")
        print("|---|---|---|")
        for key in sorted(local["cancel"]):
            print(f"| {key} | {local['cancel'][key]:.1f} | {remote['cancel'].get(key, float('nan')):.1f} |")
        a, b = local["cancelFollowUp"], remote["cancelFollowUp"]
        print(f"| 随后请求：首个事件 ms | {ms(a.get('firstEventMs'))} | {ms(b.get('firstEventMs'))} |")
        print(f"| 随后请求：总耗时 ms | {ms(a['totalMs'])} | {ms(b['totalMs'])} |")
        print(f"| 随后请求：完成 | {a['finished']} | {b['finished']} |")
    if local.get("cancelQueued"):
        print("\n排队中的请求被取消：\n")
        print("| 项 | 进程内 | 服务 |")
        print("|---|---|---|")
        for key in sorted(local["cancelQueued"]):
            print(f"| {key} | {local['cancelQueued'][key]:.1f} | {remote['cancelQueued'].get(key, float('nan')):.1f} |")

    if local.get("overhead"):
        print("\n### 服务边界的开销（每次先清缓存，同一请求重复）\n")
        print("| 方式 | 次数 | 总耗时 ms：中位数（最小–最大） | 首个事件 ms：中位数（最小–最大） | input / output |")
        print("|---|---|---|---|---|")
        rows = [("进程内", local), (f"服务（{remote['transport']}）", remote)]
        if tcp and tcp.get("overhead"):
            rows.append((f"服务（{tcp['transport']}）", tcp))
        for name, report in rows:
            # 第一次常带一次性的预热，单独看；统计用其余几次。
            turns = report["overhead"][1:]
            total = [t["totalMs"] for t in turns]
            first = [t["firstEventMs"] for t in turns]
            print(
                f"| {name} | {len(turns)} | {statistics.median(total):.0f}（{min(total):.0f}–{max(total):.0f}） "
                f"| {statistics.median(first):.0f}（{min(first):.0f}–{max(first):.0f}） "
                f"| {turns[0]['inputTokens']} / {turns[0]['outputTokens']} |"
            )
        for report in (remote, tcp):
            if report and report.get("pingMs"):
                pings = sorted(report["pingMs"])
                print(
                    f"\n- `GET /v1/health` 往返（{report['transport']}，{len(pings)} 次）："
                    f"p50 {pings[len(pings) // 2]:.2f} ms，p95 {pings[int(len(pings) * 0.95)]:.2f} ms。"
                )

    if local.get("embed") and "query.float32le.base64" in local["embed"] and "query.float32le.base64" in remote.get("embed", {}):
        print("\n### 向量\n")
        for name in ("query", "passage"):
            a, b = vectors(local["embed"], name), vectors(remote["embed"], name)
            diff = max(abs(x - y) for x, y in zip(a, b))
            print(f"- {name}：{local['embed'][name + '.count']} 段 × {local['embed'][name + '.dimensions']} 维；两种方式逐元素最大差 {diff:.3g}。")
        print(f"- 耗时 ms（query 冷 / 热，passage 冷 / 热）：进程内 {[round(v) for v in local['embedMs']]}，服务 {[round(v) for v in remote['embedMs']]}。")
    elif local.get("embed"):
        print(f"\n### 向量\n\n进程内：{ {k: v for k, v in local['embed'].items() if 'base64' not in k} }；服务：{ {k: v for k, v in remote.get('embed', {}).items() if 'base64' not in k} }")

    if remote.get("residency"):
        print(f"\n### 加载与空闲卸载（只在服务方式下）\n\n{json.dumps(remote['residency'], ensure_ascii=False)}")
    if remote.get("models"):
        print("\n### `GET /v1/models`\n")
        for model in remote["models"]:
            print(f"- `{model['tag']}`（{model['kind']}）：installed={model['installed']}，loaded={model.get('loaded')}")


main()
