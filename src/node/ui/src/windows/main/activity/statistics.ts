/**
 * 一天的活动一共占了多少时间。活动可以同时进行（一边看视频一边写代码、几台设备各做各的，ADR-0028）：合计按时间的并集算，
 * 同一时刻不论有几件事只算一次；离开、空闲与暂停的时段不是活动，不算。
 */
import type { ActivityRecord } from '@/gen/amai/v1/records_pb'
import { byStart, isPlaceholder, timesOf } from './records'

export interface DayStatistics {
  /** 各条活动时间范围的并集（毫秒）。 */
  total: number
  /** 其中有两件以上事情同时进行的时间。 */
  parallel: number
  /** 与每条活动同时进行的其他活动（按标识），按开始时间排列。没有的不在里面。 */
  concurrent: ReadonlyMap<string, readonly string[]>
}

/** 重叠至少这么久，或达到两条中较短一条的一半，才说它们"同时进行"：相邻的两件事在交界处重叠一两分钟不算。 */
const NOTABLE_OVERLAP = 10 * 60_000

export function dayStatistics(records: readonly ActivityRecord[]): DayStatistics {
  const spans = records
    .filter((record) => !isPlaceholder(record))
    .sort(byStart)
    .map((record) => {
      const { start, end } = timesOf(record)
      return { id: record.id, start: start.getTime(), end: end.getTime() }
    })
    .filter(({ start, end }) => end > start)

  // 同一时刻先结束、后开始：首尾相接的两条不算同时进行。
  const edges = spans.flatMap(({ start, end }) => [{ time: start, change: 1 }, { time: end, change: -1 }]).sort((a, b) => a.time - b.time || a.change - b.change)
  let total = 0
  let parallel = 0
  let running = 0
  let previous = 0
  for (const { time, change } of edges) {
    if (running > 0) total += time - previous
    if (running > 1) parallel += time - previous
    running += change
    previous = time
  }

  const concurrent = new Map<string, string[]>()
  const add = (id: string, other: string) => concurrent.set(id, [...(concurrent.get(id) ?? []), other])
  spans.forEach((first, index) => {
    for (const second of spans.slice(index + 1)) {
      if (second.start >= first.end) break
      const overlap = Math.min(first.end, second.end) - second.start
      const shorter = Math.min(first.end - first.start, second.end - second.start)
      if (overlap < NOTABLE_OVERLAP && overlap < shorter / 2) continue
      add(first.id, second.id)
      add(second.id, first.id)
    }
  })
  return { total, parallel, concurrent }
}
