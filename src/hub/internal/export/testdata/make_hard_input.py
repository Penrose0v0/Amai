#!/usr/bin/env python3
"""写出一份覆盖各种边界情况的**合成** Markdown 记忆目录与旧片段目录，作为导出差分测试的输入。

用法：make_hard_input.py <输出目录>   → <输出目录>/memory 与 <输出目录>/extracted

内容全部是虚构的。前半部分与 Tests/AmaiMemoryMigrationTests/MemoryMigrationSupport.swift 的 HardCases 相同
（CRLF、BOM、行尾空白、代码块里的标记、缺结束标记、不规范的条目……），后半部分补上三种记忆语言的小节名、
没有区块的文件、只有片段的日子、只有摘要 / 只有时间线 / 只有手写内容的 daily。
"""
import json
import os
import sys

A = "11111111-1111-4111-8111-111111111111"
B = "22222222-2222-4222-8222-222222222222"
C = "33333333-3333-4333-8333-333333333333"
D = "44444444-4444-4444-8444-444444444444"
E = "55555555-5555-4555-8555-555555555555"
F = "66666666-6666-4666-8666-666666666666"
G = "77777777-7777-4777-8777-777777777777"
H = "88888888-8888-4888-8888-888888888888"

files = {}

files["work.md"] = (
    "# 工作\r\n\r\n手写的第一段，行尾有空格   \r\n\r\n\r\n\r\ncafé ｆｕｌｌ　ｗｉｄｔｈ 👩‍👩‍👧‍👦\n"
    "\n## Amai 整理的记忆\n\n"
    "<!-- amai:memory:begin · 由 Amai 根据每日记录自动维护 -->\n"
    "### Lumen <!-- project:p-111111 aka:Atlas -->\n"
    "- 完成同步协议草案 <!-- src:2026-10-19,2026-10-20 -->\n"
    "  - 嵌套的子条目，是我自己加的\n"
    "  - 第二个子条目\n"
    "- 被我改过文字的条目 <!-- src:2026-10-21 kind:inferred -->\n"
    "- 去掉了注释的条目\n"
    "\n"
    "区块里的一段手写说明。\n"
    "\n"
    "还有第二段。\n"
    "### Lumen Lab\n"
    "- 完成同步协议草案 <!-- src:2026-10-22 -->\n"
    "- 注释里夹了别的文字 <!-- src:2026-10-22 这是我的备注 -->\n"
    "- 字段顺序不规范   <!--  txn:2026-10-20   src:2026-10-20 -->\n"
    "### 空的小节\n"
    "### 变更记录\n"
    "- 2026-10-25 撤下：「后端原型使用 Python 编写」（已迁移到 Go） <!-- src:2026-10-25 -->\n"
    "<!-- amai:memory:end -->\n"
    "\n## 我自己的备忘\n\n- 一\n  - 二\n\n\n末尾没有换行"
)

files["goals.md"] = (
    "# 目标\n\n下面是我记的格式示例：\n\n```markdown\n<!-- amai:memory:begin · 示例 -->\n- 这不是记忆 <!-- src:2026-01-01 -->\n"
    "<!-- amai:memory:end -->\n```\n\n## Amai 整理的记忆\n\n"
    "<!-- amai:memory:begin · x -->\n"
    "- 不属于任何小节的条目 <!-- src:2026-10-11 -->\n"
    "### Plans\n- 明年投稿 <!-- src:2026-10-12 -->\n"
    "### 自定义小节\n- 每周复盘一次 <!-- src:2026-10-13 -->\n"
    "### 長期目標\n- 三年内完成学位 <!-- src:2026-10-14 -->\n"
    "### 决策\n- 放弃第二专业 <!-- src:2026-10-15 -->\n"
    "### 计划\n- 同一个小节换了语言又出现一次 <!-- src:2026-10-16 -->\n"
    "### Change history\n- 2026-10-20 retired: \"learn Rust\" <!-- src:2026-10-20 -->\n"
    "<!-- amai:memory:end -->\n"
)

files["health.md"] = (
    "# 健康\n\n我自己记的：最近睡得不好。\n\n## Amai 整理的记忆\n\n<!-- amai:memory:begin · x -->\n### 健康关注\n"
    "- 偶尔胸闷 <!-- src:2026-11-03 -->\n\n后面被我不小心删掉了结束标记\n"
)

files["finance.md"] = (
    "﻿# 财务\n\n## Amai 整理的记忆\n\n<!-- amai:memory:begin · x -->\n### 支出\n"
    "- 11 月房租 85000 日元〔85000 JPY〕 <!-- src:2026-10-20 amount:85000 cur:JPY txn:2026-10-20 -->\n"
    "- 备注里有空格的条目 <!-- src:2026-10-21 note:a%20b%25 -->\n"
    "### Income\n- Monthly stipend 120000 JPY <!-- src:2026-10-22 amount:120000 cur:JPY -->\n"
    "<!-- amai:memory:end -->\n"
)

# 只有标题与手写内容，没有系统区块。
files["general.md"] = "# 我的档案\n\n只有手写内容，没有系统区块。\n\n```\n没有合上的代码块\n"

# 没有一级标题；区块在文件开头；区块之后有手写内容；结束标记后没有换行以外的东西。
files["social.md"] = (
    "<!-- amai:memory:begin · x -->\n"
    "### 林溪 <!-- person:p-aaaaaa -->\n"
    "- 林溪是研究室的同学（虚构人物） <!-- src:2026-10-18 -->\n"
    "- Shares a desk with 林溪 on Fridays <!-- src:2026-10-19 -->\n"
    "### 田中\n"
    "- 田中さんは共同研究者（架空の人物） <!-- src:2026-10-20 -->\n"
    "<!-- amai:memory:end -->\n"
    "\n写在区块后面的话。\n"
)

DAY = "2026-10-20"
files[f"daily/{DAY}.md"] = (
    f"# {DAY}\n\n## 摘要\n\n<!-- amai:digest:begin · 由 Amai 每日整理自动生成 -->\n"
    "活跃 2 小时 5 分（工作 2 小时 5 分），09:00–11:05。\n\n主要在写同步协议。\n\n- 完成草案\n"
    "<!-- amai:digest:end -->\n\n## 时间线\n\n"
    "<!-- amai:timeline:begin · x -->\n"
    f"- 09:00–10:30 编写同步协议草案 <!-- seg:{A} conf:0.88 src:mlx:test -->\n"
    "  在编辑器里写协议文档。\n"
    f"- 10:30–10:45 〔低置信〕使用浏览器 <!-- seg:{B} conf:0.30 src:fallback:metadata -->\n"
    "这一行是我在区块里随手写的\n"
    f"- 10:45–11:05 片段数据里已经没有的条目 <!-- seg:{C} conf:0.75 src:mlx:test -->\n"
    "  只在 Markdown 里留着。\n"
    "- 11:10–11:20 标识不是 UUID 的条目 <!-- seg:ABC conf:0.90 src:eval -->\n"
    "<!-- amai:timeline:end -->\n\n## 我的笔记\n\n今天身体不太舒服，下午去了医院。\r\n\r\n- 花了 3200 日元\n"
)

# 英文小节标题；时间线在前、摘要在后；摘要为空。
files["daily/2026-10-21.md"] = (
    "# 2026-10-21\n\n## Timeline\n\n"
    "<!-- amai:timeline:begin · x -->\n"
    f"- 23:30–00:20 Late-night reading <!-- seg:{E} conf:0.66 src:mlx:test -->\n"
    "  Read a paper about CRDTs (synthetic).\n"
    "<!-- amai:timeline:end -->\n\n## Summary\n\n"
    "<!-- amai:digest:begin · x -->\n<!-- amai:digest:end -->\n"
)

# 只有手写内容的一天。
files["daily/2026-10-22.md"] = "这一天只有我自己写的话，没有标题，也没有区块。\n"

# 只有摘要区块、没有时间线；日文标题；文件末尾没有换行。
files["daily/2026-10-23.md"] = (
    "# 2026-10-23\n\n## まとめ\n\n<!-- amai:digest:begin · x -->\n"
    "活動 1 時間（架空のデータ）。\n<!-- amai:digest:end -->"
)

# 不归迁移管的文件。
files["ideas.md"] = "不归迁移管的文件\n"


def seg(i, day, start, end, title, summary="", category="work", confidence=0.88, provider="mlx:test", next_day=False):
    end_day = day
    if next_day:
        y, m, d = day.split("-")
        end_day = f"{y}-{m}-{int(d) + 1:02d}"
    return {
        "id": i,
        "timeRange": {"start": f"{day}T{start}:00+09:00", "end": f"{end_day}T{end}:00+09:00"},
        "title": title, "summary": summary, "category": category, "apps": ["com.example.app"],
        "observations": [], "evidence": [], "confidence": confidence, "provider": provider,
        "updatedAt": f"{end_day}T{end}:00+09:00",
    }


segments = {
    DAY: [
        seg(A, DAY, "09:00", "10:30", "编写同步协议草案", "在编辑器里写协议文档。"),
        seg(B, DAY, "10:30", "10:45", "使用浏览器", category="other", confidence=0.3, provider="fallback:metadata"),
        # 空闲片段不写进 daily。
        seg(D, DAY, "12:00", "13:00", "离开", category="idle", confidence=0.8, provider="rule:idle"),
    ],
    "2026-10-21": [
        seg(E, "2026-10-21", "23:30", "00:20", "Late-night reading", "Read a paper about CRDTs (synthetic).", category="reading",
            confidence=0.66, next_day=True),
    ],
    # 只有片段、没有 Markdown 的一天；标题与摘要里有会破坏区块结构的东西。
    "2026-10-24": [
        seg(F, "2026-10-24", "08:05", "08:55", "标题里有 <!-- 注释符号 --> 与\n换行", "摘要第一行\r\n摘要第二行  ", category="research",
            confidence=0.495),
        seg(G, "2026-10-24", "09:00", "09:30", "论文を読む（架空）", "", category="reading", confidence=1),
    ],
    # 只有一段隐私跳过的片段：不该导出文件。
    "2026-10-25": [
        seg(H, "2026-10-25", "10:00", "10:30", "隐私跳过", category="other", confidence=1, provider="rule:privacy"),
    ],
}


def main():
    out = sys.argv[1]
    for path, text in files.items():
        target = os.path.join(out, "memory", path)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "wb") as handle:
            handle.write(text.encode("utf-8"))
    for day, items in segments.items():
        directory = os.path.join(out, "extracted", day)
        os.makedirs(directory, exist_ok=True)
        with open(os.path.join(directory, "segments.json"), "w", encoding="utf-8") as handle:
            json.dump(items, handle, ensure_ascii=False, sort_keys=True)


if __name__ == "__main__":
    main()
