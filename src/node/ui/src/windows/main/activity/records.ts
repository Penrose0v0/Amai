/** 活动的几条规则（哪些是占位、哪些受用户保护）与它们在界面上的写法。 */
import type { ActivityRecord } from '@/gen/amai/v1/records_pb'
import { formatDateTimeRange, formatDuration, formatTime, formatTimeRange, isSameDay, toDate } from '@/lib/format'
import { t } from '@/lib/i18n'

export interface TimeRange {
  start: Date
  end: Date
}

/** 起止时刻。契约保证两个都有；万一没有，按 1970 年显示也好过整页打不开。 */
export function timesOf(activity: ActivityRecord): TimeRange {
  const start = toDate(activity.startTime) ?? new Date(0)
  return { start, end: toDate(activity.endTime) ?? start }
}

/** 离开、空闲与暂停记录的时段：由规则写下的占位，不是一件"做了的事"。 */
export function isPlaceholder({ category, origin }: ActivityRecord): boolean {
  return category === 'idle' || origin.startsWith('rule:')
}

/** 受用户修改保护：之后的整理只能延长它的时间、补充来源。 */
export function isUserProtected({ origin, userEditedAt }: ActivityRecord): boolean {
  return origin === 'user' || userEditedAt !== undefined
}

export function titleOf({ title }: ActivityRecord): string {
  return title === '' ? t('（没有标题）') : title
}

/** 09:12–10:05。起止相同时只有一个时刻；跨过午夜的写上日期。 */
export function timeRangeText(activity: ActivityRecord): string {
  const { start, end } = timesOf(activity)
  if (end <= start) return formatTime(start)
  return isSameDay(start, end) ? formatTimeRange(start, end) : formatDateTimeRange(start, end)
}

export function durationText(activity: ActivityRecord): string {
  const { start, end } = timesOf(activity)
  return formatDuration(end.getTime() - start.getTime())
}

/** 按开始时间排列；同时开始的按标识，每次读出来的先后才一样。 */
export function byStart(a: ActivityRecord, b: ActivityRecord): number {
  return timesOf(a).start.getTime() - timesOf(b).start.getTime() || (a.id < b.id ? -1 : 1)
}
