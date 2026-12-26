import { Code, ConnectError } from '@connectrpc/connect'
import { screen, waitFor, within } from '@testing-library/react'
import type { UserEvent } from '@testing-library/user-event'
import { beforeEach, describe, expect, test, vi } from 'vitest'
import { ModelAccountService } from '@/gen/amai/v1/model_accounts_pb'
import { ModelProvider, ModelSource, SecretName, SettingsService } from '@/gen/amai/v1/settings_pb'
import { backend } from '@/lib/backend'
import { call } from '@/lib/rpc'
import { renderWithMock } from '@/test/render'
import { choose, fill } from '../shared/testing'
import ModelSettings from './model'
import { ModelProviderForm } from './model/provider-form'

const API_KEY = 'API Key 或模型服务（Anthropic / OpenAI 兼容）'
const CLAUDE = 'Claude 订阅（本机 Claude Code）'
/** 模拟的 Hub 测试连接、登录要等一会儿。 */
const SLOW = { timeout: 4000 }

const hub = async () => (await call(SettingsService.method.getSettings, {})).settings!
const storedKeys = async () => (await call(SettingsService.method.listSecrets, {})).secrets.filter(({ isSet }) => isSet).map(({ name }) => name)
const save = (user: UserEvent) => user.click(screen.getByRole('button', { name: '保存并应用' }))
const status = (text: string | RegExp) => screen.findByText(text, {}, SLOW)
/** 这一组的标题也叫 API Key，所以要限定是输入框。 */
const keyField = () => screen.findByLabelText('API Key', { selector: 'input' })

beforeEach(() => {
  // 测试里不该出现没有处理的错误输出。
  vi.spyOn(console, 'error').mockImplementation((...args) => {
    throw new Error(args.map(String).join(' '))
  })
})

describe('choosing the memory model', () => {
  test('lists every source under its own name, with the one in use selected', async () => {
    const { user } = await renderWithMock(<ModelSettings />)
    expect(await screen.findByText('Using ChatGPT plan · example-large')).toBeVisible()
    const source = screen.getByRole('combobox', { name: '来源' })
    expect(source).toHaveTextContent('ChatGPT 订阅')
    await user.click(source)
    expect(screen.getAllByRole('option').map((option) => option.textContent)).toEqual([API_KEY, 'ChatGPT 订阅', CLAUDE])
  })

  test('a service on this machine needs neither a key nor a confirmation', async () => {
    const { user } = await renderWithMock(<ModelSettings />)
    await choose(user, '来源', API_KEY)
    await choose(user, '提供商', 'OpenAI')
    expect(screen.getByText(/会发送给 OpenAI。/)).toBeVisible()
    await fill(user, 'API 地址', 'http://localhost:11434/v1')
    await fill(user, '模型', ' llama-example ')
    expect(screen.getByText(/所有内容都在本机处理/)).toBeVisible()
    expect(screen.getByText(/这个接口地址可以不填 API Key/)).toBeVisible()

    await save(user)
    expect(await status('已应用：API Key · localhost · llama-example')).toBeVisible()
    expect(screen.queryByRole('alertdialog')).toBeNull()
    expect((await hub()).memoryModel).toMatchObject({ source: ModelSource.API_KEY, provider: ModelProvider.OPENAI, openaiModel: 'llama-example', openaiBaseUrl: 'http://localhost:11434/v1' })
  })

  test('a service elsewhere is saved only after the user has seen what it receives', async () => {
    const { user } = await renderWithMock(<ModelSettings />)
    await choose(user, '来源', API_KEY)
    await fill(user, '模型', 'example-small')

    await save(user)
    const dialog = await screen.findByRole('alertdialog', { name: '把屏幕文字发给 Anthropic？' })
    expect(dialog).toHaveTextContent('都可能发送给它')
    expect(dialog).toHaveTextContent('不会发送：密码、密钥、令牌等凭据')
    await user.click(within(dialog).getByRole('button', { name: '取消' }))
    expect((await hub()).memoryModel?.source).toBe(ModelSource.CHATGPT_PLAN)
    expect(screen.getByLabelText('模型')).toHaveValue('example-small')

    await save(user)
    await user.click(await screen.findByRole('button', { name: '确认并应用' }))
    // 还缺密钥：说明会在补上之后消失。
    expect(await status('已应用：API Key · Anthropic · example-small。注意：尚未保存 Anthropic API Key，暂时无法生成记忆。')).toBeVisible()
    expect(await hub()).toMatchObject({ memoryModel: { source: ModelSource.API_KEY, anthropicModel: 'example-small' }, confirmedCloudEngine: 'anthropic:example-small' })
    await user.type(await keyField(), 'sk-example-0001{Enter}')
    expect(await status('已应用：API Key · Anthropic · example-small')).toBeVisible()
  })

  test('an already confirmed model is not confirmed again when only its parameters change', async () => {
    const { user } = await renderWithMock(<ModelSettings />)
    await choose(user, '推理强度', '不发送')
    await save(user)
    expect(await status('已应用：Using ChatGPT plan · example-large')).toBeVisible()
    expect(await hub()).toMatchObject({ memoryModel: { chatgptReasoningEffort: '' }, confirmedCloudEngine: 'chatgpt-plan:example-large' })
  })

  test('return in a field saves', async () => {
    const { user } = await renderWithMock(<ModelSettings />)
    await choose(user, '来源', API_KEY)
    await fill(user, '模型', 'example-small{Enter}')
    expect(await screen.findByRole('alertdialog')).toBeVisible()
  })

  test('keeps what was entered when it cannot be saved', async () => {
    const { user, world } = await renderWithMock(<ModelSettings />)
    world.fail(SettingsService.method.updateSettings, new ConnectError('', Code.Internal))
    await choose(user, '来源', API_KEY)
    await fill(user, '模型', 'example-small')
    await save(user)
    await user.click(await screen.findByRole('button', { name: '确认并应用' }))
    const dialog = screen.getByRole('alertdialog')
    expect(await within(dialog).findByRole('alert')).toHaveTextContent('保存配置失败：出错了，请重试。')
    world.recover(SettingsService.method.updateSettings)
    await user.click(within(dialog).getByRole('button', { name: '确认并应用' }))
    expect(await status(/^已应用：API Key · Anthropic · example-small/)).toBeVisible()
  })

  test('is not saved unconfirmed when the Hub cannot say where the content goes', async () => {
    const { user, world } = await renderWithMock(<ModelSettings />)
    world.fail(ModelAccountService.method.describeMemoryEngine, new ConnectError('', Code.Internal))
    await choose(user, '来源', API_KEY)
    await save(user)
    expect(await status('保存配置失败：出错了，请重试。')).toBeVisible()
    expect((await hub()).memoryModel?.source).toBe(ModelSource.CHATGPT_PLAN)
  })

  test('changes made elsewhere appear, except where the user is editing', async () => {
    const { user } = await renderWithMock(<ModelSettings />)
    await choose(user, '推理强度', 'high')
    const { settings, version } = await call(SettingsService.method.getSettings, {})
    await call(SettingsService.method.updateSettings, {
      settings: { memoryModel: { ...settings!.memoryModel!, chatgptModel: 'example-mini', chatgptReasoningEffort: 'minimal' } },
      updateMask: { paths: ['memory_model'] },
      expectedVersion: version,
    })
    expect(await screen.findByText('Using ChatGPT plan · example-mini')).toBeVisible()
    expect(screen.getByRole('combobox', { name: '模型' })).toHaveTextContent('Example Mini')
    expect(screen.getByRole('combobox', { name: '推理强度' })).toHaveTextContent('high')
  })

  test('a conflict with a change made elsewhere is resolved without asking the user', async () => {
    const { user } = await renderWithMock(<ModelSettings />)
    await choose(user, '推理强度', 'high')
    // 第一次写入时说已经被别处改过，像两台设备同时保存。
    const { transport } = backend()
    const unary = transport.unary.bind(transport)
    let conflicts = 1
    vi.spyOn(transport, 'unary').mockImplementation((method, ...rest) =>
      method.name === 'UpdateSettings' && conflicts-- > 0 ? Promise.reject(new ConnectError('changed', Code.Aborted)) : unary(method, ...rest),
    )
    await save(user)
    expect(await status(/^已应用/)).toBeVisible()
    expect((await hub()).memoryModel?.chatgptReasoningEffort).toBe('high')
  })

  test('waits for the Hub and recovers by itself', async () => {
    const { world } = await renderWithMock(<ModelSettings />, { offline: '1' })
    // 连不上时会先再试两次。
    expect(await screen.findByText('无法读取设置', {}, { timeout: 6000 })).toBeVisible()
    world.setReachable(true)
    expect(await screen.findByText('Using ChatGPT plan · example-large')).toBeVisible()
  }, 10_000)
})

describe('API keys', () => {
  test('are saved without being shown again, and can be replaced or deleted', async () => {
    const { user, client, container } = await renderWithMock(<ModelSettings />)
    await choose(user, '来源', API_KEY)
    const field = await keyField()
    expect(field).toHaveAttribute('type', 'password')
    expect(screen.getByRole('button', { name: '保存' })).toBeDisabled()
    await user.type(field, ' sk-example-9876 ')
    await user.click(screen.getByRole('button', { name: '保存' }))
    expect(await status('Anthropic API Key 已保存到 Amai Hub')).toBeVisible()
    expect(await screen.findByText('••••9876')).toBeVisible()
    expect(screen.getByLabelText('替换')).toHaveValue('')
    expect(container.innerHTML).not.toContain('sk-example')
    const remembered = client.getMutationCache().getAll().map(({ state }) => state.variables)
    expect(remembered.filter((value) => typeof value === 'string' && value.includes('sk-example'))).toEqual([])

    await user.click(screen.getByRole('button', { name: '删除' }))
    expect(await status('已删除 Anthropic API Key')).toBeVisible()
    expect(await storedKeys()).toEqual([])
  })

  test('typed for one provider are not offered to the other', async () => {
    const { user } = await renderWithMock(<ModelSettings />)
    await choose(user, '来源', API_KEY)
    await user.type(await keyField(), 'sk-example')
    await choose(user, '提供商', 'OpenAI')
    expect(await keyField()).toHaveValue('')
  })

  test('return in the key field saves the key, not the model', async () => {
    const { user } = await renderWithMock(<ModelSettings />)
    await choose(user, '来源', API_KEY)
    await user.type(await keyField(), 'sk-example-9876{Enter}')
    expect(await status('Anthropic API Key 已保存到 Amai Hub')).toBeVisible()
    expect(await storedKeys()).toEqual([SecretName.ANTHROPIC_API_KEY])
    expect(screen.queryByRole('alertdialog')).toBeNull()
  })

  test('that cannot be saved stay in the field', async () => {
    const { user, world } = await renderWithMock(<ModelSettings />)
    world.fail(SettingsService.method.setSecret, new ConnectError('', Code.Internal))
    await choose(user, '来源', API_KEY)
    await user.type(await keyField(), 'sk-example{Enter}')
    expect(await status('保存 Key 失败：出错了，请重试。')).toBeVisible()
    expect(await keyField()).toHaveValue('sk-example')
  })
})

describe('testing the connection', () => {
  test('uses the key that is not saved yet', async () => {
    const { user } = await renderWithMock(<ModelSettings />)
    await choose(user, '来源', API_KEY)
    await user.click(screen.getByRole('button', { name: '测试连接' }))
    expect(screen.getByText('正在测试…')).toBeVisible()
    expect(screen.getByRole('button', { name: '保存并应用' })).toBeDisabled()
    expect(await status('连接失败：未设置 Anthropic API Key')).toBeVisible()

    await user.type(await keyField(), 'sk-example')
    await user.click(screen.getByRole('button', { name: '测试连接' }))
    expect(await status('连接成功：example-large，用量 1,234 / 3 token')).toBeVisible()
    expect(await storedKeys()).toEqual([])
  })

  test('shows the reason the service gives', async () => {
    const { user } = await renderWithMock(<ModelSettings />)
    await choose(user, '来源', API_KEY)
    await user.type(await keyField(), 'sk-example')
    await fill(user, '模型', 'missing-model')
    await user.click(screen.getByRole('button', { name: '测试连接' }))
    expect(await status('连接失败：请求被拒绝：The model missing-model does not exist')).toBeVisible()
    // 换一个来源之后，上一个来源的结果不再有意义。
    await choose(user, '来源', 'ChatGPT 订阅')
    expect(screen.queryByText(/连接失败/)).toBeNull()
  })
})

describe('ChatGPT plan', () => {
  const signOut = async (user: UserEvent) => {
    await user.click(await screen.findByRole('button', { name: '退出登录' }))
    expect(await status('已退出 ChatGPT 登录并撤销授权')).toBeVisible()
  }

  test('signs in through the browser and explains once what is used', async () => {
    const { user, world } = await renderWithMock(<ModelSettings />)
    expect(await screen.findByText('demo@example.com')).toBeVisible()
    await signOut(user)
    expect(screen.queryByRole('combobox', { name: '模型' })).toBeNull()

    await user.click(screen.getByRole('button', { name: 'Continue with ChatGPT' }))
    expect(await status(/已在浏览器中打开 OpenAI 授权页面/)).toBeVisible()
    expect(world.opened).toEqual(['https://example.com/authorize'])
    expect(screen.getByRole('button', { name: '保存并应用' })).toBeDisabled()

    const welcome = await screen.findByRole('alertdialog', { name: "You're using your ChatGPT plan" }, SLOW)
    expect(welcome).toHaveTextContent('会使用你的 ChatGPT 套餐额度')
    await user.click(within(welcome).getByRole('button', { name: 'Got it' }))
    expect(screen.queryByRole('alertdialog')).toBeNull()
    expect(screen.getByText('已登录 ChatGPT')).toBeVisible()
    await waitFor(async () => expect((await call(ModelAccountService.method.getChatGPTAccount, {})).account).toMatchObject({ signedIn: true, needsWelcome: false }))
    expect(await screen.findByRole('combobox', { name: '模型' })).toHaveTextContent('Example Large')
  })

  test('the page for managing usage opens in the browser', async () => {
    const { user, world } = await renderWithMock(<ModelSettings />)
    await user.click(await screen.findByRole('button', { name: 'Manage usage' }))
    await waitFor(() => expect(world.opened).toEqual(['CHATGPT_USAGE']))
  })

  test('waiting for the browser can be given up', async () => {
    const { user } = await renderWithMock(<ModelSettings />)
    await signOut(user)
    await user.click(screen.getByRole('button', { name: 'Continue with ChatGPT' }))
    await user.click(await screen.findByRole('button', { name: '取消' }))
    expect(await screen.findByRole('button', { name: 'Continue with ChatGPT' })).toBeEnabled()
    expect(screen.queryByText(/登录失败/)).toBeNull()
  })

  test('keeps waiting for the browser while another settings page is shown', async () => {
    const { user, unmount, client } = await renderWithMock(<ModelSettings />)
    await signOut(user)
    await user.click(screen.getByRole('button', { name: 'Continue with ChatGPT' }))
    await screen.findByText('等待浏览器授权…')
    unmount()
    await waitFor(() => expect(client.isMutating()).toBe(0), SLOW)
    expect((await call(ModelAccountService.method.getChatGPTAccount, {})).account?.signedIn).toBe(true)
  })

  test('tells why signing in failed', async () => {
    const { user, world } = await renderWithMock(<ModelSettings />)
    await signOut(user)
    world.fail(ModelAccountService.method.signInChatGPT, new ConnectError('plan_not_eligible: workspace accounts are not supported', Code.FailedPrecondition))
    await user.click(screen.getByRole('button', { name: 'Continue with ChatGPT' }))
    expect(await status('登录失败：当前订阅套餐不能用于此功能：workspace accounts are not supported')).toBeVisible()
  })

  test('has to be signed in where the Hub is', async () => {
    const { user } = await renderWithMock(<ModelSettings />, { remote: '1' })
    expect(await screen.findByText(/这些设置保存在「Demo Hub」上/)).toBeVisible()
    await signOut(user)
    expect(screen.getByText('请在「Demo Hub」上的 Amai 里登录')).toBeVisible()
    expect(screen.queryByRole('button', { name: 'Continue with ChatGPT' })).toBeNull()
  })

  test('the list of models can be read again', async () => {
    const { user, world } = await renderWithMock(<ModelSettings />)
    await screen.findByRole('combobox', { name: '模型' })
    world.fail(ModelAccountService.method.listChatGPTModels, new ConnectError('usage_limit', Code.FailedPrecondition))
    await user.click(screen.getByRole('button', { name: '刷新' }))
    expect(await status('获取模型列表失败：订阅额度已用尽')).toBeVisible()
    // 已经读到的列表还能用。
    expect(screen.getByRole('combobox', { name: '模型' })).toBeEnabled()
    world.recover(ModelAccountService.method.listChatGPTModels)
    await user.click(screen.getByRole('button', { name: '刷新' }))
    await waitFor(() => expect(screen.queryByText(/获取模型列表失败/)).toBeNull())
  })
})

describe('Claude Code', () => {
  test('is ready when signed in with a subscription', async () => {
    const { user } = await renderWithMock(<ModelSettings />)
    await choose(user, '来源', CLAUDE)
    expect(screen.getByText('正在检测…')).toBeVisible()
    expect(await status('已用 Claude 订阅登录（pro）')).toBeVisible()
    expect(screen.getByText('claude 9.9.9')).toBeVisible()
    expect(screen.getByText('/usr/local/bin/claude')).toBeVisible()
    // 检测已经说明能不能用：没有单独的测试连接。
    expect(screen.queryByRole('button', { name: '测试连接' })).toBeNull()

    await choose(user, '模型', 'opus')
    await save(user)
    expect(await screen.findByRole('alertdialog', { name: '把屏幕文字发给 Anthropic（经 Claude Code）？' })).toBeVisible()
    await user.click(screen.getByRole('button', { name: '确认并应用' }))
    expect(await status('已应用：Claude 订阅（Claude Code）· opus')).toBeVisible()
    expect(await hub()).toMatchObject({ confirmedCloudEngine: 'claude-code:opus' })
  })

  test.each([
    ['/opt/missing/claude', '未找到', /没有找到 Claude Code/],
    ['/opt/broken/claude', '读不出状态', /读不出它的登录状态/],
    ['/opt/signed-out/claude', '尚未登录', /执行 \/login 并完成登录/],
    ['/opt/api-key/claude', '未使用订阅登录', /当前的登录方式是 api_key，调用不会使用订阅额度/],
  ])('says what to do next (%s)', async (path, state, guidance) => {
    const { user } = await renderWithMock(<ModelSettings />)
    await choose(user, '来源', CLAUDE)
    await status(/已用 Claude 订阅登录/)
    // 输入时不检测：每次检测都要启动一次程序。
    await fill(user, '程序路径', path)
    expect(screen.getByText(/已用 Claude 订阅登录/)).toBeVisible()
    await user.click(screen.getByRole('button', { name: '重新检测' }))
    expect(await status(state)).toBeVisible()
    expect(screen.getByText(guidance)).toBeVisible()
  })

  test('a failed check is not reported as a missing program', async () => {
    const { user, world } = await renderWithMock(<ModelSettings />)
    world.fail(ModelAccountService.method.detectClaudeCode, new ConnectError('', Code.Internal))
    await choose(user, '来源', CLAUDE)
    expect(await status('出错了，请重试。')).toBeVisible()
    expect(screen.queryByText('未找到')).toBeNull()
  })

  test('accepts a full model name', async () => {
    const { user } = await renderWithMock(<ModelSettings />)
    await choose(user, '来源', CLAUDE)
    await user.click(screen.getByRole('switch', { name: '使用完整模型 ID' }))
    await fill(user, '模型 ID', 'claude-example-1')
    await user.click(screen.getByRole('switch', { name: '使用完整模型 ID' }))
    expect(screen.getByRole('combobox', { name: '模型' })).toHaveTextContent('claude-example-1')
  })
})

describe('during onboarding', () => {
  test('nothing is chosen in advance, and applying also turns memory generation on', async () => {
    const applied = vi.fn()
    const { user } = await renderWithMock(<ModelProviderForm requiresChoice enablesGeneration onApplied={applied} />)
    expect(await screen.findByRole('combobox', { name: '来源' })).toHaveTextContent('请选择')
    expect(screen.queryByText('当前生效')).toBeNull()
    expect(screen.queryByRole('button', { name: '保存并应用' })).toBeNull()

    const { version } = await call(SettingsService.method.getSettings, {})
    await call(SettingsService.method.updateSettings, { settings: { memoryGenerationEnabled: false }, updateMask: { paths: ['memory_generation_enabled'] }, expectedVersion: version })
    await choose(user, '来源', CLAUDE)
    await save(user)
    expect(applied).not.toHaveBeenCalled()
    await user.click(await screen.findByRole('button', { name: '确认并应用' }))
    await waitFor(() => expect(applied).toHaveBeenCalledTimes(1))
    expect(await hub()).toMatchObject({ memoryGenerationEnabled: true, memoryModel: { source: ModelSource.CLAUDE_CODE } })
  })
})

describe('memory generation', () => {
  const generation = () => screen.getByRole('switch', { name: '生成活动记录与记忆' })

  test('can be turned off and on', async () => {
    const { user } = await renderWithMock(<ModelSettings />)
    expect(await screen.findByText('运行中')).toBeVisible()
    expect(screen.getByText('2026年12月4日 17:00')).toBeVisible()
    await user.click(generation())
    expect(await screen.findByText('未开启')).toBeVisible()
    expect(screen.queryByText('已整理到')).toBeNull()
    expect(generation()).not.toBeChecked()
    expect((await hub()).memoryGenerationEnabled).toBe(false)
  })

  test('goes back when the change is not saved', async () => {
    const { user, world } = await renderWithMock(<ModelSettings />)
    await screen.findByText('运行中')
    world.fail(SettingsService.method.updateSettings, new ConnectError('', Code.Internal))
    await user.click(generation())
    expect(await status('保存配置失败：出错了，请重试。')).toBeVisible()
    expect(generation()).toBeChecked()
  })

  test('asks for the confirmation that a model saved elsewhere still needs', async () => {
    const { user } = await renderWithMock(<ModelSettings />)
    await screen.findByText('运行中')
    const { version } = await call(SettingsService.method.getSettings, {})
    await call(SettingsService.method.updateSettings, { settings: {}, updateMask: { paths: ['confirmed_cloud_engine'] }, expectedVersion: version })
    expect(await screen.findByText('等待确认发送范围')).toBeVisible()
    expect(screen.getByText(/当前的记忆模型（OpenAI（ChatGPT））还没有确认发送范围/)).toBeVisible()
    await user.click(screen.getByRole('button', { name: '确认发送范围…' }))
    await user.click(within(await screen.findByRole('alertdialog')).getByRole('button', { name: '确认' }))
    expect(await status('已确认：OpenAI（ChatGPT）')).toBeVisible()
    expect(await screen.findByText('运行中')).toBeVisible()
    expect((await hub()).confirmedCloudEngine).toBe('chatgpt-plan:example-large')
  })
})
