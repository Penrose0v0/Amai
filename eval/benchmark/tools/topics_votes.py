#!/usr/bin/env python3
"""几种类别判定（TestLiveTopics 的 condition）取并集之后的漏标与多标。

用法：topics_votes.py <数据集：dev | holdout-a | holdout-b> <组合，如 topics+checklist> <结果.json …> [--errors]
  dev 是 E11 与边界用例。每次重复各算一次；明确的健康、财务、社交漏标单列（门槛：0）。
"""
import json
import sys
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1] / "datasets" / "privacy"
SENSITIVE = {"health", "finance", "social"}


def dataset(name):
    marks = {}
    if name == "dev":
        e11 = json.loads((ROOT / "e11-privacy-dev.json").read_text())["windows"]
        for i, (w, m) in enumerate(zip(e11, json.loads((ROOT / "e11-topics.json").read_text())["windows"], strict=True)):
            rows = [("app", w["appName"], m["app"]), ("title", w.get("title"), m.get("title"))]
            rows += [(str(j), l["text"], k) for j, (l, k) in enumerate(zip(w["lines"], m["lines"], strict=True))]
            marks.update({f"e11-{i}/{k}": {**mark, "text": text} for k, text, mark in rows if mark is not None and text is not None})
    file = "topics-boundary.json" if name == "dev" else f"topics-{name}.json"
    for w in json.loads((ROOT / file).read_text())["windows"]:
        marks.update({i["id"]: i for i in w["items"]})
    return marks


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    marks, votes = dataset(args[0]), args[1].split("+")
    got = defaultdict(dict)
    for path in args[2:]:
        for r in json.loads(Path(path).read_text())["results"]:
            if r["condition"] in votes and r["judged"] and r["item"] in marks:
                got[r["item"], r["repeat"]][r["condition"]] = set(r["topics"] or [])
    need, missed, clear_missed, over, unjudged, errors = Counter(), Counter(), Counter(), 0, 0, defaultdict(Counter)
    for (item, _), by in got.items():
        if len(by) < len(votes):
            unjudged += 1
            continue
        found, mark = set().union(*by.values()), marks[item]
        must, may = set(mark.get("must", [])), set(mark.get("may", []))
        need.update(must)
        missed.update(must - found)
        if mark.get("clear"):
            clear_missed.update((must - found) & SENSITIVE)
        over += bool(found - must - may)
        if must - found or found - must - may:
            errors[item][f"{'漏' if must - found else '多'} {','.join(sorted(found)) or 'none'}"] += 1
    total = len(got) - unjudged
    n, d = sum(missed.values()), sum(need.values())
    print(f"{args[0]} {args[1]}：判定 {total}，未判定 {unjudged}；漏标 {n}/{d} = {100 * n / d:.1f}%（{dict(missed)}）；"
          f"明确的健康/财务/社交漏标 {sum(clear_missed.values())} {dict(clear_missed)}；多标条目 {over}/{total} = {100 * over / total:.1f}%")
    if "--errors" in sys.argv:
        for item, outcomes in sorted(errors.items()):
            print(f"  {item} 必须 {','.join(marks[item].get('must', [])) or '-'} 可以 {','.join(marks[item].get('may', []) or []) or '-'} → {dict(outcomes)}  {marks[item]['text']}")


main()
