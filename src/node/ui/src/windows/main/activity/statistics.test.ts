import { create } from '@bufbuild/protobuf'
import { timestampFromDate } from '@bufbuild/protobuf/wkt'
import { expect, test } from 'vitest'
import { ActivityRecordSchema } from '@/gen/amai/v1/records_pb'
import { dayStatistics } from './statistics'

/** 从早上 9 点起第几分钟到第几分钟。 */
function activity(id: string, start: number, end: number, { category = 'work', origin = 'agent:run' } = {}) {
  const at = (minutes: number) => timestampFromDate(new Date(2026, 11, 4, 9, minutes))
  return create(ActivityRecordSchema, { id, startTime: at(start), endTime: at(end), category, origin })
}

const minutes = (milliseconds: number) => milliseconds / 60_000

test('overlapping activities count once; idle and skipped spans are not activity', () => {
  const statistics = dayStatistics([
    activity('late', 50, 60, { origin: 'user' }),
    activity('code', 0, 40),
    activity('video', 10, 30),
    activity('remote', 20, 50),
    activity('next', 58, 100),
    activity('away', 0, 200, { category: 'idle' }),
    activity('skipped', 100, 130, { origin: 'rule:privacy' }),
    activity('instant', 5, 5),
  ])
  expect(minutes(statistics.total)).toBe(100)
  expect(minutes(statistics.parallel)).toBe(32)
  // 首尾相接的、只在交界处重叠两分钟的不算同时进行。
  expect(Object.fromEntries(statistics.concurrent)).toEqual({ code: ['video', 'remote'], video: ['code', 'remote'], remote: ['code', 'video'] })
})

test('a short activity inside a long one counts as concurrent even below ten minutes', () => {
  const { concurrent } = dayStatistics([activity('long', 0, 60), activity('call', 20, 24)])
  expect(Object.fromEntries(concurrent)).toEqual({ long: ['call'], call: ['long'] })
})

test('a day without activities has no time', () => {
  expect(dayStatistics([])).toEqual({ total: 0, parallel: 0, concurrent: new Map() })
})
