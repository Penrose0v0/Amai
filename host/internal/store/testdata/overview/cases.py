#!/usr/bin/env python3
"""差分核对的参数组合：给定数据库里采集的起止时间（Unix 秒），输出 `amai-store overview --cases` 要的 JSON 行。

用法：cases.py <最早的 wall_time> <最晚的 wall_time>

组合（时间范围 × 预算 × 访问主体 × 时区）不是全叉乘：整段时间配全部预算与主体，20 分钟的窗口配三种预算与四种主体，
边界情形（空范围、超过一天、半开区间、小数秒、没有数据的时段）配一种预算，另有访问被拒与不同时区的几组。
"""
import json
import math
import sys

t0, t1 = float(sys.argv[1]), float(sys.argv[2])
lo = math.floor(t0 / 60) * 60.0
hi = (math.floor(t1 / 60) + 1) * 60.0

# 授权见 generate.sh：engine:claude-code 是选定的云端引擎；mcp:reader 授权到 L1，mcp:trusted 授权到 L2（额外确认）。
ALLOWED = ["owner", "device:gemma", "engine:claude-code", "mcp:reader", "mcp:trusted"]
# 没有引擎授权的云端引擎；只有别的范围（memory:work）授权的下游 Agent；没有任何授权的助手与下游 Agent。
DENIED = ["engine:unselected", "mcp:memory-only", "assistant", "external:nobody"]
BUDGETS = [("characters", 1), ("characters", 800), ("characters", 2000), ("characters", 6000), ("characters", 20000),
           ("tokens", 1), ("tokens", 400), ("tokens", 1500), ("tokens", 4000), ("tokens", 12000)]
ZONE = "Asia/Tokyo"

cases = []


def add(start, end, unit, budget, principal, zone=ZONE):
    cases.append({"from": start, "to": end, "budget": budget, "unit": unit, "principal": principal, "timeZone": zone})


# 整段。
for unit, budget in BUDGETS:
    for principal in ALLOWED:
        add(lo, hi, unit, budget, principal)

# 20 分钟的窗口（记忆生成的增量运行就是这个粒度）。
start = lo
windows = 0
while start < hi and windows < 6:
    for unit, budget in [("characters", 800), ("tokens", 1500), ("tokens", 4000)]:
        for principal in ["owner", "device:gemma", "mcp:reader", "mcp:trusted"]:
            add(start, start + 1200, unit, budget, principal)
    start += 1200
    windows += 1

# 边界情形。
SPECIAL = [
    (hi, lo),                        # from > to：空的概览
    (lo, lo),                        # from == to
    (lo - 90000, hi + 30),           # 超过一天：时间带日期
    (t0, t1),                        # 半开区间：恰好在 t1 的采集不算
    (t0 + 0.001, t1 + 0.001),        # 小数秒的边界
    (lo + 123.456, lo + 1500.789),
    (lo - 7200, lo - 3600),          # 没有数据的时段
    (lo + 600, lo + 660),            # 一分钟
]
for start, end in SPECIAL:
    for principal in ["owner", "engine:claude-code", "mcp:reader"]:
        add(start, end, "tokens", 1500, principal)

# 访问被拒。
for principal in DENIED:
    add(lo, hi, "tokens", 1500, principal)

# 时区只影响渲染：半小时偏移、负偏移、夏令时地区、UTC。
for zone in ["UTC", "Asia/Kolkata", "America/New_York", "Pacific/Chatham"]:
    for principal in ["owner", "mcp:trusted"]:
        add(lo, hi, "tokens", 4000, principal, zone)
        add(lo - 90000, hi + 30, "characters", 6000, principal, zone)

for case in cases:
    print(json.dumps(case, ensure_ascii=False))
