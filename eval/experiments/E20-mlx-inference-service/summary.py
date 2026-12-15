#!/usr/bin/env python3
"""E20：跨多次运行的汇总——一致性检查与计时。

    summary.py results/
"""
import glob
import json
import os
import statistics
import sys


def load(path):
    with open(path) as handle:
        return json.load(handle)


def trajectory(turns):
    return [(t["inputTokens"], t["cachedInputTokens"], t["outputTokens"]) for t in turns]


def outputs(turns):
    return [(t["text"], [(c["name"], c["argumentsJSON"]) for c in t["toolCalls"]]) for t in turns]


def order(requests):
    return "".join(r["label"][0] for r in sorted(requests, key=lambda r: r.get("firstEventMs") or 0))


def median(values):
    return statistics.median(values)


def main():
    directory = sys.argv[1]
    prefixes = sorted(p[: -len("-inprocess.json")] for p in glob.glob(os.path.join(directory, "*-inprocess.json")))
    print("| 运行 | 先跑 | token 轨迹（plain / tools / prepare / image） | 文字与工具调用 | 开始顺序（内 / 服） | 取消后闸门空出 ms（内 / 服） "
          "| 开销项总耗时中位数 ms（内 / 服 / TCP） | 流式跨度 ms（内 / 服 / TCP） | plain 五轮合计 ms（内 / 服） | tools 各轮合计 ms（内 / 服） |")
    print("|---|---|---|---|---|---|---|---|---|---|")
    for prefix in prefixes:
        local, remote = load(prefix + "-inprocess.json"), load(prefix + "-remote.json")
        tcp_path = prefix + "-remote-tcp.json"
        tcp = load(tcp_path) if os.path.exists(tcp_path) else None
        first = "进程内" if local["startedAt"] < remote["startedAt"] else "服务"
        scenarios = ["plain", "tools", "prepare", "image"]
        tokens = " / ".join("一致" if trajectory(local[s]) == trajectory(remote[s]) else "**不一致**" for s in scenarios)
        texts = all(outputs(local[s]) == outputs(remote[s]) for s in scenarios)
        texts = texts and local["streaming"]["text"] == remote["streaming"]["text"]
        texts = texts and outputs(local["overhead"]) == outputs(remote["overhead"])
        texts = texts and outputs([local["toolsCold"]]) == outputs([remote["toolsCold"]])

        def overhead(report):
            return median([t["totalMs"] for t in report["overhead"][1:]])

        def span(report):
            return report["streaming"]["lastDeltaMs"] - report["streaming"]["firstDeltaMs"]

        def total(report, scenario):
            return sum(t["totalMs"] for t in report[scenario][1:])

        print(
            f"| {os.path.basename(prefix)} | {first} | {tokens} | {'一致' if texts else '**不一致**'} "
            f"| {order(local['concurrency'])} / {order(remote['concurrency'])} "
            f"| {local['cancel']['gateFreeAfterCancelMs']:.1f} / {remote['cancel']['gateFreeAfterCancelMs']:.1f} "
            f"| {overhead(local):.0f} / {overhead(remote):.0f} / {overhead(tcp) if tcp else float('nan'):.0f} "
            f"| {span(local):.0f} / {span(remote):.0f} / {span(tcp) if tcp else float('nan'):.0f} "
            f"| {total(local, 'plain'):.0f} / {total(remote, 'plain'):.0f} "
            f"| {total(local, 'tools'):.0f} / {total(remote, 'tools'):.0f} |"
        )
    print("\n合计两列不含各自的第一轮（第一轮没有缓存，且带一次性的预热）。")


main()
