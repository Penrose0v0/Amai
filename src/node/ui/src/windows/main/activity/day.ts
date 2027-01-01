/** 活动页读的内容：今天是哪一天、一天里有什么、这一天整理到了哪里，以及改动之后的重读。 */
import { timestampFromDate } from '@bufbuild/protobuf/wkt'
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { useMemo, useState, useSyncExternalStore } from 'react'
import { RecordingState } from '@/gen/amai/node/v1/node_pb'
import { ActivityService } from '@/gen/amai/v1/activity_pb'
import { NoteService, type NoteRecord } from '@/gen/amai/v1/note_pb'
import { ObservationService } from '@/gen/amai/v1/observation_pb'
import type { ActivityRecord } from '@/gen/amai/v1/records_pb'
import { StatusService } from '@/gen/amai/v1/status_pb'
import { addDays, dayString, parseDay, startOfDay, toDate } from '@/lib/format'
import { useNodeStatus, useOutdatedHub } from '@/lib/node-status'
import { invalidate, rpcQuery } from '@/lib/rpc'
import { dayStatus, type DayStatus } from './day-status'
import { byStart, timesOf } from './records'
import { dayStatistics, type DayStatistics } from './statistics'

/** 这台设备上的今天（yyyy-MM-dd）。窗口会开着过夜，电脑会睡眠、会换时区：隔一会儿核对一次，回到窗口时立即核对。 */
export function useToday(): string {
  return useSyncExternalStore(followClock, () => dayString(new Date()))
}

function followClock(onChange: () => void): () => void {
  const timer = setInterval(onChange, 30_000)
  window.addEventListener('focus', onChange)
  document.addEventListener('visibilitychange', onChange)
  return () => {
    clearInterval(timer)
    window.removeEventListener('focus', onChange)
    document.removeEventListener('visibilitychange', onChange)
  }
}

/** 这一天的 0 点，按本机时区。 */
export function dayStart(day: string): Date {
  return parseDay(day) ?? startOfDay(new Date())
}

/** 前后翻若干天。 */
export function shiftDay(day: string, days: number): string {
  return dayString(addDays(dayStart(day), days))
}

const HOUR = 3_600_000

/** 从这一页打开"删除时间段"时的初值：这一天最近的一小时，今天是到现在为止的一小时。范围由用户自己再调整。 */
export function eraseRange(day: string, now = new Date()): { from: Date; to: Date } {
  const to = day === dayString(now) ? now : addDays(dayStart(day), 1)
  return { from: new Date(to.getTime() - HOUR), to }
}

/** 这一天在屏幕记录页里的范围：不越过午夜，也不到将来。 */
export function screenRange(day: string, now = new Date()): { from: Date; to: Date } {
  const from = dayStart(day)
  return { from, to: new Date(Math.min(addDays(from, 1).getTime() - 1000, now.getTime())) }
}

/** 页面上可以选中的条目。 */
export type DayItem = `activity:${string}` | `note:${string}`
export const activityItem = (id: string): DayItem => `activity:${id}`
export const noteItem = (id: string): DayItem => `note:${id}`

export interface DayContent {
  day: string
  /** 按开始时间，含离开与暂停的时段。 */
  activities: readonly ActivityRecord[]
  statistics: DayStatistics
  /** 这一天的总结：系统生成，只读。 */
  digests: readonly NoteRecord[]
  /** 用户写的笔记。 */
  notes: readonly NoteRecord[]
}

/** 方向键走的顺序，与页面上从上到下的先后相同。 */
export function itemsOf({ digests, activities, notes }: DayContent): DayItem[] {
  return [...digests.map(({ id }) => noteItem(id)), ...activities.map(({ id }) => activityItem(id)), ...notes.map(({ id }) => noteItem(id))]
}

export interface DayReading {
  /** 要显示的内容。新的一天还在读时仍是原来那天的。 */
  content: DayContent | undefined
  /** `content` 还不是 `day` 的内容。 */
  isLoading: boolean
  /** 为什么没有（或还没有）活动。没有要说明的情况时为 undefined；还没查出来时是 'unknown'，这时不能先说"没有屏幕记录"、随后又改口。 */
  status: DayStatus | 'unknown' | undefined
  error: unknown
  retry: () => void
}

/**
 * 读一天。它由几次读取拼成，换到另一天时先留着原来那天的内容，等新的一天有了结论再整个换掉：逐个替换会闪，
 * 也会把两天的内容混在一起。
 */
export function useDay(day: string, today: string): DayReading {
  // 记忆生成整理到哪里不在变更里，只能隔一会儿问一次；页面不在眼前时不问。
  const generation = useQuery({ ...rpcQuery(StatusService.method.getStatus, {}), staleTime: 30_000, refetchInterval: 60_000 })
  const recording = useNodeStatus()?.recording?.state
  const outdatedHub = useOutdatedHub()
  const [shownDay, setShownDay] = useState(day)
  const shown = useDayQueries(shownDay)
  const wanted = useDayQueries(day)
  if (shownDay !== day && (wanted.content || wanted.error || !shown.content)) setShownDay(day)

  const isLoading = shownDay !== day
  const { content } = shown
  const { memoryGeneration } = generation.data ?? {}
  const status = dayStatus({
    day: dayStart(shownDay),
    isToday: shownDay === today,
    lastActivityEnd: content && lastEnd(content.activities),
    latestObservation: shown.latestObservation,
    generationEnabled: memoryGeneration?.enabled,
    processedUntil: toDate(memoryGeneration?.processedUntil),
    recordingPaused: recording === RecordingState.PAUSED || recording === RecordingState.PERMISSION_MISSING,
    outdatedHub,
  })
  return { content, isLoading, status: generation.isPending ? 'unknown' : status, error: isLoading ? undefined : shown.error, retry: shown.retry }
}

function useDayQueries(day: string) {
  const from = dayStart(day)
  const activities = useQuery(rpcQuery(ActivityService.method.listDayActivities, { day }))
  const notes = useQuery(rpcQuery(NoteService.method.listNotes, { scope: { scope: { case: 'day', value: day } } }))
  // 查不出来时只是少一句说明，不算这一天没有读出来。
  const latest = useQuery(rpcQuery(ObservationService.method.getLatestObservationTime, { fromTime: timestampFromDate(from), toTime: timestampFromDate(addDays(from, 1)) }))
  const content = useMemo((): DayContent | undefined => {
    if (!activities.data || !notes.data) return undefined
    return {
      day,
      activities: activities.data.activities.toSorted(byStart),
      statistics: dayStatistics(activities.data.activities),
      digests: notes.data.notes.filter((note) => note.dayDigest),
      notes: notes.data.notes.filter((note) => !note.dayDigest),
    }
  }, [day, activities.data, notes.data])
  return {
    content: latest.isPending ? undefined : content,
    latestObservation: toDate(latest.data?.latestTime),
    error: activities.error ?? notes.error,
    retry: () => {
      for (const query of [activities, notes, latest]) if (query.isError) void query.refetch()
    },
  }
}

function lastEnd(activities: readonly ActivityRecord[]): Date | undefined {
  if (activities.length === 0) return undefined
  return new Date(Math.max(...activities.map((activity) => timesOf(activity).end.getTime())))
}

/**
 * 重读按天的活动与笔记。变更订阅也会让它们重读，但要晚一小会儿：改动的一方等自己这次重读完再结束，在新的内容出现之前按钮
 * 一直不可用，也不会先闪回旧的。失败之后同样重读：多半是它刚在别处被改掉或删掉了。
 */
export function useDayRefresh(): () => Promise<void> {
  const client = useQueryClient()
  return () => invalidate(client, ActivityService.method.listDayActivities, NoteService.method.listNotes)
}

/** 改动一条活动或笔记：`mutate(() => call(…))`。同一条的几种改动共用一个，进行中与失败的状态也就只有一份。 */
export function useDayWrite() {
  return useMutation({ mutationFn: (write: () => Promise<unknown>) => write(), onSettled: useDayRefresh() })
}
