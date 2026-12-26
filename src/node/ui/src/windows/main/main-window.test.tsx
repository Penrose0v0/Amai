import { screen, waitFor, within } from '@testing-library/react'
import { describe, expect, test } from 'vitest'
import { HubFailure, HubPhase, IssueAction, IssueKind, Window } from '@/gen/amai/node/v1/node_pb'
import { renderWithMock } from '@/test/render'
import { MainWindow } from './main-window'

const selected = () => screen.getAllByRole('radio').find((radio) => radio.getAttribute('aria-checked') === 'true')?.textContent

test('opens on memories and switches pages with the control and the keyboard', async () => {
  const { user } = await renderWithMock(<MainWindow />)
  expect(selected()).toBe('记忆')
  expect(screen.getByRole('radio', { name: '活动' })).toHaveAttribute('title', expect.stringContaining('屏幕记录：Amai 实际看到了什么'))

  await user.click(screen.getByRole('radio', { name: '屏幕记录' }))
  expect(selected()).toBe('屏幕记录')
  expect(await screen.findByRole('main', { name: '屏幕记录' })).toBeVisible()

  await user.keyboard('{Meta>}1{/Meta}')
  expect(selected()).toBe('活动')
})

test('keeps the search text of each page and clears it when jumping to a position', async () => {
  const { user, world } = await renderWithMock(<MainWindow />)
  await user.type(screen.getByRole('searchbox', { name: '搜索人物与记忆' }), '设计')
  await user.click(screen.getByRole('radio', { name: '活动' }))
  expect(screen.getByRole('searchbox', { name: '搜索活动' })).toHaveValue('')
  await user.click(screen.getByRole('radio', { name: '记忆' }))
  expect(screen.getByRole('searchbox', { name: '搜索人物与记忆' })).toHaveValue('设计')

  world.navigate(Window.MAIN, { case: 'memoryCategory', value: { category: 'work' } })
  await waitFor(() => expect(screen.getByRole('searchbox', { name: '搜索人物与记忆' })).toHaveValue(''))
})

test('emptying the search box goes back to browsing without pressing return', async () => {
  const { user } = await renderWithMock(<MainWindow />)
  await user.click(screen.getByRole('radio', { name: '活动' }))
  const search = screen.getByRole('searchbox', { name: '搜索活动' })
  await user.type(search, '设计{Enter}')
  expect(await screen.findByText(/^找到 \d+ 条活动$/)).toBeVisible()
  await user.type(search, '{Backspace}')
  // 还剩一个字：正在改关键词，结果留着。
  expect(screen.getByText(/^找到 \d+ 条活动$/)).toBeVisible()
  await user.type(search, '{Backspace}')
  expect(screen.queryByText(/^找到 \d+ 条活动$/)).not.toBeInTheDocument()
  expect(await screen.findByRole('button', { name: '前一天' })).toBeVisible()
})

describe('while the hub of this device cannot be used, the whole window says why', () => {
  const upgrading = { issues: [{ kind: IssueKind.HUB_PROCESS }], hub: { phase: HubPhase.UPGRADING_DATABASE, progressPercent: 42 } }
  const connected = { issues: [], hub: { phase: HubPhase.CONNECTED } }

  test('the memory of v0.2 has to be migrated first', async () => {
    const { user, world } = await renderWithMock(<MainWindow />)
    world.report({
      issues: [{ kind: IssueKind.HUB_PROCESS, actions: [IssueAction.OPEN_DOWNLOADS] }],
      hub: { phase: HubPhase.FAILED, failure: HubFailure.LEGACY_DATA },
    })
    const notice = await screen.findByRole('alert')
    expect(notice).toHaveTextContent('需要先迁移以前的记忆')
    expect(notice).toHaveTextContent('请先安装 Amai v0.3，打开它完成迁移')
    await user.click(within(notice).getByRole('button', { name: '打开下载页面…' }))
    await waitFor(() => expect(world.opened).toEqual(['RELEASES']))
  })

  test('the hub or the app did not start', async () => {
    const { user, world } = await renderWithMock(<MainWindow />)
    const relaunch = { actions: [IssueAction.RELAUNCH] }
    world.report({ issues: [{ kind: IssueKind.HUB_PROCESS, ...relaunch }], hub: { phase: HubPhase.FAILED, failure: HubFailure.DISK_SPACE } })
    expect(await screen.findByText('Amai Hub 没有运行')).toBeVisible()
    expect(screen.getByText(/磁盘空间不够升级数据库/)).toBeVisible()
    await user.click(screen.getByRole('button', { name: '重新启动 Amai' }))
    await waitFor(() => expect(world.opened).toEqual(['relaunch']))

    world.report({ issues: [{ kind: IssueKind.STARTUP, detail: 'data-directory', ...relaunch }], hub: { phase: HubPhase.CONNECTING } })
    expect(await screen.findByText('Amai 无法启动')).toBeVisible()
    expect(screen.getByText('初始化失败：data-directory')).toBeVisible()
  })

  test('its database is being upgraded, after which the pages are as they were', async () => {
    const { user, world } = await renderWithMock(<MainWindow />)
    await user.type(screen.getByRole('searchbox', { name: '搜索人物与记忆' }), '设计')
    world.report(upgrading)
    expect(await screen.findByRole('progressbar')).toHaveAttribute('aria-valuenow', '42')
    expect(screen.getByText(/现在退出的话，下次要从头再来/)).toBeVisible()
    world.report(connected)
    await waitFor(() => expect(screen.queryByRole('progressbar')).not.toBeInTheDocument())
    expect(screen.getByRole('searchbox', { name: '搜索人物与记忆' })).toHaveValue('设计')
  })

  test('but not while it restarts, which takes seconds', async () => {
    const { world } = await renderWithMock(<MainWindow />)
    world.report(upgrading)
    await screen.findByRole('progressbar')
    world.report({ issues: [{ kind: IssueKind.HUB_PROCESS, actions: [IssueAction.RELAUNCH] }], hub: { phase: HubPhase.RESTARTING, attempt: 1 } })
    await waitFor(() => expect(screen.queryByRole('progressbar')).not.toBeInTheDocument())
    expect(screen.queryByText('Amai Hub 没有运行')).not.toBeInTheDocument()
  })
})
