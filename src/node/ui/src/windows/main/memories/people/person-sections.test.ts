import { create } from '@bufbuild/protobuf'
import { expect, test } from 'vitest'
import { MemoryRecordSchema, MemoryStatus } from '@/gen/amai/v1/records_pb'
import { personSections } from './person-sections'

const memory = (id: string, category: string, section?: string, status = MemoryStatus.ACTIVE) =>
  create(MemoryRecordSchema, { id, category, status, text: id, ...(section === undefined ? {} : { section }) })
const ids = (memories: readonly { id: string }[]) => memories.map(({ id }) => id)

test('memories about a person are laid out by what they say, and none is lost', () => {
  const memories = [
    // 三个小节在数据里各有三种语言的写法。
    memory('promise', 'social', '約束'),
    memory('talk', 'social', 'Key conversations'),
    memory('relation', 'social', '关系'),
    memory('relation-en', 'social', 'Relationships'),
    memory('dinner', 'social', '饭局'),
    memory('loose', 'social'),
    memory('lumen', 'work', 'Lumen'),
    memory('unassigned', 'work'),
    memory('income', 'finance', '收入'),
    memory('running', 'goals', '计划', MemoryStatus.RETIRED),
    memory('old-relation', 'social', '关系', MemoryStatus.RETIRED),
  ]
  const { social, projects, other, retired } = personSections(memories)
  expect(social.map(({ title, memories: group }) => [title, ids(group)])).toEqual([
    ['关系', ['relation', 'relation-en']],
    ['重要交流', ['talk']],
    ['约定', ['promise']],
  ])
  expect(projects.map(({ title, memories: group }) => [title, ids(group)])).toEqual([
    ['Lumen', ['lumen']],
    [undefined, ['unassigned']],
  ])
  expect(ids(other)).toEqual(['dinner', 'loose', 'income'])
  expect(ids(retired)).toEqual(['running', 'old-relation'])
})

test('a person without memories has no sections', () => {
  expect(personSections([])).toEqual({ social: [], projects: [], other: [], retired: [] })
})
