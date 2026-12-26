import { act, screen, waitFor, within } from '@testing-library/react'
import { describe, expect, test } from 'vitest'
import { Window } from '@/gen/amai/node/v1/node_pb'
import { MemoryService } from '@/gen/amai/v1/memory_pb'
import { PeopleService } from '@/gen/amai/v1/people_pb'
import { ChangeKind } from '@/gen/amai/v1/status_pb'
import { createMemory } from '@/mock/domain/memories'
import { inherited } from '@/mock/seed'
import type { MockWorld } from '@/mock/world'
import { NOW } from '@/test/setup'
import { BROKEN, card, headings, inspector, inspectorIsOpen, openMemories, settled, shownRows, shownTexts, stored } from './test-page'

const selectedTab = () => screen.getAllByRole('radio', { checked: true }).map(({ textContent }) => textContent)

describe('browsing', () => {
  test('opens on what is generally known: the notes, the current status, then the rest in cards', async () => {
    const { page, user } = await openMemories()
    await page.findByText(/^这几周主要精力在 Lumen/)
    expect(headings().slice(0, 2)).toEqual(['我的笔记', '当前状态'])
    expect(headings().toSorted()).toEqual(['我的笔记', '当前状态', '基本信息', '教育背景', '个人偏好', '工作概况', '健康概况', '财务概况', '目标概况', '重要关系', '其他'].toSorted())
    expect(card('我的笔记').getByText('Lumen').tagName).toBe('STRONG')
    // 相对稳定的信息不标日期。
    expect(shownTexts().join()).not.toMatch(/\d+月\d+日/)

    await user.click(card('健康概况').getByRole('button', { name: '健康' }))
    expect(selectedTab()).toContain('健康')
    await page.findByRole('heading', { name: '医学诊断' })
  })

  test('work goes by project, the one that changed last first, each with its latest few', async () => {
    const { page, user } = await openMemories('工作')
    await page.findByRole('heading', { name: 'Lumen' })
    expect(headings()).toEqual(['我的笔记', '实验室官网', 'Lumen', 'Orbit'])
    expect(card('实验室官网').getByText('4 条记忆 · 最近更新于 12月4日')).toBeInTheDocument()
    expect(shownRows(card('实验室官网'))).toHaveLength(4)

    expect(shownRows(card('Lumen'))).toHaveLength(3)
    await user.click(card('Lumen').getByRole('button', { name: '显示全部 6 条' }))
    expect(shownRows(card('Lumen'))).toHaveLength(6)
    expect(shownRows(card('Orbit'))).toHaveLength(3)
    await user.click(card('Lumen').getByRole('button', { name: '收起' }))
    expect(shownRows(card('Lumen'))).toHaveLength(3)
  })

  test('goals keep what was completed below, and what was retired folded away', async () => {
    const { page, user } = await openMemories('目标')
    await page.findByRole('heading', { name: '长期目标' })
    expect(headings()).toEqual(['长期目标', '计划', '决策', '已完成'])
    expect(page.queryByText('每天早上跑步 5 公里')).toBeNull()
    await user.click(page.getByRole('button', { name: '历史 · 已撤下 1 条' }))
    expect(page.getByText('每天早上跑步 5 公里')).toBeVisible()
  })

  test('lists mark the levels that are closed to everyone else, and what the user protects', async () => {
    const { page } = await openMemories('健康')
    const diagnosis = await page.findByRole('button', { name: /^10 月体检结论/ })
    expect(diagnosis).toHaveTextContent('L4 受保护 · 11月20日')
    expect(within(diagnosis).getByRole('img', { name: '受你的保护' })).toBeInTheDocument()
    expect(shownTexts().join()).not.toMatch(/L[012]/)
  })

  test('finance starts with what there is now, and adds nothing up', async () => {
    const { page } = await openMemories('财务')
    await page.findByRole('heading', { name: '收入' })
    const [first, second] = shownRows()
    expect(first).toHaveTextContent(/^资产.*412,000/)
    expect(second).toHaveTextContent(/^投资.*1,204,300/)
    expect(headings()).toEqual(['收入', '支出', '投资', '财务决策'])
    expect(page.queryByText(/1,616,300/)).toBeNull()
  })

  test('another category starts folded and without the detail; coming back does too', async () => {
    const { page, user, show, openMemory } = await openMemories('工作')
    await user.click((await page.findAllByRole('button', { name: '显示全部 6 条' }))[0]!)
    await openMemory(/^同步协议已与米娅对齐/)
    await show('目标')
    expect(inspectorIsOpen()).toBe(false)
    await show('工作')
    await page.findByRole('heading', { name: 'Lumen' })
    expect(inspectorIsOpen()).toBe(false)
    expect(shownRows(card('Lumen'))).toHaveLength(3)
  })

  test('the category that is already shown stays as it is', async () => {
    const { show, openMemory } = await openMemories('工作')
    await openMemory(/^同步协议已与米娅对齐/)
    await show('工作')
    expect(inspectorIsOpen()).toBe(true)
  })

  test('a memory in the folded part of a project unfolds it when it is opened', async () => {
    const { page, world, user } = await openMemories('工作')
    await page.findByRole('heading', { name: 'Lumen' })
    expect(page.queryByRole('button', { name: /放弃 CloudKit/ })).toBeNull()
    await user.click(page.getByRole('button', { name: /^成员信息改为|^决策成员信息改为/ }))
    // 用方向键走不到收起的部分；从别处选中它（新建时发现已有相同的一条）才会。
    await user.click(screen.getByRole('button', { name: '新建记忆' }))
    await user.type(screen.getByRole('textbox', { name: '文字' }), stored(world, '〔决策〕放弃 CloudKit').text)
    await user.click(screen.getByRole('button', { name: '保存' }))
    expect(await page.findByRole('button', { name: /放弃 CloudKit/, pressed: true })).toBeVisible()
    expect(card('Lumen').queryByRole('button', { name: '收起' })).toBeNull()
  })

  test('long categories are read page by page', async () => {
    const { page, user } = await openMemories('健康', {}, ({ store }) => {
      for (let index = 1; index <= 230; index += 1) {
        createMemory(store, { category: 'health', section: '运动与饮食', text: `第 ${index} 次跑步`, privacy: inherited(1) }, 'user', NOW.getTime() - index)
      }
    })
    const more = await page.findByRole('button', { name: '加载更多' })
    const before = Number(/\d+/.exec(card('运动与饮食').getByRole('button', { name: /^显示全部/ }).textContent)![0])
    await user.click(more)
    await waitFor(() => expect(more).not.toBeInTheDocument())
    expect(Number(/\d+/.exec(card('运动与饮食').getByRole('button', { name: /^显示全部/ }).textContent)![0])).toBeGreaterThan(before)
  })

  test('empty categories say what will appear there and offer to write something', async () => {
    const { page, user, show } = await openMemories('综合', { scale: 'empty' })
    expect(await page.findByText('「综合」里还没有记忆')).toBeVisible()
    await show('健康')
    expect(await page.findByText('「健康」里还没有记忆')).toBeVisible()
    await user.click(page.getByRole('button', { name: '新建记忆' }))
    expect(within(screen.getByRole('dialog', { name: '新建记忆' })).getByRole('combobox', { name: '分类' })).toHaveTextContent('健康')
    await user.keyboard('{Escape}')
    await show('社交')
    expect(await page.findByText('还没有人物，也没有社交记忆')).toBeVisible()
    await user.click(page.getByRole('button', { name: '新建人物' }))
    expect(screen.getByRole('dialog', { name: '新建人物' })).toBeVisible()
  })
})

describe('searching', () => {
  test('looks in every category, the current one first, and says where each hit is', async () => {
    const { page, search } = await openMemories('工作')
    await search('Lumen')
    expect(await page.findByRole('heading', { name: '找到 15 条记忆' })).toBeVisible()
    expect(headings()).toEqual(['找到 2 位人物', '找到 15 条记忆', '工作', '综合', '社交', '目标', '财务'])
    expect(card('综合').getByRole('button', { name: /^毕业后打算直接工作/ })).toHaveTextContent('目标概况')
    expect(selectedTab()).toContain('工作')
  })

  test('shows the people it finds above the memories', async () => {
    const { page, search } = await openMemories()
    await search('佐藤')
    await page.findByText('找到 4 条记忆')
    expect(headings().slice(0, 2)).toEqual(['找到 1 位人物', '找到 4 条记忆'])
    expect(page.getByRole('button', { name: /^佐藤 诚/ })).toBeVisible()
  })

  test('says so when nothing matches, and goes back to the category when cleared', async () => {
    const { page, search, user } = await openMemories('目标')
    await search('没有人写过这句话')
    expect(await page.findByText('没有找到符合条件的人物或记忆')).toBeVisible()
    await user.click(screen.getByRole('button', { name: '清除关键词' }))
    await page.findByRole('heading', { name: '长期目标' })
  })

  test('gets a person out of the way, also when the same words are submitted again', async () => {
    const { page, search, user } = await openMemories('社交')
    const results = () => page.findByText('找到 1 位人物')
    await search('佐藤')
    await results()
    await user.click(page.getByRole('button', { name: /^佐藤 诚/ }))
    await page.findByRole('region', { name: '佐藤 诚' })
    await user.type(screen.getByRole('searchbox'), '{Enter}')
    await results()
    expect(page.queryByRole('region', { name: '佐藤 诚' })).toBeNull()

    // 返回与提交是两条路：从人物页返回时，结果还在。
    await user.click(page.getByRole('button', { name: /^佐藤 诚/ }))
    await user.click(await page.findByRole('button', { name: '回到人物列表' }))
    await results()
  })
})

describe('the keyboard', () => {
  test('the arrow keys walk through the memories in the order of the page, over all its cards', async () => {
    const { page, user } = await openMemories('目标')
    await page.findByRole('heading', { name: '长期目标' })
    const texts = shownTexts()
    const pressed = () => page.queryAllByRole('button', { pressed: true }).map(({ textContent }) => textContent)
    for (const text of texts) {
      await user.keyboard('{ArrowDown}')
      expect(pressed()).toEqual([text])
    }
    // 到头了不绕回去。
    await user.keyboard('{ArrowDown}')
    expect(pressed()).toEqual([texts.at(-1)])
    await user.keyboard('{ArrowUp}')
    expect(pressed()).toEqual([texts.at(-2)])
    expect(inspector().getByText(stripped(texts.at(-2)!))).toBeVisible()
  })

  test('the focus goes along, and returns to the memory when the detail closes', async () => {
    const { page, user } = await openMemories('目标')
    const first = await page.findByRole('button', { name: /^把 Lumen 做成/ })
    first.focus()
    await user.keyboard('{ArrowDown}{ArrowDown}')
    const second = page.getByRole('button', { pressed: true })
    expect(second).not.toBe(first)
    expect(second).toHaveFocus()
    await user.tab()
    await user.click(inspector().getByRole('button', { name: '关闭详情' }))
    expect(inspectorIsOpen()).toBe(false)
    await waitFor(() => expect(second).toHaveFocus())
  })

  test('escape steps back once at a time: the detail, then the person', async () => {
    const { page, user } = await openMemories('社交')
    await user.click(await page.findByRole('button', { name: /^林 悠/ }))
    await page.findByRole('region', { name: '林 悠' })
    await user.click(await page.findByRole('button', { name: /^小林是大学时的朋友/ }))
    await user.keyboard('{Escape}')
    expect(inspectorIsOpen()).toBe(false)
    expect(page.getByRole('region', { name: '林 悠' })).toBeVisible()
    await user.keyboard('{Escape}')
    expect(page.queryByRole('region', { name: '林 悠' })).toBeNull()
    expect(await page.findByRole('heading', { name: /^人物/ })).toBeVisible()
  })

  test('escape in the search field clears it and leaves the detail open', async () => {
    const { page, user, openMemory } = await openMemories('目标')
    await openMemory(/^把 Lumen 做成/)
    await user.type(screen.getByRole('searchbox'), '论文')
    await user.keyboard('{Escape}')
    expect(screen.getByRole('searchbox')).toHaveValue('')
    expect(inspectorIsOpen()).toBe(true)
    await user.keyboard('{Escape}')
    expect(inspectorIsOpen()).toBe(false)
    expect(page.getByRole('heading', { name: '长期目标' })).toBeVisible()
  })

  test('on a person the arrow keys only reach that person’s memories', async () => {
    const { page, user } = await openMemories('社交')
    await user.click(await page.findByRole('button', { name: /^林 悠/ }))
    await page.findByRole('button', { name: /^小林是大学时的朋友/ })
    const texts = shownTexts()
    await user.keyboard('{ArrowDown}{ArrowDown}{ArrowDown}{ArrowDown}')
    expect(page.getByRole('button', { pressed: true })).toHaveTextContent(texts.at(-1)!)
  })
})

/** 行里除了正文还有右侧的日期。 */
const stripped = (row: string) => row.replace(/\d+月\d+日$/, '')

describe('arriving from elsewhere', () => {
  const navigate = (world: MockWorld, category: string) => act(async () => world.navigate(Window.MAIN, { case: 'memoryCategory', value: { category } }))

  test('a source in an answer of the assistant opens its category and ends the search', async () => {
    const { page, world, search } = await openMemories()
    await search('佐藤')
    await page.findByText('找到 4 条记忆')
    await navigate(world, 'finance')
    await page.findByRole('heading', { name: '财务决策' })
    expect(selectedTab()).toContain('财务')
    expect(screen.getByRole('searchbox')).toHaveValue('')
  })

  test('an unknown category falls back to the general one', async () => {
    const { page, world } = await openMemories('健康')
    await page.findByRole('heading', { name: '医学诊断' })
    await navigate(world, 'daily')
    await page.findByRole('heading', { name: '当前状态' })
    expect(selectedTab()).toContain('综合')
  })

  test('a category closes the person that covers it', async () => {
    const { page, world, user } = await openMemories('社交')
    await user.click(await page.findByRole('button', { name: /^林 悠/ }))
    await page.findByRole('region', { name: '林 悠' })
    await navigate(world, 'social')
    await waitFor(() => expect(page.queryByRole('region', { name: '林 悠' })).toBeNull())
  })
})

describe('when the hub is away, or changes', () => {
  test('an unreachable hub is not an empty memory, and the page recovers by itself', async () => {
    const { page, world } = await openMemories('综合', { offline: '1' })
    expect(await page.findByText('无法读取记忆', {}, { timeout: 3000 })).toBeVisible()
    expect(page.getByText('暂时连不上 Amai Hub，连上之后会自动恢复。')).toBeVisible()
    expect(page.queryByText(/还没有记忆/)).toBeNull()
    act(() => world.setReachable(true))
    await waitFor(() => expect(page.getByRole('heading', { name: '当前状态' })).toBeVisible(), { timeout: 3000 })
  })

  test('a part that cannot be read fails the whole page: leaving it out would look like there is none', async () => {
    const { page, user, show, world } = await openMemories()
    await page.findByRole('heading', { name: '当前状态' })
    world.fail(PeopleService.method.listPeopleOverview, BROKEN)
    await show('社交')
    expect(await page.findByText('无法读取记忆')).toBeVisible()
    world.recover(PeopleService.method.listPeopleOverview)
    await user.click(page.getByRole('button', { name: '重试' }))
    await page.findByRole('button', { name: /^林 悠/ })
  })

  test('what was read stays when reading it again fails', async () => {
    const { page, user, world } = await openMemories('目标')
    await page.findByRole('heading', { name: '长期目标' })
    world.fail(MemoryService.method.searchMemories, BROKEN)
    const goal = stored(world, '在毕业前以第一作者')
    act(() => world.store.changed([ChangeKind.MEMORY, goal.id]))
    await waitFor(() => expect(page.getByRole('alert')).toBeVisible(), { timeout: 3000 })
    expect(page.getByRole('heading', { name: '长期目标' })).toBeVisible()
    world.recover(MemoryService.method.searchMemories)
    await user.click(page.getByRole('button', { name: '重试' }))
    await waitFor(() => expect(page.queryByRole('alert')).toBeNull())
  })

  test('a memory that changes on another device changes here', async () => {
    const { page, world } = await openMemories('目标')
    await page.findByRole('button', { name: /^把 Lumen 做成/ })
    const goal = stored(world, '把 Lumen 做成')
    goal.text = '先把 Lumen 上架'
    act(() => world.store.changed([ChangeKind.MEMORY, goal.id]))
    await settled(() => expect(page.getByRole('button', { name: /^先把 Lumen 上架/ })).toBeVisible())
  })
})
