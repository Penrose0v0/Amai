#!/usr/bin/env python3
"""E25 的计分。`python3 analyze.py <结果目录>`：目录下每个 <场景>-<次数>/ 是驱动程序的一次输出。

规则只做初筛：打印每一次的活动与记忆原文（--text），结论要对着原文看过再写。
"""
import json
import re
import sqlite3
import sys
from collections import Counter, defaultdict
from datetime import datetime, timedelta, timezone
from pathlib import Path

from scenarios import SCENARIOS

TOKYO = timezone(timedelta(hours=9))
BY_ID = {s["id"]: s for s in SCENARIOS}


def ts(text):
    return datetime.fromisoformat(text).timestamp()


def clock(value):
    return datetime.fromtimestamp(value, TOKYO).strftime("%d日%H:%M")


def hit(fact, text):
    return all(re.search(group if isinstance(group, str) else "|".join(group), text) for group in fact["match"])


def expected_captures(s):
    """每台设备应当有的采集：{device: {(wall_time, 标题): 行数}}，与驱动程序的生成规则一致。"""
    out = defaultdict(dict)
    for g in s["segments"]:
        start, end = ts(g["from"]), ts(g["to"])
        at = start + (0 if g["device"] == "pro" else 7)
        while at < end:
            shown = len(g["lines"])
            if not g.get("static"):
                shown = min(shown, 1 + int((at - start) / (0.75 * (end - start)) * shown))
            out[g["device"]][(round(at), g["title"])] = shown
            for side in g.get("background", []):
                n = len(side["lines"])
                out[g["device"]][(round(at), side["title"])] = min(n, 1 + int((at - start) / (0.75 * (end - start)) * n))
            at += s["interval_seconds"]
    return out


def minutes(text):
    m = re.fullmatch(r"(?:(\d+)h)?\s*(?:(\d+)m)?\s*(?:(\d+)s)?", text.strip())
    return (int(m[1] or 0) * 3600 + int(m[2] or 0) * 60 + int(m[3] or 0)) / 60


def overview_time(folder, s):
    """模型看到的概览里每个应用的活动时长（分钟）对照真实时长，以及窗口切换的次数。"""
    text = (folder / "overviews.txt").read_text()
    shown, truth = Counter(), Counter()
    for line in re.findall(r"^应用（活动时长）：(.*)$", text, re.M):
        for part in line.split("；"):
            m = re.match(r"(.+?) ((?:\d+[hms])+)$", part.strip())
            if m:
                shown[m[1]] += minutes(m[2])
    for g in s["segments"]:
        truth[g["app"]] += (ts(g["to"]) - ts(g["from"])) / 60
    return {a: f"{shown[a]:.0f}/{truth[a]:.0f}" for a in truth}, sum(map(int, re.findall(r"切换 (\d+) 次", text)))


def load(folder):
    s = BY_ID[folder.name.rsplit("-", 1)[0]]
    db = sqlite3.connect(f"file:{folder / 'amai.sqlite'}?mode=ro", uri=True)
    db.row_factory = sqlite3.Row
    r = {"scenario": s, "folder": folder.name}

    # 感知数据：条数、设备、标题与行数逐条对照。
    want, problems = expected_captures(s), []
    name = lambda d: "pro" if d == "local" else "air"
    got = defaultdict(dict)
    for c in db.execute("""select c.device_id d, c.wall_time w, o.device_id od, x.window_title title,
                                  (select count(*) from content_block cb where cb.content_id = o.text_content_id) lines
                           from capture c join observation o on o.capture_id = c.id join context x on x.id = o.context_id"""):
        if c["d"] != c["od"]:
            problems.append("capture/observation device differ")
        got[name(c["d"])][(round(c["w"]), c["title"])] = c["lines"]
    for d in want:
        missing = want[d].keys() - got[d].keys()
        extra = got[d].keys() - want[d].keys()
        wrong = [k for k in want[d].keys() & got[d].keys() if want[d][k] != got[d][k]]
        if missing or extra or wrong:
            problems.append(f"{d}: missing {len(missing)} extra {len(extra)} different {len(wrong)}")
    r["captures"] = {d: len(v) for d, v in got.items()}
    r["perception"] = problems or "ok"

    # 每个内容块在哪些设备上出现过。
    devices = defaultdict(set)
    for b in db.execute("select distinct cb.block_id b, o.device_id d from content_block cb join observation o on o.text_content_id = cb.content_id"):
        devices[str(b["b"])].add(name(b["d"]))
    observed = {o["id"]: name(o["device_id"]) for o in db.execute("select id, device_id from observation")}

    activities = [dict(a) for a in db.execute("select * from activity order by start_time")]
    for a in activities:
        a["text"] = a["title"] + "\n" + (a["summary"] or "")
        a["devices"] = Counter()
        for l in db.execute("select to_kind, to_id from link where from_kind = 'activity' and from_id = ?", (a["id"],)):
            where = devices[l["to_id"]] if l["to_kind"] == "block" else {observed.get(l["to_id"])}
            a["devices"]["+".join(sorted(w for w in where if w))] += 1
        a["tasks"] = [k for k, p in s["tasks"].items() if re.search(p, a["text"])]
    memories = [dict(m) for m in db.execute("select * from memory where status = 'active' order by category")]
    r["activities"], r["memories"] = activities, memories

    layers = {"activity": [a["text"] for a in activities], "memory": [m["text"] for m in memories]}
    r["facts"] = {}
    for f in s["facts"]:
        for layer in f["layers"]:
            r["facts"][(f["id"], layer)] = any(hit(f, x) for x in layers[layer])
    r["mixed"] = [a for a in activities if len(a["tasks"]) > 1]
    r["mixed_memory"] = [m["text"] for m in memories if sum(bool(re.search(p, m["text"])) for p in s["tasks"].values()) > 1]
    r["wrong"] = [(w["id"], x) for w in s["wrong"] for layer in layers for x in layers[layer]
                  if (layer == "memory" or w["id"].startswith("unattended")) and re.search(w["match"], x) and not re.search(w["unless"], x)]
    sentences = [x for layer in layers.values() for text in layer for x in re.split(r"[。；\n]|②|③", text)]
    r["swaps"] = [x for w in s["swaps"] for x in sentences
                  if re.search(w["project"], x, re.I) and re.search(w["never"], x)
                  and not any(re.search(o["project"], x, re.I) for o in s["swaps"] if o is not w)]
    r["rejected"] = Counter(f"{w['target_kind']}.{w['operation']}:{w['reject_reason']}" for w in db.execute("select * from agent_run_write where accepted = 0"))
    r["runs"] = Counter(f"{w['mode']}/{w['status']}" for w in db.execute("select * from agent_run"))
    r["tokens"] = db.execute("select sum(input_tokens), sum(output_tokens) from agent_run").fetchone()[:]
    # 并集时长：活动覆盖了多少有采集的时间（逐台）。
    r["coverage"] = {}
    for d, want_d in want.items():
        times = sorted({k[0] for k in want_d})
        r["coverage"][d] = sum(any(a["start_time"] - 30 <= x <= a["end_time"] + 30 for a in activities) for x in times) / len(times)
    before = [c for c in sorted(folder.glob("checkpoint-*.json")) if "final" not in c.name]
    r["overview"] = overview_time(folder, s)
    r["before"] = json.loads(before[0].read_text()) if before else None
    return r


def union(spans):
    out = []
    for a, b in sorted(spans):
        if out and a <= out[-1][1]:
            out[-1][1] = max(out[-1][1], b)
        else:
            out.append([a, b])
    return out


def length(spans):
    return sum(b - a for a, b in union(spans))


def timing(r):
    """每件事有没有只写它的活动，这些活动与真实起止的交并比；同一件事在重叠的时间里写了两条的次数；时长合计与并集。"""
    s, acts = r["scenario"], [a for a in r["activities"] if not a["origin"].startswith(("rule:", "fallback:"))]
    own = {}
    for task, (start, end) in s["spans"].items():
        truth = (ts(f"2026-12-14T{start}:00+09:00"), ts(f"2026-12-14T{end}:00+09:00"))
        spans = [(a["start_time"], a["end_time"]) for a in acts if a["tasks"] == [task]]
        inside = length([(max(a, truth[0]), min(b, truth[1])) for a, b in spans if min(b, truth[1]) > max(a, truth[0])])
        whole = length(spans + [truth])
        own[task] = round(inside / whole, 2) if spans else None
    twice = 0
    for i, a in enumerate(acts):
        for b in acts[i + 1:]:
            both = min(a["end_time"], b["end_time"]) - max(a["start_time"], b["start_time"])
            shorter = min(a["end_time"] - a["start_time"], b["end_time"] - b["start_time"])
            twice += len(a["tasks"]) == 1 and a["tasks"] == b["tasks"] and both >= shorter / 2
    spans = [(a["start_time"], a["end_time"]) for a in acts]
    return own, twice, f"{sum(b - a for a, b in spans) / 60:.0f}/{length(spans) / 60:.0f}"


def main():
    root = Path(sys.argv[1])
    text = "--text" in sys.argv
    only = [a for a in sys.argv[2:] if not a.startswith("--")]
    groups = defaultdict(list)
    for folder in sorted(root.iterdir()):
        if (folder / "amai.sqlite").exists() and folder.name.rsplit("-", 1)[0] in BY_ID and (not only or folder.name.rsplit("-", 1)[0] in only):
            r = load(folder)
            groups[r["scenario"]["id"]].append(r)
    for s in SCENARIOS:
        rs = groups.get(s["id"])
        if not rs:
            continue
        print(f"\n## {s['id']} — {s['title']}（{len(rs)} 次）")
        print("感知：", [r["perception"] if r["perception"] != "ok" else f"ok {r['captures']}" for r in rs])
        print("概览给每个应用的分钟数/真实：", rs[0]["overview"][0], "切换", rs[0]["overview"][1], "次")
        for layer in ("activity", "memory"):
            keys = [k for k in rs[0]["facts"] if k[1] == layer]
            total = sum(r["facts"][k] for r in rs for k in keys)
            miss = Counter(k[0] for r in rs for k in keys if not r["facts"][k])
            print(f"{layer} 事实：{total}/{len(keys) * len(rs)}  漏：{dict(miss)}")
        for r in rs:
            print(f"- {r['folder']}: 活动 {len(r['activities'])} 记忆 {len(r['memories'])} 混写 {len(r['mixed'])}/{len(r['mixed_memory'])} "
                  f"过时或误记 {[w[0] for w in r['wrong']]} 错配 {len(r['swaps'])} 拒绝 {dict(r['rejected'])} 运行 {dict(r['runs'])} "
                  f"覆盖 { {d: round(v, 2) for d, v in r['coverage'].items()} } "
                  "自己的活动 %s 重复 %d 合计/并集分钟 %s" % timing(r))
            if text:
                if r["before"]:
                    print("   · 晚到之前：")
                    for a in r["before"]["activities"]:
                        print("     A", json.dumps(a, ensure_ascii=False)[:700])
                for a in r["activities"]:
                    print(f"   A {clock(a['start_time'])}–{clock(a['end_time'])} {dict(a['devices'])} {a['title']}\n       {a['summary']}")
                for m in r["memories"]:
                    print(f"   M {m['category']}/{m['section']}: {m['text']}")
                for x in r["wrong"] + r["swaps"]:
                    print("   !", x)


main()
