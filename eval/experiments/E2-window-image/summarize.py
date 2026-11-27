#!/usr/bin/env python3
"""汇总 E2 的结果文件（results/run-*.json），输出 README 里用到的表。只处理数字。"""
import glob
import json
import os
import statistics as st
import sys

here = os.path.dirname(os.path.abspath(__file__))
paths = sorted(sys.argv[1:] or glob.glob(os.path.join(here, "results", "run-*.json")))
runs = [(os.path.basename(p), json.load(open(p))) for p in paths]


def med(values):
    values = [v for v in values if v is not None]
    return round(st.median(values), 3) if values else None


def signature(report, condition):
    """布局与内容特征：各窗口的类别、可见比例、大小与文字量。完全相同的只算一个样本。"""
    return tuple(
        (w["category"], w["visibleFraction"], tuple(w["framePoints"]), w.get("m1", {}).get("lines"), w.get("m1", {}).get("chars"))
        for w in condition["windows"]
    )


print("## 每次运行")
print("| 运行 | 条件 | 窗口数 | 类别 | 可见比例 | 截整屏 ms | (1) ms | (2) ms | (3) ms | 整屏行/字符 | 布局中途变化 |")
print("|---|---|---|---|---|---|---|---|---|---|---|")
for name, report in runs:
    for c in report["conditions"]:
        ws = c["windows"]
        d = c["displays"]
        print("| {} | {} | {} | {} | {} | {} | {} | {} | {} | {}/{} | {} |".format(
            name.replace(".json", ""), c["condition"], len(ws),
            ",".join(w["category"] for w in ws) or "—",
            ",".join(str(w["visibleFraction"]) for w in ws) or "—",
            c["displayCaptureMs"],
            c["totalMs"]["m1_fullScreenOCRAndAssign"], c["totalMs"]["m2_cropAndOCRPerWindow"],
            c["totalMs"]["m3_captureAndOCRPerWindow"],
            sum(x["fullLines"] for x in d), sum(x["fullChars"] for x in d),
            "是" if c["layoutChangedDuringCapture"] else "否"))

print("\n## 每个窗口（去掉布局与上一次完全相同的重复样本）")
print("| 运行 | 条件 | # | 类别 | 可见 | 裁剪像素 | (1) 行/字 | (2) 行/字 | (3) 行/字 | (2) ms | (3) 截/识 ms | 1-2 行 J | 1-2 词 J | 2-3 行 J | 2-3 词 J | (3) 不可见字符占比 |")
print("|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|")
seen = set()
rows = []
for name, report in runs:
    for c in report["conditions"]:
        sig = (c["condition"], signature(report, c))
        if sig in seen:
            continue
        seen.add(sig)
        for w in c["windows"]:
            m1, m2, m3 = w.get("m1", {}), w.get("m2", {}), w.get("m3", {})
            a, b = w.get("m1_vs_m2", {}), w.get("m2_vs_m3", {})
            rows.append((c["condition"], w))
            print("| {} | {} | {} | {} | {} | {} | {}/{} | {}/{} | {}/{} | {} | {}/{} | {} | {} | {} | {} | {} |".format(
                name.replace(".json", ""), c["condition"], w["index"], w["category"], w["visibleFraction"],
                "×".join(map(str, m2.get("cropPixels", []))) or "—",
                m1.get("lines"), m1.get("chars"), m2.get("lines"), m2.get("chars"), m3.get("lines"), m3.get("chars"),
                m2.get("ocrMs"), m3.get("captureMs"), m3.get("ocrMs"),
                a.get("lineJaccard"), a.get("termJaccard"), b.get("lineJaccard"), b.get("termJaccard"),
                m3.get("hiddenCharFraction")))

print("\n## 汇总（去重后的窗口样本）")
for condition in ("1080", "native"):
    ws = [w for c, w in rows if c == condition]
    if not ws:
        continue
    print(f"- {condition}: 窗口样本 {len(ws)}；"
          f"1-2 行重合中位数 {med([w.get('m1_vs_m2', {}).get('lineJaccard') for w in ws])}，"
          f"词重合中位数 {med([w.get('m1_vs_m2', {}).get('termJaccard') for w in ws])}；"
          f"2-3 行重合 {med([w.get('m2_vs_m3', {}).get('lineJaccard') for w in ws])}，"
          f"词重合 {med([w.get('m2_vs_m3', {}).get('termJaccard') for w in ws])}；"
          f"被遮挡窗口（可见 < 0.999）{sum(1 for w in ws if w['visibleFraction'] < 0.999)} 个")

print("\n## 同一张图重复识别是否一致（整屏，行集合 Jaccard）")
print(sorted({d.get("repeatLineJaccard") for _, r in runs for c in r["conditions"] for d in c["displays"]}, key=str))

print("\n## 模拟遮挡（盖住右下约 1/3；参照 = 未遮挡时中心不在被盖范围内的行）")
print("| 运行 | 条件 | # | 类别 | 参照行/字 | (1) 行 J | (1) 词 J | (2) 行 J | (2) 词 J | 压在边界上的行 | (b) 多采的不可见字符占比 | (1) ms | (2) ms |")
print("|---|---|---|---|---|---|---|---|---|---|---|---|---|")
seen = set()
sims = []
for name, report in runs:
    for c in report["conditions"]:
        sig = (c["condition"], signature(report, c))
        if sig in seen:
            continue
        seen.add(sig)
        for w in c["windows"]:
            s = w.get("simulatedOcclusion")
            if not s:
                continue
            a, b = s.get("m1_vs_reference", {}), s.get("m2_vs_reference", {})
            sims.append((c["condition"], s))
            print("| {} | {} | {} | {} | {}/{} | {} | {} | {} | {} | {} | {} | {} | {} |".format(
                name.replace(".json", ""), c["condition"], w["index"], w["category"],
                s["referenceLines"], s["referenceChars"],
                a.get("lineJaccard"), a.get("termJaccard"), b.get("lineJaccard"), b.get("termJaccard"),
                s["linesStraddlingBoundary"], s["hiddenCharFractionIfCapturedWhole"], s.get("m1Ms"), s.get("m2Ms")))
for condition in ("1080", "native"):
    ss = [s for c, s in sims if c == condition and s["referenceLines"] >= 5]
    if ss:
        print(f"- {condition}（参照 ≥ 5 行的 {len(ss)} 个样本）中位数："
              f"(1) 行 {med([s['m1_vs_reference'].get('lineJaccard') for s in ss])} 词 {med([s['m1_vs_reference'].get('termJaccard') for s in ss])}；"
              f"(2) 行 {med([s.get('m2_vs_reference', {}).get('lineJaccard') for s in ss])} 词 {med([s.get('m2_vs_reference', {}).get('termJaccard') for s in ss])}")

print("\n## 裁剪大小与识别（从窗口左上角裁出一块单独识别；参照 = 整窗识别结果里完全落在这一块内的行）")
print("| 运行 | 条件 | # | 面积占比 | 像素 | ms | 行/字符 | 参照行/字符 | 参照行被找回 | 参照词被找回 |")
print("|---|---|---|---|---|---|---|---|---|---|")
seen = set()
scal = []
for name, report in runs:
    for c in report["conditions"]:
        sig = (c["condition"], signature(report, c))
        if sig in seen:
            continue
        seen.add(sig)
        for w in c["windows"]:
            for e in w.get("cropSizeScaling", []):
                scal.append((c["condition"], e))
                print("| {} | {} | {} | {} | {} | {} | {}/{} | {}/{} | {} | {} |".format(
                    name.replace(".json", ""), c["condition"], w["index"], e["areaFraction"],
                    "×".join(map(str, e["pixels"])), e["ocrMs"], e["lines"], e["chars"],
                    e["referenceLines"], e["referenceChars"], e.get("referenceLinesFound"), e.get("referenceTermsFound")))
for condition in ("1080", "native"):
    for frac in (0.5, 0.25, 0.125, 0.0625):
        es = [e for c, e in scal if c == condition and e["areaFraction"] == frac and e["referenceLines"] >= 5]
        if es:
            print(f"- {condition} 面积 {frac}（参照 ≥ 5 行的 {len(es)} 个样本）：参照行找回中位数 {med([e.get('referenceLinesFound') for e in es])}，"
                  f"参照词找回中位数 {med([e.get('referenceTermsFound') for e in es])}，耗时中位数 {med([e['ocrMs'] for e in es])} ms")

print("\n## 窗口清单没有保留、但 (3) 截得到的窗口（完全被遮住或只露一条边）")
for name, report in runs:
    for c in report["conditions"]:
        for h in c.get("hiddenWindowsCapturedByM3", []):
            print(f"- {name} {c['condition']}: {h['category']} {h['framePoints']} 行 {h['m3']['lines']} 字符 {h['m3']['chars']}")

print("\n## 布局统计")
for name, report in runs:
    l = report["layout"]
    print(f"- {name.replace('.json', '')}: 原始窗口 {l['rawWindows']}（普通层 {l['rawNormalLayerWindows']}，更高层 {l['rawUpperLayerWindows']}，"
          f"其中盖住半块屏以上的 {l['upperLayerWindowsCoveringHalfADisplay']}）；保留 {l['keptWindows']}；"
          f"排除区域 {l['excludedRegionRects']}；清单耗时 {l['inventoryMs']} ms")
