/** 用户照着这些文字决定批不批准：说清楚是谁、在哪里、要做什么，内容一字不少。 */
import { create, type MessageInitShape } from '@bufbuild/protobuf'
import { describe, expect, test } from 'vitest'
import { type AgentApprovalSchema, PendingApprovalSchema } from '@/gen/amai/node/v1/assistant_pb'
import { DeviceCapability, DeviceLeaseSchema, type DeviceOperationSchema, PointerButton } from '@/gen/amai/v1/device_control_pb'
import { setLocale } from '@/lib/i18n'
import { describeApproval, describeLease } from './approval-text'
import { showingHiddenCharacters } from './hidden-characters'

type Action = NonNullable<Extract<MessageInitShape<typeof DeviceOperationSchema>, { $typeName?: never }>['action']>

const ofAgent = (value: MessageInitShape<typeof AgentApprovalSchema>, unknownContent = false) =>
  describeApproval(create(PendingApprovalSchema, { id: 'a', unknownContent, source: { case: 'agent', value } }))

const ofDevice = (action: Action, { principal = 'external:mcp:amai-agent', deviceName = 'Studio', leaseSeconds = 600, unknownContent = false } = {}) =>
  describeApproval(create(PendingApprovalSchema, { id: 'd', unknownContent, source: { case: 'device', value: { principal, deviceName, leaseSeconds, operation: { action } } } }))

describe('hidden characters', () => {
  test.each([
    ['echo 你好\n\tls -la 👍 é', 'echo 你好\n\tls -la 👍 é'],
    ['a\r\u{1b}[2Kb\0', 'a\\u{d}\\u{1b}[2Kb\\u{0}'],
    ['safe\u{202e}gpj.exe\u{200b}\u{feff}', 'safe\\u{202e}gpj.exe\\u{200b}\\u{feff}'],
    ['x\u{2028}y\u{e000}', 'x\\u{2028}y\\u{e000}'],
    ['❤\u{fe0f} q=\u{e0041}\u{e0100}\u{3164}', '❤\u{fe0f} q=\\u{e0041}\\u{e0100}\\u{3164}'],
  ])('are written out, the rest is left alone: %j', (text, shown) => {
    expect(showingHiddenCharacters(text)).toBe(shown)
    // Agent 已经写出来过的不会再变。
    expect(showingHiddenCharacters(shown)).toBe(shown)
  })
})

describe('what the agent wants to do on its machine', () => {
  test.each([
    ['execute', 'Agent 想在「Studio」上运行命令'],
    ['edit', 'Agent 想在「Studio」上修改文件'],
    ['delete', 'Agent 想在「Studio」上删除文件'],
    ['move', 'Agent 想在「Studio」上移动文件'],
    ['read', 'Agent 想在「Studio」上读取它工作目录之外的内容'],
    ['search', 'Agent 想在「Studio」上读取它工作目录之外的内容'],
    ['fetch', 'Agent 想访问网络'],
    ['other', 'Agent 想在「Studio」上使用一个工具'],
    ['', 'Agent 想在「Studio」上使用一个工具'],
  ])('kind %j', (kind, title) => {
    expect(ofAgent({ kind, machine: 'Studio' }).title).toBe(title)
  })

  test.each([
    ['', undefined],
    ['editing files in /srv/app', '本次对话里不再询问：修改 /srv/app 中的文件'],
    ['running exactly: make test', '本次对话里不再询问：运行一模一样的命令'],
    ['running exactly on "Studio" in ~/app: make test', '本次对话里不再询问：运行一模一样的命令'],
    ['fetching from example.com', '本次对话里不再询问：访问 example.com'],
    ['using mcp__demo__send', '本次对话里不再询问：使用 mcp__demo__send'],
    ['something new', 'something new'],
  ])('allowing it for the conversation covers %j', (grant, meaning) => {
    expect(ofAgent({ grant }).longer).toEqual(meaning && { title: '本次对话都允许', meaning })
  })

  test('the title and every line of the detail are shown, and where the question comes from', () => {
    expect(ofAgent({ title: 'make deploy', detail: 'cwd: /srv\u{200b}\nenv: A=1' })).toMatchObject({ detail: 'make deploy\ncwd: /srv\\u{200b}\nenv: A=1', note: undefined, canAllow: true })
    expect(ofAgent({ otherQuestion: '整理下载文件夹' }).note).toBe('来自另一段对话：整理下载文件夹')
  })
})

describe('what an agent wants to do on a device', () => {
  test.each<[Action, string, string, string | undefined]>([
    [{ case: 'readContext', value: {} }, 'Amai Agent 想查看「Studio」当前的窗口和选中的文字', '', '查看它的窗口与屏幕'],
    [{ case: 'readScreen', value: {} }, 'Amai Agent 想查看「Studio」的屏幕', '', '查看它的窗口与屏幕'],
    [{ case: 'open', value: { application: 'Safari' } }, 'Amai Agent 想在「Studio」上打开应用', 'Safari', '打开应用、文件与网址'],
    [{ case: 'open', value: { application: 'Safari', target: { case: 'url', value: 'https://example.com' } } }, 'Amai Agent 想在「Studio」上打开文件或网址', 'https://example.com\nSafari', '打开应用、文件与网址'],
    [{ case: 'open', value: { target: { case: 'path', value: '~/a.pdf' } } }, 'Amai Agent 想在「Studio」上打开文件或网址', '~/a.pdf', '打开应用、文件与网址'],
    [{ case: 'input', value: { input: { case: 'click', value: { x: 1200, y: 48 } } } }, 'Amai Agent 想在「Studio」上点击', '点击截图上的位置 (1200, 48)', '点击、滚动与键盘输入'],
    [{ case: 'input', value: { input: { case: 'click', value: { x: 1, y: 2, count: 2 } } } }, 'Amai Agent 想在「Studio」上点击', '双击截图上的位置 (1, 2)', '点击、滚动与键盘输入'],
    [{ case: 'input', value: { input: { case: 'click', value: { x: 1, y: 2, count: 3 } } } }, 'Amai Agent 想在「Studio」上点击', '连续点击 3 次截图上的位置 (1, 2)', '点击、滚动与键盘输入'],
    [{ case: 'input', value: { input: { case: 'click', value: { x: 1, y: 2, button: PointerButton.RIGHT } } } }, 'Amai Agent 想在「Studio」上点击', '右键点击截图上的位置 (1, 2)', '点击、滚动与键盘输入'],
    [{ case: 'input', value: { input: { case: 'scroll', value: { deltaY: -3 } } } }, 'Amai Agent 想在「Studio」上滚动', '向上 3 行', '点击、滚动与键盘输入'],
    [{ case: 'input', value: { input: { case: 'scroll', value: { deltaY: 5, deltaX: 2 } } } }, 'Amai Agent 想在「Studio」上滚动', '向下 5 行\n向右 2 行', '点击、滚动与键盘输入'],
    [{ case: 'input', value: { input: { case: 'scroll', value: { deltaX: -2 } } } }, 'Amai Agent 想在「Studio」上滚动', '向左 2 行', '点击、滚动与键盘输入'],
    [{ case: 'input', value: { input: { case: 'type', value: { text: 'a\u{202e}b' } } } }, 'Amai Agent 想在「Studio」上输入文字', 'a\\u{202e}b', '点击、滚动与键盘输入'],
    [{ case: 'input', value: { input: { case: 'key', value: { keys: 'cmd+s' } } } }, 'Amai Agent 想在「Studio」上按键', 'cmd+s', '点击、滚动与键盘输入'],
  ])('%j', (action, title, detail, lasting) => {
    expect(ofDevice(action)).toEqual({ title, detail, note: undefined, canAllow: true, longer: { title: '允许 10 分钟', meaning: `10 分钟内不再询问：在「Studio」上${lasting}` } })
  })

  test('a command can only be allowed once, and says where it runs', () => {
    expect(ofDevice({ case: 'run', value: { command: 'ls\u{200b} -la' } })).toEqual({
      title: 'Amai Agent 想在「Studio」上运行命令',
      detail: 'ls\\u{200b} -la',
      note: '所在目录：~',
      longer: undefined,
      canAllow: true,
    })
    expect(ofDevice({ case: 'run', value: { command: 'ls', workingDirectory: '/srv\u{202e}/x' } }).note).toBe('所在目录：/srv\\u{202e}/x')
  })

  test('nothing longer is offered when the hub does not allow it; a short while is at least a minute', () => {
    expect(ofDevice({ case: 'readScreen', value: {} }, { leaseSeconds: 0 }).longer).toBeUndefined()
    expect(ofDevice({ case: 'readScreen', value: {} }, { leaseSeconds: 30 }).longer?.title).toBe('允许 1 分钟')
  })

  test('names chosen by others show their hidden characters', () => {
    expect(ofDevice({ case: 'readScreen', value: {} }, { principal: 'external:mcp:claude\u{200b}', deviceName: 'St\u{202e}udio' }).title).toBe('claude\\u{200b} 想查看「St\\u{202e}udio」的屏幕')
  })

  test('English counts lines', async () => {
    await setLocale('en')
    expect(ofDevice({ case: 'input', value: { input: { case: 'scroll', value: { deltaY: 1, deltaX: 2 } } } }).detail).toBe('Down 1 line\nRight 2 lines')
  })
})

describe('what cannot be shown in full can only be denied', () => {
  const reason = '无法显示它的内容，只能拒绝。更新 Amai 之后可以批准。'

  test.each([
    ['an action this version does not know', ofDevice({ case: undefined })],
    ['an input this version does not know', ofDevice({ case: 'input', value: {} })],
    ['a button this version does not know', ofDevice({ case: 'input', value: { input: { case: 'click', value: { button: 9 as PointerButton } } } })],
    ['content that Node says is incomplete', ofDevice({ case: 'run', value: { command: 'ls' } }, { unknownContent: true })],
  ])('%s', (_, text) => {
    expect(text).toEqual({ title: 'Amai Agent 想在「Studio」上做一件这个版本的 Amai 不认识的事', detail: reason, canAllow: false })
  })

  test('from the agent, or from somewhere else entirely', () => {
    expect(ofAgent({ kind: 'execute', machine: 'Studio', title: 'ls', grant: 'using x' }, true)).toMatchObject({ detail: `ls\n${reason}`, longer: undefined, canAllow: false })
    expect(describeApproval(create(PendingApprovalSchema, { id: 'x' }))).toMatchObject({ detail: reason, canAllow: false })
  })
})

test.each([
  [DeviceCapability.VIEW, 'Amai Agent 可以查看「Studio」的屏幕'],
  [DeviceCapability.OPEN, 'Amai Agent 可以在「Studio」上打开应用与文件'],
  [DeviceCapability.COMMAND, 'Amai Agent 可以在「Studio」上运行命令'],
  [DeviceCapability.INPUT, 'Amai Agent 可以在「Studio」上点击与输入'],
  [DeviceCapability.UNSPECIFIED, 'Amai Agent 可以操作「Studio」'],
])('an allowance for capability %i', (capability, text) => {
  expect(describeLease(create(DeviceLeaseSchema, { principal: 'external:mcp:amai-agent', deviceName: 'Studio', capability }))).toBe(text)
})
