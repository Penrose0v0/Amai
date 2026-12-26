/** 检索条件：时间范围、应用与关键词。 */
import type { MessageInitShape } from '@bufbuild/protobuf'
import { timestampFromDate } from '@bufbuild/protobuf/wkt'
import type { SearchObservationsRequestSchema } from '@/gen/amai/v1/observation_pb'
import { MatchMode } from '@/gen/amai/v1/records_pb'
import { addDays, startOfDay } from '@/lib/format'

export const RANGES = ['today', 'yesterday', 'week', 'custom'] as const
export type Range = (typeof RANGES)[number]

/** 用户在筛选栏里选的。 */
export interface Filter {
  range: Range
  /** "自定义"的两端。换到别的范围时也留着，切回来还是原来的。 */
  from: Date
  to: Date
  /** 应用名，Hub 按包含匹配；空字符串是全部应用。 */
  app: string
}

/**
 * 一次检索实际使用的条件。两端在开始检索时定下来，翻页期间不变：新的屏幕记录一直在写入，跟着"现在"走的话，
 * 翻页会重复或漏掉。
 */
export interface Criteria {
  from: Date
  to: Date
  app: string
  keywords: string
}

export function defaultFilter(now: Date): Filter {
  return { range: 'today', from: startOfDay(now), to: now, app: '' }
}

export function criteria(filter: Filter, keywords: string, now: Date): Criteria {
  const [from, to] = bounds(filter, now)
  return { from, to, app: filter.app.trim(), keywords: keywords.trim() }
}

function bounds(filter: Filter, now: Date): [Date, Date] {
  const today = startOfDay(now)
  switch (filter.range) {
    case 'today':
      return [today, now]
    case 'yesterday':
      // 检索的两端都含：结束在今天零点之前。
      return [addDays(today, -1), new Date(today.getTime() - 1)]
    case 'week':
      // 含今天在内的七个自然日。
      return [addDays(today, -6), now]
    case 'custom':
      // 填反了就调换过来，用户的意思是明确的。
      return filter.from <= filter.to ? [filter.from, filter.to] : [filter.to, filter.from]
  }
}

/** 一页的条数。 */
const PAGE_SIZE = 30

export function searchRequest({ from, to, app, keywords }: Criteria, pageToken: string): MessageInitShape<typeof SearchObservationsRequestSchema> {
  return {
    fromTime: timestampFromDate(from),
    toTime: timestampFromDate(to),
    appName: app,
    keywords,
    match: MatchMode.ALL,
    pageSize: PAGE_SIZE,
    pageToken,
  }
}
