/** 期望的写法是 macOS 版在同样的语言与时刻下显示的（Foundation 的格式化）；有意不同的地方在用例里注明。 */
import { describe, expect, test } from 'vitest'
import {
  addDays,
  dayString,
  firstDayOfWeek,
  formatBytes,
  formatDate,
  formatDateTime,
  formatDateTimeRange,
  formatDateTimeSeconds,
  formatDuration,
  formatList,
  formatLongDateTime,
  formatMonthDay,
  formatNumber,
  formatPercent,
  formatRelative,
  formatTime,
  formatTimeRange,
  formatTimeSeconds,
  formatWeekday,
  isSameDay,
  parseDay,
  relativeDayName,
  startOfDay,
} from './format'
import { setLocale, t, type Locale } from './i18n'

/** Intl 用窄的不换行空格与细空格，显示上与普通空格没有差别。 */
const plain = (text: string) => text.replace(/[\u202f\u2009\u00a0]/g, ' ')
const at = (text: string) => new Date(`${text}+09:00`)
const moment = at('2026-12-04T15:48:05')

const DATES: Record<Locale, Record<string, string>> = {
  'zh-Hans': {
    time: '15:48',
    seconds: '15:48:05',
    date: '2026年12月4日',
    dateTime: '2026年12月4日 15:48',
    dateTimeSeconds: '2026年12月4日 15:48:05',
    long: '2026年12月4日 15:48:05',
    monthDay: '12月4日',
    otherYear: '2025年3月9日',
    weekday: '星期五',
    range: '10:39–10:42',
    sameDay: '2026年12月4日 15:48–16:02',
    acrossDays: '2026年12月4日 15:48 – 2026年12月6日 9:05',
  },
  en: {
    time: '3:48 PM',
    seconds: '3:48:05 PM',
    date: 'Dec 4, 2026',
    dateTime: 'Dec 4, 2026 at 3:48 PM',
    dateTimeSeconds: 'Dec 4, 2026 at 3:48:05 PM',
    long: 'December 4, 2026 at 3:48:05 PM',
    monthDay: 'Dec 4',
    otherYear: 'Mar 9, 2025',
    weekday: 'Friday',
    range: '10:39 – 10:42 AM',
    sameDay: 'Dec 4, 2026, 3:48 – 4:02 PM',
    acrossDays: 'Dec 4, 2026 at 3:48 PM – Dec 6, 2026 at 9:05 AM',
  },
  ja: {
    time: '15:48',
    seconds: '15:48:05',
    date: '2026年12月4日',
    dateTime: '2026年12月4日 15:48',
    dateTimeSeconds: '2026年12月4日 15:48:05',
    long: '2026年12月4日 15:48:05',
    monthDay: '12月4日',
    otherYear: '2025年3月9日',
    weekday: '金曜日',
    range: '10時39分～10時42分',
    sameDay: '2026年12月4日 15時48分～16時02分',
    acrossDays: '2026年12月4日 15:48～2026年12月6日 9:05',
  },
}

test.each(Object.entries(DATES) as [Locale, Record<string, string>][])('dates and times in %s', async (language, expected) => {
  await setLocale(language)
  const now = moment
  // 小时的补零由各引擎的语言数据决定（9:05 或 09:05）。
  const loose = (text: string) => plain(text).replace(/\b0(\d:\d\d)/g, '$1')
  expect({
    time: plain(formatTime(moment)),
    seconds: plain(formatTimeSeconds(moment)),
    date: formatDate(moment),
    dateTime: plain(formatDateTime(moment)),
    dateTimeSeconds: plain(formatDateTimeSeconds(moment)),
    long: plain(formatLongDateTime(moment)),
    monthDay: formatMonthDay(moment, now),
    otherYear: formatMonthDay(at('2025-03-09T12:00:00'), now),
    weekday: formatWeekday(moment),
    range: plain(formatTimeRange(at('2026-12-04T10:39:00'), at('2026-12-04T10:42:00'))),
    sameDay: plain(formatDateTimeRange(moment, at('2026-12-04T16:02:00'))),
    acrossDays: loose(formatDateTimeRange(moment, at('2026-12-06T09:05:00'))),
  }).toEqual(expected)
})

test.each([
  ['en', 'en-GB-u-ca-gregory-hc-h23', '4 Dec 2026 at 15:48', '1,234,567'],
  ['en', 'en-JP-u-ca-gregory-hc-h23', 'Dec 4, 2026 at 15:48', '1,234,567'],
  ['en', 'en-US-u-ca-gregory-hc-h23', 'Dec 4, 2026 at 15:48', '1,234,567'],
  // 较新的语言数据里是 "4. Dec 2026"，macOS 也是。
  ['en', 'en-DE-u-ca-gregory-hc-h23', '4 Dec 2026 at 15:48', '1.234.567'],
  ['zh-Hans', 'zh-Hans-US-u-ca-gregory-hc-h12', '2026年12月4日 下午3:48', '1,234,567'],
  ['ja', 'ja-JP-u-ca-gregory-hc-h11', '2026年12月4日 午後3:48', '1,234,567'],
] as const)('%s follows the region and the clock of %s', async (language, region, dateTime, number) => {
  await setLocale(language, region)
  expect(plain(formatDateTime(moment))).toBe(dateTime)
  expect(formatNumber(1_234_567)).toBe(number)
  expect(t('{0} 条', 1_234_567)).toContain(number)
})

test('a week starts where the region says', async () => {
  await setLocale('en', 'en-GB-u-ca-gregory-hc-h23')
  expect(firstDayOfWeek()).toBe(1)
  await setLocale('en', 'en-US-u-ca-gregory-hc-h12')
  expect(firstDayOfWeek()).toBe(0)
})

describe('relative times', () => {
  const now = moment
  const before = (milliseconds: number) => new Date(now.getTime() - milliseconds)
  const SECOND = 1000
  const HOUR = 3600 * SECOND

  test('in Chinese', () => {
    expect(formatRelative(now, now)).toBe('现在')
    expect(formatRelative(before(30 * SECOND), now)).toBe('30秒钟前')
    expect(formatRelative(before(90 * SECOND), now)).toBe('1分钟前')
    expect(formatRelative(before(HOUR), now)).toBe('1小时前')
    expect(formatRelative(at('2026-12-03T09:00:00'), now)).toBe('昨天')
    expect(formatRelative(at('2026-12-02T09:00:00'), now)).toBe('前天')
    expect(formatRelative(at('2026-11-02T09:00:00'), now)).toBe('上个月')
    expect(formatRelative(before(3 * HOUR), now, true)).toBe('3小时前')
  })

  test('in English and Japanese', async () => {
    await setLocale('en')
    expect(formatRelative(at('2026-12-03T09:00:00'), now)).toBe('yesterday')
    expect(formatRelative(at('2026-12-02T09:00:00'), now)).toBe('2 days ago')
    expect(formatRelative(at('2026-11-02T09:00:00'), now)).toBe('last month')
    expect(plain(formatRelative(before(3 * HOUR), now, true))).toBe('3h ago')
    await setLocale('ja')
    expect(formatRelative(at('2026-12-03T09:00:00'), now)).toBe('昨日')
    expect(formatRelative(at('2026-12-02T09:00:00'), now)).toBe('一昨日')
    expect(formatRelative(at('2026-11-02T09:00:00'), now)).toBe('先月')
  })

  test('late last night is still hours ago, and yesterday once a full day has passed', () => {
    const morning = at('2026-12-04T08:00:00')
    expect(formatRelative(at('2026-12-03T22:00:00'), morning)).toBe('10小时前')
    expect(formatRelative(at('2026-12-03T07:00:00'), morning)).toBe('昨天')
  })
})

test('file sizes use decimal units like the Finder', () => {
  const sizes: [number, string][] = [
    [0, '0 KB'], // macOS 写成 "Zero KB"；数字更清楚
    [512, '512 字节'],
    [1000, '1 KB'],
    [1500, '2 KB'],
    [12_345, '12 KB'],
    [999_950, '1 MB'],
    [1_234_567, '1.2 MB'],
    [12_345_678, '12.3 MB'],
    [1_073_741_824, '1.07 GB'],
    [12_345_678_901, '12.35 GB'],
  ]
  for (const [bytes, text] of sizes) expect(formatBytes(bytes)).toBe(text)
  expect(formatBytes(1_234_567n)).toBe('1.2 MB')
})

test('numbers, percentages, durations and lists', async () => {
  expect(formatNumber(1_234_567)).toBe('1,234,567')
  expect(formatPercent(0.876)).toBe('88%')
  expect(formatList(['A', 'B'])).toBe('A和B')
  expect(formatList(['A', 'B', 'C'])).toBe('A、B和C')
  expect(formatDuration(20_000)).toBe('1 分钟')
  expect(formatDuration(52 * 60_000)).toBe('52 分钟')
  expect(formatDuration(120 * 60_000)).toBe('2 小时')
  expect(formatDuration(80 * 60_000)).toBe('1 小时 20 分')
  await setLocale('en')
  expect(formatList(['A', 'B', 'C'])).toBe('A, B, and C')
  await setLocale('ja')
  expect(formatList(['A', 'B', 'C'])).toBe('A、B、C')
})

test('days are counted on the local calendar', () => {
  expect(startOfDay(moment)).toEqual(at('2026-12-04T00:00:00'))
  expect(dayString(at('2026-12-04T00:00:00'))).toBe('2026-12-04')
  expect(dayString(addDays(at('2026-12-31T23:00:00'), 1))).toBe('2027-01-01')
  expect(isSameDay(at('2026-12-04T00:00:00'), at('2026-12-04T23:59:59'))).toBe(true)
  expect(relativeDayName(moment, moment)).toBe('今天')
  expect(relativeDayName(at('2026-12-03T00:00:00'), moment)).toBe('昨天')
  expect(relativeDayName(at('2026-12-02T23:59:59'), moment)).toBeUndefined()
  expect(parseDay('2026-12-04')).toEqual(at('2026-12-04T00:00:00'))
  expect(parseDay('2026-02-30')).toBeUndefined()
  expect(parseDay('2026-12-4')).toBeUndefined()
})
