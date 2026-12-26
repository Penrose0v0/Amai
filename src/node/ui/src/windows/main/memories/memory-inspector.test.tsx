import { act, screen, waitFor, within } from '@testing-library/react'
import { describe, expect, test } from 'vitest'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { EvidenceService } from '@/gen/amai/v1/evidence_pb'
import { MemoryService } from '@/gen/amai/v1/memory_pb'
import { PeopleService } from '@/gen/amai/v1/people_pb'
import { ChangeKind } from '@/gen/amai/v1/status_pb'
import { deleteMemoryRows } from '@/mock/domain/memories'
import { BROKEN, card, headings, inspector, inspectorIsOpen, openMemories, settled, shownTexts, stored } from './test-page'

/** 「详细信息」里某一行的内容。 */
const fact = (label: string) => inspector().getByText(label, { selector: 'dt' }).nextElementSibling

type Page = Awaited<ReturnType<typeof openMemories>>

async function chooseLevel({ user }: Page, level: string) {
  await user.click(inspector().getByRole('button', { name: /^隐私等级/ }))
  await user.click(await screen.findByRole('menuitemradio', { name: level }))
}

async function askToDelete({ user }: Page) {
  await user.click(inspector().getByRole('button', { name: '更多' }))
  await user.click(await screen.findByRole('menuitem', { name: '删除…' }))
  return within(await screen.findByRole('alertdialog', { name: '删除这条记忆？' }))
}

/** Lumen 的卡片只显示最近几条，决定放弃 CloudKit 的那条收在下面。 */
async function openCloudKit() {
  const view = await openMemories('工作')
  await view.page.findByRole('heading', { name: 'Lumen' })
  await view.user.click(card('Lumen').getByRole('button', { name: '显示全部 6 条' }))
  await view.openMemory(/放弃 CloudKit/)
  return view
}

describe('what a memory shows', () => {
  test('where it is, who wrote it, how far it may go, and what it rests on', async () => {
    await openCloudKit()
    expect(inspector().getByText('工作 · Lumen')).toBeInTheDocument()
    // 列表里的「决策」是标签，详情里照原文。
    expect(inspector().getByText('〔决策〕放弃 CloudKit，改用自建同步服务，因为需要支持 Android')).toBeVisible()
    expect(inspector().getByText('由 Amai 整理，之后的整理可以改写、合并或撤下它。')).toBeVisible()
    expect(fact('隐私等级')).toHaveTextContent('L1 中')
    expect(fact('由来')).toHaveTextContent('Amai 整理生成')
    expect(fact('更新于')).toHaveTextContent('12月3日')

    const [activity, erased, text] = (await waitFor(() => {
      const items = inspector().getAllByRole('listitem')
      expect(items).toHaveLength(3)
      return items
    })) as [HTMLElement, HTMLElement, HTMLElement]
    expect(activity).toHaveTextContent('活动关键证据')
    expect(within(activity).getByRole('button', { name: /^查看/ })).toBeVisible()
    // 来源被删除之后，关联还在，并说明原因。
    expect(erased).toHaveTextContent('屏幕记录关键证据来源已删除它依据的内容已被你删除，这里只留下了关联的记录。')
    expect(within(erased).queryByRole('button')).toBeNull()
    expect(text).toHaveTextContent('屏幕文字片段')
  })

  test('its evidence leads to the activity, and the memory is still open on the way back', async () => {
    const { user } = await openCloudKit()
    await user.click((await inspector().findAllByRole('button', { name: /^查看: / }))[0]!)
    expect(await screen.findByRole('main', { name: '活动' })).toBeVisible()
    await user.click(screen.getByRole('radio', { name: '记忆' }))
    expect(await screen.findByRole('button', { name: /放弃 CloudKit/, pressed: true })).toBeVisible()
    expect(inspector().getByText('工作 · Lumen')).toBeVisible()
  })

  test('its fields, under the names they are stored with', async () => {
    const { openMemory } = await openMemories('财务')
    await openMemory(/412,000/)
    expect(fact('结构化字段')).toHaveTextContent('amount: 412000asof: 2026-12-')
    expect(fact('结构化字段')).toHaveTextContent('cur: JPY')
  })

  test('the days it came from when that is all there is', async () => {
    const { openMemory } = await openMemories()
    await openMemory(/^本科读的是计算机科学/)
    expect(await inspector().findByText('没有记录来源关联。从旧的 Markdown 记忆导入的条目只有来源日期。')).toBeVisible()
    expect(fact('由来')).toHaveTextContent('从 Markdown 记忆导入')
    expect(fact('来源日期')).toHaveTextContent('2026-11-12、2026-11-14')
  })

  test('its history only when asked for, the newest version first', async () => {
    const { user, world, openMemory } = await openMemories()
    // 没有点开时不去读：这时读会失败，也没有人看得到。
    world.fail(MemoryService.method.listMemoryRevisions, BROKEN)
    await openMemory(/^这几周主要精力在 Lumen/)
    expect(inspector().queryByRole('alert')).toBeNull()
    await user.click(inspector().getByRole('button', { name: '查看历史版本' }))
    expect(await inspector().findByText('历史版本没有读出来：出错了，请重试。')).toBeVisible()
    world.recover(MemoryService.method.listMemoryRevisions)
    await user.click(inspector().getByRole('button', { name: '重试' }))
    const latest = await inspector().findByText('这两周主要在做 Lumen 的离线同步')
    const first = inspector().getByText('最近在做 Lumen')
    expect(latest.compareDocumentPosition(first)).toBe(Node.DOCUMENT_POSITION_FOLLOWING)
    expect(first.parentElement).toHaveTextContent(/被替换（Amai 整理生成）· 当时在「当前状态」· 有效/)
    await user.click(inspector().getByRole('button', { name: '收起' }))
    expect(first).not.toBeInTheDocument()
  })

  test('that it has never been changed', async () => {
    const { user, openMemory } = await openMemories()
    await openMemory(/^周末常去神保町逛旧书店/)
    await user.click(inspector().getByRole('button', { name: '查看历史版本' }))
    expect(await inspector().findByText('这条记忆还没有被修改过。')).toBeVisible()
  })

  test('evidence that cannot be read, apart from the rest', async () => {
    const { user, world, openMemory } = await openMemories('工作')
    world.fail(EvidenceService.method.listEvidence, BROKEN)
    await openMemory(/^同步协议已与米娅对齐/)
    expect(await inspector().findByText('证据没有读出来：出错了，请重试。')).toBeVisible()
    expect(fact('由来')).toBeVisible()
    world.recover(EvidenceService.method.listEvidence)
    await user.click(inspector().getByRole('button', { name: '重试' }))
    expect(await inspector().findAllByText('关键证据')).not.toHaveLength(0)
  })
})

test('opening a memory leaves the list as it is, also when the people for the details cannot be read', async () => {
  const { page, world, client, openMemory } = await openMemories('目标')
  const row = await page.findByRole('button', { name: /^在毕业前以第一作者/ })
  world.fail(PeopleService.method.listPeopleOverview, BROKEN)
  await openMemory(/^在毕业前以第一作者/)
  await waitFor(() => expect(client.getQueryCache().findAll({ predicate: ({ state }) => state.error !== null })).toHaveLength(1))
  expect(row).toBeInTheDocument()
  expect(within(screen.getByRole('main')).queryByRole('alert')).toBeNull()
})

describe('changing a memory', () => {
  test('confirming protects it from now on', async () => {
    const view = await openMemories('目标')
    const { user, world, openMemory, page } = view
    await openMemory(/^在毕业前以第一作者/)
    await user.click(inspector().getByRole('button', { name: '确认' }))
    expect(await inspector().findByText('受你的保护（你确认过）')).toBeVisible()
    expect(inspector().getByRole('button', { name: '确认' })).toBeDisabled()
    expect(stored(world, '在毕业前以第一作者').confirmedAt).toBeDefined()
    await settled(() => expect(page.getByRole('button', { name: /^在毕业前以第一作者.*受你的保护/ })).toBeVisible())
  })

  test('retiring takes it out of the list and keeps it, and its history, below', async () => {
    const view = await openMemories('目标')
    const { user, page, openMemory } = view
    await openMemory(/^在毕业前以第一作者/)
    await user.click(inspector().getByRole('button', { name: '更多' }))
    await user.click(await screen.findByRole('menuitem', { name: '撤下' }))
    expect(await inspector().findByText('已撤下')).toBeVisible()
    expect(inspector().getByRole('button', { name: '编辑' })).toBeDisabled()
    expect(inspector().getByRole('button', { name: '确认' })).toBeDisabled()
    await settled(() => expect(page.getByRole('button', { name: '历史 · 已撤下 2 条' })).toBeVisible())
    expect(headings()).toContain('长期目标')
    expect(shownTexts().join()).not.toContain('在毕业前以第一作者')
    await user.click(inspector().getByRole('button', { name: '查看历史版本' }))
    expect(await inspector().findByText(/被替换（你写的）· 当时在「长期目标」· 有效/)).toBeVisible()
  })

  test('the user sets how far it may go, also that no cloud model ever sees it', async () => {
    const view = await openMemories('目标')
    await view.openMemory(/^在毕业前以第一作者/)
    await chooseLevel(view, 'L4 受保护')
    await waitFor(() => expect(fact('隐私等级')).toHaveTextContent('L4 受保护用户设定'))
    expect(stored(view.world, '在毕业前以第一作者').privacy).toMatchObject({ level: PrivacyLevel.L4, basis: 'user' })
    await settled(() => expect(view.page.getByRole('button', { name: /^在毕业前以第一作者/ })).toHaveTextContent('L4 受保护'))
    await chooseLevel(view, 'L0 低')
    await waitFor(() => expect(fact('隐私等级')).toHaveTextContent('L0 低用户设定'))
  })

  test('a write that fails says why, changes nothing, and can be tried again', async () => {
    const view = await openMemories('目标')
    await view.openMemory(/^在毕业前以第一作者/)
    view.world.fail(MemoryService.method.confirmMemory, BROKEN)
    await view.user.click(inspector().getByRole('button', { name: '确认' }))
    expect(await inspector().findByRole('alert')).toHaveTextContent('出错了，请重试。')
    expect(inspector().getByText('由 Amai 整理，之后的整理可以改写、合并或撤下它。')).toBeVisible()
    view.world.recover(MemoryService.method.confirmMemory)
    await waitFor(() => expect(inspector().getByRole('button', { name: '确认' })).toBeEnabled())
    await view.user.click(inspector().getByRole('button', { name: '确认' }))
    expect(await inspector().findByText('受你的保护（你确认过）')).toBeVisible()
    expect(inspector().queryByRole('alert')).toBeNull()
  })

  test('one that was deleted on another device says so', async () => {
    const { world, openMemory, page } = await openMemories('目标')
    await openMemory(/^在毕业前以第一作者/)
    const { id } = stored(world, '在毕业前以第一作者')
    deleteMemoryRows(world.store, id, { derived: new Map(), people: new Set() })
    act(() => world.store.changed([ChangeKind.MEMORY, id]))
    await settled(() => expect(inspector().getByText('这条记忆已不存在')).toBeVisible())
    expect(page.queryByRole('button', { name: /^在毕业前以第一作者/ })).toBeNull()
  })
})

describe('deleting a memory', () => {
  test('says what goes with it, and nothing happens until it is confirmed', async () => {
    const view = await openMemories('工作')
    const { user, world, page, openMemory } = view
    await openMemory(/^同步协议已与米娅对齐/)
    let prompt = await askToDelete(view)
    expect(prompt.getByText('这条记忆、此前被合并进它的 1 条旧条目和 1 个历史版本会一起删除，无法恢复。')).toBeVisible()
    await user.click(prompt.getByRole('button', { name: '取消' }))
    await waitFor(() => expect(screen.queryByRole('alertdialog')).toBeNull())
    stored(world, '同步协议已与米娅对齐')

    prompt = await askToDelete(view)
    await user.click(prompt.getByRole('button', { name: '删除' }))
    await waitFor(() => expect(inspectorIsOpen()).toBe(false))
    expect(screen.queryByRole('alertdialog')).toBeNull()
    await settled(() => expect(page.queryByRole('button', { name: /^同步协议已与米娅对齐/ })).toBeNull())
    expect(() => stored(world, '同步协议已与米娅对齐')).toThrow()
    expect(() => stored(world, '和米娅讨论了同步协议')).toThrow()
  })

  test('a failure is explained where it was confirmed', async () => {
    const view = await openMemories('目标')
    await view.openMemory(/^在毕业前以第一作者/)
    view.world.fail(MemoryService.method.deleteMemory, BROKEN)
    const prompt = await askToDelete(view)
    await view.user.click(prompt.getByRole('button', { name: '删除' }))
    expect(await prompt.findByRole('alert')).toHaveTextContent('出错了，请重试。')
    stored(view.world, '在毕业前以第一作者')
    view.world.recover(MemoryService.method.deleteMemory)
    await view.user.click(prompt.getByRole('button', { name: '删除' }))
    await waitFor(() => expect(inspectorIsOpen()).toBe(false))
  })

  test('can go ahead when what goes with it cannot be counted', async () => {
    const view = await openMemories('目标')
    await view.openMemory(/^在毕业前以第一作者/)
    view.world.fail(MemoryService.method.listMergedMemories, BROKEN)
    const prompt = await askToDelete(view)
    expect(prompt.getByText('这条记忆、此前被合并进它的旧条目和它的全部历史版本会一起删除，无法恢复。')).toBeVisible()
    await view.user.click(prompt.getByRole('button', { name: '删除' }))
    await waitFor(() => expect(inspectorIsOpen()).toBe(false))
  })
})
