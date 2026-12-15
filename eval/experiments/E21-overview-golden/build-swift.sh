#!/bin/sh
# 把概览算法的纯逻辑源文件复制到临时目录后用 swiftc 直接编译参照输出生成器。不改动正式源码，不经过 SwiftPM，不链接 GRDB。
#
# 复制的文件：
#   Sources/AmaiCore/*.swift                          全部（OCRBox、PrivacyLevel、PrivacyBasis 在这里；与 E18 的做法相同）
#   Sources/AmaiStore/PerceptionOverview.swift        类型、预算、渲染（原样）
#   Sources/AmaiStore/PerceptionOverviewBuilder.swift 切分、合并、摘录分配（原样）
#   Sources/AmaiStore/PerceptionOverviewCues.swift    线索（原样）
#   Sources/AmaiStore/DraftGeometry.swift             输入框草稿（原样）
#   Sources/AmaiStore/ElementLabels.swift             界面元素标签（原样）
# 在副本上做的裁剪（正式源码不动）：
#   1. 所有副本里的 `import AmaiCore` 一行删掉（单模块直接编译）。
#   2. Sources/AmaiStore/StoreModels.swift 只取 `public struct ObservationBlock { … }` 这一个类型（文件其余部分是数据库模型）。
#   3. Sources/AmaiStore/AmaiDatabase+Overview.swift（取数，依赖 GRDB）只取两段纯函数：
#      `static func fingerprint(_:)`（包进一个空的 `enum AmaiDatabase`，调用写法不变）与文件末尾的
#      `extension OverviewText { static func measure … }`。SQL、访问主体、日志都不取。
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
out="${1:?usage: build-swift.sh <输出目录>}"
rm -rf "$out/src"
mkdir -p "$out/src"
cp "$repo"/Sources/AmaiCore/*.swift "$out/src/"
store="$repo/Sources/AmaiStore"
for f in PerceptionOverview PerceptionOverviewBuilder PerceptionOverviewCues DraftGeometry ElementLabels; do
    cp "$store/$f.swift" "$out/src/"
done
sed -i '' '/^import AmaiCore$/d' "$out"/src/*.swift

extracted="$out/src/Extracted.swift"
{
    echo "// 由 build-swift.sh 从正式源码里逐行取出，未作修改。"
    echo "import Foundation"
    echo
    # 从类型声明到第一个顶格的 "}"。
    awk '/^public struct ObservationBlock/ { on = 1 } on { print } on && /^}/ { exit }' "$store/StoreModels.swift"
    echo
    echo "enum AmaiDatabase {"
    # 从函数声明到第一个缩进四格的 "}"。
    awk '/^    static func fingerprint\(/ { on = 1 } on { print } on && /^    }$/ { exit }' "$store/AmaiDatabase+Overview.swift"
    echo "}"
    echo
    awk '/^extension OverviewText \{/ { on = 1 } on { print }' "$store/AmaiDatabase+Overview.swift"
} > "$extracted"
grep -q "struct ObservationBlock" "$extracted" || { echo "没有取到 ObservationBlock" >&2; exit 1; }
grep -q "func fingerprint" "$extracted" || { echo "没有取到 fingerprint" >&2; exit 1; }
grep -q "func measure" "$extracted" || { echo "没有取到 measure" >&2; exit 1; }

cp "$here/swift/main.swift" "$out/src/main.swift"
swiftc -O -package-name amai "$out"/src/*.swift -o "$out/e21ref"
echo "built $out/e21ref"
