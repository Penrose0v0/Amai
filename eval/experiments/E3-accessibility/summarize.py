#!/usr/bin/env python3
"""汇总 E3 的结果文件（results/run-*.json），输出 README 里用到的表。只处理数字。"""
import glob
import json
import os
import statistics as st
import sys
from collections import defaultdict

here = os.path.dirname(os.path.abspath(__file__))
paths = sorted(sys.argv[1:] or glob.glob(os.path.join(here, "results", "run-*.json")))
runs = [(os.path.basename(p).replace(".json", ""), json.load(open(p))) for p in paths]


def med(values):
    values = [v for v in values if v is not None]
    return round(st.median(values), 3) if values else None


print("## 每个窗口")
print("| 运行 | # | 类别 | 焦点 | 可见 | 产品上限：首次/p50/p95 ms | 截断次数/读取次数 | 原因 | 放宽·可见：节点/访问/ms/字符 | 放宽·全部：节点/ms/字符 | 重复段比例 | 密码框 | OCR 词在 AX 里 (1080/原始) | AX 词在 OCR 里 (1080/原始) | 不过滤的 AX 词在 OCR 里 |")
print("|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|")
rows = []
for name, report in runs:
    for w in report["windows"]:
        p = w["production"]
        v, a = w["generousVisible"], w["generousAll"]
        o1, o2 = w.get("vsOCR1080", {}), w.get("vsOCRnative", {})
        rows.append(w)

        def gen(g, with_visited):
            if not g.get("available"):
                return "不可用（{}）".format(g.get("reason"))
            parts = [g["nodes"]] + ([g["visited"]] if with_visited else []) + [g["elapsedMs"], g["textChars"]]
            text = "/".join(map(str, parts))
            return text + ("（截断：{}）".format(",".join(g["truncations"])) if g["truncations"] else "")

        print("| {} | {} | {} | {} | {} | {}/{}/{} | {}/{} | {} | {} | {} | {} | {} | {}/{} | {}/{} | {} |".format(
            name, w["index"], w["category"], "是" if w["isFocused"] else "否", w["visibleFraction"],
            p["firstMs"], p["p50Ms"], p["p95Ms"], p["truncatedReads"] + p["unavailableReads"], p["reads"],
            ",".join(p["truncations"]) or ("不可用" if p["unavailableReads"] else "—"),
            gen(v, True), gen(a, False), v.get("duplicateSegmentFraction", "—"), v.get("secureFields", "—"),
            o1.get("ocrTermsInAX"), o2.get("ocrTermsInAX"), o1.get("axTermsInOCR"), o2.get("axTermsInOCR"),
            o2.get("unfilteredAXTermsInOCR")))

print("\n## 滚动区域裁剪的效果（有这一项数据的运行；同一时刻的同一个窗口）")
print("| 运行 | # | 类别 | 节点：全部 / 只按窗口 / 加滚动区域裁剪 | 字符：全部 / 只按窗口 / 加裁剪 | AX 词在 OCR 里：全部 / 只按窗口 / 加裁剪 | OCR 词在 AX 里：只按窗口 / 加裁剪 |")
print("|---|---|---|---|---|---|---|")
for name, report in runs:
    for w in report["windows"]:
        n = w.get("generousVisibleNoScrollClip")
        if not n or not n.get("available") or not w["generousVisible"].get("available"):
            continue
        v, a, o = w["generousVisible"], w["generousAll"], w.get("vsOCRnative", {})
        print("| {} | {} | {} | {} / {} / {} | {} / {} / {} | {} / {} / {} | {} / {} |".format(
            name, w["index"], w["category"], a.get("nodes"), n["nodes"], v["nodes"],
            a.get("textChars"), n["textChars"], v["textChars"],
            o.get("unfilteredAXTermsInOCR"), o.get("noScrollClipAXTermsInOCR"), o.get("axTermsInOCR"),
            o.get("ocrTermsInNoScrollClipAX"), o.get("ocrTermsInAX")))

print("\n## 辅助功能文字按来源（可见区域过滤后；与原始分辨率的识别结果比较）")
print("| 运行 | # | 类别 | 静态文字的值：词数 / 在 OCR 里 / 覆盖 OCR | 其他控件的值 | 标题 | 描述 |")
print("|---|---|---|---|---|---|---|")
for name, report in runs:
    for w in report["windows"]:
        b = w.get("vsOCRnative", {}).get("bySource")
        if not b:
            continue

        def cell(key):
            e = b.get(key)
            return "—" if not e else "{} / {} / {}".format(e["terms"], e.get("inOCR"), e.get("ocrTermsCovered"))

        print("| {} | {} | {} | {} | {} | {} | {} |".format(
            name, w["index"], w["category"], cell("staticTextValue"), cell("otherValue"), cell("title"), cell("description")))

print("\n## 按类别汇总（每个窗口每次运行算一个样本；同一窗口会在多次运行里重复出现）")
print("| 类别 | 样本 | 不可用 | 产品上限下截断 | p50 ms 中位数 | p95 ms 最大 | 可见节点中位数 | 全部节点中位数 | 全部节点最大 | 放宽·全部耗时最大 ms | 可见/全部 字符（中位数） | OCR 词在 AX 里（原始分辨率，中位数） | AX 词在 OCR 里（中位数） |")
print("|---|---|---|---|---|---|---|---|---|---|---|---|---|")
by = defaultdict(list)
for w in rows:
    by[w["category"]].append(w)
for cat, ws in sorted(by.items()):
    ok = [w for w in ws if w["generousVisible"].get("available")]
    print("| {} | {} | {} | {} | {} | {} | {} | {} | {} | {} | {}/{} | {} | {} |".format(
        cat, len(ws), len(ws) - len(ok),
        sum(1 for w in ws if w["production"]["truncatedReads"] > 0),
        med([w["production"]["p50Ms"] for w in ok]),
        max([w["production"]["p95Ms"] for w in ok], default=None),
        med([w["generousVisible"]["nodes"] for w in ok]),
        med([w["generousAll"]["nodes"] for w in ok if w["generousAll"].get("available")]),
        max([w["generousAll"]["nodes"] for w in ok if w["generousAll"].get("available")], default=None),
        max([w["generousAll"]["elapsedMs"] for w in ok if w["generousAll"].get("available")], default=None),
        med([w["generousVisible"]["textChars"] for w in ok]),
        med([w["generousAll"]["textChars"] for w in ok if w["generousAll"].get("available")]),
        med([w.get("vsOCRnative", {}).get("ocrTermsInAX") for w in ok]),
        med([w.get("vsOCRnative", {}).get("axTermsInOCR") for w in ok])))

print("\n## 一批的总耗时（每个可见窗口各读一次，产品上限）")
print(", ".join("{}: {} 个窗口 {} ms".format(n, r["keptWindows"], r["batchFirstReadMs"]) for n, r in runs))

print("\n## 每个节点的平均耗时（放宽上限、不过滤；ms / 节点）")
per = [(w["category"], w["generousAll"]["elapsedMs"] / max(1, w["generousAll"]["visited"]))
       for w in rows if w["generousAll"].get("available") and w["generousAll"]["visited"] >= 50]
for cat in sorted({c for c, _ in per}):
    vals = [v for c, v in per if c == cat]
    print(f"- {cat}: 中位数 {round(st.median(vals), 3)}，最大 {round(max(vals), 3)}（{len(vals)} 个样本）")
