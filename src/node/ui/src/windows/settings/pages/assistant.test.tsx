import type { MessageInitShape } from '@bufbuild/protobuf'
import { Code, ConnectError } from '@connectrpc/connect'
import { fireEvent, screen, waitFor, within } from '@testing-library/react'
import type { UserEvent } from '@testing-library/user-event'
import { beforeEach, describe, expect, test, vi } from 'vitest'
import { NodeService, PermissionKind, PermissionState } from '@/gen/amai/node/v1/node_pb'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { PrivacyService } from '@/gen/amai/v1/privacy_pb'
import { ModelProvider, ModelSource, SecretName, SettingsService, type HostSettingsSchema } from '@/gen/amai/v1/settings_pb'
import { call } from '@/lib/rpc'
import { renderWithMock } from '@/test/render'
import { choose, fill, section } from '../shared/testing'
import AssistantSettings from './assistant'
import { AssistantModelForm } from './assistant/model-form'

const OPENAI_COMPATIBLE = 'OpenAI 兼容接口或模型服务'
const READY = '已启用 · 云端 · Using ChatGPT plan · example-large'

const hub = async () => (await call(SettingsService.method.getSettings, {})).settings!
/** 助手的授权，写成 `范围: 等级`。 */
const access = async () => {
  const { grants } = await call(PrivacyService.method.listGrants, {})
  return Object.fromEntries(grants.filter(({ principal }) => principal === 'assistant').map(({ scope, maxLevel }) => [scope, PrivacyLevel[maxLevel]]))
}
/** 像别的设备那样改设置。 */
const changeElsewhere = async (paths: string[], settings: MessageInitShape<typeof HostSettingsSchema>) => {
  const { version } = await call(SettingsService.method.getSettings, {})
  await call(SettingsService.method.updateSettings, { settings, updateMask: { paths }, expectedVersion: version })
}
const saveButton = () => screen.getByRole('button', { name: '保存并应用' })
const save = (user: UserEvent) => user.click(saveButton())
const useLocalService = async (user: UserEvent) => {
  await choose(user, '来源', OPENAI_COMPATIBLE)
  await fill(user, '接口地址', 'http://localhost:11434/v1')
  await fill(user, '模型', 'llama-example')
}

beforeEach(() => {
  vi.spyOn(console, 'error').mockImplementation((...args) => {
    throw new Error(args.map(String).join(' '))
  })
})

describe('the model of the assistant', () => {
  test('shows whether it works, and only saves when something changed', async () => {
    const { user } = await renderWithMock(<AssistantModelForm />)
    expect(await screen.findByText(READY)).toBeVisible()
    expect(await screen.findByText('使用「模型」页里已设置的账户。')).toBeVisible()
    expect(saveButton()).toBeDisabled()
    await choose(user, '模型', 'Example Mini')
    expect(screen.getByText('有未保存的修改')).toBeVisible()
    await choose(user, '模型', 'Example Large')
    expect(screen.getByText(READY)).toBeVisible()
    expect(saveButton()).toBeDisabled()
  })

  test('without a model the assistant cannot be used', async () => {
    const { user } = await renderWithMock(<AssistantModelForm />)
    await choose(user, '来源', '未选择（助手不可用）')
    await save(user)
    expect(await screen.findByText('尚未选择 Agent 模型')).toBeVisible()
    expect((await hub()).assistant).toMatchObject({ cloudAcknowledged: false })
    expect((await hub()).assistant?.model).toBeUndefined()
  })

  test('a service on this machine needs neither a key nor a confirmation', async () => {
    const { user } = await renderWithMock(<AssistantModelForm />)
    await useLocalService(user)
    expect(screen.getByText('本机的模型服务：内容不会离开这台 Mac，可以不填 API Key。')).toBeVisible()
    await save(user)
    expect(await screen.findByText('已启用 · 本机 · API Key · localhost · llama-example')).toBeVisible()
    expect((await hub()).assistant).toMatchObject({ model: { source: ModelSource.API_KEY, provider: ModelProvider.OPENAI, openaiModel: 'llama-example' }, cloudAcknowledged: false })
  })

  test('another service that receives the content is confirmed first', async () => {
    const { user } = await renderWithMock(<AssistantModelForm />)
    await screen.findByText(READY)
    // 模型名从记忆模型里已经填好的开始。
    await choose(user, '来源', '未选择（助手不可用）')
    await choose(user, '来源', 'Anthropic API Key')
    expect(screen.getByText('还没有设置账户：请先在「模型」页的记忆模型里填写 API Key 或登录。')).toBeVisible()
    await fill(user, '模型', 'example-small')
    await save(user)
    const dialog = await screen.findByRole('alertdialog', { name: '使用云端模型？' })
    expect(dialog).toHaveTextContent('使用助手时，以下内容会发送给 Anthropic：你的提问与对话')
    expect(dialog).toHaveTextContent('综合（L1 中）、工作（L1 中）、目标（L1 中）、社交（L1 中）、活动记录（时间线与每日总结）（L1 中）和屏幕历史（屏幕上出现过的文字）（L1 中）')
    await user.click(within(dialog).getByRole('button', { name: '取消' }))
    expect((await hub()).assistant?.model?.source).toBe(ModelSource.CHATGPT_PLAN)
    expect(screen.getByLabelText('模型')).toHaveValue('example-small')

    await save(user)
    await user.click(await screen.findByRole('button', { name: '确认并应用' }))
    // 还缺密钥：说出缺的是哪一个。
    expect(await screen.findByText('未设置 Anthropic API Key')).toBeVisible()
    expect((await hub()).assistant).toMatchObject({ model: { source: ModelSource.API_KEY, anthropicModel: 'example-small' }, cloudAcknowledged: true })
  })

  test('a choice made elsewhere without a confirmation can be confirmed here', async () => {
    const { user } = await renderWithMock(<AssistantModelForm />)
    await screen.findByText(READY)
    await changeElsewhere(['assistant.cloud_acknowledged'], { assistant: { cloudAcknowledged: false } })
    expect(await screen.findByText(/还没有确认发送范围/)).toBeVisible()
    await save(user)
    await user.click(await screen.findByRole('button', { name: '确认并应用' }))
    expect(await screen.findByText(READY)).toBeVisible()
  })

  test('changes made elsewhere appear, except where the user is editing', async () => {
    const { user } = await renderWithMock(<AssistantModelForm />)
    await choose(user, '工作', '禁止访问')
    await call(PrivacyService.method.syncAssistantGrants, { ceilings: [{ scope: 'memory:work', maxLevel: PrivacyLevel.L0 }, { scope: 'memory:health', maxLevel: PrivacyLevel.L0 }] })
    await waitFor(() => expect(screen.getByRole('combobox', { name: '健康' })).toHaveTextContent('L0 低'))
    expect(screen.getByRole('combobox', { name: '综合' })).toHaveTextContent('禁止访问')
    expect(screen.getByRole('combobox', { name: '工作' })).toHaveTextContent('禁止访问')
    await changeElsewhere(['assistant.screen_user_input'], { assistant: { screenUserInput: false } })
    await waitFor(() => expect(screen.getByRole('switch', { name: '检查我输入的内容' })).not.toBeChecked())
    await save(user)
    await waitFor(async () => expect(await access()).toEqual({ 'memory:health': 'L0' }))
    expect((await hub()).assistant?.screenUserInput).toBe(false)
  })

  test('says so when the settings cannot be read', async () => {
    const { user, world } = await renderWithMock(<AssistantModelForm />, { offline: '1' })
    expect(await screen.findByText('无法读取设置', {}, { timeout: 8000 })).toBeVisible()
    world.setReachable(true)
    await user.click(screen.getByRole('button', { name: '重试' }))
    expect(await screen.findByText(READY)).toBeVisible()
  }, 10_000)
})

describe('what the assistant may read', () => {
  test('reading less needs no confirmation', async () => {
    const applied = vi.fn()
    const { user } = await renderWithMock(<AssistantModelForm onApplied={applied} />)
    await choose(user, '社交', '禁止访问')
    await choose(user, '工作', 'L0 低')
    await save(user)
    expect(await screen.findByText(READY)).toBeVisible()
    expect(applied).toHaveBeenCalledOnce()
    expect(await access()).toEqual({ 'memory:general': 'L1', 'memory:work': 'L0', 'memory:goals': 'L1', activity: 'L1', observation: 'L1' })
  })

  test('sending more to the same service is confirmed again, with what is highly sensitive', async () => {
    const { user } = await renderWithMock(<AssistantModelForm />)
    await choose(user, '财务', 'L2 高')
    await save(user)
    const dialog = await screen.findByRole('alertdialog', { name: '使用云端模型？' })
    expect(dialog).toHaveTextContent('财务（L2 高）')
    expect(dialog).toHaveTextContent('助手将能读取「财务」里标为 L2 的内容')
    expect(await access()).not.toHaveProperty('memory:finance')
    await user.click(within(dialog).getByRole('button', { name: '确认并应用' }))
    await waitFor(async () => expect(await access()).toHaveProperty('memory:finance', 'L2'))
    expect(await screen.findByText(READY)).toBeVisible()
  })

  test('a model on this machine only asks about what is highly sensitive', async () => {
    const { user } = await renderWithMock(<AssistantModelForm />)
    await useLocalService(user)
    await choose(user, '健康', 'L1 中')
    await save(user)
    expect(await screen.findByText(/^已启用 · 本机/)).toBeVisible()
    expect(await access()).toHaveProperty('memory:health', 'L1')

    await choose(user, '健康', 'L2 高')
    await save(user)
    const dialog = await screen.findByRole('alertdialog', { name: '允许助手读取 L2 高敏感内容？' })
    expect(dialog).toHaveTextContent('助手将能读取「健康」里标为 L2 的内容')
    await user.click(within(dialog).getByRole('button', { name: '允许读取 L2' }))
    await waitFor(async () => expect(await access()).toHaveProperty('memory:health', 'L2'))
    expect((await hub()).assistant?.cloudAcknowledged).toBe(false)
  })

  test('nothing new becomes readable when the model could not be saved', async () => {
    const { user, world } = await renderWithMock(<AssistantModelForm />)
    world.fail(SettingsService.method.updateSettings, new ConnectError('', Code.Internal))
    await useLocalService(user)
    await choose(user, '健康', 'L1 中')
    await choose(user, '社交', '禁止访问')
    await save(user)
    expect(await screen.findByText('保存配置失败：出错了，请重试。')).toBeVisible()
    // 收窄已经生效，新开放的没有。
    expect(await access()).not.toHaveProperty('memory:social')
    expect(await access()).not.toHaveProperty('memory:health')
    expect(screen.getByRole('combobox', { name: '健康' })).toHaveTextContent('L1 中')

    world.recover(SettingsService.method.updateSettings)
    await save(user)
    await waitFor(async () => expect(await access()).toHaveProperty('memory:health', 'L1'))
  })

  test('explains the levels with examples', async () => {
    const { user } = await renderWithMock(<AssistantModelForm />)
    const examples = await screen.findByRole('button', { name: '各主题的等级示例' })
    expect(screen.queryByText('助手和外部 Agent 读不到')).toBeNull()
    await user.click(examples)
    expect(screen.getAllByText('助手和外部 Agent 读不到')).toHaveLength(6)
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
    await screen.findByText(READY)
    expect(screen.queryByRole('region', { name: '权限' })).toBeNull()
  })

  test('all conversations are deleted only after a confirmation', async () => {
    const { user, world } = await renderWithMock(<AssistantSettings />)
    const { conversations } = world.assistant
    expect(conversations.size).toBeGreaterThan(0)
    await user.click(screen.getByRole('button', { name: '全部删除…' }))
    const dialog = screen.getByRole('alertdialog', { name: '删除全部对话记录？' })
    expect(within(dialog).getByRole('button', { name: '取消' })).toHaveFocus()
    expect(conversations.size).toBeGreaterThan(0)
    await user.click(within(dialog).getByRole('button', { name: '删除' }))
    await waitFor(() => expect(screen.queryByRole('alertdialog')).toBeNull())
    expect(conversations.size).toBe(0)
  })
})
