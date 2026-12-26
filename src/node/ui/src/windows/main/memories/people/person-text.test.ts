import { create, type MessageInitShape } from '@bufbuild/protobuf'
import { timestampFromDate } from '@bufbuild/protobuf/wkt'
import { describe, expect, test } from 'vitest'
import { PersonOverviewSchema, type PersonOverview } from '@/gen/amai/v1/people_pb'
import { PersonRecordSchema, type PersonRecord } from '@/gen/amai/v1/records_pb'
import { setLocale } from '@/lib/i18n'
import { NOW } from '@/test/setup'
import {
  attributeRows,
  candidateDetail,
  cleanAliases,
  filterPeople,
  initials,
  isNameTaken,
  nameKey,
  overviewCaption,
  personSubtitle,
  personTitle,
  protectionReasons,
} from './person-text'

const person = (displayName: string, fields: Omit<MessageInitShape<typeof PersonRecordSchema>, '$typeName'> = {}): PersonRecord =>
  create(PersonRecordSchema, { id: displayName, displayName, ...fields })
const overview = (record: PersonRecord, fields: Omit<MessageInitShape<typeof PersonOverviewSchema>, '$typeName'> = {}): PersonOverview =>
  create(PersonOverviewSchema, { person: record, ...fields })

describe('names', () => {
  test.each([
    ['陈 晓', '陈晓'],
    ['ＫＡＴＥ', 'kate'],
    [' Mia　Chen ', 'miachen'],
    ['ﾀﾅｶ', 'タナカ'],
  ])('%s is compared as %s, the way the Hub does it', (name, key) => {
    expect(nameKey(name)).toBe(key)
  })

  test('aliases lose the blanks, the repeats and the display name, and keep their order', () => {
    expect(cleanAliases(['  陈  老师 ', '', '陈 晓', 'Chen', 'ｃｈｅｎ', '晓晓'], '陈晓')).toEqual(['陈 老师', 'Chen', '晓晓'])
  })

  test('a name is taken when another profile uses it, also as an alias', () => {
    const people = [overview(person('陈晓', { aliases: ['陈老师'] })), overview(person('Kate'))]
    expect(isNameTaken(' 陈 老师 ', people)).toBe(true)
    expect(isNameTaken('kate', people)).toBe(true)
    // 正在编辑的那份自己不算；空的名称另有说明。
    expect(isNameTaken('Kate', people, 'Kate')).toBe(false)
    expect(isNameTaken('  ', people)).toBe(false)
  })

  test.each([
    ['Mia Chen', 'MC'],
    ['jean-luc picard', 'JP'],
    ['Kate', 'K'],
    ['John Smith (房东)', 'JS'],
    ['佐藤 诚', '佐'],
    ['𠮷田', '𠮷'],
    ['👩‍🔬 实验室', '👩‍🔬'],
    ['  ', '?'],
  ])('the monogram of "%s" is %s', (name, mark) => {
    expect(initials(name)).toBe(mark)
  })
})

describe('what tells two people with the same name apart', () => {
  const advisor = person('陈晓', { aliases: ['陈老师', '晓'], attributes: { relationship: '导师', organization: ' 东都大学 ', role: '教授' } })

  test('is the relationship and the organization', () => {
    expect(personSubtitle(advisor)).toBe('导师 · 东都大学')
    expect(personTitle(advisor)).toBe('陈晓（导师 · 东都大学）')
    expect(candidateDetail(advisor)).toBe('陈老师、晓 · 导师 · 东都大学')
  })

  test('is left out when neither is known: nothing is made up', () => {
    const plain = person('陈晓', { attributes: { role: '教授', relationship: '  ' } })
    expect(personSubtitle(plain)).toBeUndefined()
    expect(personTitle(plain)).toBe('陈晓')
    expect(candidateDetail(plain)).toBeUndefined()
  })
})

test('information is listed in a fixed order under translated names, then what the user named, as written', async () => {
  const attributes = { office: '3 号馆', note: '邮件比电话快', birthday: '3 月', organization: '东都大学', location: '', relationship: '导师' }
  expect(attributeRows(attributes).map(({ label, value }) => [label, value])).toEqual([
    ['关系', '导师'],
    ['机构', '东都大学'],
    ['备注', '邮件比电话快'],
    ['birthday', '3 月'],
    ['office', '3 号馆'],
  ])
  await setLocale('en')
  expect(attributeRows(attributes).map(({ label }) => label)).toEqual(['Relationship', 'Organization', 'Notes', 'birthday', 'office'])
})

test('people are filtered by name, alias and information, regardless of case and width', () => {
  const people = [overview(person('陈晓', { attributes: { relationship: '导师' } })), overview(person('Kate', { aliases: ['刘老师'], attributes: { organization: 'Lumen Lab' } }))]
  const found = (query: string) => filterPeople(people, query).map((entry) => entry.person?.displayName)
  expect(found('')).toEqual(['陈晓', 'Kate'])
  expect(found('导师')).toEqual(['陈晓'])
  expect(found('刘')).toEqual(['Kate'])
  expect(found(' ｌｕｍｅｎ ')).toEqual(['Kate'])
  expect(found('没有这个人')).toEqual([])
})

test('a profile is protected because the user created or changed it', () => {
  const edited = { userEditedAt: timestampFromDate(NOW) }
  expect(protectionReasons(person('甲', { origin: 'user' }))).toEqual(['你建的'])
  expect(protectionReasons(person('甲', { origin: 'agent:1', ...edited }))).toEqual(['你改过'])
  expect(protectionReasons(person('甲', { origin: 'user', ...edited }))).toEqual(['你建的', '你改过'])
  expect(protectionReasons(person('甲', { origin: 'agent:1' }))).toEqual([])
})

test('the caption says how many memories there are and when the latest one changed', async () => {
  const caption = (memoryCount: number, latest?: string) => overviewCaption(overview(person('甲'), { memoryCount, ...(latest ? { lastMemoryTime: timestampFromDate(new Date(latest)) } : {}) }))
  expect(caption(12, '2026-12-04T09:00:00+09:00')).toBe('12 条记忆 · 最近 今天')
  expect(caption(1, '2026-11-24T09:00:00+09:00')).toBe('1 条记忆 · 最近 11月24日')
  expect(caption(0)).toBe('还没有关联的记忆')
  await setLocale('en')
  expect(caption(1, '2026-12-03T09:00:00+09:00')).toMatch(/^1 memory\b/)
  expect(caption(2, '2026-12-03T09:00:00+09:00')).toMatch(/^2 memories\b/)
})
