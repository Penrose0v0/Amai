#!/usr/bin/env python3
"""在源码副本上裁剪依赖 GRDB 的部分（见 build.sh 开头的说明）。原文一行不改，只是删掉或挪进不依赖数据库的函数。"""
import sys
from pathlib import Path

repo, src = Path(sys.argv[1]), Path(sys.argv[2])


def lines_of(path):
    return path.read_text(encoding="utf-8").split("\n")


def index(lines, needle, start=0):
    for i in range(start, len(lines)):
        if needle in lines[i]:
            return i
    raise SystemExit(f"trim.py: marker not found: {needle!r}")


def index_exact(lines, exact, start=0):
    for i in range(start, len(lines)):
        if lines[i] == exact:
            return i
    raise SystemExit(f"trim.py: line not found: {exact!r}")


def drop_block(path, marker, end):
    """删掉从含 marker 的那一行到其后第一行等于 end 的那一行（含两端）。"""
    lines = lines_of(path)
    a = index(lines, marker)
    b = index_exact(lines, end, a)
    del lines[a:b + 1]
    path.write_text("\n".join(lines), encoding="utf-8")


# AssistantMemorySource：去掉 `extension MemoryAPI: AssistantMemorySource`（文件末尾）。
path = src / "Assistant_AssistantMemorySource.swift"
lines = lines_of(path)
path.write_text("\n".join(lines[:index(lines, "/// 记忆目录（Markdown）作为来源")]) + "\n", encoding="utf-8")

# MemoryRecall、AssistantSession：去掉以 MemoryAPI 为参数的便捷初始化器。
drop_block(src / "Assistant_MemoryRecall.swift", "/// 记忆目录作为来源（隔离预览、评测）。", "    }")
drop_block(src / "Assistant_AssistantSession.swift", "/// 记忆目录作为来源（隔离预览、评测）。", "    }")

# MemoryHybridSearch：不依赖数据库的部分。
hybrid = lines_of(repo / "Sources/AmaiMemory/MemoryHybridSearch.swift")
a = index(hybrid, "public struct MemorySearchOptions")
options = hybrid[index(hybrid, "/// 混合检索的参数。", 0):index_exact(hybrid, "}", a) + 1]
a = index(hybrid, "// 融合（OpenClaw hybrid.ts）")
fusion = hybrid[a:index(hybrid, "return Self.diversify(decayed", a)]
a = index(hybrid, "let present = Set(chunk.terms")
keyword = hybrid[a:index(hybrid, "let boost = ", a) + 1]
a = index(hybrid, "    // MARK: - Scoring")
scoring = hybrid[a:index(hybrid, "    static func encode", a)]

api = lines_of(repo / "Sources/AmaiMemory/MemoryAPI.swift")
timeline = api[index(api, "/// 时间线中的一个活动片段"):index(api, "// MARK: - API")]

chat = lines_of(repo / "Sources/AmaiAssistant/ChatSessionStore.swift")
a = index(chat, "    static func title(from text: String) -> String {")
title = chat[a:index_exact(chat, "    }", a) + 1]

generated = [
    "// 由 spec/assistant/gen/trim.py 从 MemoryHybridSearch.swift、MemoryAPI.swift、ChatSessionStore.swift 摘出。",
    "import Foundation",
    "",
    *options,
    "",
    "enum MemoryAPI { static let maxSearchLimit = 50 }",
    "",
    *timeline,
    "enum ChatSessionStore {",
    *title,
    "}",
    "",
    "enum MemoryIndex {",
    "    struct ChunkRow { let id: Int64; let heading: String; let day: Date?; let terms: String }",
    "    struct Candidate { let row: ChunkRow; var keyword: Double?; var vector: Double? }",
    "",
    "    static func select(_ merged: [Int64: Candidate], vectorUsed: Bool, options: MemorySearchOptions) -> [(candidate: Candidate, score: Double, ranking: Double)] {",
    *fusion,
    "        return Self.diversify(decayed, lambda: options.mmrLambda, limit: options.maxResults)",
    "    }",
    "",
    "    static func keywordScore(rank: Double, terms: [String], chunk: ChunkRow) -> Double {",
    *keyword,
    "            return (Self.score(bm25: rank) + boost) / (1 + boost)",
    "    }",
    "",
    *scoring,
    "}",
    "",
]
(src / "Memory_Extracted.swift").write_text("\n".join(generated), encoding="utf-8")
