/** 分组、排序与财务条目的写法。这些规则决定每个分类的样子，与记忆生成写进数据里的写法有约定（见 organizer.ts）。 */
import { create, type MessageInitShape } from '@bufbuild/protobuf'
import { timestampFromDate } from '@bufbuild/protobuf/wkt'
import { describe, expect, test } from 'vitest'
import { MemoryRecordSchema, type MemoryRecord } from '@/gen/amai/v1/records_pb'
import { formatMonthDay } from '@/lib/format'
import {
  amountOf,
  balances,
  financeDisplay,
  leadingTag,
  listText,
  memoryDay,
  numberRange,
  projects,
  searchGroups,
  sectionName,
  sections,
  weight,
} from './organizer'

function memory({ id = '1', updated = '2026-12-01', ...fields }: Omit<MessageInitShape<typeof MemoryRecordSchema>, 'updateTime' | '$typeName'> & { updated?: string } = {}): MemoryRecord {
  return create(MemoryRecordSchema, { id, category: 'general', text: '一条记忆', updateTime: timestampFromDate(new Date(`${updated}T12:00:00+09:00`)), ...fields })
}

const ids = (memories: readonly MemoryRecord[]) => memories.map(({ id }) => id)

describe('sections', () => {
  test('come in the recommended order, then as they appear, and the ones without a section last', () => {
    const groups = sections(
      [
        memory({ id: 'loose' }),
        memory({ id: 'custom', section: '旅行' }),
        memory({ id: 'status-a', section: '当前状态' }),
        memory({ id: 'basics', section: '基本信息' }),
        memory({ id: 'status-b', section: '当前状态' }),
      ],
      'general',
    )
    expect(groups.map(({ title, memories }) => [title, ids(memories)])).toEqual([
      ['基本信息', ['basics']],
      ['当前状态', ['status-a', 'status-b']],
      ['旅行', ['custom']],
      [undefined, ['loose']],
    ])
  })

  test('written in several languages are one, named in the language of the interface', () => {
    const groups = sections([memory({ id: 'zh', section: '计划' }), memory({ id: 'en', section: 'Plans' }), memory({ id: 'ja', section: '計画' })], 'goals', 'ja')
    expect(groups.map(({ key, title, memories }) => [key, title, ids(memories)])).toEqual([['plans', '計画', ['zh', 'en', 'ja']]])
  })

  test('of work are the names of projects, even when they read like a recommended section', () => {
    expect(sectionName({ category: 'work', section: '计划' }, 'en')).toBe('计划')
    expect(sectionName({ category: 'goals', section: '计划' }, 'en')).toBe('Plans')
    expect(sectionName({ category: 'goals', section: '' }, 'en')).toBeUndefined()
  })
})

test('projects with the latest change come first, newest memory first; the unassigned ones last', () => {
  const groups = projects([
    memory({ id: 'a-old', section: 'A', updated: '2026-11-01' }),
    memory({ id: 'loose', updated: '2026-12-04' }),
    memory({ id: 'b', section: 'B', updated: '2026-12-01' }),
    memory({ id: 'a-new', section: 'A', updated: '2026-12-03' }),
  ])
  expect(groups.map(({ title, memories }) => [title, ids(memories)])).toEqual([
    ['A', ['a-new', 'a-old']],
    ['B', ['b']],
    [undefined, ['loose']],
  ])
})

test('search results start with the current category, keep their order within one and never drop an unknown one', () => {
  const found = [
    memory({ id: 'other', category: 'travel' }),
    memory({ id: 'work', category: 'work' }),
    memory({ id: 'goal-1', category: 'goals' }),
    memory({ id: 'general', category: 'general' }),
    memory({ id: 'goal-2', category: 'goals' }),
  ]
  expect(searchGroups(found, 'goals').map(({ category, memories }) => [category, ids(memories)])).toEqual([
    ['goals', ['goal-1', 'goal-2']],
    ['general', ['general']],
    ['work', ['work']],
    ['travel', ['other']],
  ])
})

test('the weight grows with the lines, and a Chinese character is as wide as two Latin ones', () => {
  expect(weight([memory({ text: '字'.repeat(60) })])).toBeGreaterThan(weight([memory({ text: '字'.repeat(20) })]))
  expect(weight([memory({ text: '字'.repeat(40) })])).toBe(weight([memory({ text: 'a'.repeat(80) })]))
})

test('a memory is dated by its latest source day, or by its last change', () => {
  expect(formatMonthDay(memoryDay(memory({ sourceDays: ['2026-11-02', '2026-11-20', '2026-11-07'] })))).toBe(formatMonthDay(new Date(2026, 10, 20)))
  expect(formatMonthDay(memoryDay(memory({ updated: '2026-10-05' })))).toBe(formatMonthDay(new Date(2026, 9, 5)))
})

test.each([
  ['〔决策〕放弃 CloudKit', '决策', '放弃 CloudKit'],
  ['[Open] Which venue to submit to', 'Open', 'Which venue to submit to'],
  ['【待确认】航班时间', '待确认', '航班时间'],
  ['普通的一句（带括号）', undefined, '普通的一句（带括号）'],
  ['〔这个括号里的字太多了所以不是标签〕正文', undefined, '〔这个括号里的字太多了所以不是标签〕正文'],
  ['〔决策〕', undefined, '〔决策〕'],
])('the tag at the start of %s', (text, tag, body) => {
  expect(leadingTag(text)).toEqual(tag === undefined ? { body } : { tag, body })
})

describe('finance entries', () => {
  const entry = (text: string, attributes: Record<string, string>) => memory({ category: 'finance', text, attributes })

  test('group the thousands of plain numbers and leave everything else as written', () => {
    const amount = (raw: string) => amountOf(entry('', { amount: raw }))?.amount
    expect(['1204300', '-3500.5', '800', '12.50', '约 3 万', '007'].map(amount)).toEqual(['1,204,300', '-3,500.5', '800', '12.50', '约 3 万', '007'])
    expect(amountOf(entry('', {}))).toBeUndefined()
    expect(amountOf(entry('', { amount: '  ' }))).toBeUndefined()
  })

  test('drop the notes the writer added, only when they repeat the fields', () => {
    const attributes = { amount: '1204300', cur: 'JPY', asof: '2026-12-01' }
    expect(listText(entry('三菱 UFJ 的活期余额（截至 2026-12-01）〔1204300 JPY〕', attributes))).toBe('三菱 UFJ 的活期余额')
    expect(listText(entry('Balance (as of 2026-12-01)〔1204300 JPY〕', attributes))).toBe('Balance')
    expect(listText(entry('残高（2026-12-01 時点）〔1204300 JPY〕', attributes))).toBe('残高')
    expect(listText(entry('余额（截至 2026-11-01）', attributes))).toBe('余额（截至 2026-11-01）')
    expect(listText(entry('房租〔1204300 JPY〕', { amount: '90000', cur: 'JPY' }))).toBe('房租〔1204300 JPY〕')
    expect(listText(entry('〔1204300 JPY〕', attributes))).toBe('〔1204300 JPY〕')
  })

  test('say an amount or a date once: in the sentence when it is written there, otherwise next to it', () => {
    const inside = financeDisplay(entry('11 月房租 92,000 日元，2026-11-27 转出', { amount: '92000', cur: 'JPY', txn: '2026-11-27' }))
    expect(inside?.text.slice(...inside.amountRange!)).toBe('92,000')
    expect(inside?.showsDate).toBe(false)
    const beside = financeDisplay(entry('〔决策〕定投全球股票基金', { amount: '30000', cur: 'JPY', txn: '2026-11-27' }))
    expect(beside).toMatchObject({ text: '定投全球股票基金', showsDate: true, amount: { amount: '30,000', currency: 'JPY', isAsOf: false } })
    expect(beside?.amountRange).toBeUndefined()
  })

  test.each([
    ['204', '余额 1,204,300', undefined],
    ['300', '共 300 元', [2, 5]],
    ['3', '大约 3万', undefined],
    ['50', '12.50 美元', undefined],
    ['800', '花了 800。', [3, 6]],
    ['800', '1,800 与 800', [8, 11]],
  ])('finds %s as a whole number in %s', (number, text, range) => {
    expect(numberRange(number, text)).toEqual(range)
  })

  test('with an as-of date are what there is now; the others are records', () => {
    const parts = balances([
      memory({ id: 'balance', attributes: { amount: '1', asof: '2026-12-01' } }),
      memory({ id: 'payment', attributes: { amount: '1', txn: '2026-12-01' } }),
      memory({ id: 'plain' }),
    ])
    expect([ids(parts.balances), ids(parts.entries)]).toEqual([['balance'], ['payment', 'plain']])
  })
})
