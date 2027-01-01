import { expect, test } from 'vitest'
import { NOW } from '@/test/setup'
import { criteria, defaultFilter, searchRequest, type Filter } from './criteria'

const range = (change: Partial<Filter>) => {
  const { from, to } = criteria({ ...defaultFilter(NOW), ...change }, '', NOW)
  return [from, to]
}
const at = (text: string) => new Date(`${text}+09:00`)

test('ranges are whole local days, up to the moment of the search', () => {
  expect(range({ range: 'today' })).toEqual([at('2026-12-04T00:00:00'), NOW])
  // 昨天的最后一刻不能碰到今天零点的那一条。
  expect(range({ range: 'yesterday' })).toEqual([at('2026-12-03T00:00:00'), at('2026-12-03T23:59:59.999')])
  expect(range({ range: 'week' })).toEqual([at('2026-11-28T00:00:00'), NOW])
})

test('a custom range may be given in either order', () => {
  const [early, late] = [at('2026-12-01T09:00:00'), at('2026-12-02T18:30:00')]
  expect(range({ range: 'custom', from: early, to: late })).toEqual([early, late])
  expect(range({ range: 'custom', from: late, to: early })).toEqual([early, late])
})

test('the request carries every condition, without the blanks around what was typed', () => {
  const request = searchRequest(criteria({ ...defaultFilter(NOW), app: ' Safari ' }, '  CRDT 冲突  ', NOW), 'page-2')
  expect(request).toMatchObject({ appName: 'Safari', keywords: 'CRDT 冲突', pageToken: 'page-2' })
})
