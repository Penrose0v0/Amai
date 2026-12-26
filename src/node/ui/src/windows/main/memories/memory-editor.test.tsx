import { fireEvent, screen, waitFor, within } from '@testing-library/react'
import { describe, expect, test } from 'vitest'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { MemoryService } from '@/gen/amai/v1/memory_pb'
import { BROKEN, card, inspector, inspectorIsOpen, openMemories, settled, shownTexts, stored } from './test-page'

const selectedTab = () => screen.getAllByRole('radio', { checked: true }).map(({ textContent }) => textContent)
const dialogIsClosed = () => waitFor(() => expect(screen.queryByRole('dialog')).toBeNull())

type Page = Awaited<ReturnType<typeof openMemories>>

function formOf(dialog: HTMLElement, { user }: Page) {
  const form = within(dialog)
  return {
    ...form,
    text: form.getByRole('textbox', { name: '文字' }),
    section: form.getByRole('textbox', { name: '小节' }),
    choose: async (field: string, option: string) => {
      await user.click(form.getByRole('combobox', { name: field }))
      await user.click(await screen.findByRole('option', { name: option }))
    },
    save: () => user.click(form.getByRole('button', { name: '保存' })),
  }
}

async function create(view: Page) {
  await view.user.click(screen.getByRole('button', { name: '新建记忆' }))
  return formOf(await screen.findByRole('dialog', { name: '新建记忆' }), view)
}

async function edit(view: Page, memory: RegExp) {
  await view.openMemory(memory)
  await view.user.click(inspector().getByRole('button', { name: '编辑' }))
  return formOf(await screen.findByRole('dialog', { name: '编辑记忆' }), view)
}

describe('writing a new memory', () => {
  test('starts in the category that is open, and shows what was written', async () => {
    const view = await openMemories('目标')
    const { user, world } = view
    const form = await create(view)
    expect(form.getByRole('combobox', { name: '分类' })).toHaveTextContent('目标')
    expect(form.getByRole('combobox', { name: '隐私等级' })).toHaveTextContent('L1 中')
    await waitFor(() => expect(form.text).toHaveFocus())
    await user.type(form.section, ' 计划 ')
    await user.type(form.text, '  春天去九州徒步 ')
    await user.click(form.getByRole('button', { name: '添加字段' }))
    await user.keyboard(' 出发 ')
    await user.type(form.getByRole('textbox', { name: '值' }), ' 2027-03 ')
    // 没有写名称的行不算。
    await user.click(form.getByRole('button', { name: '添加字段' }))
    await form.choose('隐私等级', 'L0 低')
    await form.save()
    await dialogIsClosed()

    expect(await inspector().findByText('春天去九州徒步')).toBeVisible()
    expect(inspector().getByText('目标 · 计划')).toBeVisible()
    expect(await screen.findByRole('button', { name: /^春天去九州徒步/, pressed: true })).toBeVisible()
    expect(stored(world, '春天去九州徒步')).toMatchObject({
      section: '计划',
      attributes: { 出发: '2027-03' },
      origin: 'user',
      privacy: { level: PrivacyLevel.L0, basis: 'user' },
    })
  })

  test('can go to another category, and the page follows', async () => {
    const view = await openMemories()
    const form = await create(view)
    await form.choose('分类', '健康')
    await view.user.type(form.text, '对花生过敏')
    await form.save()
    await dialogIsClosed()
    expect(await inspector().findByText('对花生过敏')).toBeVisible()
    expect(selectedTab()).toContain('健康')
  })

  test('that already exists selects the one there is, and says so until something else is done', async () => {
    const view = await openMemories()
    const { user, world } = view
    const before = world.store.memories.size
    const form = await create(view)
    await form.choose('分类', '目标')
    await user.type(form.text, stored(world, '在毕业前以第一作者').text)
    await form.save()
    await dialogIsClosed()
    const notice = '同一分类里已经有一条文字完全相同的记忆，没有新建；已为你选中它。'
    expect(await inspector().findByText(notice)).toBeVisible()
    expect(world.store.memories.size).toBe(before)
    await user.click(inspector().getByRole('button', { name: '确认' }))
    await inspector().findByText('受你的保护（你确认过）')
    expect(inspector().queryByText(notice)).toBeNull()
  })

  test('is kept until it can be saved', async () => {
    const view = await openMemories('目标')
    const { user, world } = view
    const form = await create(view)
    await user.type(form.section, '计划')
    await form.save()
    expect(form.getByRole('alert')).toHaveTextContent('文字不能为空。')
    expect(form.text).toBeInvalid()
    expect(form.text).toHaveFocus()
    await user.keyboard('去九州徒步')
    expect(form.queryByRole('alert')).toBeNull()
    expect(form.text).toBeValid()

    for (const name of ['when', ' when ']) {
      await user.click(form.getByRole('button', { name: '添加字段' }))
      await user.keyboard(name)
    }
    await form.save()
    expect(form.getByRole('alert')).toHaveTextContent('有两个字段用了同一个名字。')
    const [, second] = form.getAllByRole('textbox', { name: '名称' })
    expect(second).toBeInvalid()
    expect(second).toHaveFocus()
    await user.click(form.getAllByRole('button', { name: '删除这个字段' })[1]!)
    expect(form.getByRole('button', { name: '添加字段' })).toHaveFocus()

    world.fail(MemoryService.method.createMemory, BROKEN)
    await form.save()
    expect(await form.findByRole('alert')).toHaveTextContent('出错了，请重试。')
    expect(form.section).toHaveValue('计划')
    expect(form.text).toHaveValue('去九州徒步')
    world.recover(MemoryService.method.createMemory)
    await form.save()
    await dialogIsClosed()
    expect(await inspector().findByText('去九州徒步')).toBeVisible()
  })

  test('is not lost by a click beside the dialog, only by escape', async () => {
    const view = await openMemories()
    const form = await create(view)
    await view.user.type(form.text, '写了一半')
    fireEvent.pointerDown(document.body)
    fireEvent.click(document.body)
    expect(form.text).toHaveValue('写了一半')
    await view.user.keyboard('{Escape}')
    await dialogIsClosed()
    expect(inspectorIsOpen()).toBe(false)
  })

  test('is saved with command and return; return alone starts a new line', async () => {
    const view = await openMemories('目标')
    const form = await create(view)
    await view.user.type(form.text, '春天去九州{Enter}夏天去北海道')
    expect(form.text).toHaveValue('春天去九州\n夏天去北海道')
    fireEvent.keyDown(form.text, { key: 'Enter', metaKey: true, keyCode: 229 })
    expect(screen.getByRole('dialog')).toBeVisible()
    await view.user.keyboard('{Meta>}{Enter}{/Meta}')
    await dialogIsClosed()
    expect(stored(view.world, '春天去九州').text).toBe('春天去九州\n夏天去北海道')
  })
})

describe('editing a memory', () => {
  test('protects it, and leaves the version before in its history', async () => {
    const view = await openMemories('目标')
    const { user, world, page } = view
    const form = await edit(view, /^在毕业前以第一作者/)
    expect(form.getByText('保存之后，这条记忆受你的保护；修改前的版本留在历史版本里。')).toBeVisible()
    // 分类只能看，不能换。
    expect(form.queryByRole('combobox')).toBeNull()
    await user.clear(form.text)
    await user.type(form.text, '在毕业前投出两篇论文')
    await form.save()
    await dialogIsClosed()
    expect(await inspector().findByText('受你的保护（你改过）')).toBeVisible()
    expect(inspector().getByText('在毕业前投出两篇论文')).toBeVisible()
    await settled(() => expect(page.getByRole('button', { name: /^在毕业前投出两篇论文/ })).toBeVisible())
    await user.click(inspector().getByRole('button', { name: '查看历史版本' }))
    expect(await inspector().findByText('在毕业前以第一作者发表一篇顶会论文')).toBeVisible()
    expect(stored(world, '在毕业前投出两篇论文').section).toBe('长期目标')
  })

  test('writes only what was changed: the rest may have changed elsewhere in the meantime', async () => {
    const view = await openMemories('目标')
    const { user, world, page } = view
    const goal = stored(world, '在毕业前以第一作者')
    const form = await edit(view, /^在毕业前以第一作者/)
    goal.text = '在毕业前以第一作者发表两篇顶会论文'
    await user.clear(form.section)
    await form.save()
    await dialogIsClosed()
    expect(goal).toMatchObject({ text: '在毕业前以第一作者发表两篇顶会论文', section: undefined })
    await settled(() => expect(page.getByRole('button', { name: /^在毕业前以第一作者发表两篇顶会论文/ })).toBeVisible())
    expect(shownTexts(card('长期目标')).join()).not.toContain('在毕业前以第一作者')
  })

  test('that changed nothing writes nothing', async () => {
    const view = await openMemories('目标')
    const form = await edit(view, /^在毕业前以第一作者/)
    await form.save()
    await dialogIsClosed()
    expect(stored(view.world, '在毕业前以第一作者').userEditedAt).toBeUndefined()
    expect(inspector().getByText('由 Amai 整理，之后的整理可以改写、合并或撤下它。')).toBeVisible()
  })

  test('into the words of another one is refused, with the draft kept', async () => {
    const view = await openMemories('目标')
    const { user, world } = view
    const form = await edit(view, /^在毕业前以第一作者/)
    const other = stored(world, '把 Lumen 做成').text
    await user.clear(form.text)
    await user.type(form.text, other)
    await form.save()
    expect(await form.findByRole('alert')).toHaveTextContent('同一分类里已经有一条文字完全相同的记忆。')
    expect(form.text).toHaveValue(other)
    stored(world, '在毕业前以第一作者')
  })

  test('changes the fields', async () => {
    const view = await openMemories('财务')
    const { user, world } = view
    const form = await edit(view, /412,000/)
    const names = form.getAllByRole('textbox', { name: '名称' }).map((field) => (field as HTMLInputElement).value)
    expect(names).toEqual(['amount', 'asof', 'cur'])
    const [amount] = form.getAllByRole('textbox', { name: '值' })
    await user.clear(amount!)
    await user.type(amount!, '500000')
    await form.save()
    await dialogIsClosed()
    await settled(() => expect(screen.getByRole('button', { name: /500,000/ })).toBeVisible())
    expect(Object.keys(world.store.memories.get(screen.getByRole('button', { name: /500,000/ }).dataset.memoryId!)!.attributes).sort()).toEqual(names)
  })
})
