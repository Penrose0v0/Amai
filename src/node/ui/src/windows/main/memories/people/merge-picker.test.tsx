/** 用户自己合并两份档案，以及撤销。是不是同一个人只由用户决定：同名的人也不会被当成一个。 */
import { screen, waitFor, within } from '@testing-library/react'
import { expect, test } from 'vitest'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { PeopleService } from '@/gen/amai/v1/people_pb'
import { call } from '@/lib/rpc'
import { BROKEN, cardOf, expectNoDialog, openSocial, personPage, settled, type SocialPage } from './test-people'

async function openPicker(view: SocialPage, card: RegExp, name: string) {
  const person = await view.openPerson(card, name)
  await view.user.click(person.getByRole('button', { name: '更多操作' }))
  await view.user.click(await screen.findByRole('menuitem', { name: '合并其他人物…' }))
  return within(await screen.findByRole('dialog', { name: '合并其他人物' }))
}

test('the other profile is found by name, alias or information, and the page follows the one that is kept', async () => {
  const view = await openSocial()
  const { user, page } = view
  const picker = await openPicker(view, /田中 大辅.*房东/, '田中 大辅')
  const filter = picker.getByRole('textbox', { name: '筛选' })
  await waitFor(() => expect(filter).toHaveFocus())
  const candidates = () => picker.queryAllByRole('listitem').map((item) => item.textContent)
  // 自己不在里面；同名的那位在，靠关系与机构分清。
  expect(candidates()).toHaveLength(6)
  expect(candidates()).toContain('田中 大辅一起做标注的本科生 · 东都大学 人机交互实验室')
  await user.type(filter, '没有这个人')
  expect(picker.getByText('没有符合的人物。')).toBeInTheDocument()
  await user.clear(filter)
  await user.type(filter, 'lumen')
  expect(candidates()).toEqual(['Mia Chen', '米娅Lumen 的合作者'])

  // 只用键盘：方向键走到那一行，回车选定，再回车合并。
  await user.keyboard('{ArrowDown}{ArrowDown}{ArrowUp}{ArrowDown}{Enter}')
  expect(picker.getByText('把「田中 大辅」和「米娅」合并为一个人。')).toBeInTheDocument()
  expect(picker.getByRole('radio', { name: '田中 大辅（房东）' })).toBeChecked()
  expect(picker.getByText(/合并可以撤销/)).toBeInTheDocument()
  expect(picker.getByRole('button', { name: '合并' })).toHaveFocus()

  await user.click(picker.getByRole('button', { name: '重新选择' }))
  expect(picker.getByRole('textbox', { name: '筛选' })).toHaveValue('lumen')
  await user.click(picker.getByRole('button', { name: /^米娅/ }))
  await user.click(picker.getByRole('radio', { name: '米娅（Lumen 的合作者）' }))
  await user.click(picker.getByRole('button', { name: '合并' }))

  const kept = await personPage('米娅')
  expectNoDialog()
  await settled(() => expect(kept.getByText('又名 田中 大辅')).toBeInTheDocument())
  const records = cardOf(await kept.findByRole('heading', { name: '档案记录' }))
  expect(await records.findByText('已并入：田中 大辅')).toBeInTheDocument()
  await user.click(page.getByRole('button', { name: '回到人物列表' }))
  expect(await page.findByText('6 位')).toBeInTheDocument()
})

test('a merge that is refused can be tried again', async () => {
  const view = await openSocial()
  const picker = await openPicker(view, /林 悠/, '林 悠')
  await view.user.click(picker.getByRole('button', { name: /^佐藤 诚/ }))
  view.world.fail(PeopleService.method.mergePeople, BROKEN)
  await view.user.click(picker.getByRole('button', { name: '合并' }))
  expect(await picker.findByRole('alert')).toHaveTextContent('出错了，请重试。')
  view.world.recover(PeopleService.method.mergePeople)
  await view.user.click(picker.getByRole('button', { name: '合并' }))
  expect(await (await personPage('林 悠')).findByText('又名 小林、佐藤 诚、佐藤教授、佐藤老师、Sato Makoto')).toBeInTheDocument()
})

test('a merge can be undone: the profile is separate again, and the pair is not suggested any more', async () => {
  const view = await openSocial()
  const { user, page } = view
  // 建议合并的正是这两份。
  expect(await page.findByRole('heading', { name: '「米娅」和「Mia Chen」可能是同一个人' })).toBeInTheDocument()
  const picker = await openPicker(view, /米娅.*合作者/, '米娅')
  await user.click(picker.getByRole('button', { name: 'Mia Chen' }))
  await user.click(picker.getByRole('button', { name: '合并' }))
  const person = await personPage('米娅')
  expect(await person.findByText('mia.chen@lumen-lab.example')).toBeInTheDocument()

  await user.click(await person.findByRole('button', { name: '撤销合并…' }))
  const dialog = within(await screen.findByRole('alertdialog', { name: '撤销与「Mia Chen」的合并？' }))
  expect(dialog.getByText(/^「Mia Chen」会恢复成一份独立的档案.*新关联到「米娅」的记忆留在这里/)).toBeInTheDocument()
  await user.click(dialog.getByRole('button', { name: '撤销合并' }))
  await settled(() => expect(person.queryByText('已并入：Mia Chen')).toBeNull())
  expect(person.queryByText('mia.chen@lumen-lab.example')).toBeNull()

  await user.click(page.getByRole('button', { name: '回到人物列表' }))
  expect(await page.findByText('7 位')).toBeInTheDocument()
  expect(page.queryByRole('heading', { name: /可能是同一个人/ })).toBeNull()
})

test('the only person has nobody to be merged with', async () => {
  const view = await openSocial({ scale: 'empty' }, () => call(PeopleService.method.createPerson, { displayName: '周 然', privacyLevel: PrivacyLevel.L1 }))
  const picker = await openPicker(view, /周 然/, '周 然')
  expect(picker.getByText('没有其他人物。')).toBeInTheDocument()
})
