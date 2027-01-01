import { screen, waitFor, within } from '@testing-library/react'
import { describe, expect, test } from 'vitest'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { MemoryService } from '@/gen/amai/v1/memory_pb'
import { PeopleService, PersonMergeStatus } from '@/gen/amai/v1/people_pb'
import { MemoryStatus } from '@/gen/amai/v1/records_pb'
import { call } from '@/lib/rpc'
import { createMemory } from '@/mock/domain/memories'
import { linkedMemories } from '@/mock/domain/people'
import { inherited } from '@/mock/seed'
import type { MockWorld } from '@/mock/world'
import { NOW } from '@/test/setup'
import { BROKEN, cardOf, openSocial, personNamed, settled, shownMemories, type SocialPage } from './test-people'

const socialMemories = ({ store }: MockWorld) => [...store.memories.values()].filter((row) => row.category === 'social' && row.status === MemoryStatus.ACTIVE).map(({ id }) => id)
const writeSocial = (text: string) => call(MemoryService.method.createMemory, { category: 'social', section: '关系', text, privacyLevel: PrivacyLevel.L1 })
const cardNames = ({ page }: Pick<SocialPage, 'page'>) => page.queryAllByRole('listitem').map((item) => item.querySelector('.text-headline')!.textContent.trim())

describe('the people', () => {
  test('are ordered by their latest activity; two with the same name are two cards', async () => {
    const { page } = await openSocial()
    await page.findByText('7 位')
    const cards = page.getAllByRole('listitem')
    expect(cards.map((card) => card.textContent)).toEqual([
      expect.stringMatching(/林 悠 小林.*大学时的朋友.*2 条记忆 · 最近 今天/),
      expect.stringMatching(/高桥 健二 健二.*同实验室的博士生 · 东都大学 人机交互实验室.*3 条记忆 · 最近 今天/),
      expect.stringMatching(/Mia Chen.*1 条记忆 · 最近 今天/),
      expect.stringMatching(/米娅.*Lumen 的合作者.*4 条记忆 · 最近 昨天/),
      expect.stringMatching(/佐藤 诚 佐藤教授、佐藤老师、Sato Makoto.*导师 · 东都大学 人机交互实验室.*5 条记忆 · 最近 昨天/),
      expect.stringMatching(/田中 大辅.*一起做标注的本科生 · 东都大学 人机交互实验室.*1 条记忆 · 最近 昨天/),
      expect.stringMatching(/田中 大辅.*房东.*1 条记忆 · 最近 11月24日/),
    ])
    // 用户建的、改过的：受保护。
    expect(cards.map((card) => within(card).queryByRole('img', { name: '受你的保护' }) !== null)).toEqual([true, false, false, false, true, false, false])
  })

  test('move up when something new is linked to them', async () => {
    const { page, world } = await openSocial()
    await page.findByText('7 位')
    const landlord = [...world.store.people.values()].find(({ attributes }) => attributes['relationship'] === '房东')!
    const { id: memoryId } = await writeSocial('田中说下周换热水器')
    await call(PeopleService.method.linkPersonMemory, { personId: landlord.id, memoryId })
    await settled(() => expect(page.getAllByRole('listitem')[0]).toHaveTextContent(/田中 大辅.*房东.*2 条记忆 · 最近 今天/))
  })

  test('are shortened when there are many, and stay expanded while one of them is open', async () => {
    const { page, user, openPerson } = await openSocial({ scale: 'large' })
    const more = await page.findByRole('button', { name: '显示全部 47 位' })
    expect(page.getAllByRole('listitem')).toHaveLength(18)
    await user.click(more)
    expect(page.getAllByRole('listitem')).toHaveLength(47)
    await openPerson(/占位人物 9 /, '占位人物 9')
    await user.click(page.getByRole('button', { name: '回到人物列表' }))
    expect(page.getAllByRole('listitem')).toHaveLength(47)
    await user.click(page.getByRole('button', { name: '收起' }))
    expect(page.getAllByRole('listitem')).toHaveLength(18)
  })
})

describe('memories without a person', () => {
  test('are all listed, by section, below the people; the linked ones are not repeated', async () => {
    const { page, world } = await openSocial()
    const card = cardOf(await page.findByRole('heading', { name: '尚未关联人物' }))
    expect(card.getByText('4 条记忆')).toBeInTheDocument()
    expect(card.getAllByRole('heading', { level: 3 }).map((heading) => heading.textContent)).toEqual(['关系', '重要交流', '约定'])
    const linked = new Set([...world.store.people.keys()].flatMap((id) => linkedMemories(world.store, id).map((memory) => memory.id)))
    const expected = socialMemories(world).filter((id) => !linked.has(id))
    expect(expected).toHaveLength(4)
    expect(new Set(shownMemories())).toEqual(new Set(expected))
    expect(page.queryByText('佐藤教授是导师，邮件回复通常在当天')).toBeNull()
  })

  test('are all read, however many pages they take', async () => {
    const { page } = await openSocial({}, ({ store }) => {
      for (let index = 0; index < 1700; index += 1) {
        createMemory(store, { category: 'social', section: '关系', text: `占位的第 ${index} 条`, privacy: inherited(1) }, 'user', NOW.getTime())
      }
    })
    const card = cardOf(await page.findByRole('heading', { name: '尚未关联人物' }))
    expect(card.getByText('1,704 条记忆')).toBeInTheDocument()
  })

  test('are shortened when there are many people, with the full number in sight', async () => {
    const { page, user } = await openSocial({ scale: 'large' })
    const card = cardOf(await page.findByRole('heading', { name: '尚未关联人物' }))
    expect(shownMemories()).toHaveLength(5)
    await user.click(card.getByRole('button', { name: '显示全部 64 条' }))
    expect(shownMemories()).toHaveLength(64)
  })

  test('are the content of the page as long as there is no profile', async () => {
    const { page } = await openSocial({ scale: 'empty' }, () => writeSocial('小周是合租的室友'))
    expect(await page.findByText(/^还没有人物档案。/)).toBeInTheDocument()
    expect(cardOf(page.getByRole('heading', { name: '尚未关联人物' })).getByText('小周是合租的室友')).toBeInTheDocument()
    expect(page.queryByRole('heading', { name: '待整理' })).toBeNull()
  })

  test('are not guessed at when the links cannot be read', async () => {
    const { page, user, world } = await openSocial({}, (hub) => hub.fail(PeopleService.method.listPersonLinks, BROKEN))
    const failure = await page.findByRole('alert')
    expect(failure).toHaveTextContent('出错了，请重试。')
    // 人物与合并建议不受影响；不能把全部社交记忆都说成没有关联。
    expect(page.getAllByRole('listitem')).toHaveLength(7)
    expect(page.queryByRole('heading', { name: '尚未关联人物' })).toBeNull()
    world.recover(PeopleService.method.listPersonLinks)
    await user.click(within(failure).getByRole('button', { name: '重试' }))
    expect(await page.findByRole('heading', { name: '尚未关联人物' })).toBeInTheDocument()
    expect(page.queryByRole('alert')).toBeNull()
  })
})

describe('a suggestion to merge', () => {
  const title = '「米娅」和「Mia Chen」可能是同一个人'
  const suggestion = async ({ page }: SocialPage) => cardOf(await page.findByRole('heading', { name: title }))

  test('says why, asks first, and keeps the name the user chooses', async () => {
    const view = await openSocial()
    const { page, user, openPerson } = view
    const card = await suggestion(view)
    expect(card.getByText('米娅（Lumen 的合作者） / Mia Chen')).toBeInTheDocument()
    expect(card.getByText(/邮件的署名是 Mia Chen，Slack 里的显示名是米娅/)).toBeInTheDocument()

    await user.click(card.getByRole('button', { name: '合并…' }))
    const dialog = within(await screen.findByRole('alertdialog', { name: '把「米娅」和「Mia Chen」合并为一个人？' }))
    expect(dialog.getByText(/合并可以撤销/)).toBeInTheDocument()
    expect(dialog.getByRole('radio', { name: '米娅（Lumen 的合作者）' })).toBeChecked()
    await user.click(dialog.getByRole('radio', { name: 'Mia Chen' }))
    await user.click(dialog.getByRole('button', { name: '合并' }))

    await settled(() => expect(page.queryByRole('heading', { name: title })).toBeNull())
    expect(page.queryByRole('button', { name: /^米娅/ })).toBeNull()
    const person = await openPerson(/Mia Chen 米娅.*5 条记忆/, 'Mia Chen')
    expect(person.getByText('又名 米娅')).toBeInTheDocument()
    // 保留的那份没有的信息从另一份补上。
    expect(cardOf(person.getByRole('heading', { name: '基本信息' })).getByText('Lumen 的合作者')).toBeInTheDocument()
  })

  test('that is cancelled changes nothing', async () => {
    const view = await openSocial()
    await view.user.click((await suggestion(view)).getByRole('button', { name: '合并…' }))
    await view.user.click(await screen.findByRole('button', { name: '取消' }))
    expect(await suggestion(view)).toBeDefined()
    expect([...view.world.store.merges.values()].filter(({ status }) => status === PersonMergeStatus.MERGED)).toHaveLength(1)
  })

  test('that is refused stays open with the reason', async () => {
    const view = await openSocial()
    await view.user.click((await suggestion(view)).getByRole('button', { name: '合并…' }))
    const dialog = within(await screen.findByRole('alertdialog'))
    view.world.fail(PeopleService.method.mergePeople, BROKEN)
    await view.user.click(dialog.getByRole('button', { name: '合并' }))
    expect(await dialog.findByRole('alert')).toHaveTextContent('出错了，请重试。')
    expect(dialog.getByRole('button', { name: '合并' })).toBeEnabled()
  })

  test('can be turned down for good; both profiles stay', async () => {
    const view = await openSocial()
    const { page, user, world } = view
    const card = await suggestion(view)
    world.fail(PeopleService.method.rejectPersonMerge, BROKEN)
    await user.click(card.getByRole('button', { name: '不是同一个人' }))
    expect(await card.findByRole('alert')).toHaveTextContent('出错了，请重试。')
    world.recover(PeopleService.method.rejectPersonMerge)
    await user.click(card.getByRole('button', { name: '不是同一个人' }))
    // 卡片要过一会儿才消失：在那之前不能再按。
    await waitFor(() => expect(card.getByRole('button', { name: '合并…' })).toBeDisabled())
    await settled(() => expect(page.queryByRole('heading', { name: title })).toBeNull())
    expect(cardNames(view)).toEqual(expect.arrayContaining(['米娅', 'Mia Chen']))
    expect([...world.store.merges.values()].map(({ status }) => status)).toContain(PersonMergeStatus.REJECTED)
  })

  test('is not shown once one of the two is gone or belongs to someone else', async () => {
    const view = await openSocial({}, (world) =>
      call(PeopleService.method.mergePeople, { keepingId: personNamed(world, '佐藤 诚').id, mergingId: personNamed(world, 'Mia Chen').id }),
    )
    await view.page.findByText('6 位')
    await view.page.findByRole('heading', { name: '尚未关联人物' })
    expect(view.page.queryByRole('heading', { name: title })).toBeNull()
  })
})

describe('searching', () => {
  test('finds people before memories, by name, alias and information, in whichever category it starts', async () => {
    const { page, search, user } = await openSocial()
    await search('田中')
    expect(await page.findByRole('heading', { name: '找到 2 位人物' })).toBeInTheDocument()
    expect(page.getAllByRole('listitem').map((item) => item.textContent)).toEqual([expect.stringMatching(/本科生.*1 条记忆/), expect.stringMatching(/房东.*1 条记忆/)])
    const [people, memories] = [page.getByRole('heading', { name: '找到 2 位人物' }), document.querySelector('[data-memory-id]')!]
    expect(people.compareDocumentPosition(memories) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()

    await user.click(screen.getByRole('radio', { name: '工作' }))
    await search('佐藤老师')
    expect(await page.findByRole('heading', { name: '找到 1 位人物' })).toBeInTheDocument()
    await search('3 号馆')
    await waitFor(() => expect(cardNames({ page })).toEqual(['佐藤 诚']))
  })

  test('gives way to the person that was opened from the results, and is there again afterwards', async () => {
    const { page, search, user, openPerson } = await openSocial()
    await search('健二')
    await openPerson(/高桥 健二/, '高桥 健二')
    await user.click(page.getByRole('button', { name: '回到人物列表' }))
    expect(page.getByRole('heading', { name: '找到 1 位人物' })).toBeInTheDocument()
  })

  test('from the page of a person shows the results', async () => {
    const { page, search, openPerson } = await openSocial()
    await openPerson(/林 悠/, '林 悠')
    await search('田中')
    expect(await page.findByRole('heading', { name: '找到 2 位人物' })).toBeInTheDocument()
    expect(screen.queryByRole('region', { name: '林 悠' })).toBeNull()
  })

  test('opens the person even when it started in another category, without its keywords', async () => {
    const { page, search, user, openPerson } = await openSocial()
    await user.click(screen.getByRole('radio', { name: '工作' }))
    await search('米娅')
    await openPerson(/米娅/, '米娅')
    expect(screen.getByRole('radio', { name: '社交' })).toBeChecked()
    expect(screen.getByRole('searchbox')).toHaveValue('')
    await user.click(page.getByRole('button', { name: '回到人物列表' }))
    expect(await page.findByText('7 位')).toBeInTheDocument()
  })
})
