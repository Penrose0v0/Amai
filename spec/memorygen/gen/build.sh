#!/bin/sh
# 把记忆生成（Sources/AmaiMemoryAgent）里不碰数据库的部分连同 AmaiCore、AmaiAgent 复制到临时目录，
# 用 swiftc 直接编译参照输出生成器。不改动正式源码，不经过 SwiftPM，不链接 GRDB（做法同 spec/agent/gen/build.sh）。
#
#   spec/memorygen/gen/build.sh <构建目录>      # 生成 <构建目录>/memorygenref
#   <构建目录>/memorygenref spec/memorygen      # 重新生成 spec/memorygen 下由 Swift 求值的全部向量
#   python3 spec/memorygen/gen/literals.py . spec/memorygen   # 重新生成 literals.jsonl、rejections.jsonl（静态提取）
#
# AmaiMemoryAgent 整体依赖 AmaiStore（GRDB），不能单独编译。原样取用的文件：
#   GenerationPrompts.swift、GenerationPlanner.swift、MemoryPolicy.swift、MemoryText.swift
# 在**副本**上裁剪的文件（正式源码不动），逐条如下：
#   1. RunEvidence.swift：只留到 `EvidenceRef` 的定义结束（第一个顶格的 `}`）。裁掉 `RunEvidenceIndex`
#      （它的 `note(_:)` 用到存储层的 `ObservationDetail`）。
#   2. GenerationTools.swift：删掉 `ToolText.disclosure`（用到存储层的 `Disclosure`）。其余原样：
#      `GenerationToolEnvironment`、`GenerationTools.standardGroups` / `catalog`、`ToolText` 的各段文字与 `page`、`excerpt`。
#   3. OverviewTools.swift、ObservationTools.swift、ActivityTools.swift、MemoryTools.swift、PersonTools.swift：
#      每个 `AgentTool(…) { arguments, context in … }` 的处理函数体换成 `{ _, _ in .text("") }`（处理函数读写数据库）。
#      名称、说明、参数 schema、读写标记这四个实参一个字符都不动，所以它们（含字符串插值）仍由 Swift 真实求值。
#   4. ObservationTools.swift：只留到 `ObservationTools` 的定义结束（第一个顶格的 `}`）。裁掉 `AttributionMarks`
#      （用到存储层的 `ObservationDetail`、`DraftGeometry`）。
#   5. 删掉只被处理函数用到、签名里有存储层类型的辅助函数：
#      ActivityTools 的 `header`、`origin`；MemoryTools 的 `facts`、`observation`、`header`；
#      PersonTools 的 `attributes`、`summary`、`linkedPeopleNote`。
#   6. 所有文件去掉 `import AmaiCore` / `import AmaiAgent` / `import AmaiStore`（单模块直接编译）。
# 存储层与写入一侧的五个类型（`AmaiDatabase`、`RunReadLedger`、`RunEvidenceIndex`、`MemoryWriter`、`RunReadClassifier`）
# 由 stubs.swift 给出空的替身：建工具目录只是把它们传来传去，不调用任何方法。
# `MemoryGenerationTask.digest`（运行记录里 promptDigest 的算法）从源文件里原样截出函数体，包进一个 enum。
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
out="${1:?usage: build.sh <构建目录>}"
agent="$repo/Sources/AmaiMemoryAgent"
rm -rf "$out/src"
mkdir -p "$out/src"
cp "$repo"/Sources/AmaiCore/*.swift "$out/src/"
for f in "$repo"/Sources/AmaiAgent/*.swift; do cp "$f" "$out/src/Agent_$(basename "$f")"; done
for f in GenerationPrompts GenerationPlanner MemoryPolicy MemoryText; do cp "$agent/$f.swift" "$out/src/Memory_$f.swift"; done

# 1. EvidenceRef。
awk '{ print } /^}$/ { exit }' "$agent/RunEvidence.swift" > "$out/src/Memory_RunEvidence.swift"
grep -q 'public enum EvidenceRef' "$out/src/Memory_RunEvidence.swift"
! grep -q 'RunEvidenceIndex {' "$out/src/Memory_RunEvidence.swift"

# 删掉一个四格缩进的成员函数：从它的 `static func 名字(` 一行到其后第一个只有 `    }` 的行。
drop_members() {
    awk -v names="$1" '
        BEGIN { pattern = "^    (private |fileprivate )?static func (" names ")\\(" }
        !skip && $0 ~ pattern { skip = 1; dropped++; next }
        skip { if ($0 == "    }") skip = 0; next }
        { print }
        END { if (dropped != split(names, parts, "|")) { print "drop_members: expected " names ", dropped " dropped > "/dev/stderr"; exit 1 } }
    '
}
# 把处理函数体换成空的。开头与结尾两行在这五个文件里的缩进是固定的（12 个空格）。
stub_handlers() {
    awk '
        /^            \) \{ arguments, context in$/ { print "            ) { _, _ in .text(\"\") },"; skip = 1; stubbed++; next }
        skip { if ($0 == "            },") skip = 0; next }
        { print }
        END { if (skip || stubbed == 0) { print "stub_handlers: unbalanced" > "/dev/stderr"; exit 1 } }
    '
}

# 2. GenerationTools。
drop_members 'disclosure' < "$agent/GenerationTools.swift" > "$out/src/Memory_GenerationTools.swift"
# 3–5. 各组工具。
stub_handlers < "$agent/OverviewTools.swift" > "$out/src/Memory_OverviewTools.swift"
awk '{ print } /^}$/ { exit }' "$agent/ObservationTools.swift" | stub_handlers > "$out/src/Memory_ObservationTools.swift"
stub_handlers < "$agent/ActivityTools.swift" | drop_members 'header|origin' > "$out/src/Memory_ActivityTools.swift"
stub_handlers < "$agent/MemoryTools.swift" | drop_members 'facts|observation|header' > "$out/src/Memory_MemoryTools.swift"
stub_handlers < "$agent/PersonTools.swift" | drop_members 'attributes|summary|linkedPeopleNote' > "$out/src/Memory_PersonTools.swift"
# 工具的个数没有因为裁剪而变：源文件里有多少个 `try AgentTool(`，副本里就有多少个。
for f in OverviewTools ObservationTools ActivityTools MemoryTools PersonTools; do
    test "$(grep -c 'try AgentTool(' "$agent/$f.swift")" = "$(grep -c 'try AgentTool(' "$out/src/Memory_$f.swift")"
    test "$(grep -c 'try AgentTool(' "$agent/$f.swift")" = "$(grep -c '{ _, _ in .text("") },' "$out/src/Memory_$f.swift")"
done

# promptDigest 的算法。
{
    echo "import CryptoKit"
    echo "import Foundation"
    echo "enum TaskDigest {"
    awk '/^    static func digest\(_ text: String\) -> String \{$/ { on = 1 } on { print } on && /^    }$/ { exit }' \
        "$agent/MemoryGenerationTask.swift"
    echo "}"
} > "$out/src/Memory_TaskDigest.swift"
grep -q 'SHA256' "$out/src/Memory_TaskDigest.swift"

# 6. 单模块直接编译。
sed -i '' -e '/^import AmaiCore$/d' -e '/^import AmaiAgent$/d' -e '/^import AmaiStore$/d' "$out"/src/*.swift
cp "$here/stubs.swift" "$out/src/stubs.swift"
cp "$here/main.swift" "$out/src/main.swift"
swiftc -O -package-name amai "$out"/src/*.swift -o "$out/memorygenref"
echo "built $out/memorygenref"
