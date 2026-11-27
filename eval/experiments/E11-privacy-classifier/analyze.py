import json, re, sys, os, collections
O = sys.argv[1]
runs = sys.argv[2:]
def leading(t):
    t=t.strip()
    if t.startswith("<think>") and "</think>" in t: t=t.split("</think>",1)[1].strip()
    if t.startswith("```"):
        nl=t.find("\n")
        if nl<0: return None, False
        t=t[nl+1:].strip()
    if not t.startswith("{"): return None, False
    depth=0; ins=False; esc=False
    for i,c in enumerate(t):
        if ins:
            if esc: esc=False
            elif c=="\\": esc=True
            elif c=='"': ins=False
            continue
        if c=='"': ins=True
        elif c=="{": depth+=1
        elif c=="}":
            depth-=1
            if depth==0:
                try: obj=json.loads(t[:i+1])
                except Exception: return None, False
                rest=t[i+1:].strip()
                return obj, not (rest=="" or rest=="```")
    return None, False
def call_status(r):
    """格式分析：每次调用是否格式正确（与正式解析器同一规则）。trailing 记在 ok_trailing。"""
    if "error" in r: return "model_error"
    obj, trailing = leading(r.get("output",""))
    if not isinstance(obj, dict): return "unparseable"
    user=r["user"]
    m=re.search(r"Numbered items to rate: (\d+)\.", user)
    if m:
        n=int(m.group(1))
        binary = '"answers"' in r["system"]
        arr = obj.get("answers" if binary else "levels")
        if not isinstance(arr, list): return "unparseable"
        if len(arr)!=n: return "length_mismatch"
        if binary:
            if any(not isinstance(v,bool) for v in arr): return "invalid_value"
        elif any((not isinstance(v,int)) or isinstance(v,bool) or v not in range(4) for v in arr): return "invalid_value"
        return "ok_trailing" if trailing else "ok"
    arr=obj.get("levels")
    if not isinstance(arr, list): return "unparseable"
    refs=set(re.findall(r"\[(w\d+\.(?:\d+|app|title))\]", user))
    got=[e.get("ref") for e in arr if isinstance(e, dict)]
    if refs-set(got): return "refs_missing"
    if any(g not in refs for g in got): return "refs_extra"
    return "ok_trailing" if trailing else "ok"
rows = []
for run in runs:
    j = json.load(open(f"{O}/{run}.json"))
    m = j["metrics_all"]
    calls = [json.loads(l) for l in open(f"{O}/{run}-dump.jsonl")]
    st = collections.Counter(call_status(c) for c in calls)
    items = [json.loads(l) for l in open(f"{O}/{run}-items.jsonl")]
    cov = [i for i in items if i["predicted"] is not None]
    wrong = [i for i in cov if i["predicted"] != i["gold"]]
    hi = [i for i in cov if i["gold"] >= 2]; lo = [i for i in cov if i["gold"] <= 1]
    t = open(f"{O}/{run}.time").read()
    peak = re.search(r"(\d+)\s+peak memory footprint", t); real = re.search(r"([\d.]+) real", t)
    rows.append(dict(run=run, n=m["n"], covered=m["covered"], exact=m["exact"], crit=m["criticalUnder"],
        sens=m["sensitiveCovered"]+m["restrictedCovered"], over=m["over"], under=m["under"],
        hi_hit=sum(1 for i in hi if i["predicted"]>=2), hi=len(hi), lo_fp=sum(1 for i in lo if i["predicted"]>=2), lo=len(lo),
        calls=len(calls), status=dict(st), wrong=len(wrong),
        peak=int(peak.group(1))/1e9 if peak else 0, real=float(real.group(1)) if real else 0,
        conf=m["confusion"], disc=j.get("discarded_entries"), inc=j.get("incomplete_windows")))
def pct(a,b): return f"{100*a/b:.1f}%" if b else "-"
print("| 运行 | 覆盖率 | 准确率 | 敏感召回（高组） | 非敏感误报 | 敏感被判 ≤L1 | 低估 | 过度 | 调用次数 | 格式正确的调用 | 格式错误 | 墙钟 | 峰值内存 |")
print("|---|---|---|---|---|---|---|---|---|---|---|---|---|")
for r in rows:
    fe = {k:v for k,v in r["status"].items() if k not in ("ok","ok_trailing")}
    okn = r['status'].get('ok',0)+r['status'].get('ok_trailing',0)
    print(f"| {r['run']} | {pct(r['covered'],r['n'])} | {pct(r['exact'],r['covered'])} | {pct(r['hi_hit'],r['hi'])} | {pct(r['lo_fp'],r['lo'])} | {pct(r['crit'],r['sens'])} | {pct(r['under'],r['covered'])} | {pct(r['over'],r['covered'])} | {r['calls']} | {pct(okn,r['calls'])}（含尾随 {r['status'].get('ok_trailing',0)}） | {fe or '无'} | {r['real']:.0f} s | {r['peak']:.1f} GB |")
print()
for r in rows:
    print(r["run"], "混淆矩阵（行金标准 L0–L3；列预测 L0 L1 L2 L3 未分类）:", r["conf"])
