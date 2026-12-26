import { create } from '@bufbuild/protobuf'
import { describe, expect, test } from 'vitest'
import { PersonRecordSchema } from '@/gen/amai/v1/records_pb'
import { changesFrom, draftOf, readDraft, type PersonDraft, type PersonProfile } from './person-draft'

const advisor = create(PersonRecordSchema, {
  id: 'advisor',
  displayName: '陈晓',
  aliases: ['陈老师', '晓'],
  attributes: { relationship: '导师', organization: '东都大学', office: '3 号馆' },
})

/** 新建时填写的内容。 */
const filled = (part: Partial<PersonDraft>): PersonDraft => ({ ...draftOf(), name: '周 然', ...part })
const fields = (...rows: [name: string, value: string][]) => rows.map(([name, value], id) => ({ id, name, value }))

describe('reading what was filled in', () => {
  test('keeps what has content: spaces are tidied, empty aliases and empty values are dropped, names are lower-cased', () => {
    const draft = filled({
      name: '  周   然 ',
      aliases: [
        { id: 0, text: ' 小周 ' },
        { id: 1, text: '' },
        { id: 2, text: '周然' },
      ],
      recommended: { ...draftOf().recommended, relationship: ' 室友 ', note: '  ' },
      custom: fields(['Birthday', ' 3 月 '], ['', '没有名称的一行'], ['hobby', '']),
    })
    expect(readDraft(draft)).toEqual({ displayName: '周 然', aliases: ['小周'], attributes: { relationship: '室友', birthday: '3 月' } })
  })

  test('needs a name', () => {
    expect(readDraft(filled({ name: '  ' }))).toEqual({ message: '名称不能为空。', at: 'name' })
  })

  test('points at the row whose name is used twice, also when it is one of the fixed ones', () => {
    const twice = '有两个字段用了同一个名字。'
    expect(readDraft(filled({ custom: fields(['Team', 'a'], ['team ', 'b']) }))).toEqual({ message: twice, at: 1 })
    expect(readDraft(filled({ custom: fields(['生日', '3 月'], ['Relationship', 'x']) }))).toEqual({ message: twice, at: 1 })
  })
})

describe('what is written', () => {
  const edited = (part: Partial<PersonDraft>) => changesFrom(advisor, readDraft({ ...draftOf(advisor), ...part }) as PersonProfile)

  test('is nothing when nothing changed', () => {
    expect(edited({})).toBeUndefined()
    expect(edited({ name: ' 陈晓 ', custom: fields(['OFFICE', '3 号馆']) })).toBeUndefined()
  })

  test('is only the part that changed, in full', () => {
    expect(edited({ name: '陈 晓' })).toEqual({ displayName: '陈 晓' })
    expect(edited({ aliases: [{ id: 1, text: '晓' }] })).toEqual({ aliases: ['晓'] })
    expect(edited({ aliases: [] })).toEqual({ aliases: [] })
    expect(edited({ recommended: { ...draftOf(advisor).recommended, organization: '' } })).toEqual({ attributes: { relationship: '导师', office: '3 号馆' } })
  })
})
