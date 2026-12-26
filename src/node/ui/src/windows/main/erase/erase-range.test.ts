import { create } from '@bufbuild/protobuf'
import { TimestampSchema, timestampFromDate, type Timestamp } from '@bufbuild/protobuf/wkt'
import { expect, test } from 'vitest'
import type { EraseRequest } from '../frame'
import { eraseRange, eraseRangeText } from './erase-range'

const at = (text: string) => new Date(`${text}+09:00`)
/** 秒以下的部分写成纳秒：存储里的时刻比毫秒细。 */
const exact = (text: string, nanos: number): Timestamp => create(TimestampSchema, { seconds: timestampFromDate(at(text)).seconds, nanos })
const nanoseconds = (time: { seconds?: bigint; nanos?: number } | undefined) => (time?.seconds ?? 0n) * 1_000_000_000n + BigInt(time?.nanos ?? 0)

const request: EraseRequest = {
  from: at('2026-12-04T15:41:00'),
  to: at('2026-12-04T15:42:00'),
  record: {
    time: exact('2026-12-04T15:41:07', 123_456_789),
    span: { from: exact('2026-12-04T15:30:00', 200_000), to: exact('2026-12-04T15:41:07', 123_456_789), count: 4 },
  },
}
const custom = { from: request.from, to: request.to }

test('one moment is erased with half a millisecond around it, and nothing else', () => {
  const range = eraseRange(request, 'moment', custom)!
  const moment = nanoseconds(request.record!.time)
  expect(moment - nanoseconds(range.fromTime)).toBe(500_000n)
  expect(nanoseconds(range.toTime) - moment).toBe(500_000n)
})

test('the span covers the first and the last time the content was seen', () => {
  const range = eraseRange(request, 'span', custom)!
  // 往前放宽半毫秒越过了整秒。
  expect(range.fromTime).toMatchObject({ seconds: request.record!.span!.from.seconds - 1n, nanos: 999_700_000 })
  expect(nanoseconds(range.toTime) - nanoseconds(request.record!.span!.to)).toBe(500_000n)
})

test('a custom range is taken as it is, and must end after it starts', () => {
  expect(eraseRange(request, 'custom', custom)).toEqual({ fromTime: timestampFromDate(custom.from), toTime: timestampFromDate(custom.to) })
  expect(eraseRange(request, 'custom', { from: custom.to, to: custom.from })).toBeUndefined()
  expect(eraseRange(request, 'custom', { from: custom.from, to: custom.from })).toBeUndefined()
  expect(eraseRange({ from: custom.from, to: custom.to }, 'custom', custom)).toBeDefined()
})

test('the range is written out to the second', () => {
  expect(eraseRangeText(request, 'moment', custom)).toBe('2026年12月4日 15:41:07')
  expect(eraseRangeText(request, 'span', custom)).toBe('2026年12月4日 15:30:00 – 15:41:07')
  expect(eraseRangeText(request, 'custom', { ...custom, to: at('2026-12-05T01:00:00') })).toBe('2026年12月4日 15:41:00 – 2026年12月5日 01:00:00')
})
