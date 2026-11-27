#!/bin/zsh
# E5 图像脱敏验证：编译并运行全部实验。
# 用法：./run.sh <输出目录>      （输出目录放在仓库之外；不使用仓库的 .build）
# 只用 swiftc 把本目录的脚本与 Sources/AmaiCore/SecretRedactor.swift 一起编译，不调用 swift build。
set -euo pipefail

HERE=${0:A:h}
REPO=${HERE:h:h:h}
OUT=${1:?用法：run.sh <输出目录>}
SHARDS=${SHARDS:-8}
PER_CONDITION=${PER_CONDITION:-6}
mkdir -p "$OUT"

# 第一轮固定用提交 4745491 时的规则：从 git 里取出、把类型改名为 SecretRedactorV1，与工作区里的现行版本一起编译。
# 第二轮（Round2.swift）用现行版本的 secretRanges / linesToMask，并以 V1 作为基线。
git -C "$REPO" show 4745491:Sources/AmaiCore/SecretRedactor.swift \
    | sed 's/^public enum SecretRedactor {/enum SecretRedactorV1 {/' > "$OUT/SecretRedactorV1.swift"
grep -q '^enum SecretRedactorV1 {' "$OUT/SecretRedactorV1.swift"

swiftc -O -swift-version 5 -o "$OUT/e5" \
    "$HERE/main.swift" "$HERE/Canary.swift" "$HERE/Screen.swift" "$HERE/Pipeline.swift" "$HERE/Round2.swift" \
    "$OUT/SecretRedactorV1.swift" "$REPO/Sources/AmaiCore/SecretRedactor.swift"

# ONLY=round2 时只跑第二轮（约 1 分钟）。
ONLY=${ONLY:-all}

# Vision 的文字识别在同一进程里并行不起来，按分片起多个进程。
run_shards() {  # run_shards <子目录> <其余参数...>
    local name=$1; shift
    local dirs=()
    for k in $(seq 0 $((SHARDS - 1))); do
        dirs+=("$OUT/$name/shard$k")
        "$OUT/e5" --out "$OUT/$name/shard$k" --per-condition $PER_CONDITION --jobs 1 --shard $k/$SHARDS "$@" \
            > /dev/null 2> "$OUT/$name-shard$k.log" &
    done
    wait
    local merge_flags=()
    [[ " $* " == *" --round2 "* ]] && merge_flags=(--round2)
    "$OUT/e5" --out "$OUT/$name" --per-condition $PER_CONDITION --merge "${(j:,:)dirs}" $merge_flags > /dev/null
}

if [[ $ONLY != round2 ]]; then

date +"start %H:%M:%S"
# 1. 主实验：三种渲染方式，应用现有的 OCR 设置。分片 0 顺带导出样例图。
run_shards main --dump 12
date +"main done %H:%M:%S"
# 2. 对照（只跑应用实际保存的 2x→1080）：关掉语言纠正；只用英文识别；只用英文并关掉语言纠正。
run_shards nolc --modes "2x→1080" --no-language-correction
run_shards en --modes "2x→1080" --languages en-US
run_shards en-nolc --modes "2x→1080" --languages en-US --no-language-correction
date +"side runs done %H:%M:%S"
# 3. 计时：单进程串行，每个条件 2 张。
"$OUT/e5" --out "$OUT/timing" --per-condition $PER_CONDITION --timing 48 > /dev/null
date +"timing done %H:%M:%S"
fi
# 4. 第二轮：同一批画面、三种渲染方式，只做一次 OCR，比较几种整行遮挡的判定。
run_shards round2 --round2
date +"round2 done %H:%M:%S"
echo "第二轮结果：$OUT/round2/round2.md"
[[ $ONLY == round2 ]] && exit 0
echo "结果：$OUT/main/summary.md  $OUT/{nolc,en,en-nolc}/summary.md  $OUT/timing/timing.md"
