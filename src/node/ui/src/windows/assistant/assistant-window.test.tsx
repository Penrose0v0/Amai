/** 助手面板里用户能做的事，对着模拟的 Node 与 Hub。对话本身的各种走向在 conversation.test.ts。 */
import { Code, ConnectError } from '@connectrpc/connect'
import { act, fireEvent, screen, waitFor, within } from '@testing-library/react'
import { useState } from 'react'
import { describe, expect, test } from 'vitest'
import { HubPhase, IssueAction, IssueKind } from '@/gen/amai/node/v1/node_pb'
import { AssistantService } from '@/gen/amai/v1/assistant_pb'
import { AssistantReadiness, ModelProvider, ModelSource, SettingsService } from '@/gen/amai/v1/settings_pb'
import { setLocale } from '@/lib/i18n'
import { call } from '@/lib/rpc'
import { renderWithMock } from '@/test/render'
import { AssistantWindow } from './assistant-window'

/** 外壳可能丢掉藏着的页面，之后重新载入：窗口的状态全没了，Node 与 Hub 还是原来的。 */
function ReloadablePage() {
  const [page, setPage] = useState(0)
  return (
    <>
      <AssistantWindow key={page} />
      <button onClick={() => setPage(page + 1)}>重新载入页面</button>
    </>
  )
}

async function openPanel(params: Record<string, string> = {}, page = <AssistantWindow />) {
  const view = await renderWithMock(page, { scale: 'empty', ...params })
  view.world.assistant.pace = { searching: 0, thinking: 0, writing: 0 }
  return { ...view, assistant: view.world.assistant }
}

const input = () => screen.getByRole<HTMLTextAreaElement>('textbox', { name: '问点什么…' })
const button = (name: string | RegExp) => screen.getByRole('button', { name })
const findButton = (name: string | RegExp) => screen.findByRole('button', { name })
/** 助手可以用了：建议已经列出来。 */
const ready = () => findButton('我今天做了什么')

describe('writing a question', () => {
  test('Return sends it, Shift-Return starts a new line', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    await user.type(input(), '第一行{Shift>}{Enter}{/Shift}第二行')
    expect(input()).toHaveValue('第一行\n第二行')
    assistant.next({ text: '好的' })
    await user.type(input(), '{Enter}')
    expect(await screen.findByText('好的')).toBeInTheDocument()
    expect(input()).toHaveValue('')
    expect(input()).toHaveFocus()
    expect(assistant.asked).toMatchObject([{ question: '第一行\n第二行', includeMemory: true, attachScreen: false }])
  })

  test.each([
    ['macos', '{Meta>}{Enter}{/Meta}', '{Control>}{Enter}{/Control}'],
    ['windows', '{Control>}{Enter}{/Control}', '{Meta>}{Enter}{/Meta}'],
  ] as const)('the command key works with Return on %s, other modifiers do not send', async (platform, send, other) => {
    const { user, assistant } = await openPanel({ platform })
    await ready()
    await user.type(input(), `问题${other}{Alt>}{Enter}{/Alt}`)
    expect(assistant.asked).toHaveLength(0)
    await user.type(input(), send)
    await waitFor(() => expect(assistant.asked).toHaveLength(1))
  })

  test('Return that confirms a word of the input method does not send', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    await user.type(input(), 'ni hao')
    fireEvent.keyDown(input(), { key: 'Enter', isComposing: true })
    // Safari 在组字结束之后才给出的那一次。
    fireEvent.keyDown(input(), { key: 'Enter', keyCode: 229 })
    expect(assistant.asked).toHaveLength(0)
    expect(input()).toHaveValue('ni hao')
  })

  test('while an answer is being written the next question can be typed but waits', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    assistant.next({ text: '写了一半的回答', holdAt: 4 })
    await user.type(input(), '第一个{Enter}')
    expect(await screen.findByText('写了一半')).toBeInTheDocument()
    await user.type(input(), '第二个{Enter}')
    expect(input()).toHaveValue('第二个')
    expect(assistant.asked).toHaveLength(1)
    assistant.release()
    await findButton('发送 (⌘↩)')
    await user.type(input(), '{Enter}')
    await waitFor(() => expect(assistant.asked).toHaveLength(2))
  })

  test('the current window goes along only when asked for, and the choice belongs to the panel', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    const attach = button('带上屏幕')
    expect(attach).toHaveAttribute('aria-pressed', 'false')
    await user.click(attach)
    await waitFor(() => expect(attach).toHaveAttribute('aria-pressed', 'true'))
    expect(assistant.panel.value.attachScreen).toBe(true)
    expect(input()).toHaveFocus()
    await user.type(input(), '这是什么{Enter}')
    await waitFor(() => expect(assistant.asked).toMatchObject([{ attachScreen: true }]))
  })
})

describe('suggestions', () => {
  test('ask at once and leave a half-written question alone', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    await user.type(input(), '写到一半')
    await user.click(button('概括屏幕上的内容'))
    expect(await screen.findByText('请帮我概括屏幕上正在显示的内容。')).toBeInTheDocument()
    expect(assistant.asked).toMatchObject([{ question: '请帮我概括屏幕上正在显示的内容。', includeMemory: true }])
    expect(input()).toHaveValue('写到一半')
  })

  test('are about the selected text when there is some; translating and polishing do not search memories', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    act(() => assistant.look({ appName: 'Safari', windowTitle: '一篇文章', hasSelection: true }))
    expect(await screen.findByText('正在看 Safari · 一篇文章 · 已选中文字')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: '我今天做了什么' })).not.toBeInTheDocument()
    assistant.next({ text: '译文' })
    await user.click(button('翻译所选内容'))
    await waitFor(() => expect(assistant.asked).toMatchObject([{ question: '请把我选中的内容翻译成中文。', includeMemory: false }]))
    await findButton('重新生成')

    // 对话开始之后又选中了别的文字：不用新开一段对话。
    const actions = within(screen.getByRole('group', { name: '处理选中的文字' }))
    expect(actions.getAllByRole('button').map((action) => action.textContent)).toEqual(['翻译', '润色', '解释', '概括'])
    await user.click(actions.getByRole('button', { name: '解释' }))
    await waitFor(() => expect(assistant.asked.at(-1)).toMatchObject({ question: '请解释我选中的内容。', includeMemory: true }))
  })

  test('say why selected text cannot be read, and lead to the permission', async () => {
    const { user, assistant } = await openPanel()
    act(() => assistant.look({ appName: 'Safari', accessibilityMissing: true }))
    expect(await screen.findByText(/没有辅助功能权限，读不到选中的文字。/)).toBeInTheDocument()
    await user.click(button('授权…'))
    await waitFor(() => expect(button('授权…')).toBeEnabled())
  })
})

describe('an answer', () => {
  test('says what is happening until the first words arrive', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    assistant.next({ text: '回答', holdAt: -1 }, { text: '翻译好了', holdAt: 0 })
    await user.type(input(), '问题{Enter}')
    expect(await screen.findByText('正在检索记忆…')).toBeInTheDocument()
    expect(screen.getByRole('log')).toHaveAttribute('aria-busy', 'true')
    assistant.release()
    expect(await screen.findByText('回答')).toBeInTheDocument()
    await waitFor(() => expect(screen.getByRole('log')).toHaveAttribute('aria-busy', 'false'))

    // 只处理选中的文字时没有检索，不说"正在检索记忆"。
    act(() => assistant.look({ appName: 'Safari', hasSelection: true }))
    await user.click(await findButton('翻译'))
    expect(await screen.findByText('正在整理回答…')).toBeInTheDocument()
    expect(screen.queryByText('正在检索记忆…')).not.toBeInTheDocument()
  })

  test('that was stopped keeps its text and offers to ask again, not to regenerate', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    assistant.next({ text: '写了一半的回答', holdAt: 4 }, { text: '完整的回答' })
    await user.type(input(), '问题{Enter}')
    expect(await screen.findByText('写了一半')).toBeInTheDocument()
    await user.click(button('停止'))
    expect(screen.getByText('已停止')).toBeInTheDocument()
    expect(screen.getByText('写了一半')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: '重新生成' })).not.toBeInTheDocument()

    await user.click(button('重试'))
    expect(await screen.findByText('完整的回答')).toBeInTheDocument()
    expect(screen.queryByText('写了一半')).not.toBeInTheDocument()
    expect(screen.getAllByText('问题')).toHaveLength(1)
    expect(await findButton('重新生成')).toBeInTheDocument()
  })

  test.each([
    ['unreachable', '连不上 Amai Hub。'],
    ['model', '助手现在不可用：Amai Hub 上的助手模型没有就绪。'],
    ['unpaired', '这台设备与 Amai Hub 的配对已经失效，需要重新配对。'],
    ['cut off', '出错了，请重试。'],
  ] as const)('that failed halfway (%s) keeps its text and says why', async (how, reason) => {
    const { user, assistant } = await openPanel()
    await ready()
    assistant.next({ text: '写了一半的回答', fails: { at: 'middle', how } }, { text: '完整的回答' })
    await user.type(input(), '问题{Enter}')
    expect(await screen.findByRole('alert')).toHaveTextContent(reason)
    // 模拟的 Hub 在写到一半时出错。
    expect(screen.getByText('写了一')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: '重新生成' })).not.toBeInTheDocument()
    await user.click(button('重试'))
    expect(await screen.findByText('完整的回答')).toBeInTheDocument()
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
  })

  test('that is empty says so', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    assistant.next({ text: '' })
    await user.type(input(), '问题{Enter}')
    expect(await screen.findByText('（模型没有给出回答）')).toBeInTheDocument()
    expect(button('重试')).toBeInTheDocument()
  })

  test('can be copied and regenerated; earlier ones only copied', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    assistant.next({ text: '**第一**个' }, { text: '第二个' }, { text: '换过的第二个' })
    await user.type(input(), '一{Enter}')
    await screen.findByText('第一')
    await findButton('发送 (⌘↩)')
    await user.type(input(), '二{Enter}')
    await screen.findByText('第二个')

    const [first] = screen.getAllByRole('button', { name: '复制' })
    await user.click(first!)
    expect(await navigator.clipboard.readText()).toBe('**第一**个')
    expect(await findButton('已复制')).toBeInTheDocument()
    // 接着打字，字仍然进输入框。
    expect(input()).toHaveFocus()

    await user.click(await findButton('重新生成'))
    expect(await screen.findByText('换过的第二个')).toBeInTheDocument()
    expect(screen.queryByText('第二个')).not.toBeInTheDocument()
    expect(screen.getByText('第一')).toBeInTheDocument()
  })

  test('lists the memories it used, and opens them in the main window', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    assistant.next({
      text: '有来源的回答',
      sources: [
        { category: 'daily', date: '2026-12-03', section: '下午' },
        { category: 'work', section: 'Lumen', date: '2026-12-01' },
        { category: 'daily' },
        ...Array.from({ length: 7 }, (_, index) => ({ category: 'goals', section: `目标 ${index + 1}` })),
      ],
    })
    await user.type(input(), '问题{Enter}')
    const sources = within(await screen.findByRole('group', { name: '记忆来源' }))
    expect(sources.getAllByRole('button').map(({ textContent }) => textContent)).toEqual([
      '2026-12-03 · 下午',
      '工作 · Lumen · 2026-12-01',
      '每日记录',
      '目标 · 目标 1',
      '目标 · 目标 2',
      '目标 · 目标 3',
      '目标 · 目标 4',
      '目标 · 目标 5',
      '显示全部 10 条',
    ])
    await user.click(sources.getByRole('button', { name: '显示全部 10 条' }))
    expect(sources.getAllByRole('button')).toHaveLength(10)
    await user.click(sources.getByRole('button', { name: '工作 · Lumen · 2026-12-01' }))
    await waitFor(() => expect(assistant.openedSources).toMatchObject([{ category: 'work', section: 'Lumen', date: '2026-12-01' }]))
  })

  test('is prepared for the next question as soon as it ends', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    await waitFor(() => expect(assistant.prepared).toHaveLength(1))
    assistant.next({ text: '回答', holdAt: 0 })
    await user.type(input(), '问题{Enter}')
    await screen.findByText('正在整理回答…')
    // 正在回答时换了窗口：等这一轮结束再准备。
    act(() => assistant.look({ appName: 'Safari' }))
    await screen.findByText('正在看 Safari')
    expect(assistant.prepared).toHaveLength(1)
    assistant.release()
    await waitFor(() => expect(assistant.prepared).toHaveLength(2))
    act(() => assistant.look({ appName: 'Mail' }))
    await waitFor(() => expect(assistant.prepared).toHaveLength(3))
    expect(new Set(assistant.prepared).size).toBe(1)
  })
})

describe('the panel', () => {
  const isOpen = (assistant: Awaited<ReturnType<typeof openPanel>>['assistant']) => assistant.panel.value.visible

  test.each([false, true])('closes the same way with Escape and with its button (pinned: %s)', async (pinned) => {
    const { user, assistant } = await openPanel()
    await ready()
    if (pinned) await user.click(button('固定面板'))
    await waitFor(() => expect(button('固定面板')).toHaveAttribute('aria-pressed', String(pinned)))
    expect(assistant.panel.value.pinned).toBe(pinned)

    await user.keyboard('{Escape}')
    await waitFor(() => expect(isOpen(assistant)).toBe(false))
    act(() => assistant.summon())
    await waitFor(() => expect(isOpen(assistant)).toBe(true))
    await user.click(button('关闭 (esc)'))
    await waitFor(() => expect(isOpen(assistant)).toBe(false))
  })

  test('stays open when Escape is meant for something else', async () => {
    const { user, assistant } = await openPanel({ scale: 'normal' })
    await ready()
    // 放弃输入法里正在写的词。
    fireEvent.keyDown(input(), { key: 'Escape', isComposing: true })
    await user.click(button('查看历史对话'))
    await screen.findByRole('dialog', { name: '对话历史' })
    await user.keyboard('{Escape}')
    await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument())
    expect(isOpen(assistant)).toBe(true)
    await waitFor(() => expect(input()).toHaveFocus())
  })

  test('says that an excluded app was not read as soon as it opens', async () => {
    const { assistant } = await openPanel()
    await screen.findByText('正在看 Xcode · SyncEngine.swift — Lumen')
    act(() => assistant.hide())
    act(() => {
      assistant.block()
      assistant.summon()
    })
    expect(await screen.findByText('当前应用在隐私排除范围内，未读取屏幕')).toBeInTheDocument()
    expect(assistant.asked).toHaveLength(0)
    expect(screen.queryByText(/正在看/)).not.toBeInTheDocument()
    act(() => assistant.look())
    expect(await screen.findByText(/正在看 Xcode/)).toBeInTheDocument()
    expect(screen.queryByText('当前应用在隐私排除范围内，未读取屏幕')).not.toBeInTheDocument()
  })

  test('starts a new conversation after being closed for a while, otherwise continues', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    assistant.next({ text: '第一个回答' })
    await user.type(input(), '问题{Enter}')
    await screen.findByText('第一个回答')
    await user.type(input(), '写到一半')

    act(() => assistant.hide())
    act(() => assistant.summon())
    await waitFor(() => expect(assistant.panel.value.shownCount).toBe(2n))
    expect(screen.getByText('第一个回答')).toBeInTheDocument()
    expect(input()).toHaveValue('写到一半')

    act(() => assistant.hide())
    act(() => assistant.summon({ newSession: true }))
    await ready()
    expect(screen.queryByText('第一个回答')).not.toBeInTheDocument()
    expect(input()).toHaveValue('')
    expect(input()).toHaveFocus()
  })

  test('keeps a question that was half written before anything was asked', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    await user.type(input(), '写到一半')
    act(() => assistant.hide())
    act(() => assistant.summon({ newSession: true }))
    await waitFor(() => expect(assistant.prepared).toHaveLength(2))
    expect(input()).toHaveValue('写到一半')
  })

  describe('when its page is loaded again', () => {
    const askOnce = async ({ user, assistant }: Awaited<ReturnType<typeof openPanel>>, question: string, answer: string) => {
      assistant.next({ text: answer })
      await user.type(input(), `${question}{Enter}`)
      await screen.findByText(answer)
    }
    const reload = async ({ user }: Awaited<ReturnType<typeof openPanel>>) => {
      const before = input()
      await user.click(button('重新载入页面'))
      expect(before).not.toBeInTheDocument()
    }

    test('because it crashed, the conversation is still there', async () => {
      const panel = await openPanel({}, <ReloadablePage />)
      await ready()
      await askOnce(panel, '第一个问题', '第一个回答')
      await reload(panel)
      expect(await screen.findByText('第一个回答')).toBeInTheDocument()

      // 这一次唤出开始了新的对话：崩溃之后接回来的是新的这一段。
      act(() => panel.assistant.hide())
      act(() => panel.assistant.summon({ newSession: true }))
      await ready()
      await askOnce(panel, '第二个问题', '第二个回答')
      await reload(panel)
      expect(await screen.findByText('第二个回答')).toBeInTheDocument()
      expect(screen.queryByText('第一个回答')).not.toBeInTheDocument()
    })

    test('because the hidden panel had dropped it, the same rules apply as without', async () => {
      const panel = await openPanel({}, <ReloadablePage />)
      const dropPage = async () => {
        act(() => panel.assistant.hide())
        sessionStorage.clear()
        await reload(panel)
      }
      await ready()
      await askOnce(panel, '第一个问题', '第一个回答')
      await dropPage()
      act(() => panel.assistant.summon())
      expect(await screen.findByText('第一个回答')).toBeInTheDocument()

      await dropPage()
      act(() => panel.assistant.summon({ newSession: true }))
      await ready()
      expect(screen.queryByText('第一个回答')).not.toBeInTheDocument()
    })
  })

  test('a new conversation can be started with the keyboard', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    assistant.next({ text: '第一个回答' })
    await user.type(input(), '问题{Enter}')
    await screen.findByText('第一个回答')
    await user.keyboard('{Meta>}n{/Meta}')
    await ready()
    const [before] = assistant.asked
    await user.type(input(), '另一段{Enter}')
    await waitFor(() => expect(assistant.asked).toHaveLength(2))
    expect(assistant.asked[1]?.sessionId).not.toBe(before?.sessionId)
  })

  test('names the model in use and says where the content goes', async () => {
    const { user, world } = await openPanel()
    const model = await findButton('Using ChatGPT plan · example-large')
    await user.hover(model)
    expect(await screen.findByRole('tooltip')).toHaveTextContent('云端模型：对话内容、屏幕上下文和检索到的记忆会发送给该服务。')
    await user.click(model)
    await waitFor(() => expect(world.opened).toEqual(['settings:ASSISTANT']))
  })

  test.each([
    [{}, '本机的模型服务：内容不离开这台 Mac。'],
    [{ remote: '1' }, '模型服务运行在「Demo Hub」上：内容只发送到那台设备。'],
  ])('a model on the machine of the hub (%o)', async (params, explanation) => {
    const { user } = await openPanel(params)
    const model = { source: ModelSource.API_KEY, provider: ModelProvider.OPENAI, openaiBaseUrl: 'http://127.0.0.1:11434/v1', openaiModel: 'local-model' }
    await call(SettingsService.method.updateSettings, { settings: { assistant: { model } }, updateMask: { paths: ['assistant.model'] } })
    await user.hover(await findButton('API Key · 127.0.0.1 · local-model'))
    expect(await screen.findByRole('tooltip')).toHaveTextContent(explanation)
  })
})

describe('when the assistant cannot answer', () => {
  test('a hub that cannot be reached is not taken for a missing model', async () => {
    const { user, world, assistant } = await openPanel({ offline: '1' })
    expect(await screen.findByText('连不上 Amai Hub。')).toBeInTheDocument()
    expect(screen.queryByText('先为助手选择一个模型')).not.toBeInTheDocument()
    expect(button('重新启动 Amai')).toBeInTheDocument()
    await user.type(input(), '问题{Enter}')
    expect(input()).toHaveValue('问题')
    expect(assistant.asked).toHaveLength(0)

    act(() => world.setReachable(true))
    await ready()
    await user.type(input(), '{Enter}')
    await waitFor(() => expect(assistant.asked).toHaveLength(1))
  })

  test('a hub on another device can be tried again', async () => {
    const { user, world } = await openPanel({ offline: '1', remote: '1' })
    expect(await screen.findByText(/连不上「Demo Hub」上的 Amai Hub/)).toBeInTheDocument()
    await user.click(button('打开设备设置…'))
    await waitFor(() => expect(world.opened).toEqual(['settings:DEVICES']))
    await user.click(button('重试'))
    expect(await screen.findByText('正在连接…')).toBeInTheDocument()
    expect(await ready()).toBeInTheDocument()
  })

  test('there is nothing to do while the hub is starting', async () => {
    const { world } = await openPanel()
    await ready()
    act(() => world.report({ hub: { phase: HubPhase.CONNECTING } }))
    expect(await screen.findByText('正在连接…')).toBeInTheDocument()
    act(() => world.report({ hub: { phase: HubPhase.UPGRADING_DATABASE, progressPercent: 40 }, issues: [{ kind: IssueKind.HUB_PROCESS, actions: [] }] }))
    expect(await screen.findByText(/正在升级数据库（40%）/)).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /重试|重新启动/ })).not.toBeInTheDocument()
  })

  test.each([
    [{ readiness: AssistantReadiness.NO_MODEL }, '先为助手选择一个模型', '还没有选择 Agent 模型。请在设置的「助手」中选择。'],
    [{ readiness: AssistantReadiness.CLOUD_NOT_ACKNOWLEDGED }, '助手还没有准备好', '所选模型在云端运行。请先在设置的「助手」中确认发送范围。'],
    [{ readiness: AssistantReadiness.UNAVAILABLE, failureKind: 'usage_limit' }, '助手还没有准备好', '订阅额度已用尽'],
    [{ readiness: AssistantReadiness.UNAVAILABLE, failureKind: 'missing_api_key' }, '助手还没有准备好', '未设置 Anthropic API Key'],
  ])('a model that is not ready (%o) leads to the settings', async (problem, title, reason) => {
    const { user, world, assistant } = await openPanel()
    await ready()
    assistant.problem = problem
    act(() => assistant.hide())
    act(() => assistant.summon())
    expect(await screen.findByText(title)).toBeInTheDocument()
    expect(screen.getByText(reason)).toBeInTheDocument()
    await user.click(button('打开设置…'))
    await waitFor(() => expect(world.opened).toEqual(['settings:ASSISTANT']))
  })

  test('the conversation stays readable, with the reason below it', async () => {
    const { user, world, assistant } = await openPanel()
    await ready()
    assistant.next({ text: '第一个回答' })
    await user.type(input(), '问题{Enter}')
    await screen.findByText('第一个回答')
    act(() => world.report({ hub: { phase: HubPhase.RESTARTING, attempt: 2 }, issues: [{ kind: IssueKind.HUB_PROCESS, actions: [IssueAction.RELAUNCH] }] }))
    expect(await screen.findByText(/正在重新启动（第 2 次）/)).toBeInTheDocument()
    expect(screen.getByText('第一个回答')).toBeInTheDocument()
    expect(button('发送 (⌘↩)')).toHaveAttribute('aria-disabled', 'true')
  })

  test('the reason why the model failed is looked up again after a failed answer', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    assistant.next({ holdAt: -1, fails: { at: 'context', how: 'model' } })
    await user.type(input(), '问题{Enter}')
    await screen.findByText('正在检索记忆…')
    assistant.problem = { readiness: AssistantReadiness.UNAVAILABLE, failureKind: 'usage_limit' }
    assistant.release()
    expect(await screen.findByRole('alert')).toHaveTextContent('助手现在不可用：Amai Hub 上的助手模型没有就绪。')
    expect(await screen.findByText('订阅额度已用尽')).toBeInTheDocument()
  })
})

describe('earlier conversations', () => {
  const openHistory = async (user: Awaited<ReturnType<typeof openPanel>>['user']) => {
    await user.click(button('查看历史对话'))
    const history = within(await screen.findByRole('dialog', { name: '对话历史' }))
    await history.findAllByRole('listitem')
    return history
  }

  test('can be opened and continued', async () => {
    const { user, assistant } = await openPanel({ scale: 'normal' })
    await ready()
    const history = await openHistory(user)
    await user.click(history.getByRole('button', { name: /^混合逻辑时钟/ }))
    expect(await screen.findByText('那两台设备同时改了同一段呢')).toBeInTheDocument()
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument()
    await waitFor(() => expect(input()).toHaveFocus())
    assistant.next({ text: '接着回答' })
    await user.type(input(), '接着问{Enter}')
    await waitFor(() => expect(assistant.asked).toMatchObject([{ sessionId: 'seed-clocks' }]))
    // 再打开时，刚问过的这一段标着是正在看的。
    await findButton('重新生成')
    expect((await openHistory(user)).getByRole('button', { name: /^混合逻辑时钟/, current: true })).toBeInTheDocument()
  })

  test('are walked through, opened and deleted with the keyboard', async () => {
    const { user } = await openPanel({ scale: 'normal' })
    await ready()
    const history = await openHistory(user)
    const rows = history.getAllByRole('listitem').map((row) => within(row).getAllByRole('button')[0])
    await user.keyboard('{ArrowDown}')
    await user.keyboard('{ArrowDown}')
    expect(rows[1]).toHaveFocus()
    await user.keyboard('{ArrowUp}')
    expect(rows[0]).toHaveFocus()

    await user.keyboard('{Backspace}')
    expect(await screen.findByRole('alertdialog', { name: '删除这个对话？' })).toBeInTheDocument()
    await user.keyboard('{Escape}')
    await waitFor(() => expect(rows[0]).toHaveFocus())
    await user.keyboard('{Enter}')
    expect(await screen.findByText('那两台设备同时改了同一段呢')).toBeInTheDocument()
  })

  test('are deleted after asking; the one being read makes room for a new conversation', async () => {
    const { user, assistant } = await openPanel({ scale: 'normal' })
    await ready()
    await user.click((await openHistory(user)).getByRole('button', { name: /^混合逻辑时钟/ }))
    await screen.findByText('那两台设备同时改了同一段呢')
    const history = await openHistory(user)
    const count = assistant.conversations.size
    await user.click(history.getByRole('button', { name: /^删除「混合逻辑时钟/ }))
    const dialog = within(await screen.findByRole('alertdialog', { name: '删除这个对话？' }))
    await user.click(dialog.getByRole('button', { name: '取消' }))
    expect(assistant.conversations.size).toBe(count)

    await user.click(history.getByRole('button', { name: /^删除「混合逻辑时钟/ }))
    await user.click(await screen.findByRole('button', { name: '删除' }))
    await waitFor(() => expect(history.queryByRole('button', { name: /^混合逻辑时钟/ })).not.toBeInTheDocument())
    expect(assistant.conversations.has('seed-clocks')).toBe(false)
    await ready()
  })

  test('that cannot be deleted stay, with the reason', async () => {
    const { user, world, assistant } = await openPanel({ scale: 'normal' })
    await ready()
    world.fail(AssistantService.method.deleteAssistantSession, new ConnectError('stopped', Code.Internal))
    const history = await openHistory(user)
    await user.click(history.getAllByRole('button', { name: /^删除「/ })[0]!)
    await user.click(await screen.findByRole('button', { name: '删除' }))
    expect(await screen.findByRole('alert')).toHaveTextContent('出错了，请重试。')
    expect(assistant.conversations.size).toBe(5)
  })

  test('one that could not be read is read again when the hub is back', async () => {
    const { user, world } = await openPanel({ scale: 'normal' })
    await ready()
    const history = await openHistory(user)
    world.fail(AssistantService.method.getAssistantTranscript, new ConnectError('stopped', Code.Internal))
    await user.click(history.getByRole('button', { name: /^混合逻辑时钟/ }))
    expect(await screen.findByText('这段对话没有读出来')).toBeInTheDocument()
    world.recover(AssistantService.method.getAssistantTranscript)
    act(() => world.setReachable(false))
    await waitFor(() => expect(button('发送 (⌘↩)')).toHaveAttribute('aria-disabled', 'true'))
    act(() => world.setReachable(true))
    expect(await screen.findByText('那两台设备同时改了同一段呢')).toBeInTheDocument()
  })

  test('says so when there are none', async () => {
    const { user } = await openPanel()
    await ready()
    await user.click(button('查看历史对话'))
    expect(await screen.findByText('还没有对话')).toBeInTheDocument()
  })
})

describe('deleting part of a conversation', () => {
  const askTwice = async (panel: Awaited<ReturnType<typeof openPanel>>) => {
    panel.assistant.next({ text: '第一个回答' }, { text: '第二个回答' })
    await ready()
    await panel.user.type(input(), '第一个问题{Enter}')
    await screen.findByText('第一个回答')
    await findButton('重新生成')
    await panel.user.type(input(), '第二个问题{Enter}')
    await screen.findByText('第二个回答')
    await findButton('重新生成')
  }
  const recorded = ({ assistant }: Awaited<ReturnType<typeof openPanel>>) => [...assistant.conversations.values()].flatMap(({ messages }) => messages.map(({ text }) => text))

  test('an answer goes, the question stays and can be asked again', async () => {
    const panel = await openPanel()
    await askTwice(panel)
    await panel.user.click(screen.getAllByRole('button', { name: '删除这条回答' })[1]!)
    await panel.user.click(within(await screen.findByRole('alertdialog', { name: '删除这条回答？' })).getByRole('button', { name: '删除' }))
    expect(await screen.findByText('这个问题还没有回答。')).toBeInTheDocument()
    expect(recorded(panel)).toEqual(['第一个问题', '第一个回答', '第二个问题'])
    expect(button('重试')).toBeInTheDocument()
    await waitFor(() => expect(input()).toHaveFocus())
  })

  test('a question goes with its answer; the last one takes the conversation with it', async () => {
    const panel = await openPanel()
    await askTwice(panel)
    const remove = async () => {
      await panel.user.click(screen.getAllByRole('button', { name: '删除这个问题和它的回答' })[0]!)
      await panel.user.click(within(await screen.findByRole('alertdialog', { name: '删除这个问题和它的回答？' })).getByRole('button', { name: '删除' }))
    }
    await remove()
    await waitFor(() => expect(screen.queryByText('第一个问题')).not.toBeInTheDocument())
    expect(recorded(panel)).toEqual(['第二个问题', '第二个回答'])
    await remove()
    await ready()
    expect(panel.assistant.conversations.size).toBe(0)
  })

  test('that fails keeps it, with the reason', async () => {
    const panel = await openPanel()
    await askTwice(panel)
    panel.world.fail(AssistantService.method.deleteAssistantMessage, new ConnectError('stopped', Code.Internal))
    await panel.user.click(screen.getAllByRole('button', { name: '删除这条回答' })[0]!)
    await panel.user.click(await screen.findByRole('button', { name: '删除' }))
    expect(await screen.findByRole('alert')).toHaveTextContent('出错了，请重试。')
    expect(recorded(panel)).toHaveLength(4)
  })
})

test('names change with the language, also in answers that are already there', async () => {
  const { user, assistant } = await openPanel()
  await ready()
  assistant.next({ text: '```sh\nls\n```' })
  await user.type(input(), '问题{Enter}')
  await findButton('复制代码')
  await act(() => setLocale('en'))
  expect(await findButton('Copy code')).toBeInTheDocument()
  expect(button('Regenerate')).toBeInTheDocument()
})
