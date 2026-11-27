#!/usr/bin/env python3
"""打印一次影子运行写下的活动与记忆（只用于 E12 的合成数据库）。用法：dump.py <store 目录>..."""
import os
import sqlite3
import sys

for store in sys.argv[1:]:
    if not os.path.exists(os.path.join(store, "SYNTHETIC")):
        sys.exit(f"{store}: 不是合成数据库（没有 SYNTHETIC 标记），拒绝读取")
    db = sqlite3.connect(f"file:{os.path.join(store, 'amai.sqlite')}?mode=ro", uri=True)
    print(f"===== {store}")
    for start, end, title, summary in db.execute(
        "SELECT time(start_time,'unixepoch','+9 hours'), time(end_time,'unixepoch','+9 hours'), title, summary FROM activity ORDER BY start_time"
    ):
        print(f"[活动 {start}–{end}] {title}\n    {summary}")
    for category, section, text, status in db.execute(
        "SELECT category, section, text, status FROM memory ORDER BY category, created_at"
    ):
        print(f"[记忆 {category}/{section}{'' if status == 'active' else ' · ' + status}] {text}")
