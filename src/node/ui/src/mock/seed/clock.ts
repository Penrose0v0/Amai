/**
 * 把"今天几点""昨天几点"换成具体时刻。今天的时间线按名义钟点（09:10–17:30）写，再整体缩放到已经过去的时段里，
 * 所以不管现在是一天里的什么时候，都不会写出未来的时间。时刻是毫秒数，按本机时区。
 */
const MINUTE = 60_000
const HOUR = 60 * MINUTE
export const DAY = 24 * HOUR

const NOMINAL_START = 9 * HOUR + 10 * MINUTE
const NOMINAL_END = 17 * HOUR + 30 * MINUTE

export class SeedClock {
  readonly now: number
  readonly midnight: number
  /** 今天的屏幕记录从何时开始、到何时为止（"现在"前约 5 分钟）。 */
  readonly sessionStart: number
  readonly sessionEnd: number
  /** 今天最后一条活动的结束时间（"现在"前约 45 分钟）：之后的屏幕记录还没有被整理成活动。 */
  readonly activityEnd: number

  constructor(now: Date) {
    this.now = now.getTime()
    this.midnight = new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime()
    const elapsed = this.now - this.midnight
    // 刚过零点时按比例缩短，不写到昨天去。
    this.sessionEnd = this.now - Math.min(5 * MINUTE, elapsed * 0.1)
    let start = this.midnight + NOMINAL_START
    // 今天还没过去多少：把"今天"压进最近的三个小时里，最早到 0 点。
    if (this.sessionEnd - start < 3 * HOUR) start = Math.max(this.midnight, this.sessionEnd - 3 * HOUR)
    this.sessionStart = start
    const span = this.sessionEnd - start
    let last = this.now - 45 * MINUTE
    if (last - start < span * 0.5) last = start + span * 0.6
    this.activityEnd = last
  }

  /** 往前第几天的 0 点（0 是今天，-1 是昨天）。 */
  day(offset: number): number {
    const date = new Date(this.midnight)
    date.setDate(date.getDate() + offset)
    return date.getTime()
  }

  /** 过去某一天的钟点。 */
  at(offset: number, hour: number, minute: number): number {
    return this.day(offset) + hour * HOUR + minute * MINUTE
  }

  /** 今天的名义钟点对应的真实时刻。 */
  today(hour: number, minute: number): number {
    const fraction = (hour * HOUR + minute * MINUTE - NOMINAL_START) / (NOMINAL_END - NOMINAL_START)
    return this.sessionStart + fraction * (this.activityEnd - this.sessionStart)
  }

  /** 最后一条活动之后、还没被整理的那一段里的时刻（0…1）。 */
  tail(fraction: number): number {
    return this.activityEnd + fraction * (this.sessionEnd - this.activityEnd)
  }

  /** 多少天之前（可以是小数）。 */
  ago(days: number): number {
    return this.now - days * DAY
  }

  /** yyyy-MM-dd，按本机时区。 */
  dayString(time: number): string {
    return dayString(time)
  }
}

export function dayString(time: number): string {
  const date = new Date(time)
  const pad = (value: number) => String(value).padStart(2, '0')
  return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())}`
}
