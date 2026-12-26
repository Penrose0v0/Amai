import { fireEvent, screen, waitFor, within } from '@testing-library/react'
import { describe, expect, test } from 'vitest'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { MemoryService } from '@/gen/amai/v1/memory_pb'
import { PeopleService } from '@/gen/amai/v1/people_pb'
import { MemoryStatus } from '@/gen/amai/v1/records_pb'
import { call } from '@/lib/rpc'
import { linkedMemories } from '@/mock/domain/people'
import { BROKEN, cardOf, expectNoDialog, openSocial, personNamed, personPage, settled, shownMemories, type SocialPage } from './test-people'

const titles = (scope: ReturnType<typeof cardOf>, level: number) => scope.queryAllByRole('heading', { level }).map((heading) => heading.textContent)
/** 某张卡片里的记忆，连同它写出的位置与日期。 */
const memoriesUnder = (scope: ReturnType<typeof cardOf>, name: string) =>
  cardOf(scope.getByRole('heading', { name }))
    .getAllByRole('button')
    .flatMap((row) => (row.dataset.memoryId ? [row.textContent] : []))

async function sato(view: SocialPage) {
  const person = await view.openPerson(/佐藤 诚/, '佐藤 诚')
  await person.findByRole('heading', { name: '与你的关系' })
  await person.findByRole('heading', { name: '档案记录' })
  return person
}

describe('the page of a person', () => {
  test('puts the profile first, then the memories by what they say, then the records of the profile', async () => {
    const person = await sato(await openSocial())
    expect(person.getByRole('heading', { level: 1 })).toHaveTextContent('佐藤 诚')
    expect(person.getByText('导师 · 东都大学 人机交互实验室')).toBeInTheDocument()
    expect(person.getByText('又名 佐藤教授、佐藤老师、Sato Makoto')).toBeInTheDocument()
    expect(person.getByText('受你的保护（你改过）')).toBeInTheDocument()
    expect(titles(person, 2)).toEqual(['基本信息', '与你的关系', '重要交流', '相关项目', '其他关联记忆', '档案记录'])

    expect(person.getAllByRole('term').map((term) => [term.textContent, term.nextElementSibling!.textContent])).toEqual([
      ['关系', '导师'],
      ['机构', '东都大学 人机交互实验室'],
      ['职务', '教授'],
      ['联系方式', 'sato@hci-lab.example'],
      ['备注', '每两周周四下午面谈一次；找他邮件比 Slack 快。'],
      ['office', '3 号馆 512 室'],
    ])
    expect(memoriesUnder(person, '与你的关系')).toEqual([expect.stringMatching(/^佐藤教授是导师，邮件回复通常在当天/)])
    expect(titles(cardOf(person.getByRole('heading', { name: '相关项目' })), 3)).toEqual(['实验室官网'])
    // 其他分类的写出它在哪里。
    expect(memoriesUnder(person, '其他关联记忆')).toEqual([expect.stringMatching(/UIST.*目标 · 计划/), expect.stringMatching(/米娅负责 Android 端.*综合 · 重要关系/)])
  })

  test('opens the sources and the earlier versions of the profile on request', async () => {
    const view = await openSocial()
    const person = await sato(view)
    const records = cardOf(person.getByRole('heading', { name: '档案记录' }))
    await view.user.click(records.getByRole('button', { name: '档案的修改记录 · 1 次' }))
    const [revision] = records.getAllByRole('listitem')
    expect([...revision!.querySelectorAll('p')].map((line) => line.textContent)).toEqual([
      '2026年12月2日 10:48 你修改之前',
      '佐藤 诚',
      '又名 佐藤教授、佐藤老师',
      '关系导师',
      '机构东都大学 人机交互实验室',
      '职务教授',
    ])

    await view.user.click(records.getByRole('button', { name: '来源证据 · 2 条' }))
    expect(records.getByText(/每条记忆另有自己的证据/)).toBeInTheDocument()
    const [first] = await records.findAllByRole('button', { name: /^查看: / })
    await view.user.click(first!)
    expect(await screen.findByRole('main', { name: /屏幕记录|活动/ })).toBeInTheDocument()
    expect(screen.queryByRole('region', { name: '佐藤 诚' })).toBeNull()
    // 回来时这个人还开着。
    await view.user.click(screen.getByRole('radio', { name: '记忆' }))
    expect(screen.getByRole('region', { name: '佐藤 诚' })).toBeInTheDocument()
  })

  test('has only the parts there is something to say in', async () => {
    const { openPerson } = await openSocial({}, () => call(PeopleService.method.createPerson, { displayName: '周 然', privacyLevel: PrivacyLevel.L1 }))
    const person = await openPerson(/周 然.*还没有关联的记忆/, '周 然')
    expect(await person.findByText(/^还没有关联的记忆。打开任意一条记忆/)).toBeInTheDocument()
    expect(person.getByText('受你的保护（你建的）')).toBeInTheDocument()
    expect(titles(person, 2)).toEqual([])
    expect(person.queryByText(/又名/)).toBeNull()
  })

  test('keeps retired memories apart, folded away', async () => {
    const view = await openSocial()
    const person = await sato(view)
    const talk = view.page.getByRole('button', { name: /扩展为两个实验/ }).dataset.memoryId!
    await call(MemoryService.method.retireMemory, { id: talk })
    await settled(() => expect(person.queryByRole('heading', { name: '重要交流' })).toBeNull())
    await view.user.click(person.getByRole('button', { name: '历史 · 已撤下 1 条' }))
    expect(person.getByRole('button', { name: /扩展为两个实验.*社交 · 重要交流/ })).toBeInTheDocument()
  })

  test('shortens a long section', async () => {
    const view = await openSocial({}, async ({ store }) => {
      const [person] = store.people.values()
      for (let index = 1; index <= 45; index += 1) {
        const { id: memoryId } = await call(MemoryService.method.createMemory, { category: 'social', section: '重要交流', text: `第 ${index} 次交流`, privacyLevel: PrivacyLevel.L1 })
        await call(PeopleService.method.linkPersonMemory, { personId: person!.id, memoryId })
      }
    })
    const person = await sato(view)
    expect(memoriesUnder(person, '重要交流')).toHaveLength(30)
    await view.user.click(person.getByRole('button', { name: '显示全部 46 条' }))
    expect(memoriesUnder(person, '重要交流')).toHaveLength(46)
  })
})

describe('getting around', () => {
  test('the focus goes into the page and back to the card; escape goes back one step at a time', async () => {
    const view = await openSocial()
    const { user, page } = view
    const person = await sato(view)
    const region = screen.getByRole('region', { name: '佐藤 诚' })
    expect(region).toHaveFocus()

    await view.openMemory(/^佐藤教授是导师/)
    await user.keyboard('{Escape}')
    expect(screen.queryByRole('complementary', { name: '详情' })).toBeNull()
    expect(region).toBeInTheDocument()
    expect(person.getByRole('button', { name: /^佐藤教授是导师/ })).toHaveFocus()
    await user.keyboard('{Escape}')
    expect(region).not.toBeInTheDocument()
    // 焦点停在一条已经没有了的记忆上之后，回到打开这一页的那张名片。
    await waitFor(() => expect(page.getByRole('button', { name: /^佐藤 诚/ })).toHaveFocus())
  })

  test('another category closes the person, another page does not', async () => {
    const view = await openSocial()
    await sato(view)
    await view.user.click(screen.getByRole('radio', { name: '屏幕记录' }))
    expect(screen.queryByRole('region', { name: '佐藤 诚' })).toBeNull()
    await view.user.click(screen.getByRole('radio', { name: '记忆' }))
    expect(screen.getByRole('region', { name: '佐藤 诚' })).toBeInTheDocument()

    await view.user.click(screen.getByRole('radio', { name: '工作' }))
    await view.user.click(screen.getByRole('radio', { name: '社交' }))
    expect(await view.page.findByText('7 位')).toBeInTheDocument()
    expect(screen.queryByRole('region', { name: '佐藤 诚' })).toBeNull()
  })

  test('a person who is merged into another one while being looked at leads to that one, and stays there when the merge is undone', async () => {
    const view = await openSocial()
    await view.openPerson(/Mia Chen/, 'Mia Chen')
    const { merge } = await call(PeopleService.method.mergePeople, { keepingId: personNamed(view.world, '米娅').id, mergingId: personNamed(view.world, 'Mia Chen').id })
    await settled(() => expect(within(screen.getByRole('region', { name: '米娅' })).getByText('又名 Mia Chen')).toBeInTheDocument())
    await call(PeopleService.method.undoPersonMerge, { mergeId: merge!.id })
    await settled(() => expect(screen.queryByText('又名 Mia Chen')).toBeNull())
    expect(screen.getByRole('region', { name: '米娅' })).toBeInTheDocument()
  })

  test('a person deleted elsewhere is explained, with the way back', async () => {
    const view = await openSocial()
    await view.openPerson(/林 悠/, '林 悠')
    await call(PeopleService.method.deletePerson, { id: personNamed(view.world, '林 悠').id })
    expect(await view.page.findByText('这一条已经不存在，可能刚被删除。')).toBeInTheDocument()
    const [, back] = view.page.getAllByRole('button', { name: '回到人物列表' })
    await view.user.click(back!)
    expect(await view.page.findByText('6 位')).toBeInTheDocument()
  })

  test('a profile that cannot be read is not said to be gone', async () => {
    const view = await openSocial()
    await view.page.findByText('7 位')
    view.world.fail(PeopleService.method.getPerson, BROKEN)
    const person = await view.openPerson(/林 悠/, '人物')
    expect(await person.findByRole('alert')).toHaveTextContent('无法读取这份档案')
    view.world.recover(PeopleService.method.getPerson)
    await view.user.click(person.getByRole('button', { name: '重试' }))
    expect(await personPage('林 悠')).toBeDefined()
  })

  test('memories that cannot be read are not said to be missing', async () => {
    const view = await openSocial()
    await view.page.findByText('7 位')
    view.world.fail(PeopleService.method.listPersonMemories, BROKEN)
    const person = await view.openPerson(/林 悠/, '林 悠')
    const failure = await person.findByRole('alert')
    expect(person.queryByText(/^还没有关联的记忆/)).toBeNull()
    view.world.recover(PeopleService.method.listPersonMemories)
    await view.user.click(within(failure).getByRole('button', { name: '重试' }))
    expect(await person.findByRole('heading', { name: '与你的关系' })).toBeInTheDocument()
  })
})

describe('changing a profile', () => {
  test('sets the privacy level at once, up to L4, and says when it could not', async () => {
    const view = await openSocial()
    const { user, world } = view
    const person = await view.openPerson(/米娅.*合作者/, '米娅')
    const choose = async (level: string) => {
      await user.click(person.getByRole('button', { name: /^隐私等级: / }))
      await user.click(await screen.findByRole('menuitemradio', { name: level }))
    }
    world.fail(PeopleService.method.setPersonPrivacy, BROKEN)
    await choose('L2 高')
    expect(await person.findByRole('alert')).toHaveTextContent('出错了，请重试。')
    expect(person.getByRole('button', { name: '隐私等级: L1 中' })).toBeInTheDocument()
    world.recover(PeopleService.method.setPersonPrivacy)
    await choose('L4 受保护')
    expect(await person.findByRole('button', { name: '隐私等级: L4 受保护' })).toBeInTheDocument()
    expect(person.queryByRole('alert')).toBeNull()
    expect(personNamed(world, '米娅').privacy).toMatchObject({ level: PrivacyLevel.L4, basis: 'user' })
  })

  test('unlinks a memory after a confirmation; the memory stays, now without a person', async () => {
    const view = await openSocial()
    const { user, page, world } = view
    const person = await sato(view)
    await view.openMemory(/^佐藤教授是导师/)
    const row = person.getByRole('button', { name: /^佐藤教授是导师/ })
    const { memoryId } = row.dataset
    const ask = async () => {
      fireEvent.contextMenu(row)
      await user.click(await screen.findByRole('menuitem', { name: '解除关联…' }))
      return within(await screen.findByRole('alertdialog', { name: '解除这条记忆与「佐藤 诚」的关联？' }))
    }
    const first = await ask()
    expect(first.getByText(/^记忆本身会保留.*Amai 之后不会自己再把它关联回去/)).toBeInTheDocument()
    await user.click(first.getByRole('button', { name: '取消' }))
    expectNoDialog()
    expect(linkedMemories(world.store, personNamed(world, '佐藤 诚').id)).toHaveLength(5)

    await user.click((await ask()).getByRole('button', { name: '解除关联' }))
    await settled(() => expect(row).not.toBeInTheDocument())
    // 它不在这一页上了，说着它的详情也收起。
    expect(screen.queryByRole('complementary', { name: '详情' })).toBeNull()
    await user.click(page.getByRole('button', { name: '回到人物列表' }))
    expect(shownMemories()).toContain(memoryId)
    expect(world.store.memories.get(memoryId!)!.status).toBe(MemoryStatus.ACTIVE)
  })

  test('deletes the profile, not the memories, and goes back to the list', async () => {
    const view = await openSocial()
    const { user, page, world } = view
    const person = await sato(view)
    const linked = shownMemories()
    await user.click(person.getByRole('button', { name: '更多操作' }))
    await user.click(await screen.findByRole('menuitem', { name: '删除…' }))
    const dialog = within(await screen.findByRole('alertdialog', { name: '删除「佐藤 诚」的档案？' }))
    expect(dialog.getByText(/关联的 5 条记忆会保留.*Amai 之后不会自己再用这个名称建立档案/)).toBeInTheDocument()

    world.fail(PeopleService.method.deletePerson, BROKEN)
    await user.click(dialog.getByRole('button', { name: '删除' }))
    expect(await dialog.findByRole('alert')).toHaveTextContent('出错了，请重试。')
    world.recover(PeopleService.method.deletePerson)
    await user.click(dialog.getByRole('button', { name: '删除' }))
    expect(await page.findByText('6 位')).toBeInTheDocument()
    expectNoDialog()
    expect(page.queryByRole('button', { name: /^佐藤 诚/ })).toBeNull()
    expect(linked.map((id) => world.store.memories.get(id)?.status)).toEqual(linked.map(() => MemoryStatus.ACTIVE))
    // 只与这个人有关的社交记忆回到"尚未关联人物"。
    await settled(() => expect(cardOf(page.getByRole('heading', { name: '尚未关联人物' })).getByText('6 条记忆')).toBeInTheDocument())
  })
})
