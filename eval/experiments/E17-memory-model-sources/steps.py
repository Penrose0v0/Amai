#!/usr/bin/env python3
"""steps.py <before|after> <run.out>…：从 amai-agent shadow --trace 的输出里算每一步的模型耗时与实际重算的 token。
before：旧的用量口径（in = 这一步实际算的 token，cached 只是 0/1 标记）。after：in = 提示词总长，cached = 命中缓存的。"""
import re, sys, statistics as st
mode = sys.argv[1]
def parse(path):
    text = open(path).read()
    total_s = int(re.search(r'· (\d+) s$', text.split('\n')[1]).group(1))
    steps = []
    for m in re.finditer(r'^  #(\d+) in (\d+) / cached (\d+) / out (\d+) · (.*)$', text, re.M):
        tools = [] if m.group(5).startswith('（') else m.group(5).split('; ')
        steps.append(dict(n=int(m.group(1)), inp=int(m.group(2)), cached=int(m.group(3)), out=int(m.group(4)), calls=len(tools)))
    ends = [(int(m.group(1)), m.group(2)) for m in re.finditer(r'^  \+(\d+)ms tool\.(start|end) ', text, re.M)]
    # 每次调用：start（未知工具没有）+ end。按 end 切分。
    calls, cur = [], None
    for t, kind in ends:
        if kind == 'start': cur = t
        else:
            calls.append((cur if cur is not None else t, t)); cur = None
    i, prev_end = 0, 0
    for s in steps:
        if s['calls']:
            mine = calls[i:i + s['calls']]; i += s['calls']
            if not mine: s['sec'] = None; continue
            s['sec'] = (mine[0][0] - prev_end) / 1000; prev_end = mine[-1][1]
        else:
            s['sec'] = max(0.0, total_s - prev_end / 1000)
        s['fresh'] = s['inp'] if mode == 'before' else s['inp'] - s['cached']
        s['prompt'] = None if mode == 'before' else s['inp']
    return steps, total_s
for path in sys.argv[2:]:
    steps, total = parse(path)
    warm = [s for s in steps[1:] if s.get('sec') is not None]
    short = [s for s in warm if s['out'] <= 150]
    name = path.split('/')[-1].replace('.out', '')
    fresh = sum(s['fresh'] for s in steps)
    line = f"{name:16} steps {len(steps):3} · {total:5}s · 实际重算 {fresh:8} token"
    if mode == 'after':
        prompt = sum(s['inp'] for s in steps); line += f"（提示词合计 {prompt}，命中 {100*(prompt-fresh)/prompt:.0f}%）"
    if warm:
        line += f" · 第 2 步起每步重算 中位 {int(st.median(s['fresh'] for s in warm))}"
        line += f" · 每步耗时 中位 {st.median(s['sec'] for s in warm):.1f}s"
    if short:
        line += f" · 短输出步（≤150 token，{len(short)} 步）中位 {st.median(s['sec'] for s in short):.1f}s"
    print(line)
