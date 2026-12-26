import { create } from '@bufbuild/protobuf'
import { timestampFromDate } from '@bufbuild/protobuf/wkt'
import { describe, expect, test } from 'vitest'
import { ObservationHitSchema, type ObservationHit } from '@/gen/amai/v1/observation_pb'
import { gridColumns, groupHits, neighbour, placeGrid, placeList, visibleItems, type RecordLayout } from './record-layout'

const hit = (id: string, at: string): ObservationHit => create(ObservationHitSchema, { id, lastSeen: timestampFromDate(new Date(`${at}+09:00`)) })

/** 每组给出条数，组的起点依次往前一小时。 */
function grid(counts: readonly number[], width: number): RecordLayout {
  const groups = counts.map((count, group) => ({
    start: new Date(2026, 11, 4, 18 - group),
    hits: Array.from({ length: count }, (_, index) => hit(`${group}-${index}`, '2026-12-04T09:00:00')),
  }))
  return placeGrid(groups, width)
}

test('one day is grouped by hour, several days by date', () => {
  const hits = [hit('a', '2026-12-04T15:40:00'), hit('b', '2026-12-04T15:02:00'), hit('c', '2026-12-04T09:59:59'), hit('d', '2026-12-03T23:59:59')]
  const groups = (byHour: boolean) => groupHits(hits, byHour).map((group) => [group.start.toISOString(), group.hits.map(({ id }) => id).join('')])
  expect(groups(true)).toEqual([
    ['2026-12-04T06:00:00.000Z', 'ab'],
    ['2026-12-04T00:00:00.000Z', 'c'],
    ['2026-12-03T14:00:00.000Z', 'd'],
  ])
  expect(groups(false)).toEqual([
    ['2026-12-03T15:00:00.000Z', 'abc'],
    ['2026-12-02T15:00:00.000Z', 'd'],
  ])
})

describe('the grid', () => {
  // 最窄的内容区（最小窗口开着检查器）到比内容的最大宽度还宽。
  test.each([200, 324, 500, 716, 1100, 1400])('fits its tiles into a width of %i, without overlaps', (width) => {
    const { items, height } = grid([7, 1, 12], width)
    const records = items.filter((item) => item.kind === 'record')
    expect(records).toHaveLength(20)
    for (const record of records) expect(record.left + record.width).toBeLessThanOrEqual(width)
    const bottoms = items.map((item) => item.top + item.height)
    expect(height).toBe(Math.max(...bottoms))
    items.forEach((item, index) => {
      const next = items[index + 1]
      const sameRow = item.kind === 'record' && next?.kind === 'record' && item.top === next.top
      if (sameRow) expect(next.left).toBeGreaterThan(item.left + item.width)
      else if (next) expect(next.top).toBeGreaterThan(item.top + item.height)
    })
  })

  test('uses more columns as the window grows, and at least one', () => {
    expect([100, 324, 500, 716, 924].map(gridColumns)).toEqual([1, 1, 2, 3, 4])
  })
})

test('only what crosses the viewport is drawn, however long the list is', () => {
  const { items, height } = placeList(
    Array.from({ length: 5000 }, (_, index) => hit(`${index}`, '2026-12-04T09:00:00')),
    800,
  )
  expect(height).toBe(550_000)
  const drawn = visibleItems(items, 300_010, 300_720)
  expect(drawn.map((item) => item.key)).toEqual(['2727', '2728', '2729', '2730', '2731', '2732', '2733'])
  expect(visibleItems(items, -600, 0)).toEqual([])
  expect(visibleItems(items, height - 1, height + 600)).toHaveLength(1)
})

describe('arrow keys', () => {
  // 三列：0-0 0-1 0-2 / 0-3，1-0 1-1，2-0 2-1 2-2。
  const layout = grid([4, 2, 3], 640)
  const from = (current: string | undefined, direction: Parameters<typeof neighbour>[2]) => neighbour(layout, current, direction)?.key

  test('left and right follow the order of time, across rows and groups', () => {
    expect(from('0-0', 'next')).toBe('0-1')
    expect(from('0-3', 'next')).toBe('1-0')
    expect(from('1-0', 'previous')).toBe('0-3')
  })

  test('up and down go to the nearest tile of the neighbouring row', () => {
    expect(from('0-0', 'down')).toBe('0-3')
    expect(from('0-2', 'down')).toBe('0-3')
    expect(from('0-3', 'down')).toBe('1-0')
    expect(from('2-1', 'up')).toBe('1-1')
    expect(from('2-2', 'up')).toBe('1-1')
  })

  test('nothing selected starts at the first; the ends do not wrap', () => {
    expect(from(undefined, 'next')).toBe('0-0')
    expect(from(undefined, 'down')).toBe('0-0')
    expect(from(undefined, 'previous')).toBeUndefined()
    expect(from('0-1', 'up')).toBeUndefined()
    expect(from('2-2', 'next')).toBeUndefined()
    // 从证据跳来、列表里没有的那一条：往后走从头开始。
    expect(from('elsewhere', 'down')).toBe('0-0')
  })
})
