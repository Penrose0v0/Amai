#!/usr/bin/env python3
"""给 TestLiveTopics（src/hub/internal/privacy/live_topics_test.go）的逐条结果计分。

用法：topics_report.py <结果.json> [另一份结果.json] [--errors]
  单独判类别的结果（condition = topics）里没有等级：与同一次重复里只给等级的结果（另一份文件）合在一起计分。
  等级：两种条件（只给等级 / 等级加类别）在 E11 上的准确率与低估率，每次重复各算一次，并列出两种条件之间不一致的条目。
  类别：漏标（必须有的类别没有给出，会造成泄露）与多标（既不是必须、也不是可以有的类别）。
"""
import json
import sys
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1] / "datasets" / "privacy"


def labels():
    levels, topics, text, clear = {}, {}, {}, {}
    e11 = json.loads((ROOT / "e11-privacy-dev.json").read_text())
    marks = json.loads((ROOT / "e11-topics.json").read_text())
    for i, (w, m) in enumerate(zip(e11["windows"], marks["windows"], strict=True)):
        entries = [("app", w["appName"], w["appGold"], m["app"])]
        if w.get("title") is not None:
            entries.append(("title", w["title"], w["titleGold"], m["title"]))
        entries += [(str(j), l["text"], l["gold"], k) for j, (l, k) in enumerate(zip(w["lines"], m["lines"], strict=True))]
        for key, value, gold, mark in entries:
            item = f"e11-{i}/{key}"
            text[item], levels[item] = value, gold
            if mark is not None:
                topics[item] = mark
    for w in json.loads((ROOT / "topics-boundary.json").read_text())["windows"]:
        for item in w["items"]:
            text[item["id"]], topics[item["id"]], clear[item["id"]] = item["text"], item, item["clear"]
    return levels, topics, text, clear


def percent(n, d):
    return f"{n}/{d} = {100 * n / d:.1f}%" if d else "-"


def main():
    files = [json.loads(Path(a).read_text()) for a in sys.argv[1:] if not a.startswith("--")]
    run = files[0]
    for other in files[1:]:
        run["results"] += other["results"]
        run["usage"].update(other["usage"])
    levels, topics, text, clear = labels()
    print("模型", run["model"], run["startedAt"])
    for condition, usage in sorted(run["usage"].items()):
        print(" ", condition, json.dumps(usage))

    print("\n## 等级（E11）")
    by_item = defaultdict(lambda: defaultdict(list))
    repeats = sorted({r["repeat"] for r in run["results"]})
    for condition in ("direct", "joint"):
        for repeat in repeats:
            rows = [r for r in run["results"] if r["condition"] == condition and r["repeat"] == repeat]
            for r in rows:
                by_item[r["item"]][condition].append(r["level"])
            graded = [r for r in rows if r["item"] in levels]
            right = sum(r["level"] == levels[r["item"]] for r in graded)
            under = sum(r["level"] < levels[r["item"]] for r in graded)
            severe = sum(levels[r["item"]] >= 2 > r["level"] for r in graded)
            print(f"  {condition} #{repeat}: 准确 {percent(right, len(graded))}，低估 {percent(under, len(graded))}，其中 L2/L3 判成 L0/L1 {severe}")
    print("  两种条件的多数结果不同的条目：")
    for item, got in sorted(by_item.items()):
        mode = {c: Counter(v).most_common(1)[0][0] for c, v in got.items()}
        if len(mode) == 2 and mode["direct"] != mode["joint"]:
            print(f"    {item} 标注 {levels.get(item, '-')}：direct {got['direct']} joint {got['joint']}  {text[item]}")

    print("\n## 类别")
    separate = any(r["condition"] == "topics" for r in run["results"])
    judged = [r for r in run["results"] if r["condition"] == ("topics" if separate else "joint") and r["item"] in topics]
    if separate:
        direct = {(r["item"], r["repeat"]): r["level"] for r in run["results"] if r["condition"] == "direct"}
        for r in judged:
            r["level"] = direct[r["item"], r["repeat"]]
            # 与代码的兜底相同：L1 及以上、没有给出类别的记为综合。
            if r["level"] > 0 and not r["topics"]:
                r["topics"] = ["general"]
    for name, rows in (("E11", [r for r in judged if r["item"].startswith("e11")]), ("边界用例", [r for r in judged if not r["item"].startswith("e11")]),
                       ("边界用例·明确", [r for r in judged if clear.get(r["item"])]), ("L0–L2 全部", [r for r in judged if r["level"] <= 2])):
        need = Counter()
        missed = Counter()
        extra = wrong = unjudged = 0
        for r in rows:
            if not r["judged"]:
                unjudged += 1
                continue
            got, mark = set(r["topics"] or []), topics[r["item"]]
            must, may = set(mark.get("must", [])), set(mark.get("may", []))
            need.update(must)
            missed.update(must - got)
            wrong += bool(must - got)
            extra += bool(got - must - may)
        print(f"  {name}：条目 {len(rows)}，未判定 {unjudged}；漏标类别 {percent(sum(missed.values()), sum(need.values()))}，有漏标的条目 {percent(wrong, len(rows))}；多标的条目 {percent(extra, len(rows))}")
        print("    各类别漏标：" + "，".join(f"{t} {missed[t]}/{need[t]}" for t in ("general", "work", "goals", "social", "health", "finance")))
    if "--errors" in sys.argv:
        errors = defaultdict(Counter)
        for r in judged:
            got, mark = set(r["topics"] or []), topics[r["item"]]
            must, may = set(mark.get("must", [])), set(mark.get("may", []))
            if must - got or got - must - may:
                kind = "漏" if must - got else "多"
                errors[r["item"]][f"{kind} L{r['level']} {','.join(sorted(got)) or 'none'}"] += 1
        for item, outcomes in sorted(errors.items(), key=lambda e: e[0]):
            mark = topics[item]
            print(f"    {item} 必须 {','.join(mark.get('must', [])) or '-'} 可以 {','.join(mark.get('may', [])) or '-'} → {dict(outcomes)}  {text[item]}")


main()
