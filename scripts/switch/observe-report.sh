#!/usr/bin/env bash
#
# 观察期报告：把 observe.sh 追加的 samples.jsonl 汇总成 Markdown 表格（docs/switch-to-host.md「观察期」）。只读。
#
#   scripts/switch/observe-report.sh [--out <目录>] [--since <ISO 时间>]
#
# 输出：
#   1. 总览：采样次数、时间范围、Host 进程重启次数（pid 变化）、记忆生成的运行与失败、完整性问题出现的次数；
#   2. 每个进程的 phys_footprint（中位数 / 95 分位 / 最大）、平均 CPU 占用（相邻两次采样的 CPU 时间差 / 墙钟时间差，同一 pid 内）、能耗；
#   3. 磁盘：第一次与最后一次采样的各项占用与增长；
#   4. 每天一行：采样数、Host 记忆生成的最近结论、连续失败数、后台任务失败数的增量、发件流积压的最大值、电量范围。
#
set -euo pipefail

OUT="${HOME}/Library/Application Support/Amai-observation"
SINCE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --out) OUT="$2"; shift 2 ;;
        --since) SINCE="$2"; shift 2 ;;
        -h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument $1" >&2; exit 2 ;;
    esac
done
FILE="${OUT}/samples.jsonl"
[ -s "${FILE}" ] || { echo "no samples in ${FILE}" >&2; exit 1; }

jq -rs --arg since "${SINCE}" '
def pct(p): sort | if length == 0 then null else .[((length - 1) * p | floor)] end;
def mb: if . == null then "-" else ((. / 1048576 * 10 | round) / 10 | tostring) end;
def kbmb: if . == null then "-" else ((. / 1024 * 10 | round) / 10 | tostring) end;
def num: if . == null then "-" else tostring end;
def proc($role): .processes[] | select(.role == $role);
def day: .at[0:10];

[ .[] | select($since == "" or .at >= $since) ] as $s
| ($s | length) as $n
| if $n == 0 then "no samples" else
(
  "# Amai 观察期报告\n",
  "采样 \($n) 次，\($s[0].at) – \($s[-1].at)。\n",
  "## 总览\n",
  "| 项目 | 数值 |", "|---|---|",
  "| Host 进程（不同 pid） | \([$s[] | proc("amai-host") | select(.running) | .pid] | unique | length) |",
  "| Host 不在的采样 | \([$s[] | proc("amai-host") | select(.running | not)] | length) |",
  "| 推理服务（不同 pid） | \([$s[] | proc("amai-inference") | select(.running) | .pid] | unique | length) |",
  "| 记忆生成：最近的结论 | \($s[-1].host_status.memory_generation.lastRunStatus // "-") |",
  "| 记忆生成：连续失败（最大） | \([$s[] | .host_status.memory_generation.consecutiveFailures // 0] | max) |",
  "| 记忆生成：最近的错误类别 | \([$s[] | .host_status.memory_generation.lastErrorCategory // empty] | unique | join(", ") | if . == "" then "-" else . end) |",
  "| 完整性问题出现的采样 | \([$s[] | select((.doctor.integrity_problems // 0) > 0)] | length) |",
  "| doctor 耗时（中位数 ms） | \([$s[] | .doctor_ms // empty] | pct(0.5) | num) |",
  "",
  "## 进程\n",
  "| 进程 | phys_footprint 中位数 MB | p95 MB | 最大 MB | 平均 CPU % | 能耗中位数 |", "|---|---|---|---|---|---|",
  ( ["app", "amai-host", "amai-inference"][] as $role
    | [$s[] | {at, p: proc($role)} | select(.p.running)] as $r
    | ([range(1; $r | length) as $i | select($r[$i].p.pid == $r[$i - 1].p.pid)
        | (($r[$i].p.cpu_seconds - $r[$i - 1].p.cpu_seconds) / (($r[$i].at | fromdate) - ($r[$i - 1].at | fromdate)))
        | select(. >= 0)]) as $cpu
    | "| \($role) | \([$r[].p.phys_footprint // empty] | pct(0.5) | mb) | \([$r[].p.phys_footprint // empty] | pct(0.95) | mb) | \([$r[].p.phys_footprint // empty] | max | mb) | \(if ($cpu | length) == 0 then "-" else (($cpu | add) / ($cpu | length) * 1000 | round / 10 | tostring) end) | \([$r[].p.power // empty] | pct(0.5) | num) |"
  ),
  "",
  "## 磁盘（MB）\n",
  "| 项目 | 开始 | 最后 | 增长 |", "|---|---|---|---|",
  ( $s[0].disk | keys[] as $k
    | "| \($k | sub("_kb$"; "")) | \($s[0].disk[$k] | kbmb) | \($s[-1].disk[$k] | kbmb) | \(if $s[0].disk[$k] == null or $s[-1].disk[$k] == null then "-" else (($s[-1].disk[$k] - $s[0].disk[$k]) | kbmb) end) |"
  ),
  "",
  "## 每天\n",
  "| 日期（UTC） | 采样 | 记忆生成最近结论 | 连续失败最大 | 后台任务失败增量 | 发件流积压最大 | 感知数据增量 | 电量 % |", "|---|---|---|---|---|---|---|---|",
  ( $s | group_by(day)[] as $d
    | ([$d[] | .doctor.jobs // [] | map(.failures) | add // 0]) as $jf
    | ([$d[] | .doctor.store.observations // empty]) as $obs
    | "| \($d[0] | day) | \($d | length) | \($d[-1].host_status.memory_generation.lastRunStatus // "-") | \([$d[] | .host_status.memory_generation.consecutiveFailures // 0] | max) | \(if ($jf | length) < 2 then "-" else ($jf[-1] - $jf[0] | tostring) end) | \([$d[] | .doctor.streams // [] | map(.backlog) | max // 0] | max) | \(if ($obs | length) < 2 then "-" else ($obs[-1] - $obs[0] | tostring) end) | \([$d[] | .battery.percent // empty] | if length == 0 then "-" else "\(min)–\(max)" end) |"
  )
) end
' "${FILE}"
