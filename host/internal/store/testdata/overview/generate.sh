#!/bin/bash
# 感知概览的跨实现差分核对（overview_golden_test.go）的输入：合成数据库，与 Swift 实现在它们上面生成的概览。
#
#   generate.sh golden <amai-store>
#       对本目录里每个 <名字>.sqlite.gz，在它的副本上用 Swift 的 `amai-store overview --cases` 生成 <名字>.golden.jsonl.gz
#       （每行一组参数与 Swift 的输出：渲染文本、结构化结果，或访问被拒）。Swift 的概览实现有变化时重新运行。
#   generate.sh dbs <amai-store> <amai-agent> <amai-bench> <仓库根目录>
#       重新生成数据库（感知数据的标识是随机的，所以之后必须再运行 golden）：
#         morning / window / ocr / session   `amai-agent synth` 的四种合成场景
#         workday                            Benchmark 的 workday 场景经真实的采集与入库管线（不带模型）写成的数据库：
#                                            多屏、12 个窗口、辅助功能与文字识别都有、有被隐私策略跳过的采集
#       然后在每个库里写下授权（Swift 的 `amai-store grant`），并给 morning / window / workday 按固定规则填上隐私等级
#       （合成库刚生成时除了 L4 都没有分类，下游主体什么都看不到）；ocr / session 保持未分类。
#
# amai-store 需要带 `overview --cases` 的版本：在仓库里 `swift build --build-system native --product amai-store`。
# 只读写合成数据，全部在临时目录里进行；**绝不指向真实的数据目录**。
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
MODE="${1:-}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

golden() {
  local store="$1" name dir range
  for gz in "$HERE"/*.sqlite.gz; do
    name="$(basename "$gz" .sqlite.gz)"
    dir="$WORK/golden-$name"
    mkdir -p "$dir"
    gzip -dc "$gz" > "$dir/amai.sqlite"
    range="$(sqlite3 "$dir/amai.sqlite" "SELECT printf('%.17g %.17g', MIN(wall_time), MAX(wall_time)) FROM capture")"
    # shellcheck disable=SC2086
    python3 "$HERE/cases.py" $range > "$dir/cases.jsonl"
    "$store" overview --store "$dir" --cases "$dir/cases.jsonl" | gzip -9 -n > "$HERE/$name.golden.jsonl.gz"
    echo "$name: $(wc -l < "$dir/cases.jsonl" | tr -d ' ') cases"
  done
}

# 按固定规则填上隐私等级：各等级与未分类混在一起，个别应用与标题对下游不可见。只动还没有等级的行（L4 保持）。
classify() {
  sqlite3 "$1" <<'SQL'
UPDATE block SET privacy_level = CASE id % 6 WHEN 0 THEN 0 WHEN 1 THEN 1 WHEN 2 THEN 2 WHEN 3 THEN 3 ELSE 1 END,
                 privacy_basis = 'auto:fixture'
 WHERE privacy_level IS NULL AND id % 6 != 4;
UPDATE context SET app_level = CASE WHEN id % 5 = 4 THEN 2 ELSE id % 2 END, app_basis = 'auto:fixture'
 WHERE app_level IS NULL AND id % 7 != 6;
UPDATE context SET title_level = id % 3, title_basis = 'auto:fixture'
 WHERE window_title IS NOT NULL AND title_level IS NULL AND id % 4 != 3;
SQL
}

# amai-bench probe 结束时会删掉它的临时数据库，也没有保留的选项。probe 运行期间每秒用 SQLite 的在线备份
# （只读连接，一致的快照）把它复制出来；最后一次成功的备份就是入库结束后的数据库（入库结束到删除之间有几秒只读的阶段）。
# 只认启动之后新出现的工作目录。
keep_probe_database() {
  local out="$1" pid="$2" root old=" " d f
  root="$(getconf DARWIN_USER_TEMP_DIR)"
  shopt -s nullglob
  for d in "$root"/amai-bench-probe-*; do old="$old$d "; done
  while kill -0 "$pid" 2>/dev/null; do
    for d in "$root"/amai-bench-probe-*; do
      case "$old" in *" $d "*) continue ;; esac
      f="$d/store/amai.sqlite"
      if [ -e "$f" ]; then
        rm -f "$out.next"
        if sqlite3 "file:$f?mode=ro" ".timeout 2000" ".backup '$out.next'" 2>/dev/null; then mv "$out.next" "$out"; fi
      fi
    done
    sleep 1
  done
}

dbs() {
  local store="$1" agent="$2" bench="$3" repo="$4" name db batches captures
  "$agent" synth --store "$WORK/morning" > /dev/null
  "$agent" synth --store "$WORK/window" --scenario attribution --variant window > /dev/null
  "$agent" synth --store "$WORK/ocr" --scenario attribution --variant ocr > /dev/null
  "$agent" synth --store "$WORK/session" --scenario session > /dev/null

  mkdir -p "$WORK/workday"
  pushd "$repo" > /dev/null
  "$bench" probe eval/benchmark/datasets/synthetic/workday.json > "$WORK/probe.log" 2>&1 &
  popd > /dev/null
  keep_probe_database "$WORK/workday/amai.sqlite" "$!"
  wait
  batches="$(sed -n 's/.*tick [0-9]*，批次 \([0-9]*\)，.*/\1/p' "$WORK/probe.log")"
  captures="$(sqlite3 "$WORK/workday/amai.sqlite" "SELECT COUNT(*) FROM capture")"
  if [ -z "$batches" ] || [ "$batches" != "$captures" ]; then
    echo "workday: the kept database has $captures captures, the run wrote ${batches:-?} batches" >&2
    exit 1
  fi

  for name in morning window ocr session workday; do
    db="$WORK/$name/amai.sqlite"
    case "$name" in morning | window | workday) classify "$db" ;; esac
    "$store" grant --store "$WORK/$name" --principal engine:claude-code > /dev/null
    "$store" grant --store "$WORK/$name" --principal mcp:reader --scope observation --level 1 > /dev/null
    "$store" grant --store "$WORK/$name" --principal mcp:trusted --scope observation --level 2 --confirm-sensitive > /dev/null
    "$store" grant --store "$WORK/$name" --principal mcp:memory-only --scope memory:work --level 1 > /dev/null
    sqlite3 "$db" "PRAGMA wal_checkpoint(TRUNCATE)" > /dev/null
    [ "$(sqlite3 "$db" "PRAGMA integrity_check")" = "ok" ]
    gzip -9 -n -c "$db" > "$HERE/$name.sqlite.gz"
    echo "$name: $(sqlite3 "$db" "SELECT COUNT(*) FROM capture") captures, $(sqlite3 "$db" "SELECT COUNT(*) FROM observation") observations"
  done
}

case "$MODE" in
  golden) golden "$2" ;;
  dbs) dbs "$2" "$3" "$4" "$5" ;;
  *)
    sed -n '2,16p' "$0" >&2
    exit 1
    ;;
esac
