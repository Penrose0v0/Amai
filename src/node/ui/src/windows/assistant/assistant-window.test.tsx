/** 助手面板里用户能做的事，对着模拟的 Node 与 Agent。等待批准的操作在 approvals.test.tsx。 */
import { Code, ConnectError } from '@connectrpc/connect'
import { act, fireEvent, screen, waitFor, within } from '@testing-library/react'
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest'
import { AgentProblemKind, AgentService, AgentStatus, BackendLogin } from '@/gen/amai/node/v1/agent_pb'
import { AssistantService } from '@/gen/amai/node/v1/assistant_pb'
import { setLocale } from '@/lib/i18n'
import { WITHHELD_LINE } from '@/mock/assistant'
import { renderWithMock } from '@/test/render'
import { AssistantWindow } from './assistant-window'

async function openPanel(params: Record<string, string> = {}) {
  const view = await renderWithMock(<AssistantWindow />, { scale: 'empty', agent: 'remote', ...params })
  const { assistant, agent } = view.world
  assistant.pace = { sending: 0, tool: 0, thinking: 0, writing: 0 }
  return { ...view, assistant, agent }
}

type Panel = Awaited<ReturnType<typeof openPanel>>

const input = () => screen.getByRole<HTMLTextAreaElement>('textbox', { name: '问点什么…' })
const button = (name: string | RegExp) => screen.getByRole('button', { name })
const findButton = (name: string | RegExp) => screen.findByRole('button', { name })
/** 可以提问了：建议已经列出来。 */
const ready = () => findButton('我今天做了什么')
/** 这一轮结束了。 */
const answered = () => findButton('重新生成')

async function askOnce({ user, assistant }: Panel, question: string, answer: string) {
  assistant.next({ text: answer })
  await user.type(input(), `${question}{Enter}`)
  await screen.findByText(answer)
  await answered()
}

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
    expect(assistant.asked).toEqual(['第一行\n第二行'])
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

  test('is sent once, however fast Return is pressed again', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    await user.type(input(), '问题')
    fireEvent.keyDown(input(), { key: 'Enter' })
    fireEvent.keyDown(input(), { key: 'Enter' })
    await answered()
    expect(assistant.asked).toEqual(['问题'])
  })

  test('goes on during an answer: what is said then is read in the same turn', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    assistant.next({ text: '写了一半的回答', holdAt: 4 }, { text: '都看到了' })
    await user.type(input(), '第一个{Enter}')
    expect(await screen.findByText('写了一半')).toBeInTheDocument()
    // 没有写什么时只有停止。
    expect(screen.queryByRole('button', { name: '发送 (⌘↩)' })).not.toBeInTheDocument()
    await user.type(input(), '第二个')
    expect(button('停止')).toBeInTheDocument()
    await user.click(button('发送 (⌘↩)'))
    expect(await screen.findByText('已收到，做完手上这一步就看')).toBeInTheDocument()
    expect(input()).toHaveValue('')
    expect(assistant.asked).toEqual(['第一个', '第二个'])
    assistant.release()
    expect(await screen.findByText('都看到了')).toBeInTheDocument()
    expect(screen.getByText('写了一半的回答')).toBeInTheDocument()
    await answered()
  })

  test('the choice to include the screen belongs to the panel', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    const attach = button('带上屏幕')
    expect(attach).toHaveAttribute('aria-pressed', 'false')
    await user.click(attach)
    await waitFor(() => expect(attach).toHaveAttribute('aria-pressed', 'true'))
    expect(assistant.panel.value.attachScreen).toBe(true)
    expect(input()).toHaveFocus()
  })
})

describe('who answers, and how much is asked first', () => {
  const mode = (name: string) => findButton(`做事之前：${name}`)
  const model = (name: string) => findButton(`模型：${name}`)
  const choice = (name: string | RegExp) => screen.findByRole('menuitemradio', { name })

  test('the mode is chosen next to the input, for this and later conversations', async () => {
    const panel = await openPanel()
    const { user, assistant } = panel
    await user.click(await mode('手动'))
    expect(await choice(/^手动/)).toBeChecked()
    await user.click(await choice(/^自动/))
    await mode('自动')
    await waitFor(() => expect(input()).toHaveFocus())
    await askOnce(panel, '问题', '好的')
    await user.click(button('新建对话 (⌘N)'))
    await mode('自动')
    expect(assistant.current.exchanges).toHaveLength(0)
  })

  test('allowing everything is confirmed and ends with the conversation', async () => {
    const { user } = await openPanel()
    await user.click(await mode('手动'))
    await user.click(await choice(/^都不问/))
    await user.click(within(await screen.findByRole('alertdialog', { name: '这段对话里全部直接允许？' })).getByRole('button', { name: '取消' }))
    await user.click(await mode('手动'))
    await user.click(await choice(/^都不问/))
    await user.click(within(await screen.findByRole('alertdialog')).getByRole('button', { name: '全部直接允许' }))
    await mode('都不问')
    await user.click(button('新建对话 (⌘N)'))
    await mode('手动')
  })

  test('the models of every backend that works are offered; the one in use is marked', async () => {
    const { user, agent } = await openPanel()
    await user.click(await model('默认模型'))
    expect(await choice(/^Default/)).toBeChecked()
    expect(screen.queryByText('Codex')).not.toBeInTheDocument()
    await user.keyboard('{Escape}')
    const settings = agent.state.value.settings!
    act(() => agent.set({ settings: { ...settings, backends: settings.backends.map((one) => ({ ...one, login: BackendLogin.OWN })) } }))
    await user.click(await model('默认模型'))
    await user.click(await choice('codex-small'))
    await model('codex-small')
    expect(await screen.findByText('Codex · Demo Studio')).toBeInTheDocument()
    await waitFor(() => expect(input()).toHaveFocus())
  })

  test('how hard it thinks is chosen next to the model, and follows it', async () => {
    const { user, assistant } = await openPanel()
    const effort = (name: string) => findButton(`思考强度：${name}`)
    await user.click(await effort('默认强度'))
    expect(await choice(/^高/)).toBeChecked()
    await user.click(await choice(/^最高/))
    await effort('强度：最高')
    expect(assistant.current.answering?.effort).toBe('max')
    await waitFor(() => expect(input()).toHaveFocus())
    // 新的模型也有这一级：留着。
    await user.click(await model('默认模型'))
    await user.click(await choice(/^Large/))
    await model('Large')
    await effort('强度：最高')
    // 没有这一级的模型不能选，也就不再显示。
    await user.click(await model('Large'))
    await user.click(await choice(/^Small/))
    await model('Small')
    await waitFor(() => expect(screen.queryByRole('button', { name: /^思考强度/ })).not.toBeInTheDocument())
    expect(assistant.current.answering?.effort).toBe('')
  })

  test('a refused choice says why and leaves everything as it was', async () => {
    const { user, agent } = await openPanel()
    await user.click(await mode('手动'))
    agent.refuse({ kind: AgentProblemKind.UNREACHABLE })
    await user.click(await choice(/^自动/))
    expect(await screen.findByRole('alert')).toHaveTextContent('连不上 Amai Agent。')
    await mode('手动')
  })

  test('nothing is offered by an agent that is too old, and no auto by a backend that cannot judge', async () => {
    const { user, agent } = await openPanel()
    const settings = agent.state.value.settings!
    act(() => agent.set({ settings: { ...settings, permissions: 'auto', backends: settings.backends.map((one) => ({ ...one, judges: false })) } }))
    await user.click(await mode('手动'))
    await choice(/^手动/)
    expect(screen.queryByRole('menuitemradio', { name: /^自动/ })).not.toBeInTheDocument()
    await user.keyboard('{Escape}')
    act(() => agent.set({ settings: { ...settings, selectable: false } }))
    await waitFor(() => expect(screen.queryByRole('button', { name: /^做事之前/ })).not.toBeInTheDocument())
    expect(screen.queryByRole('button', { name: /^模型/ })).not.toBeInTheDocument()
  })
})

describe('files sent with a question', () => {
  const picture = new File(['png'], '截图.png', { type: 'image/png' })
  const notes = new File(['x'.repeat((1 << 20) + 5)], 'notes.txt', { type: 'text/plain' })
  const attached = () => screen.queryAllByRole('button', { name: /^拿掉「/ }).map((one) => one.getAttribute('aria-label'))
  const sent = ({ assistant }: Panel) => [...assistant.files.values()].map(({ file }) => [file.name, Number(file.size)])

  beforeEach(() => {
    vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:picture')
    vi.spyOn(URL, 'revokeObjectURL').mockReturnValue()
  })
  afterEach(() => vi.restoreAllMocks())

  test('are chosen, pasted or dropped, can be taken out, and stay in the conversation', async () => {
    const panel = await openPanel()
    const { user, assistant } = panel
    await ready()
    await user.upload(screen.getByTestId('file-picker'), [notes, picture])
    expect(attached()).toEqual(['拿掉「notes.txt」', '拿掉「截图.png」'])
    await user.click(button('拿掉「截图.png」'))
    fireEvent.paste(input(), { clipboardData: { types: ['Files'], files: [picture] } })
    const dataTransfer = { types: ['Files'], files: [new File(['a,b'], 'table.csv')], items: [{ kind: 'file', webkitGetAsEntry: () => ({ isDirectory: false }) }] }
    fireEvent.dragOver(document.body, { dataTransfer })
    expect(screen.getByText('松开，随问题发送')).toBeInTheDocument()
    fireEvent.drop(document.body, { dataTransfer })
    expect(screen.queryByText('松开，随问题发送')).not.toBeInTheDocument()
    expect(attached()).toEqual(['拿掉「notes.txt」', '拿掉「截图.png」', '拿掉「table.csv」'])

    // 不写字也可以发。
    assistant.next({ text: '看过了' })
    await user.click(button('发送 (⌘↩)'))
    expect(await screen.findByText('看过了')).toBeInTheDocument()
    expect(attached()).toEqual([])
    expect(sent(panel)).toEqual([
      ['notes.txt', (1 << 20) + 5],
      ['截图.png', 3],
      ['table.csv', 3],
    ])
    const files = within(screen.getByRole('list', { name: '发送的文件' }))
    expect(files.getByText('notes.txt')).toBeInTheDocument()
    await user.click(files.getByRole('button', { name: '放大「截图.png」' }))
    expect(within(await screen.findByRole('dialog')).getByRole('img', { name: '截图.png' })).toBeInTheDocument()
  })

  test('a folder is refused, pasted text is only text', async () => {
    const { user } = await openPanel()
    await ready()
    fireEvent.drop(document.body, { dataTransfer: { types: ['Files'], files: [new File([], 'folder')], items: [{ kind: 'file', webkitGetAsEntry: () => ({ isDirectory: true }) }] } })
    expect(await screen.findByRole('alert')).toHaveTextContent('不能发送文件夹，请选择里面的文件。')
    fireEvent.paste(input(), { clipboardData: { types: ['text/plain', 'text/html', 'Files'], files: [picture] } })
    expect(attached()).toEqual([])
    await user.type(input(), '问题')
    expect(input()).toHaveValue('问题')
  })

  test('come back with the words when the question was not asked', async () => {
    const panel = await openPanel()
    const { user, assistant } = panel
    await ready()
    await user.upload(screen.getByTestId('file-picker'), picture)
    await user.type(input(), '这是什么')
    assistant.next({ refused: { kind: AgentProblemKind.UNREACHABLE } }, { text: '一张截图' })
    await user.type(input(), '{Enter}')
    expect(await screen.findByRole('alert')).toBeInTheDocument()
    expect(input()).toHaveValue('这是什么')
    expect(attached()).toEqual(['拿掉「截图.png」'])
    await user.type(input(), '{Enter}')
    expect(await screen.findByText('一张截图')).toBeInTheDocument()
  })
})

describe('the last question', () => {
  const edit = () => findButton('修改问题')

  test('can be changed and asked again, files included, while the draft waits', async () => {
    const panel = await openPanel()
    const { user, assistant } = panel
    await ready()
    await askOnce(panel, '第一个', '第一个回答')
    await user.upload(screen.getByTestId('file-picker'), new File(['a'], 'a.txt', { type: 'text/plain' }))
    await askOnce(panel, '写错的问题', '答错了')
    expect(screen.getAllByRole('button', { name: '修改问题' })).toHaveLength(1)
    await user.type(input(), '写到一半')

    await user.click(await edit())
    expect(screen.getByText('正在修改上一个问题，发送后重新回答。')).toBeInTheDocument()
    expect(input()).toHaveValue('写错的问题')
    expect(input()).toHaveFocus()
    await user.click(button('不改了'))
    expect(input()).toHaveValue('写到一半')
    expect(screen.queryByRole('button', { name: '拿掉「a.txt」' })).not.toBeInTheDocument()

    await user.click(await edit())
    expect(button('拿掉「a.txt」')).toBeInTheDocument()
    await user.clear(input())
    assistant.next({ text: '答对了' })
    await user.type(input(), '改好的问题{Enter}')
    expect(await screen.findByText('答对了')).toBeInTheDocument()
    expect(screen.queryByText('答错了')).not.toBeInTheDocument()
    expect(screen.queryByText('写错的问题')).not.toBeInTheDocument()
    expect(screen.getByText('第一个回答')).toBeInTheDocument()
    expect(within(screen.getByRole('list', { name: '发送的文件' })).getByText('a.txt')).toBeInTheDocument()
    expect(input()).toHaveValue('写到一半')
    expect(screen.queryByText('正在修改上一个问题，发送后重新回答。')).not.toBeInTheDocument()
  })

  test('stays as it was when the change is refused, and the change is not lost', async () => {
    const panel = await openPanel()
    const { user, assistant } = panel
    await ready()
    await askOnce(panel, '问题', '原来的回答')
    await user.click(await edit())
    assistant.next({ refused: { kind: AgentProblemKind.UNREACHABLE } })
    await user.type(input(), '改过{Enter}')
    expect(await screen.findByRole('alert')).toBeInTheDocument()
    expect(screen.getByText('原来的回答')).toBeInTheDocument()
    expect(input()).toHaveValue('问题改过')
    expect(screen.getByText('正在修改上一个问题，发送后重新回答。')).toBeInTheDocument()
  })
})

describe('a question that was not asked comes back', () => {
  test.each([
    ['withheld', '这句话含有密码、验证码一类的字样，没有发出。请换个说法，或在设置里关闭「检查我输入的内容」。'],
    [{ kind: AgentProblemKind.UNREACHABLE }, '连不上 Amai Agent。它所在的机器可能没有开机、睡眠了，或者不在同一个网络。'],
    [{ kind: AgentProblemKind.REFUSED, code: 'login_required', message: 'not logged in' }, '执行层还没有登录，请在设置的「助手」里登录。'],
    [{ kind: AgentProblemKind.REFUSED, code: 'something_new', message: 'the agent said so' }, 'the agent said so'],
  ] as const)('with the reason (%j)', async (refused, reason) => {
    const { user, assistant } = await openPanel()
    await ready()
    assistant.next({ refused })
    await user.type(input(), '问题{Enter}')
    expect(await screen.findByRole('alert')).toHaveTextContent(reason)
    expect(input()).toHaveValue('问题')
    expect(screen.queryByRole('log')).not.toBeInTheDocument()

    // 再问一次，说明就换掉了。
    await user.type(input(), '{Enter}')
    await answered()
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
  })

  test('in front of what was written meanwhile, without a word when the user took it back', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    assistant.next({ holdAt: 'sending' })
    await user.type(input(), '第一个{Enter}')
    expect(await screen.findByText('正在发送…')).toBeInTheDocument()
    expect(screen.getByText('第一个')).toBeInTheDocument()
    await user.type(input(), '第二个')
    await user.click(button('停止'))
    await waitFor(() => expect(input()).toHaveValue('第一个\n第二个'))
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
    await ready()
  })

  test('also when Node does not answer', async () => {
    const { user, world } = await openPanel()
    await ready()
    world.fail(AssistantService.method.ask, new ConnectError('gone', Code.Unavailable))
    await user.type(input(), '问题{Enter}')
    expect(await screen.findByRole('alert')).toHaveTextContent('操作没有完成，请重试。')
    expect(input()).toHaveValue('问题')
    await user.click(button('关闭提示'))
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
  })
})

describe('suggestions', () => {
  test('ask at once and leave a half-written question alone', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    await user.type(input(), '写到一半')
    await user.click(button('概括屏幕上的内容'))
    expect(await screen.findByText('请帮我概括屏幕上正在显示的内容。')).toBeInTheDocument()
    expect(assistant.asked).toEqual(['请帮我概括屏幕上正在显示的内容。'])
    expect(input()).toHaveValue('写到一半')
  })

  test('are about the selected text when there is some', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    act(() => assistant.look({ appName: 'Safari', windowTitle: '一篇文章', hasSelection: true }))
    expect(await screen.findByText('正在看 Safari · 一篇文章 · 已选中文字')).toBeInTheDocument()
    expect(within(screen.getByRole('main')).getAllByRole('button').map(({ textContent }) => textContent)).toEqual(['翻译所选内容', '润色所选内容', '解释所选内容', '概括所选内容'])
    await user.click(button('翻译所选内容'))
    await waitFor(() => expect(assistant.asked).toEqual(['请把我选中的内容翻译成中文。']))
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
    assistant.next({ text: '回答', holdAt: 0 })
    await user.type(input(), '问题{Enter}')
    expect(await screen.findByText('正在思考…')).toBeInTheDocument()
    expect(screen.getByRole('log')).toHaveAttribute('aria-busy', 'true')
    assistant.release()
    expect(await screen.findByText('回答')).toBeInTheDocument()
    await waitFor(() => expect(screen.getByRole('log')).toHaveAttribute('aria-busy', 'false'))
    expect(screen.queryByText('正在思考…')).not.toBeInTheDocument()
  })

  test('shows the tools while they are used, and folds them away afterwards', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    assistant.next({
      text: '做完了',
      tools: [
        { name: 'mcp__amai__search_memory', input: { query: 'Lumen' } },
        { name: 'Bash', title: 'npm test' },
      ],
      denied: ['rm -rf build'],
      holdAt: 'tool',
    })
    await user.type(input(), '跑一下测试{Enter}')
    expect(await screen.findByText('npm test')).toBeInTheDocument()
    expect(screen.getByText('检索个人记忆：Lumen')).toBeInTheDocument()
    // 工具自己就是进度。
    expect(screen.queryByText('正在思考…')).not.toBeInTheDocument()
    act(() => void assistant.request({ id: '1', source: { case: 'agent', value: { kind: 'execute', machine: 'Studio', title: 'npm test' } } }))
    expect(await screen.findByText('等待你的批准')).toBeInTheDocument()
    act(() => assistant.settle('1'))
    await waitFor(() => expect(screen.queryByText('等待你的批准')).not.toBeInTheDocument())
    assistant.release()
    await screen.findByText('做完了')
    expect(await findButton('用了 2 次工具')).toBeInTheDocument()
    expect(screen.queryByText('npm test')).not.toBeInTheDocument()
    expect(screen.getByText('没有得到允许：rm -rf build')).toBeInTheDocument()
  })

  test('that was stopped keeps its text, and can be asked for again', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    assistant.next({ text: '写了一半的回答', holdAt: 4 }, { text: '完整的回答' })
    await user.type(input(), '问题{Enter}')
    expect(await screen.findByText('写了一半')).toBeInTheDocument()
    await user.click(button('停止'))
    expect(await screen.findByText('已停止。')).toBeInTheDocument()
    expect(screen.getByText('写了一半')).toBeInTheDocument()

    await user.click(button('重新生成'))
    expect(await screen.findByText('完整的回答')).toBeInTheDocument()
    expect(screen.queryByText('写了一半')).not.toBeInTheDocument()
    expect(screen.getAllByText('问题')).toHaveLength(1)
    expect(input()).toHaveValue('')
  })

  test('that failed halfway keeps its text and says why', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    assistant.next({ text: '写了一半的回答', fails: { kind: AgentProblemKind.REFUSED, code: 'timeout' } })
    await user.type(input(), '问题{Enter}')
    expect(await screen.findByText('用的时间太长，没有完成。')).toBeInTheDocument()
    expect(screen.getByText('写了一')).toBeInTheDocument()
    expect(button('重新生成')).toBeInTheDocument()
  })

  test('that is empty says so', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    assistant.next({ text: '' })
    await user.type(input(), '问题{Enter}')
    expect(await screen.findByText('（没有给出回答）')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: '复制' })).not.toBeInTheDocument()
    expect(button('重新生成')).toBeInTheDocument()
  })

  test('that could not be asked for again leaves the one before', async () => {
    const panel = await openPanel()
    await ready()
    await askOnce(panel, '问题', '原来的回答')
    panel.assistant.next({ refused: { kind: AgentProblemKind.REFUSED, code: 'busy' } })
    await panel.user.click(button('重新生成'))
    expect(await screen.findByRole('alert')).toHaveTextContent('Agent 正在执行任务，等它结束之后再试。')
    expect(screen.getByText('原来的回答')).toBeInTheDocument()
    expect(input()).toHaveValue('')
  })

  test('can be copied; only the last one can be regenerated', async () => {
    const panel = await openPanel()
    const { user, assistant } = panel
    await ready()
    assistant.next({ text: '**第一**个' })
    await user.type(input(), '一{Enter}')
    await screen.findByText('第一')
    await answered()
    await askOnce(panel, '二', '第二个')
    expect(screen.getAllByRole('button', { name: '重新生成' })).toHaveLength(1)

    const [first] = screen.getAllByRole('button', { name: '复制' })
    await user.click(first!)
    expect(await navigator.clipboard.readText()).toBe('**第一**个')
    expect(await findButton('已复制')).toBeInTheDocument()
    // 接着打字，字仍然进输入框。
    expect(input()).toHaveFocus()

    assistant.next({ text: '换过的第二个' })
    await user.click(button('重新生成'))
    expect(await screen.findByText('换过的第二个')).toBeInTheDocument()
    expect(screen.queryByText('第二个')).not.toBeInTheDocument()
    expect(screen.getByText('第一')).toBeInTheDocument()
  })

  test('says in the question which line was withheld, in the words of the interface', async () => {
    const panel = await openPanel()
    await ready()
    panel.assistant.next({ text: '好的' })
    await panel.user.type(input(), '帮我看看')
    fireEvent.change(input(), { target: { value: `帮我看看\n${WITHHELD_LINE}` } })
    await panel.user.type(input(), '{Enter}')
    expect(await screen.findByText(/帮我看看\s（这里含有密码一类的字样，没有发出）/)).toBeInTheDocument()
    expect(screen.queryByText(/line withheld/)).not.toBeInTheDocument()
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
        // 主窗口打不开的不列。
        { category: 'something-new' },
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
})

describe('the panel', () => {
  const isOpen = ({ assistant }: Panel) => assistant.panel.value.visible

  test.each([false, true])('closes the same way with Escape and with its button (pinned: %s)', async (pinned) => {
    const panel = await openPanel()
    const { user, assistant } = panel
    await ready()
    if (pinned) await user.click(button('固定面板'))
    await waitFor(() => expect(button('固定面板')).toHaveAttribute('aria-pressed', String(pinned)))
    expect(assistant.panel.value.pinned).toBe(pinned)

    await user.keyboard('{Escape}')
    await waitFor(() => expect(isOpen(panel)).toBe(false))
    act(() => assistant.summon())
    await waitFor(() => expect(isOpen(panel)).toBe(true))
    await user.click(button('关闭 (esc)'))
    await waitFor(() => expect(isOpen(panel)).toBe(false))
  })

  test('stays open when Escape is meant for something else', async () => {
    const panel = await openPanel({ scale: 'normal' })
    await ready()
    // 放弃输入法里正在写的词。
    fireEvent.keyDown(input(), { key: 'Escape', isComposing: true })
    await panel.user.click(button('查看历史对话'))
    await screen.findByRole('dialog', { name: '对话历史' })
    await panel.user.keyboard('{Escape}')
    await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument())
    expect(isOpen(panel)).toBe(true)
    await waitFor(() => expect(input()).toHaveFocus())
  })

  test('says that an excluded app was not read as soon as it opens', async () => {
    const { assistant } = await openPanel()
    await screen.findByText('正在看 Xcode · SyncEngine.swift — Lumen')
    act(() => assistant.block())
    expect(await screen.findByText('当前应用在隐私排除范围内，未读取屏幕')).toBeInTheDocument()
    expect(screen.queryByText(/正在看/)).not.toBeInTheDocument()
    act(() => assistant.look())
    expect(await screen.findByText(/正在看 Xcode/)).toBeInTheDocument()
    expect(screen.queryByText('当前应用在隐私排除范围内，未读取屏幕')).not.toBeInTheDocument()
  })

  test('keeps the conversation and what is being written while it is closed; Node decides when to start anew', async () => {
    const panel = await openPanel()
    const { user, assistant } = panel
    await ready()
    await askOnce(panel, '问题', '第一个回答')
    await user.type(input(), '写到一半')
    act(() => assistant.hide())
    act(() => assistant.summon())
    await waitFor(() => expect(isOpen(panel)).toBe(true))
    expect(screen.getByText('第一个回答')).toBeInTheDocument()
    expect(input()).toHaveValue('写到一半')

    act(() => assistant.hide())
    act(() => {
      assistant.show()
      assistant.summon()
    })
    await ready()
    expect(screen.queryByText('第一个回答')).not.toBeInTheDocument()
    expect(input()).toHaveValue('写到一半')
    expect(input()).toHaveFocus()
  })

  test('a new conversation can be started with the keyboard; the running turn goes on by itself', async () => {
    const { user, assistant } = await openPanel()
    await ready()
    assistant.next({ text: '写了一半的回答', holdAt: 4 })
    await user.type(input(), '第一段{Enter}')
    await screen.findByText('写了一半')
    await user.keyboard('{Meta>}n{/Meta}')
    await ready()

    await user.click(button('查看历史对话'))
    const history = within(await screen.findByRole('dialog', { name: '对话历史' }))
    expect(await history.findByLabelText('正在执行')).toBeInTheDocument()
    // 正在执行的不能删。
    expect(history.queryByRole('button', { name: '删除「第一段」' })).not.toBeInTheDocument()
    await user.keyboard('{ArrowDown}{Backspace}')
    expect(screen.queryByRole('alertdialog')).not.toBeInTheDocument()
    await user.keyboard('{Enter}')
    expect(await screen.findByText('写了一半')).toBeInTheDocument()
    assistant.release()
    expect(await screen.findByText('写了一半的回答')).toBeInTheDocument()
  })

  test('says who answers and where, and what that means', async () => {
    const { user, world, agent } = await openPanel()
    const label = await findButton('Claude Code · Demo Studio')
    await user.hover(label)
    expect(await screen.findByRole('tooltip')).toHaveTextContent('由 Amai Agent 回答。问题、屏幕上下文和它读到的记忆会发送给它使用的模型服务。')
    await user.click(label)
    await waitFor(() => expect(world.opened).toEqual(['settings:ASSISTANT']))
    act(() => agent.set({ status: AgentStatus.CONNECTING }))
    expect(await findButton(/^正在连接…/)).toBeInTheDocument()
  })
})

describe('when the assistant cannot be used', () => {
  test.each([
    [{ status: AgentStatus.NOT_SET_UP }, '先设置 Amai Agent'],
    [{ settings: { defaultBackend: 'codex', backends: [{ name: 'codex', installed: true, login: BackendLogin.NONE }] } }, '还不能使用 Codex'],
    [{ settings: { defaultBackend: 'pi', backends: [{ name: 'pi' }] } }, '还不能使用 Pi'],
  ])('it says why and leads to the settings (%j)', async (state, title) => {
    const { user, world, agent, assistant } = await openPanel()
    act(() => agent.set(state))
    expect(await screen.findByText(title)).toBeInTheDocument()
    await user.type(input(), '问题{Enter}')
    expect(assistant.asked).toHaveLength(0)
    expect(input()).toHaveValue('问题')
    await user.click(button('打开设置…'))
    await waitFor(() => expect(world.opened).toEqual(['settings:ASSISTANT']))
  })

  test('a disabled one can be enabled right here, or says why not', async () => {
    const { user, world, agent } = await openPanel()
    act(() => agent.set({ status: AgentStatus.DISABLED, enabled: false }))
    expect(await screen.findByText('Amai Agent 已停用')).toBeInTheDocument()
    act(() => agent.set({ working: true }))
    await waitFor(() => expect(button('启用')).toBeDisabled())
    act(() => agent.set({ working: false, problem: { kind: AgentProblemKind.NOT_STARTED, message: 'port in use' } }))
    expect(await screen.findByRole('alert')).toHaveTextContent('Amai Agent 没有启动：port in use')
    await user.click(button('启用'))
    expect(await ready()).toBeInTheDocument()
    expect(world.failure(AgentService.method.setAgentEnabled)).toBeUndefined()
  })

  test('the conversation stays readable, with the reason below it', async () => {
    const panel = await openPanel()
    await ready()
    await askOnce(panel, '问题', '第一个回答')
    act(() => panel.agent.set({ status: AgentStatus.DISABLED }))
    expect(await screen.findByText('Amai Agent 已停用')).toBeInTheDocument()
    expect(screen.getByText('第一个回答')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: '重新生成' })).not.toBeInTheDocument()
    expect(button('发送 (⌘↩)')).toHaveAttribute('aria-disabled', 'true')
    await panel.user.click(button('启用'))
    await answered()
  })
})

describe('while the agent cannot be reached', () => {
  test('the conversation can be read and questions can be asked; it can be tried again at once', async () => {
    const panel = await openPanel()
    await ready()
    await askOnce(panel, '问题', '第一个回答')
    act(() => panel.agent.set({ status: AgentStatus.OFFLINE, statusProblem: { kind: AgentProblemKind.UNREACHABLE } }))
    expect(await screen.findByText(/^连不上 Amai Agent。/)).toBeInTheDocument()
    expect(screen.getByText('第一个回答')).toBeInTheDocument()
    await askOnce(panel, '再问', '第二个回答')
    await panel.user.click(button('重试'))
    await waitFor(() => expect(screen.queryByText(/^连不上 Amai Agent。/)).not.toBeInTheDocument())
  })

  test.each([
    [AgentProblemKind.UNAUTHORIZED, 'Amai Agent 不再接受这台 Mac，需要重新配对。'],
    [AgentProblemKind.IDENTITY_MISMATCH, '这个地址上的不是配对时的 Amai Agent。如果那台机器重装过，请重新配对。'],
  ])('pairing again happens in the settings (%s)', async (kind, reason) => {
    const { user, world, agent } = await openPanel()
    await ready()
    act(() => agent.set({ status: AgentStatus.NEEDS_PAIRING, statusProblem: { kind } }))
    expect(await screen.findByText(reason)).toBeInTheDocument()
    await user.click(button('打开设置…'))
    await waitFor(() => expect(world.opened).toEqual(['settings:ASSISTANT']))
  })
})

describe('earlier conversations', () => {
  const openHistory = async (user: Panel['user']) => {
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
    await screen.findByText('接着回答')
    expect(assistant.current.id).toBe('seed-clocks')
    // 再打开时，刚问过的这一段标着是正在看的。
    await answered()
    expect((await openHistory(user)).getByRole('button', { name: /^混合逻辑时钟/, current: true })).toBeInTheDocument()
  })

  test('left by the previous assistant can only be read', async () => {
    const { user } = await openPanel({ scale: 'normal' })
    await ready()
    await user.type(input(), '写到一半')
    await user.click((await openHistory(user)).getByRole('button', { name: /^这周跑步怎么样/ }))
    expect(await screen.findByText('这是以前的内置助手留下的对话，只能查看。')).toBeInTheDocument()
    expect(screen.getByText('下周怎么安排比较好')).toBeInTheDocument()
    expect(screen.queryByRole('textbox')).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: '重新生成' })).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /Demo Studio/ })).not.toBeInTheDocument()
    // 那时没有得到回答的问题，不说成是刚刚停下的。
    expect(screen.queryByText('已停止。')).not.toBeInTheDocument()
    await user.click(button('新建对话'))
    await ready()
    expect(input()).toHaveValue('写到一半')
    expect(input()).toHaveFocus()
  })

  test('on a hub that cannot be reached are missing, the others are there', async () => {
    const { user, world } = await openPanel({ scale: 'normal' })
    await ready()
    act(() => world.setReachable(false))
    expect((await openHistory(user)).getAllByRole('listitem')).toHaveLength(3)
  })

  test('that cannot be opened say why', async () => {
    const { user, assistant } = await openPanel({ scale: 'normal' })
    await ready()
    const history = await openHistory(user)
    assistant.conversations.clear()
    await user.click(history.getByRole('button', { name: /^混合逻辑时钟/ }))
    expect(await screen.findByRole('alert')).toHaveTextContent('session not found')
  })

  test('are found by what was said in them', async () => {
    const { user } = await openPanel({ scale: 'normal' })
    await ready()
    const history = await openHistory(user)
    const all = history.getAllByRole('listitem').length
    await user.type(history.getByRole('searchbox', { name: '搜索对话' }), '两台设备')
    await waitFor(() => expect(history.getAllByRole('listitem').length).toBeLessThan(all))
    const found = history.getByRole('button', { name: /^混合逻辑时钟/ })
    expect(found).toHaveTextContent('两台设备')
    await user.clear(history.getByRole('searchbox'))
    await user.type(history.getByRole('searchbox'), '没有说过的话')
    expect(await history.findByText('没有找到「没有说过的话」')).toBeInTheDocument()
    // 先清空，再按一次才关上。
    await user.keyboard('{Escape}')
    await waitFor(() => expect(history.getAllByRole('listitem')).toHaveLength(all))
    await user.keyboard('{Escape}')
    await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument())
  })

  test('can be renamed; Escape keeps the name', async () => {
    const { user, assistant } = await openPanel({ scale: 'normal' })
    await ready()
    const history = await openHistory(user)
    const rename = async (typed: string) => {
      await user.click(history.getAllByRole('button', { name: /^给「.*」改名$/ })[0]!)
      const field = await history.findByRole('textbox', { name: '对话的名称' })
      expect(field).toHaveFocus()
      await user.clear(field)
      await user.type(field, typed)
    }
    await rename('不要的名称{Escape}')
    expect(history.queryByRole('textbox', { name: '对话的名称' })).not.toBeInTheDocument()
    expect([...assistant.conversations].some(({ title }) => title === '不要的名称')).toBe(false)
    await rename('时钟的笔记{Enter}')
    expect(await history.findByRole('button', { name: /^时钟的笔记/ })).toBeInTheDocument()
    // 以前的内置助手留下的不能改。
    expect(history.queryByRole('button', { name: /^给「这周跑步怎么样/ })).not.toBeInTheDocument()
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
    expect([...assistant.conversations].some(({ id }) => id === 'seed-clocks')).toBe(false)
    await ready()
  })

  test.each([
    ['refuses', undefined, 'Agent 正在执行任务，等它结束之后再试。'],
    ['does not answer', new ConnectError('stopped', Code.Internal), '操作没有完成，请重试。'],
  ])('stay when the other side %s', async (_, error, reason) => {
    const { user, world } = await openPanel({ scale: 'normal' })
    await ready()
    if (error) world.fail(AssistantService.method.deleteConversation, error)
    else world.adjust(AssistantService.method.deleteConversation, (reply) => Object.assign(reply, { problem: { kind: AgentProblemKind.REFUSED, code: 'busy' } }))
    const history = await openHistory(user)
    await user.click(history.getAllByRole('button', { name: /^删除「/ })[0]!)
    await user.click(await screen.findByRole('button', { name: '删除' }))
    expect(await screen.findByRole('alert')).toHaveTextContent(reason)
    expect(screen.getByRole('alertdialog')).toBeInTheDocument()
  })

  test('says so when there are none', async () => {
    const { user } = await openPanel()
    await ready()
    await user.click(button('查看历史对话'))
    expect(await screen.findByText('还没有对话')).toBeInTheDocument()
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
