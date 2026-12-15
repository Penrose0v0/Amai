#!/bin/sh
# 把 Sources/AmaiCore 与 Sources/AmaiPrivacy 里含提示词、请求构造与回复解析的两个文件复制到临时目录，
# 用 swiftc 直接编译参照输出生成器。不改动正式源码，不经过 SwiftPM（做法同 spec/agent/gen/build.sh）。
#
# AmaiPrivacy 整体依赖 AmaiStore（GRDB），不能单独编译，所以只取：
#   - PrivacyStandard.swift（p6 标准、按顺序输出的提示词与解析、OrderedPrivacyClassifier）
#   - PrivacyClassifier.swift（契约、编号格式的提示词与解析、ChatModelPrivacyClassifier）
# 它们从 AmaiStore 只用到 PrivacyClassificationWindow 这一个结构体：从 AmaiStore 的源文件里原样截出它的定义。
# PrivacyClassificationService / Worker / MemoryEngineClassifier 不在其中；Service 里唯一进入提示词的字面量
# （派生数据的窗口名）由下面的 sed 从源文件里取出，生成器原样输出。
#
#   spec/privacy/gen/build.sh <构建目录>      # 生成 <构建目录>/privacyref
#   <构建目录>/privacyref spec/privacy        # 重新生成 spec/privacy 下的全部向量
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
out="${1:?usage: build.sh <构建目录>}"
rm -rf "$out/src"
mkdir -p "$out/src"
cp "$repo"/Sources/AmaiCore/*.swift "$out/src/"
cp "$repo/Sources/AmaiPrivacy/PrivacyStandard.swift" "$out/src/Privacy_PrivacyStandard.swift"
cp "$repo/Sources/AmaiPrivacy/PrivacyClassifier.swift" "$out/src/Privacy_PrivacyClassifier.swift"
# 单模块直接编译：去掉对 AmaiCore、AmaiStore 的导入。
sed -i '' -e '/^import AmaiCore$/d' -e '/^import AmaiStore$/d' "$out"/src/*.swift
# PrivacyClassificationWindow 的定义（到第一个顶格的 `}` 为止）。
{
    echo "import Foundation"
    awk '/^public struct PrivacyClassificationWindow/ { on = 1 } on { print } on && /^}/ { exit }' \
        "$repo/Sources/AmaiStore/AmaiDatabase+PrivacyClassification.swift"
} > "$out/src/Store_PrivacyClassificationWindow.swift"
# 派生数据（记忆、活动、笔记）分类时的窗口名。
name="$(sed -n 's/.*appName: \("Amai memory[^"]*"\).*/\1/p' "$repo/Sources/AmaiPrivacy/PrivacyClassificationService.swift")"
test -n "$name"
echo "let derivedWindowAppName = $name" > "$out/src/Service_literals.swift"
cp "$here/main.swift" "$out/src/main.swift"
swiftc -O -package-name amai "$out"/src/*.swift -o "$out/privacyref"
echo "built $out/privacyref"
