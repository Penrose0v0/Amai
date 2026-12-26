/** 记忆详情里的"相关人物"：在任何分类里都能看出、改动一条记忆与谁有关。 */
import { screen, waitFor, within } from '@testing-library/react'
import { expect, test } from 'vitest'
import { PeopleService } from '@/gen/amai/v1/people_pb'
import { BROKEN, expectNoDialog, inspector, openSocial, personPage, settled, shownMemories } from './test-people'

/** 详情里列出的人。 */
const related = () =>
  inspector()
    .queryAllByRole('button', { name: /^解除关联… / })
    .map((button) => button.getAttribute('aria-label')!.replace('解除关联… ', ''))

test('lists the people a memory of any category is about, and opens them', async () => {
  const view = await openSocial()
  await view.user.click(screen.getByRole('radio', { name: '综合' }))
  await view.openMemory(/^导师佐藤教授每两周面谈一次/)
  await waitFor(() => expect(related()).toEqual(['佐藤 诚', '米娅']))
  expect(inspector().getByText('导师 · 东都大学 人机交互实验室')).toBeInTheDocument()
  await view.user.click(inspector().getByRole('button', { name: /^米娅/ }))
  expect(await personPage('米娅')).toBeDefined()
  expect(screen.getByRole('radio', { name: '社交' })).toBeChecked()
  expect(screen.queryByRole('complementary', { name: '详情' })).toBeNull()
})

test('a memory without a person can be linked to someone who is known, and unlinked again', async () => {
  const view = await openSocial()
  const { user } = view
  await view.openMemory(/^健二提醒第 3 批数据/)
  expect(await inspector().findByText('这条记忆还没有关联到人物。')).toBeInTheDocument()
  const [memoryId] = shownMemories().filter((id) => view.world.store.memories.get(id)!.text.startsWith('健二提醒'))

  view.world.fail(PeopleService.method.linkPersonMemory, BROKEN)
  const link = async () => {
    await user.click(inspector().getByRole('button', { name: '添加人物' }))
    await user.click(await screen.findByRole('menuitem', { name: '高桥 健二（同实验室的博士生 · 东都大学 人机交互实验室）' }))
  }
  await link()
  expect(await inspector().findByRole('alert')).toHaveTextContent('出错了，请重试。')
  view.world.recover(PeopleService.method.linkPersonMemory)
  await link()
  await settled(() => expect(related()).toEqual(['高桥 健二']))
  // 它不再算作没有关联的；详情还开着。
  await settled(() => expect(shownMemories()).not.toContain(memoryId))

  // 已经关联的不在可以添加的人里；同名的两位都在，靠括号里的分清。
  await user.click(inspector().getByRole('button', { name: '添加人物' }))
  const offered = (await screen.findAllByRole('menuitem')).map((item) => item.textContent)
  expect(offered).toHaveLength(7)
  expect(offered.filter((name) => name.startsWith('田中 大辅'))).toEqual(['田中 大辅（一起做标注的本科生 · 东都大学 人机交互实验室）', '田中 大辅（房东）'])
  expect(offered.at(-1)).toBe('新建人物…')
  await user.keyboard('{Escape}')

  await user.click(inspector().getByRole('button', { name: '解除关联… 高桥 健二' }))
  const dialog = within(await screen.findByRole('alertdialog', { name: '解除这条记忆与「高桥 健二」的关联？' }))
  await user.click(dialog.getByRole('button', { name: '解除关联' }))
  await settled(() => expect(related()).toEqual([]))
  await settled(() => expect(shownMemories()).toContain(memoryId))
})

test('a new person can be created from a memory, without leaving it', async () => {
  const view = await openSocial()
  const { user, page } = view
  await view.openMemory(/^学妹早纪/)
  await waitFor(() => expect(inspector().getByRole('button', { name: '添加人物' })).toBeEnabled())
  await user.click(inspector().getByRole('button', { name: '添加人物' }))
  await user.click(await screen.findByRole('menuitem', { name: '新建人物…' }))
  const form = within(await screen.findByRole('dialog', { name: '新建人物' }))
  await user.type(form.getByRole('textbox', { name: '名称' }), '早纪')
  await user.click(form.getByRole('button', { name: '保存' }))
  await waitFor(expectNoDialog)
  await settled(() => expect(related()).toEqual(['早纪']))
  expect(await page.findByText('8 位')).toBeInTheDocument()
  expect(inspector().getByText(/^学妹早纪/)).toBeInTheDocument()
})

test('people that cannot be read are not said to be missing', async () => {
  const view = await openSocial()
  await view.page.findByText('7 位')
  view.world.fail(PeopleService.method.listLinkedPeople, BROKEN)
  await view.openMemory(/^学妹早纪/)
  const failure = await inspector().findByRole('alert')
  expect(inspector().queryByText('这条记忆还没有关联到人物。')).toBeNull()
  expect(inspector().getByRole('button', { name: '添加人物' })).toBeDisabled()
  view.world.recover(PeopleService.method.listLinkedPeople)
  await view.user.click(within(failure).getByRole('button', { name: '重试' }))
  expect(await inspector().findByText('这条记忆还没有关联到人物。')).toBeInTheDocument()
})
