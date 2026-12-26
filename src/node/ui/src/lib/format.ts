/**
 * 日期、时长、数量与文件大小的写法：语言是界面的，次序、12 或 24 小时制、分组跟随系统的地区。与 macOS 版的显示一致
 * （对照见 format.test.ts）。
 *
 * 日期与时刻分开格式化再拼接：整体交给 Intl 时，几个引擎随附的语言数据不同，日文会写成 2026/12/04，时间段的写法也各不相同。
 * "哪一天"按这台设备的时区。
 */
import { type Timestamp, timestampDate } from '@bufbuild/protobuf/wkt'
import { formatLocale, locale, t } from './i18n'

type Options = Intl.DateTimeFormatOptions

const formatters = new Map<string, Intl.DateTimeFormat>()

/** 构造一个 Intl 格式化对象要零点几毫秒，列表里每行都要用：按语言与选项复用。 */
function formatter(options: Options): Intl.DateTimeFormat {
  const key = `${formatLocale()}|${JSON.stringify(options)}`
  let found = formatters.get(key)
  if (!found) {
    found = new Intl.DateTimeFormat(formatLocale(), options)
    // 本来用 24 小时制的地区选了 12 小时制时，WebKit 按样式会把小时补成两位（下午03:48），逐项给出才是 3:48。
    // 24 小时制只能用样式：逐项给出时，该补的地区也不补（9:05）。
    if (options.timeStyle && found.resolvedOptions().hour12) {
      const seconds: Options = options.timeStyle === 'medium' ? { second: '2-digit' } : {}
      found = new Intl.DateTimeFormat(formatLocale(), { hour: 'numeric', minute: '2-digit', ...seconds })
    }
    formatters.set(key, found)
  }
  return found
}

const TIME: Options = { timeStyle: 'short' }
const TIME_SECONDS: Options = { timeStyle: 'medium' }
const DATE: Options = { year: 'numeric', month: 'short', day: 'numeric' }
const LONG_DATE: Options = { year: 'numeric', month: 'long', day: 'numeric' }

export function toDate(time: Timestamp | undefined): Date | undefined {
  return time && timestampDate(time)
}

/** 15:48 / 3:48 PM */
export function formatTime(date: Date): string {
  return formatter(TIME).format(date)
}

/** 15:48:05 */
export function formatTimeSeconds(date: Date): string {
  return formatter(TIME_SECONDS).format(date)
}

/** 2026年12月4日 / Dec 4, 2026 */
export function formatDate(date: Date): string {
  return formatter(DATE).format(date)
}

/** 2026年12月4日 15:48 / Dec 4, 2026 at 3:48 PM */
export function formatDateTime(date: Date): string {
  return join(formatDate(date), formatTime(date))
}

export function formatDateTimeSeconds(date: Date): string {
  return join(formatDate(date), formatTimeSeconds(date))
}

/** December 4, 2026 at 3:48:05 PM：只用在详情的第一行。 */
export function formatLongDateTime(date: Date): string {
  return join(formatter(LONG_DATE).format(date), formatTimeSeconds(date))
}

function join(date: string, time: string): string {
  return locale() === 'en' ? `${date} at ${time}` : `${date} ${time}`
}

/** 10:39–10:42 */
export function formatTimeRange(start: Date, end: Date): string {
  return formatter(TIME).formatRange(start, end)
}

/** 同一天只写一次日期：2026年12月4日 15:48–16:02。 */
export function formatDateTimeRange(start: Date, end: Date, seconds = false): string {
  if (isSameDay(start, end)) {
    const times = formatter(seconds ? TIME_SECONDS : TIME).formatRange(start, end)
    return locale() === 'en' ? `${formatDate(start)}, ${times}` : `${formatDate(start)} ${times}`
  }
  const format = seconds ? formatDateTimeSeconds : formatDateTime
  return locale() === 'ja' ? `${format(start)}～${format(end)}` : `${format(start)} – ${format(end)}`
}

/** 12月5日；不是今年时带年份。 */
export function formatMonthDay(day: Date, now = new Date()): string {
  return formatter(day.getFullYear() === now.getFullYear() ? { month: 'short', day: 'numeric' } : DATE).format(day)
}

/** 2026年12月 / December 2026 */
export function formatMonth(day: Date): string {
  return formatter({ year: 'numeric', month: 'long' }).format(day)
}

/** 星期五 / Friday；`narrow` 是月历里用的一个字（五 / F）。 */
export function formatWeekday(day: Date, style: 'long' | 'narrow' = 'long'): string {
  return formatter({ weekday: style }).format(day)
}

/** 今天、昨天，其余为 undefined。 */
export function relativeDayName(day: Date, now = new Date()): string | undefined {
  if (isSameDay(day, now)) return t('今天')
  if (isSameDay(day, addDays(now, -1))) return t('昨天')
  return undefined
}

const MINUTE = 60_000
const HOUR = 60 * MINUTE
const DAY = 24 * HOUR

/** 3 分钟前、昨天、上个月。`short` 是列表里用的紧凑写法（3分钟前 / 3m ago）。 */
export function formatRelative(date: Date, now = new Date(), short = false): string {
  const format = new Intl.RelativeTimeFormat(formatLocale(), short ? { numeric: 'always', style: 'narrow' } : { numeric: 'auto' })
  const difference = date.getTime() - now.getTime()
  const distance = Math.abs(difference)
  const sign = Math.sign(difference)
  const inUnits = (unit: number) => sign * Math.floor(distance / unit)
  if (distance < MINUTE) return format.format(inUnits(1000), 'second')
  if (distance < HOUR) return format.format(inUnits(MINUTE), 'minute')
  if (distance < DAY) return format.format(inUnits(HOUR), 'hour')
  // 按日历算天数：昨天晚上在今天早上看是"昨天"，不是"10 小时前"之后突然变成"1 天前"。
  const days = Math.round((startOfDay(date).getTime() - startOfDay(now).getTime()) / DAY)
  const count = Math.max(1, Math.abs(days))
  if (count < 7) return format.format(sign * count, 'day')
  if (count < 30) return format.format(sign * Math.floor(count / 7), 'week')
  if (count < 365) return format.format(sign * Math.floor(count / 30), 'month')
  return format.format(sign * Math.floor(count / 365), 'year')
}

/** 52 分钟、1 小时 20 分。不足一分钟按一分钟。 */
export function formatDuration(milliseconds: number): string {
  const minutes = Math.max(1, Math.round(milliseconds / MINUTE))
  const hours = Math.floor(minutes / 60)
  if (hours === 0) return t('{0} 分钟', minutes)
  return minutes % 60 === 0 ? t('{0} 小时', hours) : t('{0} 小时 {1} 分', hours, minutes % 60)
}

export function formatNumber(value: number | bigint): string {
  return new Intl.NumberFormat(formatLocale()).format(value)
}

/** 88% */
export function formatPercent(fraction: number): string {
  return new Intl.NumberFormat(formatLocale(), { style: 'percent', maximumFractionDigits: 0 }).format(fraction)
}

/** 按 1000 进位，与访达显示的一致：KB 取整，MB 一位小数，GB 起两位。 */
export function formatBytes(bytes: number | bigint): string {
  const value = Number(bytes)
  const units = ['KB', 'MB', 'GB', 'TB'] as const
  let scaled = value / 1000
  let unit = 0
  // 先取整再决定单位：999,950 字节是 1 MB，不是 1000 KB。
  while (unit < units.length - 1 && round(scaled, Math.min(unit, 2)) >= 1000) {
    scaled /= 1000
    unit += 1
  }
  if (value > 0 && value < 1000) return `${formatNumber(value)} ${t('字节')}`
  return `${formatNumber(round(scaled, Math.min(unit, 2)))} ${units[unit]}`
}

function round(value: number, digits: number): number {
  return Number(value.toFixed(digits))
}

/** A、B 和 C */
export function formatList(items: readonly string[]): string {
  return new Intl.ListFormat(formatLocale(), { type: 'conjunction' }).format(items)
}

// 日历上的计算

/** 一周从星期几开始（0 是星期日），按系统的地区。引擎不知道时按星期日。 */
export function firstDayOfWeek(): number {
  const region: Intl.Locale & { getWeekInfo?: () => { firstDay: number }; weekInfo?: { firstDay: number } } = new Intl.Locale(formatLocale())
  return ((region.getWeekInfo?.() ?? region.weekInfo)?.firstDay ?? 7) % 7
}

export function startOfDay(date: Date): Date {
  return new Date(date.getFullYear(), date.getMonth(), date.getDate())
}

/** 按日历加天数：夏令时切换的那天不是 24 小时。 */
export function addDays(date: Date, days: number): Date {
  const moved = new Date(date)
  moved.setDate(moved.getDate() + days)
  return moved
}

export function isSameDay(a: Date, b: Date): boolean {
  return a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth() && a.getDate() === b.getDate()
}

/** yyyy-MM-dd：契约里"哪一天"的写法。 */
export function dayString(date: Date): string {
  const pad = (value: number, length: number) => String(value).padStart(length, '0')
  return `${pad(date.getFullYear(), 4)}-${pad(date.getMonth() + 1, 2)}-${pad(date.getDate(), 2)}`
}

/** 这一天的 0 点（本机时区）。写法不对时为 undefined。 */
export function parseDay(day: string): Date | undefined {
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(day)
  if (!match) return undefined
  const date = new Date(Number(match[1]), Number(match[2]) - 1, Number(match[3]))
  return dayString(date) === day ? date : undefined
}
