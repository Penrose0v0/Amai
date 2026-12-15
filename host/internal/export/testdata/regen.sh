#!/bin/sh
# 重新生成导出差分测试的输入库与 Swift 黄金文件。只用合成数据；不读写 ~/Library/Application Support/Amai 与 ~/.amai。
#
# 用法（在仓库根目录）：
#   swift build --build-system native --product amai-store
#   swift build --build-system native --product amai-agent      # 只为 people 场景；也可以用已有的二进制
#   AMAI_STORE=.build/arm64-apple-macosx/debug/amai-store AMAI_AGENT=<amai-agent> \
#       sh host/internal/export/testdata/regen.sh <工作目录（新的、空的）>
#
# 步骤：
#   1. 输入库：
#        preview-zh / preview-en / preview-ja  samples/ 下的示例记忆目录，经 memory-migrate-dry-run 导入；
#        hard                                  make_hard_input.py 写出的难例目录，同样导入；
#        hard-edited                           hard 的副本，再由 Go 的 mutate 工具（经 Host 的存储层）做一组"导入之后"的改动；
#        people                                amai-agent synth --scenario people。
#   2. 黄金文件：对每个库，amai-store export 以三种记忆语言各导出一次 Markdown，再导出一次 JSON
#      （时区 Asia/Tokyo，导出时间固定为 1800000000）。
#   3. 每个库的 amai.sqlite 压成 .gz 放进 testdata/stores/，黄金文件放进 testdata/golden/<库>/<语言|json>/。
#
# 导入时的时区取 TZ（daily 条目的时刻按它解释）；与导出用同一个时区。
set -eu

work=${1:?用法：regen.sh <新的空工作目录>}
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../../.." && pwd)
store_cli=${AMAI_STORE:-$repo/.build/arm64-apple-macosx/debug/amai-store}
agent_cli=${AMAI_AGENT:-$repo/.build/arm64-apple-macosx/debug/amai-agent}
zone=Asia/Tokyo
now=1800000000

mkdir -p "$work"
[ -z "$(ls -A "$work")" ] || { echo "工作目录必须是空的：$work" >&2; exit 1; }

import() { # 名称 记忆目录 片段目录
    TZ=$zone "$store_cli" memory-migrate-dry-run --memory "$2" --extracted "$3" --out "$work/import-$1" > "$work/import-$1.log"
    mkdir -p "$work/stores/$1"
    cp "$work/import-$1/store/amai.sqlite" "$work/stores/$1/amai.sqlite"
}

import preview-zh "$repo/samples/memory-preview" "$repo/samples/timeline-preview"
import preview-en "$repo/samples/memory-preview-en" "$repo/samples/timeline-preview-en"
import preview-ja "$repo/samples/memory-preview-ja" "$repo/samples/timeline-preview-ja"

python3 "$here/make_hard_input.py" "$work/hard-input"
import hard "$work/hard-input/memory" "$work/hard-input/extracted"

mkdir -p "$work/stores/hard-edited"
cp "$work/stores/hard/amai.sqlite" "$work/stores/hard-edited/amai.sqlite"
(cd "$repo/host" && go run ./internal/export/testdata/mutate "$work/stores/hard-edited")

"$agent_cli" synth --store "$work/synth-people" --scenario people > "$work/synth-people.log"
mkdir -p "$work/stores/people"
cp "$work/synth-people/amai.sqlite" "$work/stores/people/amai.sqlite"

rm -rf "$here/stores" "$here/golden"
mkdir -p "$here/stores" "$here/golden"
for name in preview-zh preview-en preview-ja hard hard-edited people; do
    # 库的小副本：把 WAL 并回主文件再压缩。
    sqlite3 "$work/stores/$name/amai.sqlite" "PRAGMA wal_checkpoint(TRUNCATE); VACUUM;" > /dev/null
    rm -f "$work/stores/$name/amai.sqlite-wal" "$work/stores/$name/amai.sqlite-shm"
    gzip -9 -n -c "$work/stores/$name/amai.sqlite" > "$here/stores/$name.sqlite.gz"
    for language in zh-Hans en ja; do
        "$store_cli" export --store "$work/stores/$name" --to "$here/golden/$name/$language" \
            --language "$language" --time-zone $zone --now $now > /dev/null
        rm -rf "$here/golden/$name/$language/.conflicts"
    done
    "$store_cli" export --store "$work/stores/$name" --to "$here/golden/$name/json" --json --time-zone $zone --now $now > /dev/null
done
echo "done: $(find "$here/golden" -type f | wc -l | tr -d ' ') golden files"
