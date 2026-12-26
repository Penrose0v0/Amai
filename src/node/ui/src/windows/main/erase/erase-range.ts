/** 删除哪一段时间。 */
import { create, type MessageInitShape } from '@bufbuild/protobuf'
import { TimestampSchema, timestampFromDate, type Timestamp } from '@bufbuild/protobuf/wkt'
import type { EraseRangeRequestSchema } from '@/gen/amai/v1/observation_pb'
import { formatDateTimeRange, formatDateTimeSeconds, toDate } from '@/lib/format'
import type { EraseRequest } from '../frame'

export type EraseScope =
  /** 这一条被记录下来的那一刻。 */
  | 'moment'
  /** 这份内容从首次到末次出现的整段时间。 */
  | 'span'
  | 'custom'

export interface CustomRange {
  from: Date
  to: Date
}

type Range = Pick<MessageInitShape<typeof EraseRangeRequestSchema>, 'fromTime' | 'toTime'>

/** 数据库里的时间是浮点秒。按"恰好等于这一刻"去删，可能因为舍入差一点而删不到，所以两端各放宽半毫秒。 */
const PADDING = 500_000n
const SECOND = 1_000_000_000n

function shifted(time: Timestamp, nanoseconds: bigint): Timestamp {
  const total = time.seconds * SECOND + BigInt(time.nanos) + nanoseconds
  return create(TimestampSchema, { seconds: total / SECOND, nanos: Number(total % SECOND) })
}

function padded(from: Timestamp, to: Timestamp): Range {
  return { fromTime: shifted(from, -PADDING), toTime: shifted(to, PADDING) }
}

/** 将要删除的时间段，两端都含；自定义的范围不成立（结束不晚于开始）时为 undefined。 */
export function eraseRange({ record }: EraseRequest, scope: EraseScope, custom: CustomRange): Range | undefined {
  if (record && scope === 'moment') return padded(record.time, record.time)
  if (record?.span && scope === 'span') return padded(record.span.from, record.span.to)
  return custom.from < custom.to ? { fromTime: timestampFromDate(custom.from), toTime: timestampFromDate(custom.to) } : undefined
}

/** 这段时间在说明里的写法，精确到秒。 */
export function eraseRangeText({ record }: EraseRequest, scope: EraseScope, custom: CustomRange): string {
  const moment = toDate(record?.time)
  if (moment && scope === 'moment') return formatDateTimeSeconds(moment)
  const from = toDate(record?.span?.from)
  const to = toDate(record?.span?.to)
  if (from && to && scope === 'span') return formatDateTimeRange(from, to, true)
  return formatDateTimeRange(custom.from, custom.to, true)
}
