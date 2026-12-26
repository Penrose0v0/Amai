/** 活动页的行为。数据是模拟 Hub 里的三天（src/mock/seed）：今天是 2026 年 12 月 4 日（星期五）18:00。 */
import { Code, ConnectError } from '@connectrpc/connect'
import { fireEvent, screen, waitFor, within } from '@testing-library/react'
import { describe, expect, test, vi } from 'vitest'
import { RecordingState, Window } from '@/gen/amai/node/v1/node_pb'
import { ActivityService } from '@/gen/amai/v1/activity_pb'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { NoteService } from '@/gen/amai/v1/note_pb'
import { ChangeKind, StatusService } from '@/gen/amai/v1/status_pb'
import { renderWithMock } from '@/test/render'
import { MainWindow } from '../main-window'

const BROKEN = new ConnectError('', Code.Internal)

async function openActivities(params: Record<string, string> = {}) {
  const view = await renderWithMock(<MainWindow />, params)
  await view.user.click(screen.getByRole('radio', { name: '活动' }))
  const page = within(await screen.findByRole('main', { name: '活动' }))
  await page.findByRole('button', { name: '前一天' })
  const { store } = view.world
  return {
    ...view,
    page,
    /** 列表里的一行，名称是"标题, 时间范围"。 */
    row: (title: RegExp | string) => page.findByRole('button', { name: title }),
    stored: (title: string) => [...store.activities.values()].find((activity) => activity.title === title)!,
    /** 按下快捷键（⌘ 加一个键）。 */
    command: (key: string) => view.user.keyboard(`{Meta>}{${key}}{/Meta}`),
  }
}

/** 昨天的一条活动，已经选中。今天的时间线随"现在"压缩，昨天的时刻才是整的。 */
async function openYesterday(title: string) {
  const view = await openActivities()
  await view.command('ArrowLeft')
  await view.user.click(await view.row(new RegExp(`^${title}`)))
  return { ...view, activity: view.stored(title) }
}

const date = () => screen.getByRole('heading', { level: 1 }).textContent
const details = () => within(screen.getByRole('complementary', { name: '详情' }))
const dialog = () => within(screen.getByRole('dialog'))
const isClosed = () => expect(screen.queryByRole('complementary', { name: '详情' })).toBeNull()
const selected = () => screen.queryAllByRole('button', { pressed: true }).map((row) => row.getAttribute('aria-label') ?? row.textContent)

describe('a day', () => {
  test('lists the activities of today oldest first, with their total and what is not organized yet', async () => {
    const { page } = await openActivities()
    const list = within(await page.findByRole('list', { name: '活动' }))
    const names = list.getAllByRole('button').map((row) => row.getAttribute('aria-label'))
    expect(names).toHaveLength(8)
    expect(names[0]).toMatch(/^实现笔记导出的附件处理, 09:10–/)
    expect(names.at(-1)).toMatch(/^回复导师邮件并更新周计划, .*–17:15$/)
    expect(page.getByText(/^活动合计 .+，其中 .+同时进行多件事$/)).toBeVisible()
    expect(list.getAllByText('与另一件事同时进行')).toHaveLength(2)
    expect(page.getByText(/^17:15 之后的屏幕记录还没有整理成活动/)).toBeVisible()
    expect(page.getByText(/^今天 · 星期五$/)).toBeVisible()
    expect(date()).toBe('12月4日')
  })

  test('shows the summary of the day first, then idle spans, protected activities and notes', async () => {
    const { page, command, row } = await openActivities()
    await command('ArrowLeft')
    const summary = await row('这一天的总结')
    const placeholder = await row('离开或空闲, 12:10–13:15')
    expect(summary.compareDocumentPosition(placeholder)).toBe(Node.DOCUMENT_POSITION_FOLLOWING)
    expect(placeholder).toHaveTextContent('12:10离开或空闲 · 1 小时 5 分')
    expect(within(await row(/^回复佐藤教授关于论文初稿的意见/)).getByRole('img', { name: '受你的保护' })).toBeInTheDocument()
    // 笔记里的链接与格式照样显示，但整行是一个按钮，里面没有别的可以点的东西。
    const note = await row(/^今天没做完的/)
    expect(note.querySelector('strong')).toHaveTextContent('今天没做完的')
    expect(within(note).queryByRole('button')).toBeNull()
    expect(page.queryByText(/还没有整理成活动/)).toBeNull()
  })

  test('moves between days with the buttons, the keyboard and the calendar, but not past today', async () => {
    const { user, page, command } = await openActivities()
    const [previous, today, next] = ['前一天', '回到今天', '后一天'].map((name, index) => page.getByRole('button', { name: index === 1 ? '今天' : name }))
    expect(next).toBeDisabled()
    expect(today).toBeDisabled()
    await command('ArrowRight')
    expect(date()).toBe('12月4日')

    await user.click(previous!)
    await command('ArrowLeft')
    expect(date()).toBe('12月2日')
    await command('ArrowRight')
    expect(date()).toBe('12月3日')
    expect(page.getByText(/^昨天 · 星期四$/)).toBeVisible()
    await command('t')
    expect(date()).toBe('12月4日')

    await user.click(page.getByRole('button', { name: '12月4日' }))
    const calendar = within(await screen.findByRole('dialog', { name: '选择日期' }))
    expect(calendar.getByRole('button', { name: /12月5日/ })).toBeDisabled()
    await user.keyboard('{ArrowUp}{Enter}')
    expect(date()).toBe('11月27日')
    expect(screen.queryByRole('dialog')).toBeNull()
  })

  test('keeps the previous day, out of reach, until the next one has been read', async () => {
    const { page, command, row, world } = await openActivities()
    const old = await row(/^实现笔记导出的附件处理/)
    world.options.delay = 60
    await command('ArrowLeft')
    expect(date()).toBe('12月3日')
    expect(old.closest('[inert]')).toHaveAttribute('aria-busy', 'true')
    await row(/^实现 Lumen 的离线同步队列/)
    expect(page.queryByRole('button', { name: /^实现笔记导出的附件处理/ })).toBeNull()
    expect(screen.getByRole('main').querySelector('[inert]')).toBeNull()
  })

  test('follows midnight without leaving the day that is being read', async () => {
    const { page } = await openActivities()
    await page.findByRole('list', { name: '活动' })
    vi.setSystemTime(new Date('2026-12-05T00:01:00+09:00'))
    window.dispatchEvent(new Event('focus'))
    expect(await page.findByText(/^昨天 · 星期五$/)).toBeVisible()
    expect(page.getByRole('button', { name: '后一天' })).toBeEnabled()
  })

  test('says why a day could not be read, and reads it again', async () => {
    const { user, page, command, row, world } = await openActivities()
    await page.findByRole('list', { name: '活动' })
    world.setReachable(false)
    await command('ArrowLeft')
    const alert = within(await page.findByRole('alert', {}, { timeout: 3000 }))
    expect(alert.getByText('无法读取活动')).toBeVisible()
    world.setReachable(true)
    const retry = alert.queryByRole('button', { name: '重试' })
    if (retry) await user.click(retry)
    await row('这一天的总结')
  })
})

describe('a day without activities', () => {
  test('today, before anything was recorded', async () => {
    const { page } = await openActivities({ scale: 'empty' })
    expect(await page.findByText('今天还没有活动')).toBeVisible()
    expect(page.queryByRole('button', { name: '查看屏幕记录' })).toBeNull()
    expect(page.getByText(/^这一天还没有笔记/)).toBeVisible()
  })

  test('today, while recording is paused', async () => {
    const { page, world } = await openActivities({ scale: 'empty' })
    world.node.set({ ...world.node.value, recording: RecordingState.PAUSED })
    expect(await page.findByText('记录已暂停')).toBeVisible()
  })

  test('a day whose screen records are waiting, will not be organized, or gave nothing', async () => {
    const { user, page, command, world, client } = await openActivities()
    world.adjust(StatusService.method.getStatus, (reply) => {
      if (reply.memoryGeneration) reply.memoryGeneration.processedUntil = undefined
    })
    await client.invalidateQueries({ queryKey: [StatusService.typeName] })
    for (let days = 0; days < 3; days += 1) await command('ArrowLeft')
    expect(date()).toBe('12月1日')
    expect(await page.findByText('还没有整理完')).toBeVisible()

    world.adjust(StatusService.method.getStatus, (reply) => {
      if (reply.memoryGeneration) reply.memoryGeneration.enabled = false
    })
    await client.invalidateQueries({ queryKey: [StatusService.typeName] })
    expect(await page.findByText('屏幕记录没有整理成活动')).toBeVisible()

    await user.click(page.getByRole('button', { name: '查看屏幕记录' }))
    expect(screen.getByRole('radio', { name: '屏幕记录' })).toBeChecked()

    // 整理过、但没有形成活动：没有什么可等的。
    world.adjust(StatusService.method.getStatus, () => {})
    await client.invalidateQueries({ queryKey: [StatusService.typeName] })
    await command('1')
    expect(await page.findByText('这一天没有活动')).toBeVisible()
  })
})

describe('the details', () => {
  test('open with a click, close with another, with Escape and with the button', async () => {
    const { user, command, row } = await openActivities()
    await command('ArrowLeft')
    const title = '修复冲突合并中的时间戳比较错误, 10:50–12:10'
    await user.click(await row(title))
    expect(selected()).toEqual([title])
    expect(details().getByRole('heading', { name: '修复冲突合并中的时间戳比较错误' })).toBeVisible()
    expect(details().getByText('10:50–12:10 · 1 小时 20 分')).toBeVisible()
    await user.click(await row(title))
    isClosed()

    await user.click(await row(title))
    await user.keyboard('{Escape}')
    isClosed()

    await user.click(await row(title))
    await user.click(details().getByRole('button', { name: '关闭详情' }))
    isClosed()
    // 用键盘的人接着从那一行往下走。
    expect(await row(title)).toHaveFocus()
  })

  test('follow the arrow keys through the day, stopping at both ends', async () => {
    const { user, page, command, row } = await openActivities()
    await command('ArrowLeft')
    await row('这一天的总结')
    await user.keyboard('{ArrowUp}')
    isClosed()
    await user.keyboard('{ArrowDown}')
    expect(selected()).toEqual(['这一天的总结'])
    await user.keyboard('{ArrowUp}')
    expect(selected()).toEqual(['这一天的总结'])
    await user.keyboard('{ArrowDown}{ArrowRight}')
    expect(selected()).toEqual(['修复冲突合并中的时间戳比较错误, 10:50–12:10'])

    const last = await row(/^今天没做完的/)
    last.focus()
    await user.click(last)
    await user.keyboard('{ArrowDown}')
    expect(selected()).toHaveLength(1)
    await user.keyboard('{ArrowUp}')
    expect(page.getByRole('button', { name: /^合并的 bug 终于找到了/ })).toHaveFocus()
    // 翻到另一天之后没有选中的内容。
    await command('ArrowRight')
    isClosed()
  })

  test('list what else was going on at the same time', async () => {
    const { user, row } = await openActivities()
    await user.click(await row(/^用第 3 批数据跑 Orbit 批量标注/))
    await user.click(details().getByRole('button', { name: /^看本地优先软件的讲座录像 · \d/ }))
    expect(selected()).toEqual([expect.stringMatching(/^看本地优先软件的讲座录像, /)])
    expect(details().getByRole('button', { name: /^用第 3 批数据跑 Orbit 批量标注 · \d/ })).toBeVisible()
  })

  test('keep their place while the day changes underneath', async () => {
    const { activity, world } = await openYesterday('记录跑步并整理本周计划')
    expect(details().getByText('20:45–22:30 · 1 小时 45 分')).toBeVisible()
    activity.end += 20 * 60_000
    world.store.changed([ChangeKind.ACTIVITY, activity.id])
    expect(await details().findByText('20:45–22:50 · 2 小时 5 分')).toBeVisible()

    // 记忆生成把它换成了另一条：不再有选中的内容，也不说它"不存在"。
    world.store.activities.delete(activity.id)
    world.store.changed([ChangeKind.ACTIVITY, activity.id, true])
    await waitFor(isClosed)
  })

  test('lead to the evidence in the screen history', async () => {
    const { user } = await openYesterday('阅读 CRDT 资料并比较同步方案')
    const evidence = within((await details().findByRole('heading', { name: '证据' })).closest('section')!)
    expect(await evidence.findByText('来源已删除')).toBeVisible()
    await user.click(evidence.getAllByRole('button', { name: /^查看: / })[0]!)
    expect(screen.getByRole('radio', { name: '屏幕记录' })).toBeChecked()
    // 回来时还是那一天、那一条。
    await user.click(screen.getByRole('radio', { name: '活动' }))
    expect(date()).toBe('12月3日')
    expect(selected()).toEqual(['阅读 CRDT 资料并比较同步方案, 13:15–14:20'])
  })
})

test('opens at the day another window asks for, and ignores a day that does not exist', async () => {
  const { row, world } = await openActivities()
  world.navigate(Window.MAIN, { case: 'activityDay', value: { day: '2026-12-02' } })
  await row(/^给 Orbit 的批量标注脚本加去重/)
  expect(date()).toBe('12月2日')
  world.navigate(Window.MAIN, { case: 'activityDay', value: { day: '2026-02-30' } })
  await waitFor(() => expect(date()).toBe('12月2日'))
})

describe('editing an activity', () => {
  const field = (label: string) => dialog().getByLabelText(label)
  const save = () => dialog().getByRole('button', { name: '保存' })

  test('writes only what was changed and protects the activity from later runs', async () => {
    const { user, activity, row, world } = await openYesterday('记录跑步并整理本周计划')
    expect(details().getByText(/^由 Amai 根据屏幕内容整理/)).toBeVisible()
    await user.click(details().getByRole('button', { name: '编辑' }))
    await user.clear(field('标题'))
    await user.type(field('标题'), '  跑步与周计划  ')
    // 编辑期间它又延长了：没有动过的结束时间以最新的为准。
    const { summary } = activity
    activity.end += 20 * 60_000
    world.store.changed([ChangeKind.ACTIVITY, activity.id])
    await user.click(save())

    expect(await row('跑步与周计划, 20:45–22:50')).toHaveAttribute('aria-pressed', 'true')
    expect(screen.queryByRole('dialog')).toBeNull()
    expect(details().getByText(/^受你的保护/)).toBeVisible()
    expect(activity).toMatchObject({ title: '跑步与周计划', summary, day: '2026-12-03' })
    expect(activity.userEditedAt).toBeDefined()
  })

  test('checks the title and the times before writing', async () => {
    const { user, activity } = await openYesterday('实现 Lumen 的离线同步队列')
    await user.click(details().getByRole('button', { name: '编辑' }))
    await user.clear(field('标题'))
    await user.click(save())
    expect(dialog().getByRole('alert')).toHaveTextContent('文字不能为空。')
    await user.type(field('标题'), '同步队列')
    fireEvent.change(field('结束'), { target: { value: '2026-12-03T08:59' } })
    await user.click(save())
    expect(dialog().getByRole('alert')).toHaveTextContent('结束时间不能早于开始时间。')
    await user.click(dialog().getByRole('button', { name: '取消' }))
    expect(screen.queryByRole('dialog')).toBeNull()
    expect(activity).toMatchObject({ title: '实现 Lumen 的离线同步队列', userEditedAt: undefined })
    await waitFor(() => expect(details().getByRole('button', { name: '编辑' })).toHaveFocus())
  })

  test('says where the activity went when it moved to another day', async () => {
    const { user, page, activity, command, row } = await openYesterday('实现 Lumen 的离线同步队列')
    await user.click(details().getByRole('button', { name: '编辑' }))
    fireEvent.change(field('开始'), { target: { value: '2026-12-02T09:00' } })
    await user.click(save())
    expect(await page.findByText('这条活动的开始时间改到了 2026-12-02，已移到那一天。')).toBeVisible()
    isClosed()
    expect(page.queryByRole('button', { name: /^实现 Lumen 的离线同步队列/ })).toBeNull()
    expect(activity.day).toBe('2026-12-02')
    await command('ArrowLeft')
    // 跨过午夜的一条写明日期。
    expect(await row('实现 Lumen 的离线同步队列, 2026年12月2日 09:00 – 2026年12月3日 10:50')).toBeVisible()
    expect(page.queryByText(/已移到那一天/)).toBeNull()
  })

  test('keeps what was written when saving fails, and does not bring back what was deleted meanwhile', async () => {
    const { user, activity, world } = await openYesterday('实现 Lumen 的离线同步队列')
    await user.click(details().getByRole('button', { name: '编辑' }))
    await user.type(field('标题'), '（重写）')
    world.fail(ActivityService.method.saveActivity, BROKEN)
    await user.click(save())
    expect(await dialog().findByRole('alert')).toHaveTextContent('出错了，请重试。')
    expect(field('标题')).toHaveValue('实现 Lumen 的离线同步队列（重写）')
    world.recover(ActivityService.method.saveActivity)

    world.store.activities.delete(activity.id)
    await user.click(save())
    await waitFor(() => expect(dialog().getByRole('alert')).toHaveTextContent('内容已经不在了，可能刚被删除。'))
    expect(world.store.activities.has(activity.id)).toBe(false)
  })
})

describe('deleting', () => {
  const question = () => within(screen.getByRole('alertdialog', { name: '确认删除？' }))

  test('asks first, says why it failed, and closes the details once it is done', async () => {
    const { user, page, activity, world } = await openYesterday('实现 Lumen 的离线同步队列')
    const remove = () => user.click(details().getByRole('button', { name: '删除…' }))
    await remove()
    expect(question().getByText(/^删除这条活动后无法恢复。引用它的记忆会保留/)).toBeVisible()
    await user.click(question().getByRole('button', { name: '取消' }))
    expect(world.store.activities.has(activity.id)).toBe(true)

    await remove()
    world.fail(ActivityService.method.deleteActivity, BROKEN)
    await user.click(question().getByRole('button', { name: '删除' }))
    expect(await question().findByRole('alert')).toHaveTextContent('出错了，请重试。')
    world.recover(ActivityService.method.deleteActivity)
    await user.click(question().getByRole('button', { name: '删除' }))
    await waitFor(isClosed)
    await waitFor(() => expect(page.queryByRole('button', { name: /^实现 Lumen 的离线同步队列/ })).toBeNull())
    expect(world.store.activities.has(activity.id)).toBe(false)
  })
})

describe('privacy and categories', () => {
  test('a level chosen by the user stays through later edits', async () => {
    const { user, activity } = await openYesterday('实现 Lumen 的离线同步队列')
    await user.click(details().getByRole('button', { name: /^隐私等级: / }))
    await user.click(await screen.findByRole('menuitemradio', { name: 'L3 极高' }))
    expect(await details().findByRole('button', { name: '隐私等级: L3 极高' })).toBeVisible()
    expect(activity.privacy).toMatchObject({ level: PrivacyLevel.L3, basis: 'user' })
    await user.click(details().getByRole('button', { name: '编辑' }))
    await user.type(dialog().getByLabelText('标题'), '！')
    await user.click(dialog().getByRole('button', { name: '保存' }))
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull())
    expect(details().getByRole('button', { name: '隐私等级: L3 极高' })).toBeVisible()
  })

  test('categories keep one order, can be none at all, and can be handed back to the model', async () => {
    const { user, activity, world } = await openYesterday('实现 Lumen 的离线同步队列')
    activity.topics = { categories: ['work', 'finance'], byUser: false }
    world.store.changed([ChangeKind.ACTIVITY, activity.id])
    await details().findByRole('button', { name: '涉及类别: 工作和财务' })
    const choose = async (role: 'menuitem' | 'menuitemcheckbox', name: string) => {
      await user.click(details().getByRole('button', { name: /^涉及类别: / }))
      await user.click(await screen.findByRole(role, { name }))
    }
    await user.click(details().getByRole('button', { name: /^涉及类别: / }))
    expect(await screen.findByRole('menuitem', { name: '恢复自动判断' })).toHaveAttribute('aria-disabled', 'true')
    await user.keyboard('{Escape}')

    await choose('menuitemcheckbox', '健康')
    expect(await details().findByRole('button', { name: '涉及类别: 工作、健康和财务' })).toBeEnabled()
    expect(details().getByText('由你设定')).toBeVisible()
    await choose('menuitemcheckbox', '工作')
    await details().findByRole('button', { name: '涉及类别: 健康和财务' })
    await choose('menuitem', '不涉及个人信息')
    await details().findByRole('button', { name: '涉及类别: 不涉及个人信息' })
    await choose('menuitem', '恢复自动判断')
    await details().findByRole('button', { name: '涉及类别: 尚未判断' })
    expect(activity.topics).toBeUndefined()
  })

  test('a change that failed is explained next to the actions, and the old value stays', async () => {
    const { user, world } = await openYesterday('实现 Lumen 的离线同步队列')
    const before = details().getByRole('button', { name: /^隐私等级: / }).getAttribute('aria-label')
    world.fail(ActivityService.method.setActivityPrivacy, BROKEN)
    await user.click(details().getByRole('button', { name: /^隐私等级: / }))
    await user.click(await screen.findByRole('menuitemradio', { name: 'L4 受保护' }))
    expect(await details().findByRole('alert')).toHaveTextContent('出错了，请重试。')
    expect(details().getByRole('button', { name: /^隐私等级: / })).toHaveAccessibleName(before!)
  })
})

describe('notes', () => {
  const written = () => dialog().getByRole('textbox')
  const save = () => dialog().getByRole('button', { name: '保存' })

  test('are kept byte for byte, with the level the user chose', async () => {
    const { user, page, world } = await openActivities()
    await user.click(page.getByRole('button', { name: '前一天' }))
    await user.click(screen.getAllByRole('button', { name: '新建笔记' })[0]!)
    await user.click(save())
    expect(dialog().getByRole('alert')).toHaveTextContent('文字不能为空。')
    fireEvent.change(written(), { target: { value: '  记得给妈妈打电话\n\n' } })
    await user.click(dialog().getByRole('combobox', { name: '隐私等级' }))
    await user.click(await screen.findByRole('option', { name: 'L2 高' }))
    await user.click(save())
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull())

    expect(selected()).toEqual(['记得给妈妈打电话'])
    const note = [...world.store.notes.values()].at(-1)
    expect(note).toMatchObject({ body: '  记得给妈妈打电话\n\n', scope: { day: '2026-12-03' }, level: PrivacyLevel.L2 })
  })

  test('can be changed and deleted; a failure keeps the text', async () => {
    const { user, command, row, world } = await openActivities()
    await command('ArrowLeft')
    await user.click(await row(/^合并的 bug 终于找到了/))
    await user.click(details().getByRole('button', { name: '编辑' }))
    expect(dialog().queryByRole('combobox')).toBeNull()
    await user.type(written(), '补充。')
    world.fail(NoteService.method.updateNote, BROKEN)
    await user.click(save())
    expect(await dialog().findByRole('alert')).toBeVisible()
    expect(written()).toHaveValue('合并的 bug 终于找到了，是拿墙上时间比的。以后凡是排序都用逻辑时钟。\n补充。')
    world.recover(NoteService.method.updateNote)
    await user.click(save())
    expect(await details().findByText(/补充。/)).toBeVisible()

    const before = world.store.notes.size
    await user.click(details().getByRole('button', { name: '删除…' }))
    expect(screen.getByText('删除这条笔记后无法恢复。')).toBeVisible()
    await user.click(screen.getByRole('button', { name: '删除' }))
    await waitFor(isClosed)
    expect(world.store.notes.size).toBe(before - 1)
  })

  test('the summary of a day can be read but not changed', async () => {
    const { user, command, row } = await openActivities()
    await command('ArrowLeft')
    await user.click(await row('这一天的总结'))
    expect(details().getByRole('heading', { name: '总结' })).toBeVisible()
    expect(details().getByText('总结由 Amai 生成，不在这里编辑。')).toBeVisible()
    expect(details().getAllByRole('button').map((button) => button.getAttribute('aria-label'))).toEqual(['关闭详情'])
  })
})

describe('searching', () => {
  const search = async ({ user }: { user: Awaited<ReturnType<typeof openActivities>>['user'] }, text: string) => {
    const field = screen.getByRole('searchbox', { name: '搜索活动' })
    await user.clear(field)
    await user.type(field, `${text}{Enter}`)
  }

  test('finds activities of every day, newest first, and opens one on its own day', async () => {
    const view = await openActivities()
    await view.user.click(await view.row(/^精读 CRDT 入门文章/))
    await search(view, '  orbit ')
    expect(await view.page.findByText(/^找到 \d 条活动$/)).toBeVisible()
    isClosed()
    expect(screen.getByRole('button', { name: '新建笔记' })).toBeDisabled()
    const results = view.page.getAllByRole('listitem').map((item) => item.textContent)
    expect(results[0]).toMatch(/^12月4日 · .*用第 3 批数据跑 Orbit 批量标注/)
    expect(results.at(-1)).toMatch(/^12月2日 · 10:00–11:10给 Orbit 的批量标注脚本加去重/)

    // 清空之后还是原来那一天、那一条。
    await view.user.click(screen.getByRole('button', { name: '清除关键词' }))
    expect(selected()).toEqual([expect.stringMatching(/^精读 CRDT 入门文章/)])

    await search(view, 'orbit')
    await view.user.click(await view.row(/^12月2日 · 10:00–11:10/))
    expect(screen.getByRole('searchbox', { name: '搜索活动' })).toHaveValue('')
    await waitFor(() => expect(selected()).toEqual(['给 Orbit 的批量标注脚本加去重, 10:00–11:10']))
    expect(date()).toBe('12月2日')
  })

  test('tells nothing found from a search that failed', async () => {
    const view = await openActivities()
    await search(view, '没有这样的活动')
    expect(await view.page.findByText('没有「没有这样的活动」的结果')).toBeVisible()
    view.world.fail(ActivityService.method.searchActivities, BROKEN)
    await search(view, 'orbit')
    expect(await view.page.findByText('无法检索活动')).toBeVisible()
    view.world.recover(ActivityService.method.searchActivities)
    await view.user.click(view.page.getByRole('button', { name: '重试' }))
    expect(await view.page.findByText(/^找到 \d 条活动$/)).toBeVisible()
  })

  test('pressing Return again repeats a search that failed', async () => {
    const view = await openActivities()
    view.world.fail(ActivityService.method.searchActivities, BROKEN)
    await search(view, 'orbit')
    expect(await view.page.findByText('无法检索活动')).toBeVisible()
    view.world.recover(ActivityService.method.searchActivities)
    await view.user.keyboard('{Enter}')
    expect(await view.page.findByText(/^找到 \d 条活动$/)).toBeVisible()
  })

  test('loads the rest on demand', async () => {
    const view = await openActivities({ scale: 'large' })
    await search(view, '占位')
    const count = () => view.page.getAllByRole('listitem').length
    expect(await view.page.findByText('找到 50+ 条活动')).toBeVisible()
    expect(count()).toBe(50)
    view.world.fail(ActivityService.method.searchActivities, BROKEN)
    await view.user.click(view.page.getByRole('button', { name: '加载更多' }))
    expect(await view.page.findByRole('alert')).toHaveTextContent('后面的结果没有读出来：出错了，请重试。')
    expect(count()).toBe(50)
    view.world.recover(ActivityService.method.searchActivities)
    await view.user.click(view.page.getByRole('button', { name: '重试' }))
    await waitFor(() => expect(count()).toBe(100))
    expect(view.page.getByText('找到 100+ 条活动')).toBeVisible()
    await view.user.click(view.page.getByRole('button', { name: '加载更多' }))
    expect(await view.page.findByText('已显示全部 150 条结果')).toBeVisible()
    expect(view.page.getByText('找到 150 条活动')).toBeVisible()
  })

  test('explains when a result was deleted before it was opened', async () => {
    const view = await openActivities()
    await search(view, 'orbit')
    const result = await view.row(/^12月2日 · 10:00–11:10/)
    view.world.store.activities.delete(view.stored('给 Orbit 的批量标注脚本加去重').id)
    await view.user.click(result)
    expect(await screen.findByText('这一条已经不存在，可能刚被删除。')).toBeVisible()
    await view.user.keyboard('{Escape}')
    isClosed()
  })
})

describe('the menu', () => {
  test('erasing a time range starts from the last hour of the day', async () => {
    const { user, page } = await openActivities()
    await user.click(page.getByRole('button', { name: '前一天' }))
    await user.click(screen.getByRole('button', { name: '更多' }))
    await user.click(await screen.findByRole('menuitem', { name: '删除时间段…' }))
    const erase = within(await screen.findByRole('dialog', { name: '删除屏幕记录' }))
    expect(erase.getByLabelText('开始')).toHaveValue('2026-12-03T23:00')
    expect(erase.getByLabelText('结束')).toHaveValue('2026-12-04T00:00')
  })

  test('exports in both formats', async () => {
    const { user } = await openActivities()
    for (const format of ['Markdown', 'JSON']) {
      await user.click(screen.getByRole('button', { name: '更多' }))
      await user.click(await screen.findByRole('menuitem', { name: `导出为 ${format}…` }))
      const result = within(await screen.findByRole('dialog', { name: `已导出为 ${format}` }))
      await user.click(result.getByRole('button', { name: '完成' }))
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull())
    }
  })
})
