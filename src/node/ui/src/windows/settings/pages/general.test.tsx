import { Code, ConnectError } from '@connectrpc/connect'
import { fireEvent, screen, waitFor, within } from '@testing-library/react'
import { describe, expect, test } from 'vitest'
import { HubFailure, HubPhase, IssueAction, IssueKind, NodeService, OpenAtLogin, RecordingState } from '@/gen/amai/node/v1/node_pb'
import { SettingsService } from '@/gen/amai/v1/settings_pb'
import { call } from '@/lib/rpc'
import { renderWithMock } from '@/test/render'
import { choose, section } from '../shared/testing'
import GeneralPage from './general'

const memoryLanguage = async () => (await call(SettingsService.method.getSettings, {})).settings?.memoryLanguage

describe('recording', () => {
  test('can be paused and resumed', async () => {
    const { user, world } = await renderWithMock(<GeneralPage />)
    await user.click(await screen.findByRole('button', { name: '暂停' }))
    expect(await screen.findByText('已暂停')).toBeInTheDocument()
    expect(world.node.value.recording).toBe(RecordingState.PAUSED)
    await user.click(screen.getByRole('button', { name: '继续' }))
    expect(await screen.findByText('正在记录')).toBeInTheDocument()
  })

  test('cannot be changed while it is still starting, or before old data has been migrated', async () => {
    const { world } = await renderWithMock(<GeneralPage />)
    world.report({ recording: { state: RecordingState.UNSPECIFIED } })
    expect(await screen.findByText('正在启动')).toBeInTheDocument()
    expect(screen.getByRole('button', { name: '暂停' })).toBeDisabled()
    world.report({ recording: { state: RecordingState.PAUSED }, hub: { phase: HubPhase.FAILED, failure: HubFailure.LEGACY_DATA } })
    await waitFor(() => expect(screen.getByRole('button', { name: '继续' })).toBeDisabled())
  })

  test('says why it does not start by itself when the exclusions cannot be read, and leaves the decision to the user', async () => {
    const { user, world } = await renderWithMock(<GeneralPage />)
    const config = { kind: IssueKind.CONFIG, actions: [IssueAction.REVEAL_CONFIG] }
    world.report({ recording: { state: RecordingState.PAUSED }, issues: [{ ...config, configProblems: [{ item: 'exclusions' }] }] })
    expect(await screen.findByText('配置文件里有不能用的值，已使用默认值：exclusions')).toBeInTheDocument()
    expect(screen.getByText('其余的设置照常使用，原文件没有改动。')).toBeInTheDocument()
    expect(screen.getByText(/所以 Amai 不会自动开始记录/)).toBeInTheDocument()
    expect(screen.getByRole('button', { name: '继续' })).toBeEnabled()
    await user.click(screen.getByRole('button', { name: '显示配置文件' }))
    await waitFor(() => expect(world.opened).toEqual(['folder:CONFIG']))

    // 用户自己开始之后：说清楚哪些排除没有生效。
    world.report({ recording: { state: RecordingState.RUNNING }, issues: [{ ...config, configProblems: [{ item: 'config.json' }] }] })
    expect(await screen.findByText('配置文件读不出来，全部使用了默认值。')).toBeInTheDocument()
    expect(screen.getByText('现在按默认的名单排除：你在配置文件里另外排除的应用与窗口仍然会被记录。')).toBeInTheDocument()

    // 与排除无关的项：不影响记录，只说明用了默认值。
    world.report({ issues: [{ ...config, configProblems: [{ item: 'screen.interval' }] }] })
    expect(await screen.findByText('配置文件里有不能用的值，已使用默认值：screen.interval')).toBeInTheDocument()
    expect(screen.queryByText(/按默认的名单排除/)).not.toBeInTheDocument()
  })

  test('a change that did not go through is reported', async () => {
    const { user, world } = await renderWithMock(<GeneralPage />)
    world.fail(NodeService.method.setRecording, new ConnectError('stopped', Code.Internal))
    await user.click(await screen.findByRole('button', { name: '暂停' }))
    expect(await within(section('记录')).findByRole('alert')).toHaveTextContent('出错了，请重试。')
    expect(screen.getByText('正在记录')).toBeInTheDocument()

    // 已经停下，只是没有记住：说清楚下次会怎样。
    world.report({ recording: { state: RecordingState.PAUSED } })
    await waitFor(() => expect(within(section('记录')).getByRole('alert')).toHaveTextContent('下次打开 Amai 时会恢复记录'))
  })
})

describe('opening at login', () => {
  const toggle = () => screen.getByRole('switch', { name: '登录时自动打开 Amai' })

  test('turns on and off', async () => {
    const { user } = await renderWithMock(<GeneralPage />)
    await waitFor(() => expect(toggle()).toBeEnabled())
    expect(toggle()).not.toBeChecked()
    await user.click(toggle())
    await waitFor(() => expect(toggle()).toBeEnabled())
    expect(toggle()).toBeChecked()
    await user.click(toggle())
    await waitFor(() => expect(toggle()).not.toBeChecked())
  })

  test('says when the system still has to allow it, which is not a failure', async () => {
    const { user, world } = await renderWithMock(<GeneralPage />)
    world.loginItem.needsApproval = true
    await waitFor(() => expect(toggle()).toBeEnabled())
    await user.click(toggle())
    expect(await screen.findByText('macOS 还没有允许：请在系统设置的「登录项」里打开 Amai。')).toBeInTheDocument()
    await user.click(within(section('启动')).getByRole('button', { name: '打开系统设置' }))
    await waitFor(() => expect(world.opened).toEqual(['login items']))
    expect(toggle()).toBeChecked()
    expect(within(section('启动')).queryByRole('alert')).not.toBeInTheDocument()
  })

  test('shows the reason the system gave, and what the system has now', async () => {
    const { user, world } = await renderWithMock(<GeneralPage />)
    world.fail(NodeService.method.updatePreferences, new ConnectError('Operation not permitted', Code.Internal))
    await waitFor(() => expect(toggle()).toBeEnabled())
    await user.click(toggle())
    expect(await screen.findByText('没有改成功：Operation not permitted')).toBeInTheDocument()
    expect(toggle()).not.toBeChecked()
    // 再试一次成功之后不留着上次的原因。
    world.recover(NodeService.method.updatePreferences)
    await user.click(toggle())
    await waitFor(() => expect(toggle()).toBeChecked())
    expect(screen.queryByText(/没有改成功/)).not.toBeInTheDocument()
  })

  test('follows a change made in the system settings when the window comes back', async () => {
    const { world } = await renderWithMock(<GeneralPage />)
    await waitFor(() => expect(toggle()).toBeEnabled())
    world.loginItem.state = OpenAtLogin.ON
    fireEvent.focus(window)
    await waitFor(() => expect(toggle()).toBeChecked())
  })

  test('is not offered for a copy that cannot be registered', async () => {
    const { world } = await renderWithMock(<GeneralPage />)
    world.loginItem.state = OpenAtLogin.UNAVAILABLE
    fireEvent.focus(window)
    expect(await screen.findByText(/这份 Amai 不能登记为登录项/)).toBeInTheDocument()
    expect(toggle()).toBeDisabled()
  })
})

describe('languages', () => {
  test('the interface changes at once', async () => {
    const { user } = await renderWithMock(<GeneralPage />)
    await waitFor(() => expect(screen.getByRole('combobox', { name: '界面语言' })).toBeEnabled())
    await choose(user, '界面语言', 'English')
    // 这个页面没有放在订阅语言的根组件里，重新画一次就换。
    await waitFor(() => expect(document.documentElement.lang).toBe('en'))
    expect((await call(NodeService.method.getPreferences, {})).preferences?.locale).toBe('en')
  })

  test('the memory language is saved on the Hub, also when it was just changed elsewhere', async () => {
    const { user, world } = await renderWithMock(<GeneralPage />)
    await waitFor(() => expect(screen.getByRole('combobox', { name: '记忆语言' })).toBeEnabled())
    // 每次写入之前，另一台设备抢先改了别的设置。
    let raced = false
    world.adjust(SettingsService.method.getSettings, (reply) => {
      if (!raced) reply.version -= 1n
      raced = true
    })
    await choose(user, '记忆语言', '日本語')
    await waitFor(async () => expect(await memoryLanguage()).toBe('ja'))
    expect(screen.getByRole('combobox', { name: '记忆语言' })).toHaveTextContent('日本語')
    expect(within(section('语言')).queryByRole('alert')).not.toBeInTheDocument()
  })

  test('the memory language goes back when it was not saved', async () => {
    const { user, world } = await renderWithMock(<GeneralPage />)
    await waitFor(() => expect(screen.getByRole('combobox', { name: '记忆语言' })).toBeEnabled())
    world.fail(SettingsService.method.updateSettings, new ConnectError('disk full', Code.Internal))
    await choose(user, '记忆语言', 'English')
    expect(await screen.findByText('保存配置失败：出错了，请重试。')).toBeInTheDocument()
    expect(screen.getByRole('combobox', { name: '记忆语言' })).toHaveTextContent('简体中文')
    expect(await memoryLanguage()).toBe('zh-Hans')
  })

  test('without the Hub the memory language is unknown, and it comes back with the Hub', async () => {
    const { world } = await renderWithMock(<GeneralPage />, { offline: '1' })
    expect(await screen.findByText('暂时连不上 Amai Hub，连上之后会自动恢复。', {}, { timeout: 5000 })).toBeInTheDocument()
    const language = screen.getByRole('combobox', { name: '记忆语言' })
    expect(language).toBeDisabled()
    expect(language).toHaveTextContent('—')
    world.setReachable(true)
    await waitFor(() => expect(language).toHaveTextContent('简体中文'))
    expect(language).toBeEnabled()
  }, 10_000)
})

describe('markdown export', () => {
  test('shows where the files are and when they were last written', async () => {
    const { user, world } = await renderWithMock(<GeneralPage />)
    expect(await screen.findByText('~/Library/Application Support/Amai/memory')).toBeInTheDocument()
    expect(within(section('Markdown 导出')).getByText('2026年12月4日 17:53')).toBeInTheDocument()
    await user.click(screen.getByRole('button', { name: '在访达中显示: 位置' }))
    await waitFor(() => expect(world.opened).toEqual(['folder:MEMORY']))
  })

  test('nothing exported yet', async () => {
    await renderWithMock(<GeneralPage />, { scale: 'empty' })
    expect(await within(section('Markdown 导出')).findByText('尚无')).toBeInTheDocument()
  })

  test('happens on the other device when the Hub is there', async () => {
    await renderWithMock(<GeneralPage />, { remote: '1' })
    expect(await screen.findByText('在「Demo Hub」上')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /在访达中显示/ })).not.toBeInTheDocument()
    expect(screen.getByText('记忆语言保存在「Demo Hub」上，对连接它的所有设备生效。')).toBeInTheDocument()
  })
})
