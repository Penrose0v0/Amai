import { Code, ConnectError } from '@connectrpc/connect'
import { fireEvent, screen, waitFor } from '@testing-library/react'
import type { UserEvent } from '@testing-library/user-event'
import { describe, expect, test } from 'vitest'
import { NodeService, RecordingState } from '@/gen/amai/node/v1/node_pb'
import { ModelSource, SettingsService } from '@/gen/amai/v1/settings_pb'
import { useLocale } from '@/lib/i18n'
import { call } from '@/lib/rpc'
import { renderWithMock } from '@/test/render'
import { choose, fill, section } from '../settings/shared/testing'
import { OnboardingWindow } from './onboarding-window'

/** 与真的窗口一样，语言变了整棵树重新渲染。 */
function Page() {
  useLocale()
  return <OnboardingWindow />
}

const open = (params: Record<string, string> = {}) => renderWithMock(<Page />, { onboarding: '1', ...params })
const hub = async () => (await call(SettingsService.method.getSettings, {})).settings!
const press = async (user: UserEvent, name: string) => user.click(await screen.findByRole('button', { name }))
const at = (title: string) => screen.findByRole('heading', { level: 1, name: title })
const nextButton = () => screen.getByRole('button', { name: '下一步' })

/** 从第一步走到某一步，途中什么也不选。 */
async function goTo(user: UserEvent, title: string) {
  while (!screen.queryByRole('heading', { level: 1, name: title })) {
    await press(user, screen.queryByRole('button', { name: '稍后设置' }) ? '稍后设置' : '下一步')
    await waitFor(() => expect(screen.queryByRole('button', { name: '稍后设置' })?.hasAttribute('disabled') ?? false).toBe(false))
  }
}

describe('steps', () => {
  test('lead from the language to the start of recording, and nothing is recorded before', async () => {
    const { user, world } = await open()
    await at('欢迎使用 Amai')
    expect(screen.queryByRole('button', { name: '上一步' })).toBeNull()
    expect(screen.getByRole('progressbar', { name: '首次使用引导' })).toHaveAttribute('aria-valuetext', '第 1 步，共 6 步')

    await press(user, '下一步')
    expect(await at('Amai 会记录什么')).toHaveFocus()
    expect(await screen.findByText(/^每 10 秒看一次屏幕上的窗口.*最多 72 小时/)).toBeVisible()
    expect(screen.getByText(/^屏幕记录与记忆都保存在本机。/)).toBeVisible()
    await press(user, '下一步')
    await at('权限')
    await press(user, '上一步')
    await at('Amai 会记录什么')

    await goTo(user, '选择记忆模型')
    await press(user, '稍后设置')
    await at('Amai Agent（可选）')
    await press(user, '下一步')
    await at('准备好了')
    expect(screen.getByRole('progressbar')).toHaveAttribute('aria-valuetext', '第 6 步，共 6 步')
    expect(world.node.value).toMatchObject({ onboardingRequired: true, recording: RecordingState.PAUSED })

    await press(user, '开始记录')
    await waitFor(() => expect(world.node.value).toMatchObject({ onboardingRequired: false, recording: RecordingState.RUNNING }))
  })

  test('of a device that uses a hub elsewhere leave out what is set up over there', async () => {
    const { user } = await open({ remote: '1' })
    await at('欢迎使用 Amai')
    expect(screen.getByRole('progressbar')).toHaveAttribute('aria-valuetext', '第 1 步，共 5 步')
    expect(screen.getByText('Demo Hub')).toBeVisible()
    expect(screen.queryByText('记忆语言')).toBeNull()
    expect(screen.queryByRole('button', { name: '连接…' })).toBeNull()
    await press(user, '下一步')
    expect(await screen.findByText(/经加密的连接直接存到「Demo Hub」/)).toBeVisible()
    // 模型在那台设备上选，后面没有这一步。
    expect(screen.getByText(/^「Demo Hub」上的 Amai 把屏幕记录整理成/)).toBeVisible()
    expect(screen.queryByText(/后面选的模型/)).toBeNull()
    await press(user, '下一步')
    await at('权限')
    await press(user, '下一步')
    // 每台设备自己选用哪个 Agent。
    await at('Amai Agent（可选）')
    await press(user, '下一步')
    await at('准备好了')
    expect(screen.getByText('由「Demo Hub」上的 Amai 整理，在两台 Mac 上都可以查看。')).toBeVisible()
    expect(screen.queryByText(/打开对话；先选中文字再打开/)).toBeNull()
  })

  test('on Windows ask for no permission', async () => {
    const { user } = await open({ platform: 'windows' })
    await waitFor(() => expect(screen.getByRole('progressbar')).toHaveAttribute('aria-valuetext', '第 1 步，共 5 步'))
    await press(user, '下一步')
    await at('Amai 会记录什么')
    await press(user, '下一步')
    await at('选择记忆模型')
    await goTo(user, '准备好了')
    expect(screen.queryByText(/还没有屏幕录制权限/)).toBeNull()
  })

  test('go on where they stopped after the window was closed or Amai restarted', async () => {
    const first = await open()
    await goTo(first.user, 'Amai Agent（可选）')
    first.unmount()

    const { user } = await open()
    await at('Amai Agent（可选）')
    await press(user, '上一步')
    await at('选择记忆模型')
    // 已经选过稍后设置，不用再选一次。
    expect(nextButton()).toBeEnabled()
  })
})

describe('language', () => {
  test('of the interface changes at once', async () => {
    const { user } = await open()
    await choose(user, '界面语言', 'English')
    await at('Welcome to Amai')
    expect(screen.getByRole('button', { name: 'Next' })).toBeEnabled()
  })

  test('of the memories is saved in the hub', async () => {
    const { user } = await open()
    await waitFor(() => expect(screen.getByRole('combobox', { name: '记忆语言' })).toHaveTextContent('简体中文'))
    await choose(user, '记忆语言', '日本語')
    await waitFor(async () => expect((await hub()).memoryLanguage).toBe('ja'))
  })
})

describe('permissions', () => {
  test('update by themselves; recording starts after a restart', async () => {
    const { user, world } = await open()
    await goTo(user, '权限')
    expect(section('必需')).toHaveTextContent('在系统设置的「屏幕与系统音频录制」里打开 Amai 的开关')
    await user.click(screen.getAllByRole('button', { name: '系统设置…' })[1]!)
    await waitFor(() => expect(world.opened).toEqual(['permission:ACCESSIBILITY']))

    await user.click(screen.getAllByRole('button', { name: '授权' })[0]!)
    await waitFor(() => expect(section('必需')).toHaveTextContent('已授权'))
    expect(section('必需')).toHaveTextContent('已经授权，完成设置时 Amai 会重新启动一次。')
    expect(screen.getAllByRole('button', { name: '授权' })).toHaveLength(1)

    await goTo(user, '准备好了')
    expect(screen.queryByText(/还没有屏幕录制权限/)).toBeNull()
    expect(screen.getByText('为了让刚才的设置生效，Amai 会重新启动一次。')).toBeVisible()
    await press(user, '开始记录并重新启动')
    expect(await screen.findByRole('button', { name: '正在重新启动…' })).toBeDisabled()
  })

  test('can be given later, and the last step says so', async () => {
    const { user } = await open()
    await goTo(user, '准备好了')
    expect(screen.getByText(/^还没有屏幕录制权限。可以先完成设置/)).toBeVisible()
    expect(screen.getByRole('button', { name: '开始记录' })).toBeEnabled()
  })

  test('that cannot be asked for are reported', async () => {
    const { user, world } = await open()
    world.fail(NodeService.method.requestPermission, new ConnectError('no', Code.Internal))
    await goTo(user, '权限')
    await user.click(screen.getAllByRole('button', { name: '授权' })[0]!)
    expect(await screen.findByRole('alert')).toHaveTextContent('出错了，请重试。')
  })
})

describe('memory model', () => {
  test('is chosen by the user: nothing is preselected, and choosing one also turns generation on', async () => {
    const { user } = await open()
    await call(SettingsService.method.updateSettings, { settings: { memoryGenerationEnabled: false }, updateMask: { paths: ['memory_generation_enabled'] } })
    await goTo(user, '选择记忆模型')
    expect(await screen.findByRole('combobox', { name: '来源' })).toHaveTextContent('请选择')
    expect(nextButton()).toBeDisabled()

    await choose(user, '来源', 'API Key 或模型服务（Anthropic / OpenAI 兼容）')
    await choose(user, '提供商', 'OpenAI')
    await fill(user, 'API 地址', 'http://localhost:11434/v1')
    await fill(user, '模型', 'llama-example')
    expect(nextButton()).toBeDisabled()
    await press(user, '保存并应用')
    await waitFor(() => expect(nextButton()).toBeEnabled())
    expect(await hub()).toMatchObject({ memoryGenerationEnabled: true, memoryModel: { source: ModelSource.API_KEY } })
    expect(screen.queryByRole('button', { name: '稍后设置' })).toBeNull()

    await goTo(user, '准备好了')
    expect(screen.getByText(/大约每 20 分钟把新的屏幕记录整理成活动记录/)).toBeVisible()
  })

  test('set up later turns generation off', async () => {
    const { user } = await open()
    await goTo(user, '选择记忆模型')
    expect((await hub()).memoryGenerationEnabled).toBe(true)
    await press(user, '稍后设置')
    await at('Amai Agent（可选）')
    expect((await hub()).memoryGenerationEnabled).toBe(false)
    await goTo(user, '准备好了')
    expect(screen.getByText(/^还没有选择记忆模型，Amai 会先只保存屏幕记录。/)).toBeVisible()
  })

  test('a hub that cannot be reached is reported, but does not keep Amai from recording', async () => {
    const { user, world } = await open()
    await goTo(user, '选择记忆模型')
    world.fail(SettingsService.method.updateSettings, new ConnectError('no', Code.Internal))
    await press(user, '稍后设置')
    expect(await screen.findByRole('alert')).toHaveTextContent('保存配置失败：出错了，请重试。')
    await at('选择记忆模型')
    await press(user, '下一步')
    await at('Amai Agent（可选）')
    await goTo(user, '准备好了')
    expect(screen.getByText(/^还没有选择记忆模型/)).toBeVisible()
  })
})

describe('return', () => {
  test('is the main button of the window, unless a control or the form of the step needs it', async () => {
    const { user } = await open()
    await at('欢迎使用 Amai')
    // 焦点在按钮上时按的是那个按钮。
    screen.getByRole('button', { name: '连接…' }).focus()
    fireEvent.keyDown(document.activeElement!, { key: 'Enter' })
    await at('欢迎使用 Amai')

    screen.getByRole('heading', { level: 1 }).focus()
    await user.keyboard('{Enter}')
    await at('Amai 会记录什么')
    await user.keyboard('{Enter}')
    await at('权限')
    await user.keyboard('{Enter}')
    await at('选择记忆模型')
    await press(user, '稍后设置')
    await at('Amai Agent（可选）')
    await user.keyboard('{Enter}')
    await at('准备好了')
  })
})

describe('the agent', () => {
  test('is optional: installing it here goes on to what it uses and may read', async () => {
    const { user } = await open()
    await goTo(user, 'Amai Agent（可选）')
    await screen.findByRole('region', { name: 'Amai Agent' })
    expect(screen.queryByRole('region', { name: '执行层' })).toBeNull()
    await press(user, '安装')
    expect(await screen.findByRole('region', { name: '执行层' })).toBeVisible()
    expect(await screen.findByRole('button', { name: '保存并应用' })).toBeEnabled()
    expect(screen.queryByRole('region', { name: '设备操控' })).toBeNull()
    await press(user, '下一步')
    expect(await screen.findByText('按 ⇧⌘Space 打开对话；先选中文字再打开，可以翻译、润色或解释。它也能替你执行任务，需要批准的操作会在对话里问你。')).toBeVisible()
  })
})

describe('finishing', () => {
  test('that fails can be tried again', async () => {
    const { user, world } = await open()
    await goTo(user, '准备好了')
    world.fail(NodeService.method.finishOnboarding, new ConnectError('no', Code.Internal))
    await press(user, '开始记录')
    expect(await screen.findByRole('alert')).toHaveTextContent('出错了，请重试。')
    expect(localStorage.getItem('amai.onboarding')).toBe('done later')
    world.recover(NodeService.method.finishOnboarding)
    await press(user, '开始记录')
    await waitFor(() => expect(world.node.value.onboardingRequired).toBe(false))
    expect(localStorage.getItem('amai.onboarding')).toBeNull()
  })
})
