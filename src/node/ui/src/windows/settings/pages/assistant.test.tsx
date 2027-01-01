import { create } from '@bufbuild/protobuf'
import { Code, ConnectError } from '@connectrpc/connect'
import { fireEvent, screen, waitFor, within } from '@testing-library/react'
import type { UserEvent } from '@testing-library/user-event'
import { beforeEach, describe, expect, test, vi } from 'vitest'
import { AgentProblemKind, AgentProblemSchema, AgentService, AgentStatus, MemoryLinkStatus } from '@/gen/amai/node/v1/agent_pb'
import { AssistantService, DeleteAllConversationsResponseSchema, type DeleteAllConversationsResponse } from '@/gen/amai/node/v1/assistant_pb'
import { NodeService, PermissionKind, PermissionState } from '@/gen/amai/node/v1/node_pb'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { DeviceCapability, DeviceControlService, DeviceGrantMode } from '@/gen/amai/v1/device_control_pb'
import { PrivacyService } from '@/gen/amai/v1/privacy_pb'
import { SecretName, SettingsService } from '@/gen/amai/v1/settings_pb'
import { AGENT_PRINCIPAL } from '@/lib/agent'
import { backend } from '@/lib/backend'
import { call, scopeKey } from '@/lib/rpc'
import { renderWithMock } from '@/test/render'
import { choose, fill, section } from '../shared/testing'
import AssistantSettings from './assistant'
import { AgentSetup } from './assistant/agent-setup'

const hub = async () => (await call(SettingsService.method.getSettings, {})).settings!
/** Agent 的授权，写成 `范围: 等级`。 */
const access = async () => {
  const { grants } = await call(PrivacyService.method.listGrants, {})
  return Object.fromEntries(grants.filter(({ principal }) => principal === AGENT_PRINCIPAL).map(({ scope, maxLevel }) => [scope, PrivacyLevel[maxLevel]]))
}
const press = async (user: UserEvent, name: string, container?: HTMLElement) => user.click(await (container ? within(container) : screen).findByRole('button', { name }))
const confirmation = (name: string) => screen.findByRole('alertdialog', { name })
const AGENT = 'Amai Agent'

beforeEach(() => {
  vi.spyOn(console, 'error').mockImplementation((...args) => {
    throw new Error(args.map(String).join(' '))
  })
})

describe('which agent is used', () => {
  test('one can be installed on this device', async () => {
    const { user, world } = await renderWithMock(<AgentSetup />, { agent: 'none' })
    expect(await screen.findByText('在后台运行，登录 macOS 时自动启动。')).toBeVisible()
    expect(screen.queryByRole('region', { name: '个人记忆' })).toBeNull()
    world.agent.refuse({ kind: AgentProblemKind.NOT_STARTED, message: 'port 7717 is in use' })
    await press(user, '安装')
    expect(await screen.findByRole('alert')).toHaveTextContent('Amai Agent 没有启动：port 7717 is in use')
    await press(user, '安装')
    expect(await within(section(AGENT)).findByText('已连接')).toBeVisible()
    expect(screen.queryByRole('alert')).toBeNull()
    expect(section(AGENT)).toHaveTextContent('启用Demo Mac · 0.4.2')
  })

  test('a build without one, or a platform without one, says so', async () => {
    const { world } = await renderWithMock(<AgentSetup />, { agent: 'none' })
    await screen.findByRole('button', { name: '安装' })
    world.agent.set({ canInstall: false })
    expect(await screen.findByText('这个版本的 Amai 没有附带 Amai Agent。')).toBeVisible()
    expect(screen.getByRole('button', { name: '安装' })).toBeDisabled()
    world.agent.set({ platformSupported: false })
    expect(await screen.findByText('这台设备上还不能安装 Amai Agent，要连接另一台机器上的。')).toBeVisible()
    expect(screen.queryByRole('button', { name: '安装' })).toBeNull()
    expect(screen.getByRole('button', { name: '连接…' })).toBeEnabled()
  })

  test('it can be turned off, and its settings are hidden while it is', async () => {
    const { user, world } = await renderWithMock(<AgentSetup />)
    await user.click(await screen.findByRole('switch', { name: '启用' }))
    await waitFor(() => expect(world.agent.state.value.status).toBe(AgentStatus.DISABLED))
    await waitFor(() => expect(screen.queryByRole('region', { name: '执行层' })).toBeNull())
    expect(screen.queryByText('状态')).toBeNull()
    expect(screen.getByRole('button', { name: '移除…' })).toBeEnabled()
  })

  test('letting it go is confirmed, and takes back what it was allowed', async () => {
    const { user, world } = await renderWithMock(<AgentSetup />)
    await press(user, '移除…')
    const dialog = await confirmation('不再使用「Demo Mac」上的 Amai Agent？')
    expect(dialog).toHaveTextContent('它读取个人记忆与操作设备的权限会一并收回。')
    await press(user, '取消', dialog)
    expect(screen.getByRole('button', { name: '移除…' })).toHaveFocus()
    expect(await access()).not.toEqual({})
    await press(user, '移除…')
    await press(user, '移除', await confirmation('不再使用「Demo Mac」上的 Amai Agent？'))
    expect(await screen.findByRole('button', { name: '安装' })).toBeVisible()
    expect(await access()).toEqual({})
    expect(world.agent.grants).toEqual([])
  })

  test('one that cannot be reached can be retried', async () => {
    const { user } = await renderWithMock(<AgentSetup />, { agent: 'offline' })
    expect(await within(await screen.findByRole('region', { name: AGENT })).findByText('连不上')).toBeVisible()
    expect(section(AGENT)).toHaveTextContent('它所在的机器可能没有开机、睡眠了')
    expect(section('个人记忆')).toHaveTextContent('Agent 连上之后才知道')
    expect(screen.getByRole('combobox', { name: '使用' })).toBeDisabled()
    await press(user, '重试')
    expect(await within(section(AGENT)).findByText('已连接')).toBeVisible()
    expect(screen.getByRole('combobox', { name: '使用' })).toBeEnabled()
  })

  test('other devices may connect to one on this device', async () => {
    const { user, world } = await renderWithMock(<AgentSetup />)
    const toggle = await screen.findByRole('switch', { name: '允许其他设备连接' })
    expect(toggle).toHaveAccessibleDescription('打开后，你的其他设备配对之后也能使用这个 Agent。')
    await user.click(toggle)
    await waitFor(() => expect(toggle).toHaveAccessibleDescription('在另一台 Mac 的 Amai 里输入：192.0.2.10:7718和demo-mac.local:7718'))
    world.agent.refuse({ kind: AgentProblemKind.REFUSED, code: 'busy' })
    await user.click(toggle)
    expect(await within(section(AGENT)).findByRole('alert')).toHaveTextContent('Agent 正在执行任务，等它结束之后再试。')
    expect(toggle).toBeChecked()
    // 别的机器上的由那台机器决定。
    world.agent.become('remote')
    await waitFor(() => expect(screen.queryByRole('switch', { name: '允许其他设备连接' })).toBeNull())
  })

  test('an operation that did not reach Amai is reported', async () => {
    const { user, world } = await renderWithMock(<AgentSetup />, { agent: 'none' })
    world.fail(AgentService.method.beginAgentPairing, new ConnectError('', Code.Internal))
    await press(user, '连接…')
    expect(await screen.findByRole('alert')).toHaveTextContent('出错了，请重试。')
  })
})

describe('pairing with one on another machine', () => {
  const dialog = () => screen.findByRole('dialog', { name: '连接另一台机器上的 Amai Agent' })
  const connect = async (user: UserEvent, address: string) => {
    await fill(user, '地址', address)
    await user.keyboard('{Enter}')
  }

  test('takes its address and the code it shows', async () => {
    const { user, world } = await renderWithMock(<AgentSetup />, { agent: 'none' })
    await press(user, '连接…')
    await dialog()
    expect(screen.getByLabelText('地址')).toHaveFocus()
    expect(screen.getByRole('button', { name: '下一步' })).toBeDisabled()
    await connect(user, '192.0.2.20')
    const code = await screen.findByLabelText('验证码')
    expect(code).toHaveFocus()
    expect(screen.getByText('amai-agent clients pair').tagName).toBe('CODE')
    await user.type(code, 'aaaa-aaaa{Enter}')
    expect(await screen.findByRole('alert')).toHaveTextContent('验证码不对，还可以再试 2 次。')
    expect(code).toHaveValue('')
    // 状态又发来一次时，正在输入的不丢。
    await user.type(code, 'k7qm')
    world.agent.set({ reachableAddresses: [] })
    await user.type(code, '3xp')
    expect(screen.getByRole('button', { name: '配对' })).toBeDisabled()
    await user.type(code, 'd{Enter}')
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull())
    expect(section(AGENT)).toHaveTextContent('启用Demo Studio · 0.4.2')
    expect(screen.queryByRole('switch', { name: '允许其他设备连接' })).toBeNull()
  })

  test.each([
    ['not an address!', '地址的格式不对。'],
    ['unreachable', '连不上这个地址。请确认那台机器上的 Amai Agent 正在运行'],
    ['busy', 'Too many pairing requests.'],
    ['outdated', 'Amai Agent 的版本与这个 App 不匹配，请更新。'],
  ])('to %s says what is wrong', async (address, problem) => {
    const { user } = await renderWithMock(<AgentSetup />, { agent: 'none' })
    await press(user, '连接…')
    await connect(user, address)
    expect(await screen.findByRole('alert')).toHaveTextContent(problem)
    expect(screen.getByLabelText('地址')).toHaveValue(address)
  })

  test.each([
    ['impostor', '无法确认对方就是你要连接的 Agent'],
    ['expired', '请求已过期，请重新开始。'],
    ['keychain', '没能把 Agent 的令牌保存到钥匙串。'],
  ])('with %s starts over after the code', async (address, problem) => {
    const { user } = await renderWithMock(<AgentSetup />, { agent: 'none' })
    await press(user, '连接…')
    await connect(user, address)
    await user.type(await screen.findByLabelText('验证码'), 'K7QM-3XPD{Enter}')
    expect(await screen.findByRole('alert')).toHaveTextContent(problem)
    expect(screen.getByLabelText('地址')).toHaveValue(address)
  })

  test('keeps the code when only the connection dropped', async () => {
    const { user } = await renderWithMock(<AgentSetup />, { agent: 'none' })
    await press(user, '连接…')
    await connect(user, 'flaky')
    const code = await screen.findByLabelText('验证码')
    await user.type(code, 'K7QM-3XPD{Enter}')
    expect(await screen.findByRole('alert')).toHaveTextContent('连不上这个地址。')
    expect(code).toHaveValue('K7QM-3XPD')
    await user.click(screen.getByRole('button', { name: '配对' }))
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull())
  })

  test('again starts from the address it had, and can be cancelled', async () => {
    const { user, world } = await renderWithMock(<AgentSetup />, { agent: 'unpaired' })
    expect(await screen.findByText('Amai Agent 不再接受这台 Mac，需要重新配对。')).toBeVisible()
    await press(user, '重新配对…')
    await dialog()
    expect(screen.getByLabelText('地址')).toHaveValue('192.0.2.20:7718')
    await user.keyboard('{Escape}')
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull())
    expect(world.agent.state.value.status).toBe(AgentStatus.NEEDS_PAIRING)
    expect(screen.getByRole('button', { name: '重新配对…' })).toHaveFocus()
  })
})

describe('what the agent runs on', () => {
  const settings = (world: Awaited<ReturnType<typeof renderWithMock>>['world']) => world.agent.state.value.settings!

  test('is chosen here, with its own model', async () => {
    const { user, world } = await renderWithMock(<AgentSetup />)
    expect(await within(await screen.findByRole('region', { name: '执行层' })).findByText('已登录')).toBeVisible()
    expect(screen.queryByRole('button', { name: '保存模型' })).toBeNull()
    await fill(user, '模型', 'example-large')
    await press(user, '保存模型')
    await waitFor(() => expect(settings(world).backends[0]!.model).toBe('example-large'))
    await waitFor(() => expect(screen.queryByRole('button', { name: '保存模型' })).toBeNull())
    await choose(user, '使用', 'Codex')
    await waitFor(() => expect(settings(world).defaultBackend).toBe('codex'))
    expect(await screen.findByText('还没有登录')).toBeVisible()
    expect(screen.getByLabelText('模型')).toHaveValue('')
  })

  test('a model that was not accepted stays in the field, with the reason in this section', async () => {
    const { user, world } = await renderWithMock(<AgentSetup />)
    world.agent.refuse({ kind: AgentProblemKind.REFUSED, code: 'invalid', message: 'No such model.' })
    await fill(user, '模型', 'example-typo')
    await user.keyboard('{Enter}')
    expect(await within(section('执行层')).findByRole('alert')).toHaveTextContent('No such model.')
    expect(within(section(AGENT)).queryByRole('alert')).toBeNull()
    expect(screen.getByLabelText('模型')).toHaveValue('example-typo')
    expect(screen.getByRole('button', { name: '保存模型' })).toBeEnabled()
  })

  test('allowing everything is confirmed; the other choices are not', async () => {
    const { user, world } = await renderWithMock(<AgentSetup />)
    await choose(user, '做事之前', '全部直接允许')
    const dialog = await confirmation('全部直接允许？')
    expect(dialog).toHaveTextContent('Agent 在「Demo Mac」上运行任何命令、修改或删除任何文件之前都不再问你。')
    await press(user, '取消', dialog)
    expect(settings(world).permissions).toBe('approve-reads')
    expect(screen.getByRole('combobox', { name: '做事之前' })).toHaveTextContent('读取直接允许，其余先问我')
    await choose(user, '做事之前', '全部直接允许')
    await press(user, '全部直接允许', await confirmation('全部直接允许？'))
    await waitFor(() => expect(settings(world).permissions).toBe('approve-all'))
    await waitFor(() => expect(screen.getByRole('combobox', { name: '做事之前' })).toBeEnabled())
    await choose(user, '做事之前', '由模型判断，它拿不准时问我')
    await waitFor(() => expect(settings(world).permissions).toBe('auto'))
  })

  test('a rule the user wrote in the agent is shown as it is', async () => {
    const { world } = await renderWithMock(<AgentSetup />)
    await screen.findByRole('region', { name: '执行层' })
    world.agent.set({ settings: { ...settings(world), permissions: 'approve-reads+search' } })
    await waitFor(() => expect(screen.getByRole('combobox', { name: '做事之前' })).toHaveTextContent('approve-reads+search'))
  })

  test('signing in happens on a page that may give a code', async () => {
    const { user, world } = await renderWithMock(<AgentSetup />)
    await press(user, '重新登录…')
    // 这一行很快就换成登录页的链接，找到之后再断言时可能已经不在了。
    await screen.findByText(/^(正在准备…|Downloading 48\.2 MB…)$/)
    await user.click(await screen.findByRole('link', { name: '打开登录页面' }))
    await waitFor(() => expect(world.opened).toEqual(['https://example.com/login/claude']))
    expect(screen.getByRole('button', { name: '提交' })).toBeDisabled()
    await user.type(screen.getByLabelText('页面给出的码（没有就不用填）'), 'example-code{Enter}')
    expect(await screen.findByRole('button', { name: '重新登录…' })).toBeVisible()
  })

  test('one that is missing is installed first, and shows the code to enter on the page', async () => {
    const { user, world } = await renderWithMock(<AgentSetup />)
    await choose(user, '使用', 'Pi')
    await waitFor(() => expect(screen.getByRole('button', { name: '安装并登录…' })).toBeEnabled())
    await press(user, '安装并登录…')
    expect(await screen.findByText('在页面里输入这个码：WXYZ-1234')).toBeVisible()
    expect(screen.queryByLabelText('页面给出的码（没有就不用填）')).toBeNull()
    await waitFor(() => expect(settings(world).backends[2]!.installed).toBe(true))
    // Pi 只能在它自己的界面里登录。
    expect(await screen.findByText('已登录')).toBeVisible()
    expect(screen.queryByRole('button', { name: /登录/ })).toBeNull()
  })

  test('setting one up can be cancelled', async () => {
    const { user } = await renderWithMock(<AgentSetup />)
    await press(user, '重新登录…')
    await press(user, '取消')
    expect(await screen.findByRole('button', { name: '重新登录…' })).toBeVisible()
    expect(screen.queryByRole('link', { name: '打开登录页面' })).toBeNull()
  })
})

describe('what the agent may read', () => {
  const saveButton = () => screen.findByRole('button', { name: '保存并应用' })
  const QUESTION = '允许 Amai Agent 读取你的个人记忆？'

  test('reading less needs no confirmation', async () => {
    const { user } = await renderWithMock(<AgentSetup />)
    expect(await screen.findByText('已连接，可以使用 6 个工具')).toBeVisible()
    expect(await saveButton()).toBeDisabled()
    await choose(user, '工作', '禁止访问')
    expect(screen.getByText('有未保存的修改')).toBeVisible()
    await press(user, '保存并应用')
    await waitFor(async () => expect(await access()).toEqual({ 'memory:general': 'L1', 'memory:goals': 'L1', activity: 'L1', observation: 'L1' }))
    await waitFor(() => expect(screen.queryByText('有未保存的修改')).toBeNull())
    expect(await saveButton()).toBeDisabled()
  })

  test('reading more is confirmed, with what is highly sensitive', async () => {
    const { user } = await renderWithMock(<AgentSetup />)
    await choose(user, '财务', 'L2 高')
    await press(user, '保存并应用')
    const dialog = await confirmation(QUESTION)
    expect(dialog).toHaveTextContent('财务（L2 高）')
    expect(dialog).toHaveTextContent('读到的内容会发送给 Claude Code 的模型服务')
    expect(dialog).toHaveTextContent('「财务」开放到了 L2，例如医疗信息')
    expect(dialog).not.toHaveTextContent('这台 Mac 会开始接受来自网络的连接')
    await press(user, '取消', dialog)
    expect(await access()).not.toHaveProperty('memory:finance')
    await press(user, '保存并应用')
    await press(user, '允许', await confirmation(QUESTION))
    await waitFor(async () => expect(await access()).toHaveProperty('memory:finance', 'L2'))
    await waitFor(() => expect(screen.queryByRole('alertdialog')).toBeNull())
  })

  test('the first time starts from a suggestion, and says when this device starts to accept connections', async () => {
    const { user, world } = await renderWithMock(<AgentSetup />, { agent: 'none' })
    await screen.findByRole('button', { name: '连接…' })
    world.agent.connected('Demo Studio')
    world.agent.linkMemory({ status: MemoryLinkStatus.OFF, opensNetwork: true })
    expect(await screen.findByText('还没有连接')).toBeVisible()
    // 以前的内置助手有的。
    await waitFor(() => expect(screen.getByRole('combobox', { name: '社交' })).toHaveTextContent('L1 中'))
    expect(screen.getByRole('combobox', { name: '健康' })).toHaveTextContent('禁止访问')
    await press(user, '保存并应用')
    const dialog = await confirmation(QUESTION)
    expect(dialog).toHaveTextContent('这台 Mac 会开始接受来自网络的连接，Agent 才能连过来')
    await press(user, '允许', dialog)
    expect(await screen.findByText('已连接，可以使用 6 个工具')).toBeVisible()
    expect(await access()).toHaveProperty('memory:social', 'L1')
  })

  test('keeps what was chosen when it could not be applied', async () => {
    const { user, world } = await renderWithMock(<AgentSetup />)
    await choose(user, '健康', 'L1 中')
    await press(user, '保存并应用')
    world.agent.refuse({ kind: AgentProblemKind.HUB_UNREACHABLE })
    await press(user, '允许', await confirmation(QUESTION))
    await waitFor(() => expect(screen.queryByRole('alertdialog')).toBeNull())
    expect(within(section('个人记忆')).getByRole('alert')).toHaveTextContent('连不上 Amai Hub。')
    expect(screen.getByRole('combobox', { name: '健康' })).toHaveTextContent('L1 中')
    expect(await saveButton()).toBeEnabled()
  })

  test('changes made in the privacy settings appear, except where the user is editing', async () => {
    const { user } = await renderWithMock(<AgentSetup />)
    await choose(user, '工作', '禁止访问')
    await call(PrivacyService.method.setGrant, { principal: AGENT_PRINCIPAL, scope: 'memory:health', maxLevel: PrivacyLevel.L0 })
    await waitFor(() => expect(screen.getByRole('combobox', { name: '健康' })).toHaveTextContent('L0 低'))
    expect(screen.getByRole('combobox', { name: '工作' })).toHaveTextContent('禁止访问')
  })

  test('an agent that cannot reach Amai says why and can be connected again', async () => {
    const { user, world } = await renderWithMock(<AgentSetup />)
    await screen.findByText('已连接，可以使用 6 个工具')
    world.agent.linkMemory({ status: MemoryLinkStatus.FAILED, error: 'dial tcp: connection refused' })
    expect(await screen.findByText('Agent 连不上 Amai')).toBeVisible()
    expect(section('个人记忆')).toHaveTextContent('dial tcp: connection refused')
    await press(user, '重新连接')
    expect(await screen.findByText('已连接，可以使用 6 个工具')).toBeVisible()
    world.agent.linkMemory({ status: MemoryLinkStatus.OWN })
    expect(await screen.findByText('它用自己的配置连接着 Amai；保存之后改用这里的授权')).toBeVisible()
  })

  test('with a hub elsewhere says where the access is kept', async () => {
    await renderWithMock(<AgentSetup />, { remote: '1' })
    expect(await screen.findByText('授权保存在「Demo Hub」上，对连接它的所有设备生效。')).toBeVisible()
  })

  test('explains the levels with examples', async () => {
    const { user } = await renderWithMock(<AgentSetup />)
    const examples = await screen.findByRole('button', { name: '各主题的等级示例' })
    expect(screen.queryByText('助手和外部 Agent 读不到')).toBeNull()
    await user.click(examples)
    expect(screen.getAllByText('助手和外部 Agent 读不到')).toHaveLength(6)
  })
})

describe('operating devices', () => {
  const picker = (device: string, name: string) => within(section(device)).getByRole('combobox', { name })
  const pick = async (user: UserEvent, device: string, name: string, option: string) => {
    await user.click(picker(device, name))
    await user.click(await screen.findByRole('option', { name: option }))
  }

  test('has to be allowed on this device', async () => {
    const { user, world } = await renderWithMock(<AssistantSettings />)
    const toggle = await screen.findByRole('switch', { name: '允许操作这台 Mac' })
    expect(toggle).toHaveAccessibleDescription('关着时，下面的授权对这台 Mac 都不起作用。')
    expect(await screen.findByRole('region', { name: 'Demo Mac' })).toHaveTextContent('现在没有连着，或者没有允许操作。')
    await user.click(toggle)
    await waitFor(() => expect(toggle).toHaveAccessibleDescription('已准备好。'))
    expect(world.node.value.deviceControl.allowed).toBe(true)
    // 每 3 秒读一次。
    await waitFor(() => expect(section('Demo Mac')).not.toHaveTextContent('现在没有连着'), { timeout: 4000 })
    world.fail(NodeService.method.setDeviceControl, new ConnectError('', Code.Internal))
    await user.click(toggle)
    expect(await within(section('设备操控')).findByRole('alert')).toHaveTextContent('操作没有完成，请重试。')
    expect(toggle).toBeChecked()
  })

  test('is granted for each device and each kind of action', async () => {
    const { user, world } = await renderWithMock(<AssistantSettings />)
    await screen.findByRole('region', { name: 'Demo Laptop' })
    expect(picker('Demo Mac', '权限等级')).toHaveTextContent('自定义')
    expect(picker('Demo Mac', '打开应用、文件与网址')).toHaveTextContent('直接允许')
    await user.click(picker('Demo Mac', '运行命令'))
    expect((await screen.findAllByRole('option')).map(({ textContent }) => textContent)).toEqual(['禁止', '先问我', '与 Agent 所在电脑相同'])
    await user.keyboard('{Escape}')
    await pick(user, 'Demo Laptop', '点击、滚动与键盘输入', '先问我')
    await waitFor(() => expect(world.agent.grants).toContainEqual({ principal: AGENT_PRINCIPAL, deviceId: 'mock-laptop', capability: DeviceCapability.INPUT, mode: DeviceGrantMode.ASK }))
    await pick(user, 'Demo Mac', '查看窗口与屏幕', '禁止')
    await waitFor(() => expect(picker('Demo Mac', '点击、滚动与键盘输入')).toBeDisabled())
    expect(picker('Demo Mac', '点击、滚动与键盘输入')).toHaveTextContent('禁止')
  })

  test('has one level for a device, up to what the agent may do on its own computer', async () => {
    const { user, world } = await renderWithMock(<AssistantSettings />)
    await screen.findByRole('region', { name: 'Demo Laptop' })
    const modes = () => world.agent.grants.filter(({ deviceId }) => deviceId === 'mock-laptop').map(({ mode }) => mode)
    await pick(user, 'Demo Laptop', '权限等级', '与 Agent 所在电脑相同')
    await waitFor(() => expect(modes()).toEqual(Array(4).fill(DeviceGrantMode.AGENT)))
    expect(picker('Demo Laptop', '权限等级')).toHaveAccessibleDescription(/在那边会问你的，这里也问你/)
    expect(within(section('Demo Laptop')).queryByRole('combobox', { name: '运行命令' })).toBeNull()
    await pick(user, 'Demo Laptop', '权限等级', '先问我')
    await waitFor(() => expect(modes()).toEqual(Array(4).fill(DeviceGrantMode.ASK)))
    // 逐项选择时不因为四项碰巧相同就收起来。
    await pick(user, 'Demo Laptop', '权限等级', '自定义')
    expect(picker('Demo Laptop', '运行命令')).toHaveTextContent('先问我')
    expect(modes()).toEqual(Array(4).fill(DeviceGrantMode.ASK))
    // 没有存好的不显示成已经改了。
    world.fail(DeviceControlService.method.setDeviceGrant, new ConnectError('', Code.Internal))
    await pick(user, 'Demo Laptop', '权限等级', '与 Agent 所在电脑相同')
    expect(await within(section('Demo Laptop')).findByRole('alert')).toHaveTextContent('操作没有完成，请重试。')
    await waitFor(() => expect(picker('Demo Laptop', '权限等级')).toHaveTextContent('先问我'))
  })

  test('says what a device cannot do yet, and when a grant was not saved', async () => {
    const { user, world } = await renderWithMock(<AssistantSettings />)
    world.agent.attached = [{ deviceId: 'mock-laptop', capabilities: [DeviceCapability.VIEW, DeviceCapability.OPEN, DeviceCapability.COMMAND] }]
    expect(await screen.findByRole('region', { name: 'Demo Laptop' })).toBeVisible()
    await waitFor(() => expect(section('Demo Laptop')).toHaveTextContent('它没有辅助功能权限，不能点击与输入。'), { timeout: 4000 })
    world.agent.attached = [{ deviceId: 'mock-laptop', capabilities: [DeviceCapability.OPEN] }]
    await waitFor(() => expect(section('Demo Laptop')).toHaveTextContent('它没有屏幕录制权限，看不到屏幕。'), { timeout: 4000 })
    world.fail(DeviceControlService.method.setDeviceGrant, new ConnectError('', Code.Internal))
    await pick(user, 'Demo Laptop', '运行命令', '先问我')
    expect(await within(section('Demo Laptop')).findByRole('alert')).toHaveTextContent('操作没有完成，请重试。')
    await waitFor(() => expect(picker('Demo Laptop', '运行命令')).toHaveTextContent('禁止'))
  }, 12_000)

  test('is left out with a hub that does not know it yet', async () => {
    const { world, client } = await renderWithMock(<AssistantSettings />)
    world.fail(DeviceControlService.method.getDeviceControl, new ConnectError('', Code.Unimplemented))
    await client.resetQueries({ queryKey: scopeKey(DeviceControlService) })
    await waitFor(() => expect(screen.queryByRole('region', { name: 'Demo Mac' })).toBeNull())
    expect(await screen.findByRole('switch', { name: '允许操作这台 Mac' })).toBeEnabled()
  })
})

describe('the embedding service', () => {
  const EMBEDDING = '检索用的向量服务'
  const embedding = async () => {
    const { baseUrl, model, confirmedRemote } = (await hub()).embedding!
    return { baseUrl, model, confirmedRemote }
  }
  const enter = async (user: UserEvent, address: string) => {
    const region = await screen.findByRole('region', { name: EMBEDDING })
    const field = (name: string) => within(region).getByLabelText(name)
    await user.clear(field('接口地址'))
    await user.type(field('接口地址'), address)
    await user.clear(field('模型'))
    await user.type(field('模型'), 'example-embedding{Enter}')
    return region
  }

  test('one on this machine is used right away, and can be turned off again', async () => {
    const { user } = await renderWithMock(<AssistantSettings />)
    const region = await enter(user, 'http://localhost:11434/v1/')
    expect(await within(region).findByText('已启用 · 本机 · example-embedding')).toBeVisible()
    expect(await embedding()).toEqual({ baseUrl: 'http://localhost:11434/v1', model: 'example-embedding', confirmedRemote: '' })
    await user.click(within(region).getByRole('button', { name: '不使用' }))
    expect(await within(region).findByText('未配置：只按关键词检索')).toBeVisible()
    expect(within(region).getByLabelText('接口地址')).toHaveValue('')
    expect(within(region).queryByRole('button', { name: '不使用' })).toBeNull()
  })

  test('one elsewhere is confirmed once for each address', async () => {
    const { user } = await renderWithMock(<AssistantSettings />)
    const region = await enter(user, 'https://models.example.com/v1')
    const dialog = await screen.findByRole('alertdialog', { name: '把检索内容发给远程服务？' })
    expect(dialog).toHaveTextContent('「models.example.com」不在这台 Mac 上。')
    await user.click(within(dialog).getByRole('button', { name: '取消' }))
    expect(await embedding()).toEqual({ baseUrl: '', model: '', confirmedRemote: '' })

    await user.type(within(region).getByLabelText('API Key（可选）'), 'sk-example-0042{Enter}')
    await user.click(await screen.findByRole('button', { name: '确认并保存' }))
    expect(await within(region).findByText('已启用 · 远程 · example-embedding')).toBeVisible()
    expect(within(region).getByLabelText('API Key（可选）')).toHaveValue('')
    expect(await within(region).findByPlaceholderText('已保存 ••••0042')).toBeVisible()

    await user.type(within(region).getByLabelText('模型'), '-v2{Enter}')
    expect(await within(region).findByText('已启用 · 远程 · example-embedding-v2')).toBeVisible()
    expect(screen.queryByRole('alertdialog')).toBeNull()

    await user.click(within(region).getByRole('button', { name: '不使用' }))
    await within(region).findByText('未配置：只按关键词检索')
    const { secrets } = await call(SettingsService.method.listSecrets, {})
    expect(secrets.find(({ name }) => name === SecretName.EMBEDDING_API_KEY)?.isSet).toBe(false)
  })

  test('an address without a scheme is refused with a reason', async () => {
    const { user } = await renderWithMock(<AssistantSettings />)
    const region = await enter(user, 'localhost:11434/v1')
    expect(await within(region).findByRole('alert')).toHaveTextContent('接口地址要以 http:// 或 https:// 开头。')
    expect(within(region).getByLabelText('接口地址')).toHaveValue('localhost:11434/v1')
    await user.type(within(region).getByLabelText('接口地址'), '/')
    expect(within(region).queryByRole('alert')).toBeNull()
  })

  test('keeps what was entered when it cannot be saved', async () => {
    const { user, world } = await renderWithMock(<AssistantSettings />)
    world.fail(SettingsService.method.updateSettings, new ConnectError('', Code.Internal))
    const region = await enter(user, 'http://localhost:11434/v1')
    expect(await within(region).findByRole('alert')).toHaveTextContent('保存配置失败')
    expect(within(region).getByLabelText('模型')).toHaveValue('example-embedding')
  })
})

describe('on this device', () => {
  test('settings that cannot be read are reported and can be read again', async () => {
    const { user, world } = await renderWithMock(<AssistantSettings />, { offline: '1' })
    const region = await screen.findByRole('region', { name: '检索用的向量服务' }, { timeout: 8000 })
    world.setReachable(true)
    await press(user, '重试', region)
    expect(await screen.findByText('未配置：只按关键词检索')).toBeVisible()
  }, 10_000)

  test('another shortcut takes effect at once', async () => {
    const { user } = await renderWithMock(<AssistantSettings />)
    await waitFor(() => expect(screen.getByRole('combobox', { name: '打开对话' })).toHaveTextContent('⇧⌘Space'))
    await choose(user, '打开对话', '⌃⌥Space')
    await waitFor(async () => expect((await call(NodeService.method.getPreferences, {})).preferences?.chatHotKey?.id).toBe('control+option+space'))
    expect(screen.getByRole('combobox', { name: '打开对话' })).toHaveTextContent('⌃⌥Space')
  })

  test('says when another app already uses the shortcut', async () => {
    const { world } = await renderWithMock(<AssistantSettings />)
    world.adjust(NodeService.method.getPreferences, ({ preferences }) => {
      if (preferences) preferences.hotKeyUnavailable = true
    })
    fireEvent.focus(window)
    expect(await screen.findByText('无法注册 ⇧⌘Space：可能已被其他应用占用，请换一个组合。')).toBeVisible()
  })

  test('the accessibility permission can be requested when it is missing', async () => {
    const { user, world } = await renderWithMock(<AssistantSettings />)
    await waitFor(() => expect(within(section('权限')).getByText('已授权')).toBeVisible())
    world.report({ permissions: [{ kind: PermissionKind.ACCESSIBILITY, state: PermissionState.NOT_GRANTED }] })
    const request = await screen.findByRole('button', { name: '授权…' })
    world.fail(NodeService.method.requestPermission, new ConnectError('', Code.Internal))
    await user.click(request)
    expect(await within(section('权限')).findByRole('alert')).toBeVisible()
  })

  test('Windows needs no permission for it', async () => {
    await renderWithMock(<AssistantSettings />, { platform: 'windows' })
    await screen.findByRole('switch', { name: '允许操作这台电脑' })
    expect(screen.queryByRole('region', { name: '权限' })).toBeNull()
  })

  test('what the user types can be checked first', async () => {
    const { user } = await renderWithMock(<AssistantSettings />)
    const toggle = await screen.findByRole('switch', { name: '检查我输入的内容' })
    await waitFor(() => expect(toggle).toBeEnabled())
    expect(toggle).toBeChecked()
    await user.click(toggle)
    await waitFor(async () => expect((await hub()).assistant?.screenUserInput).toBe(false))
    expect(toggle).not.toBeChecked()
  })

  describe('all conversations', () => {
    /** 对话记录由助手面板的模拟管，这里只看这一页怎么说结果。 */
    const answer = (reply: Partial<Pick<DeleteAllConversationsResponse, 'left' | 'problem'>>) => {
      const { transport } = backend()
      const unary = transport.unary.bind(transport)
      const asked = vi.fn()
      vi.spyOn(transport, 'unary').mockImplementation(async (method, ...rest) => {
        const { deleteAllConversations } = AssistantService.method
        if ((method as unknown) !== deleteAllConversations) return unary(method, ...rest)
        asked()
        return { stream: false, method, service: method.parent, header: new Headers(), trailer: new Headers(), message: create(DeleteAllConversationsResponseSchema, reply) } as never
      })
      return asked
    }
    const remove = async (user: UserEvent) => {
      await press(user, '全部删除…')
      const dialog = await confirmation('删除全部对话记录？')
      expect(within(dialog).getByRole('button', { name: '取消' })).toHaveFocus()
      await press(user, '删除', dialog)
      await waitFor(() => expect(screen.queryByRole('alertdialog')).toBeNull())
    }

    test('are deleted only after a confirmation', async () => {
      const { user } = await renderWithMock(<AssistantSettings />)
      const asked = answer({ left: 0 })
      await press(user, '全部删除…')
      await press(user, '取消', await confirmation('删除全部对话记录？'))
      expect(asked).not.toHaveBeenCalled()
      await remove(user)
      expect(asked).toHaveBeenCalledOnce()
      expect(await screen.findByText('已删除')).toBeVisible()
    })

    test('that are left, or why, are reported', async () => {
      const { user } = await renderWithMock(<AssistantSettings />)
      answer({ left: 2 })
      await remove(user)
      expect(await screen.findByText('有 2 段对话没有删除：正在执行，或连接断开了。')).toBeVisible()
      answer({ left: 3, problem: create(AgentProblemSchema, { kind: AgentProblemKind.UNREACHABLE }) })
      await remove(user)
      expect(await screen.findByText(/^连不上 Amai Agent。/)).toBeVisible()
    })
  })
})
