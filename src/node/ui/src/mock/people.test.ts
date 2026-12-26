/** 人物档案的写入规则。页面怎样说明、测试怎样断言都以它为准，所以要与 Hub（src/hub/internal/store/person.go）一致。全部经契约调用。 */
import type { MessageInitShape } from '@bufbuild/protobuf'
import { beforeEach, expect, test } from 'vitest'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { PeopleService, PersonMergeStatus, type UpdatePersonRequestSchema } from '@/gen/amai/v1/people_pb'
import { setBackend } from '@/lib/backend'
import { call } from '@/lib/rpc'
import { createMockBackend } from './backend'

beforeEach(() => setBackend(createMockBackend(new URLSearchParams({ lang: 'zh-Hans', scale: 'empty' }))))

const { createPerson, updatePerson, getPerson, mergePeople, undoPersonMerge, listPersonMerges, listPersonRevisions } = PeopleService.method

async function create(displayName: string, aliases: string[] = [], attributes: Record<string, string> = {}): Promise<string> {
  const { person } = await call(createPerson, { displayName, aliases, attributes, privacyLevel: PrivacyLevel.L1 })
  return person!.id
}
async function profile(id: string) {
  const { displayName, aliases, attributes } = (await call(getPerson, { id })).person!
  return { displayName, aliases, attributes }
}

test('a new name keeps the old one as an alias, unless the aliases are given', async () => {
  const id = await create('陈晓', ['晓'])
  await call(updatePerson, { id, displayName: '陈晓老师' })
  expect((await profile(id)).aliases).toEqual(['晓', '陈晓'])
  await call(updatePerson, { id, displayName: '陈老师', aliases: { values: ['晓', '陈 老师'] } })
  expect(await profile(id)).toMatchObject({ displayName: '陈老师', aliases: ['晓'] })
  expect((await call(listPersonRevisions, { personId: id })).revisions.map(({ displayName }) => displayName)).toEqual(['陈晓', '陈晓老师'])
  expect(await call(updatePerson, { id, aliases: { values: [' 晓 '] } })).toMatchObject({ changed: false })
})

test('what came from a merged profile stays with it: editing the kept one and undoing leaves two clean profiles', async () => {
  const kept = await create('Katherine Liu', ['Katie'], { relationship: '合作者' })
  const merged = await create('Kate', ['刘老师'], { organization: 'Lumen Lab', relationship: '同事' })
  const { merge } = await call(mergePeople, { keepingId: kept, mergingId: merged })
  expect(await profile(merged)).toEqual({ displayName: 'Katherine Liu', aliases: ['Katie', 'Kate', '刘老师'], attributes: { relationship: '合作者', organization: 'Lumen Lab' } })

  // 编辑器给出的是合并之后看到的整份。旧档案的名称始终是别名，去掉它要撤销合并。
  await call(updatePerson, { id: kept, aliases: { values: ['Katie', 'K.'] }, attributes: { values: { relationship: '合作者', organization: 'Lumen Lab', note: '周三有空' } } })
  expect(await profile(kept)).toEqual({ displayName: 'Katherine Liu', aliases: ['Katie', 'K.', 'Kate'], attributes: { relationship: '合作者', organization: 'Lumen Lab', note: '周三有空' } })

  await call(undoPersonMerge, { mergeId: merge!.id })
  expect(await profile(kept)).toEqual({ displayName: 'Katherine Liu', aliases: ['Katie', 'K.'], attributes: { relationship: '合作者', note: '周三有空' } })
  expect(await profile(merged)).toEqual({ displayName: 'Kate', aliases: [], attributes: { organization: 'Lumen Lab', relationship: '同事' } })
  expect((await call(listPersonMerges, { involving: kept })).merges.map(({ status }) => status)).toEqual([PersonMergeStatus.UNDONE])
})

test('a write that breaks a rule changes nothing and names the rule', async () => {
  const id = await create('陈晓')
  const rejected = (change: Omit<MessageInitShape<typeof UpdatePersonRequestSchema>, '$typeName'>) => expect(call(updatePerson, { id, ...change })).rejects
  await rejected({ displayName: ' ' }).toMatchObject({ rawMessage: 'invalid write: person name is empty' })
  await rejected({ displayName: '长'.repeat(121) }).toMatchObject({ rawMessage: 'invalid write: person name is too long' })
  await rejected({ displayName: '新的名称', aliases: { values: Array.from({ length: 21 }, (_, index) => `别名 ${index}`) } }).toMatchObject({ rawMessage: 'invalid write: too many aliases' })
  await rejected({ attributes: { values: { note: '长'.repeat(401) } } }).toMatchObject({ rawMessage: 'invalid write: a person attribute is too long' })
  expect(await profile(id)).toEqual({ displayName: '陈晓', aliases: [], attributes: {} })

  const other = await create('Kate')
  await call(mergePeople, { keepingId: id, mergingId: other })
  await expect(call(updatePerson, { id: other, displayName: 'Katie' })).rejects.toMatchObject({ rawMessage: `invalid write: person ${other} was merged into ${id}` })
})
