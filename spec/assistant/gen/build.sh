#!/bin/sh
# 把助手里不碰数据库的 Swift 源码复制到临时目录，用 swiftc 直接编译参照输出生成器。
# 不改动正式源码，不经过 SwiftPM（做法同 spec/agent/gen/build.sh）。
#
#   spec/assistant/gen/build.sh <构建目录>      # 生成 <构建目录>/assistantref
#   <构建目录>/assistantref spec/assistant      # 重新生成 spec/assistant 下的全部向量
#
# 原样复制：Sources/AmaiCore 全部；AmaiMemory 的 MemoryDirectory、MemorySearchText；
# AmaiAssistant 的 AssistantTypes、ContextBuilder、DateMentions、ScreenLook。
# 在副本上裁剪（trim.py，依赖 GRDB 的部分编不进来）：
#   - AssistantMemorySource：去掉文件末尾的 `extension MemoryAPI: AssistantMemorySource`；
#   - MemoryRecall、AssistantSession：各去掉一个以 MemoryAPI 为参数的便捷初始化器；
#   - MemoryHybridSearch：只取 MemorySearchOptions、打分函数（calibrate、linear、score(bm25:)、decay、diversify），
#     以及 search() 里"融合 → 门槛 → 衰减 → 排序"的那一段与 keywordCandidates 里算得分的四行，
#     原文包进不依赖数据库的函数（select、keywordScore）；
#   - MemoryAPI：只取 TimelineEntry、DayTimeline 两个结构体；
#   - ChatSessionStore：只取 title(from:)。
# main.swift 里有生成用的假对象（不是被测代码）：脚本化的 ChatModel、假的 LiveContextReading、
# 返回固定数据的 AssistantMemorySource、可调的时钟；AssistantSession、MemoryRecall、ContextBuilder、DateMentions 等原样运行。
# 产出：strings.json、text.jsonl、dates.jsonl、hybrid.jsonl、context.jsonl、recall.jsonl、session.jsonl（见 spec/assistant/README.md）。
# DatabaseMemorySource、MemoryIndex 的数据库部分、ChatSessionStore 的存取不在其中（由 Go 侧的移植测试覆盖）。
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
out="${1:?usage: build.sh <构建目录>}"
rm -rf "$out/src"
mkdir -p "$out/src"
cp "$repo"/Sources/AmaiCore/*.swift "$out/src/"
for f in MemoryDirectory MemorySearchText; do cp "$repo/Sources/AmaiMemory/$f.swift" "$out/src/Memory_$f.swift"; done
for f in AssistantTypes ContextBuilder DateMentions ScreenLook AssistantMemorySource MemoryRecall AssistantSession; do
  cp "$repo/Sources/AmaiAssistant/$f.swift" "$out/src/Assistant_$f.swift"
done
python3 "$here/trim.py" "$repo" "$out/src"
# 单模块直接编译：去掉对其他模块的导入。
sed -i '' -e '/^import AmaiCore$/d' -e '/^import AmaiMemory$/d' "$out"/src/*.swift
cp "$here/main.swift" "$out/src/main.swift"
swiftc -Onone -package-name amai "$out"/src/*.swift -o "$out/assistantref"
echo "built $out/assistantref"
