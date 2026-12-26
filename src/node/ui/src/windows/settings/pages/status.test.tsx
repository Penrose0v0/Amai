import { Code, ConnectError } from '@connectrpc/connect'
import { screen, waitFor, within } from '@testing-library/react'
import { describe, expect, test } from 'vitest'
import { HubFailure, HubPhase, IssueAction, IssueKind, NodeService, PermissionKind, PermissionState, RecordingState } from '@/gen/amai/node/v1/node_pb'
import { ModelAccountService } from '@/gen/amai/v1/model_accounts_pb'
import { ModelProvider, ModelSource, SettingsService } from '@/gen/amai/v1/settings_pb'
import { MemoryEngineReadiness, StatusService } from '@/gen/amai/v1/status_pb'
import type { MockWorld } from '@/mock/world'
import { renderWithMock } from '@/test/render'
import { section } from '../shared/testing'
import StatusPage from './status'

/** 一段里的「名称：取值」。 */
function value(sectionName: string, label: string): Promise<HTMLElement> {
  return waitFor(() => {
    const name = within(section(sectionName)).getByText(label, { selector: 'span' })
    return name.parentElement!.nextElementSibling as HTMLElement
  })
}

const setRecording = (world: MockWorld, recording: RecordingState) => world.node.set({ ...world.node.value, recording })

describe('screen capture', () => {
  const capture = '屏幕采集'

  test('shows the counts and the pace', async () => {
    await renderWithMock(<StatusPage />)
    expect(await value(capture, '状态')).toHaveTextContent('正在记录')
    expect(await value(capture, '已截图')).toHaveTextContent('4,962（其中画面重复 3,120）')
    expect(await value(capture, '显示器')).toHaveTextContent('2 块')
    expect(await value(capture, '跳过')).toHaveTextContent('214')
    expect(await value(capture, '失败')).toHaveTextContent('0')
    expect(await value(capture, '上次截图')).toHaveTextContent('17:59:54')
    expect(await value(capture, '应用切换')).toHaveTextContent('402')
    expect(await value(capture, '原始数据缓冲')).toHaveTextContent('5.4 MB')
    expect(await value(capture, '等待识别文字')).toHaveTextContent('1 条')
    expect(await value(capture, '电源档位')).toHaveTextContent('平衡 · 间隔 10 秒')
    expect(await value(capture, '屏幕录制权限')).toHaveTextContent('已授权')
    for (const absent of ['上次错误', '系统']) expect(within(section(capture)).queryByText(absent)).not.toBeInTheDocument()
  })

  test('follows the state without being asked', async () => {
    const { world } = await renderWithMock(<StatusPage />)
    await value(capture, '状态')
    world.report({ recording: { state: RecordingState.RUNNING, systemBlocked: true } })
    expect(await value(capture, '系统')).toHaveTextContent('睡眠或锁屏，暂不截图')
    world.report({ recording: { state: RecordingState.FAILING, systemBlocked: false } })
    world.adjust(NodeService.method.getCaptureMetrics, ({ metrics }) => {
      metrics!.failures = 7n
      metrics!.lastError = 'timeout'
    })
    await waitFor(async () => expect(await value(capture, '状态')).toHaveTextContent('截图连续失败'))
    // 计数每两秒读一次。
    await waitFor(async () => expect(await value(capture, '上次错误')).toHaveTextContent('timeout'), { timeout: 4000 })
    expect(await value(capture, '失败')).toHaveTextContent('7')
  })

  test('has no interval while paused', async () => {
    const { world, client } = await renderWithMock(<StatusPage />)
    await value(capture, '状态')
    setRecording(world, RecordingState.PAUSED)
    await client.invalidateQueries()
    await waitFor(async () => expect(await value(capture, '状态')).toHaveTextContent('已暂停'))
    await waitFor(async () => expect((await value(capture, '电源档位')).textContent).toBe('暂停'))
  })

  test('mentions the permission only where one is needed', async () => {
    const { world } = await renderWithMock(<StatusPage />)
    await value(capture, '状态')
    world.report({ permissions: [{ kind: PermissionKind.SCREEN_RECORDING, state: PermissionState.NOT_GRANTED }] })
    await waitFor(async () => expect(await value(capture, '屏幕录制权限')).toHaveTextContent('未授权'))
    world.report({ permissions: [{ kind: PermissionKind.SCREEN_RECORDING, state: PermissionState.NOT_REQUIRED }] })
    await waitFor(() => expect(screen.queryByText('屏幕录制权限')).not.toBeInTheDocument())
  })

  test('says so while the counts cannot be read', async () => {
    const { world, client } = await renderWithMock(<StatusPage />)
    expect(screen.getByText('正在启动…')).toBeInTheDocument()
    await value(capture, '状态')
    world.fail(NodeService.method.getCaptureMetrics, new ConnectError('no', Code.Internal))
    await client.resetQueries()
    expect(await within(section(capture)).findByRole('alert')).toHaveTextContent('出错了，请重试。')
    world.recover(NodeService.method.getCaptureMetrics)
    await client.invalidateQueries()
    expect(await value(capture, '状态')).toHaveTextContent('正在记录')
  })
})

describe('issues', () => {
  test('are listed with what can be done, except opening this page', async () => {
    const { user, world } = await renderWithMock(<StatusPage />)
    await value('屏幕采集', '状态')
    expect(screen.queryByRole('region', { name: '需要注意' })).not.toBeInTheDocument()
    world.report({
      issues: [
        { kind: IssueKind.CAPTURE_FAILING, actions: [IssueAction.OPEN_STATUS], detail: 'timeout' },
        { kind: IssueKind.HUB_PROCESS, actions: [IssueAction.RELAUNCH] },
      ],
      hub: { phase: HubPhase.FAILED, failure: HubFailure.DATABASE_IN_USE },
    })
    const issues = within(await screen.findByRole('region', { name: '需要注意' }))
    expect(issues.getByText('截图连续失败（timeout），稍后会自动重试')).toBeInTheDocument()
    expect(issues.getByText(/主数据库正被其他程序使用/)).toBeInTheDocument()
    expect(issues.getAllByRole('button').map((button) => button.textContent)).toEqual(['重新启动 Amai'])
    await user.click(issues.getByRole('button', { name: '重新启动 Amai' }))
    await waitFor(() => expect(world.opened).toEqual(['relaunch']))
    expect(await value('Amai Hub', '连接')).toHaveTextContent('没有运行')
  })

  test('show how far the database upgrade is', async () => {
    const { world } = await renderWithMock(<StatusPage />)
    await value('屏幕采集', '状态')
    world.report({ issues: [{ kind: IssueKind.HUB_PROCESS }], hub: { phase: HubPhase.UPGRADING_DATABASE, progressPercent: 42 } })
    expect(await screen.findByRole('progressbar')).toHaveAttribute('aria-valuenow', '42')
    expect(await value('Amai Hub', '连接')).toHaveTextContent('正在升级数据库…')
  })
})

describe('the hub', () => {
  const hub = 'Amai Hub'

  test('on this device, with nothing waiting', async () => {
    await renderWithMock(<StatusPage />)
    expect(await value(hub, '连接')).toHaveTextContent('已连接')
    expect(await value(hub, '位置')).toHaveTextContent('这台 Mac')
    expect(await value(hub, '版本')).toHaveTextContent('0.5.0')
    expect(await value(hub, '等待保存的记录')).toHaveTextContent('没有')
    expect(await value(hub, '上次保存')).toHaveTextContent('2026年12月4日 17:59:56')
    expect(within(section(hub)).queryByText('没有保存的记录')).not.toBeInTheDocument()
  })

  test('elsewhere and out of reach: what waits here, and trying again', async () => {
    const { user, world } = await renderWithMock(<StatusPage />, { remote: '1' })
    await value(hub, '连接')
    world.setReachable(false)
    world.report({ outbox: { pending: 37n, pendingBytes: 1_834_512n, dropped: 2n } })
    await waitFor(async () => expect(await value(hub, '连接')).toHaveTextContent('连不上'))
    expect(await value(hub, '位置')).toHaveTextContent('Demo Hub · 192.0.2.10:7419')
    expect(await value(hub, '等待保存的记录')).toHaveTextContent('37 条 · 1.8 MB')
    expect(await value(hub, '没有保存的记录')).toHaveTextContent('2 条')
    await user.click(within(section(hub)).getByRole('button', { name: '重试' }))
    await waitFor(async () => expect(await value(hub, '连接')).toHaveTextContent('已连接'))
    expect(within(section(hub)).queryByRole('button')).not.toBeInTheDocument()
    // 导出在那台设备上。
    expect(screen.queryByRole('region', { name: 'Markdown 导出' })).not.toBeInTheDocument()
  })

  test('says since when records are waiting', async () => {
    await renderWithMock(<StatusPage />, { offline: '1' })
    await value(hub, '连接')
    expect(within(section(hub)).getByText('最早的一条：2026年12月4日 17:35')).toBeInTheDocument()
  })
})

test('shows what the store holds and when the files were last exported', async () => {
  await renderWithMock(<StatusPage />)
  expect(await value('感知数据', '已保存')).toHaveTextContent(/^记录 [\d,]+ 条 · 文字 [\d,]+ 份$/)
  expect(await value('感知数据', '占用空间')).toHaveTextContent(/[KMG]B$/)
  expect(await value('感知数据', '最新一条')).toHaveTextContent(/^2026年12月4日 \d+:\d\d:\d\d$/)
  expect(await value('Markdown 导出', '文件上次修改')).toHaveTextContent('2026年12月4日 17:53:00')
})

test('nothing has been exported yet', async () => {
  await renderWithMock(<StatusPage />, { scale: 'empty' })
  await waitFor(async () => expect(await value('Markdown 导出', '文件上次修改')).toHaveTextContent('尚无'))
})

describe('memory generation', () => {
  const generation = '记忆生成'

  test('shows the model, how far it got and what it did', async () => {
    const { world, client } = await renderWithMock(<StatusPage />)
    world.adjust(SettingsService.method.getSettings, ({ settings }) => {
      Object.assign(settings!.memoryModel!, { source: ModelSource.API_KEY, provider: ModelProvider.ANTHROPIC, anthropicModel: 'example-large' })
    })
    world.adjust(StatusService.method.getStatus, ({ memoryGeneration }) => {
      Object.assign(memoryGeneration!, { engineReadiness: MemoryEngineReadiness.READY, fallbackRuns: 3, consecutiveFailures: 2 })
    })
    await client.invalidateQueries()
    await waitFor(async () => expect(await value(generation, '记忆模型')).toHaveTextContent('API Key · Anthropic · example-large'))
    expect(await value(generation, '状态')).toHaveTextContent('运行中')
    expect(await value(generation, '已整理到')).toHaveTextContent('2026年12月4日 17:00')
    expect(await value(generation, '最近一次运行')).toHaveTextContent('2026年12月4日 17:15:00')
    expect(await value(generation, '本次启动累计')).toHaveTextContent('模型运行 12 次 · 占位时间线 3 次')
    expect(await value(generation, '连续失败')).toHaveTextContent('2')
  })

  test.each([
    [{ enabled: false }, '未开启'],
    [{ engineReadiness: MemoryEngineReadiness.NOT_CONFIGURED }, '还没有选择记忆模型'],
    [{ engineReadiness: MemoryEngineReadiness.CLOUD_NOT_CONFIRMED }, '等待确认发送范围'],
    [{ engineReadiness: MemoryEngineReadiness.UNAVAILABLE }, '记忆模型不可用'],
  ])('names the state %o', async (change, name) => {
    const { world, client } = await renderWithMock(<StatusPage />)
    world.adjust(StatusService.method.getStatus, ({ memoryGeneration }) => {
      Object.assign(memoryGeneration!, change)
    })
    await client.invalidateQueries()
    await waitFor(async () => expect(await value(generation, '状态')).toHaveTextContent(name))
  })

  test('shows the ChatGPT account while the plan is in use', async () => {
    const { world, client } = await renderWithMock(<StatusPage />)
    world.adjust(SettingsService.method.getSettings, ({ settings }) => {
      Object.assign(settings!.memoryModel!, { source: ModelSource.CHATGPT_PLAN, chatgptModel: '' })
    })
    world.adjust(ModelAccountService.method.getChatGPTAccount, ({ account }) => {
      Object.assign(account!, { signedIn: true, email: 'demo@example.com', planUsageGranted: false })
    })
    await client.invalidateQueries()
    await waitFor(async () => expect(await value(generation, 'ChatGPT')).toHaveTextContent('已登录 demo@example.com · 未授予套餐用量'))
    expect(await value(generation, '记忆模型')).toHaveTextContent('Using ChatGPT plan · 未选择模型')
  })
})

test('without a hub the device still says how capture is doing', { timeout: 10_000 }, async () => {
  const { world } = await renderWithMock(<StatusPage />, { offline: '1' })
  expect(await value('屏幕采集', '状态')).toHaveTextContent('正在记录')
  for (const name of ['感知数据', '记忆生成']) {
    expect(await within(await screen.findByRole('region', { name }, { timeout: 6000 })).findByRole('alert')).toHaveTextContent('暂时连不上 Amai Hub，连上之后会自动恢复。')
  }
  world.setReachable(true)
  expect(await value('感知数据', '已保存')).toBeInTheDocument()
  expect(await value('记忆生成', '状态')).toBeInTheDocument()
})
