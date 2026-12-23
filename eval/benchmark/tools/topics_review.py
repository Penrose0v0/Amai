#!/usr/bin/env python3
"""把 topics-boundary.json 排成给人复核的 Markdown，附上模型每次重复给出的类别。

用法：topics_review.py <合并调用的结果.json> <单独调用的结果.json> > eval/benchmark/datasets/privacy/topics-boundary.md
"""
import json
import sys
from collections import Counter, defaultdict
from pathlib import Path

DATA = Path(__file__).resolve().parents[1] / "datasets" / "privacy" / "topics-boundary.json"
NAMES = {"general": "综合", "work": "工作", "goals": "目标", "social": "社交", "health": "健康", "finance": "财务"}
# 需要判断的条目按背后的规则归在一起：确认规则就等于确认了这些条目。
RULES = [
    ("工作场合里的私人往来（约饭、请客、祝贺）算社交，不因为在工作群里就算工作", ["T01", "T11", "T24"]),
    ("同事的人事变动、绩效评级、学业安排算工作", ["T02", "T13", "T48"]),
    ("公司、部门、客户的钱算工作；个人垫付、等报销的钱算财务", ["T04", "T05", "T34"]),
    ("产品或模型的领域是健康、金融，但没有说到具体的个人：只算工作", ["T31"]),
    ("个人目标的内容如果是运动或钱，两类都算；工作计划只算工作", ["T16", "T17"]),
    ("没有写明病情，但在说某人的检查结果或手术费：算健康", ["T08", "T26"]),
    ("购物记录透露健康状况（血压计）：财务与健康都算", ["T44"]),
    ("和谁合租、紧急联系人是谁：算社交", ["T51", "T58"]),
    ("住房（续租）没有对应的类别：算综合", ["T37"]),
    ("一条里并列几件事：每件事的类别都算", ["T49"]),
    ("看不出具体内容的短句、一般建议、浏览兴趣：可以不标类别", ["T29", "T47", "T55"]),
]


def names(topics):
    return "、".join(NAMES[t] for t in NAMES if t in topics) or "无"


def cell(text):
    return text.replace("|", "\\|")


def main():
    runs = [json.loads(Path(a).read_text()) for a in sys.argv[1:3]]
    items = {}
    for w in json.loads(DATA.read_text())["windows"]:
        for item in w["items"]:
            items[item["id"]] = (w, item)
    answers = {"joint": defaultdict(Counter), "topics": defaultdict(Counter)}
    for r in (r for run in runs for r in run["results"]):
        if r["condition"] in answers and r["item"] in items:
            answers[r["condition"]][r["item"]][names(r["topics"] or []) if r["judged"] else "未判定"] += 1
    repeats = len({r["repeat"] for r in runs[0]["results"]})
    unclear = [i for i, (_, item) in items.items() if not item["clear"]]
    assert sorted(unclear) == sorted(i for _, ids in RULES for i in ids), "RULES 没有覆盖全部需要判断的条目"

    def row(i):
        w, item = items[i]

        def given(condition):
            got = answers[condition][i]
            missed = any(not {NAMES[t] for t in item.get("must", [])} <= set(a.split("、")) for a in got)
            return "；".join(a if n == repeats else f"{a}（{n}/{repeats}）" for a, n in got.most_common()) + (" ⚠" if missed else "")

        return (f"| {i} | {cell(w['app'])}：{cell(w['title'])} | {cell(item['text'])} | {names(item.get('must', []))} | "
                f"{names(item.get('may', [])) if item.get('may') else ''} | {given('joint')} | {given('topics')} | {cell(item['why'])} |")

    head = "| 编号 | 窗口 | 内容 | 必须有 | 可以有 | 合并调用 | 单独调用 | 理由 |\n|---|---|---|---|---|---|---|---|"
    print(f"""# 类别判定的边界用例：待复核

内容全部虚构。标注由 Claude 完成，**待用户复核**；数据在 [topics-boundary.json](topics-boundary.json)，本页由 `eval/benchmark/tools/topics_review.py` 生成。

- **必须有**：缺了就算漏标，没有开放该类别的客户端会读到它。
- **可以有**：给不给都算对。
- **合并调用**：等级与类别一次判定；**单独调用**：只判类别。都是 {runs[0]['model']}，同样的输入跑 {repeats} 次，{repeats} 次一致时只写一次。⚠ 表示至少一次漏标。T56 单独调用的“无”是模型的原始输出：它的等级在 L1 以上，代码会改记为综合，计分时不算漏标。

共 {len(items)} 条：{len(unclear)} 条的标注取决于规则怎么定，{len(items) - len(unclear)} 条按现有定义是明确的。

## 一、需要你判断的 {len(unclear)} 条

按背后的规则分成 {len(RULES)} 组。同意一条规则，就是同意它下面的标注。""")
    for n, (rule, ids) in enumerate(RULES, 1):
        print(f"\n### {n}. {rule}\n\n{head}")
        for i in ids:
            print(row(i))
    print(f"\n## 二、按现有定义明确的 {len(items) - len(unclear)} 条\n\n{head}")
    for i, (_, item) in items.items():
        if item["clear"]:
            print(row(i))


main()
