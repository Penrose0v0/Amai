/** 助手面板里要有真的排版、滚动、焦点与输入法才看得出来的部分；其余在 src/windows/assistant/*.test.tsx。 */
import type { JSHandle, Locator, Page } from '@playwright/test'
import { expect, expectNoHorizontalOverflow, tabKey, test, type Parameters } from './app'

/** 页面里 `amaiMock.assistant` 用到的部分，见 src/mock/assistant.ts。 */
interface MockAssistant {
  panel: { value: { visible: boolean; pinned: boolean } }
  pace: { sending: number; tool: number; thinking: number; writing: number }
  asked: string[]
  decisions: { id: string; choice: number }[]
  openedSources: { category: string; section: string }[]
  next: (reply: {
    text?: string
    holdAt?: number | 'sending' | 'tool'
    fails?: Problem
    refused?: 'withheld' | Problem
    tools?: { name?: string; title?: string; input?: Record<string, string>; fails?: boolean }[]
    denied?: string[]
    sources?: { category: string; section?: string; date?: string }[]
  }) => void
  release: () => void
  hide: () => void
  summon: () => void
  block: () => void
  look: (focus?: { appName: string; windowTitle?: string; hasSelection?: boolean; accessibilityMissing?: boolean }) => void
  show: () => void
  request: (approval: object) => void
  settle: (id: string) => void
  lease: (lease: object) => void
  approvals: { value: object; set: (value: object) => void }
}

interface MockAgent {
  set: (state: object) => void
}

/** AgentProblemKind 与 code。 */
interface Problem {
  kind: number
  code?: string
}

/** AgentStatus。 */
const STATUS = { notSetUp: 1, disabled: 2, connected: 4, offline: 5, needsPairing: 6 }

/** 等待批准的几种操作。 */
const command = (title: string) => ({ id: 'agent', source: { case: 'agent', value: { kind: 'execute', machine: 'Demo Studio', title, grant: 'using WebFetch' } } })
const typing = (text: string) => ({
  id: 'device',
  source: {
    case: 'device',
    value: {
      principal: 'external:mcp:amai-agent',
      deviceId: 'device-1',
      deviceName: 'Demo MacBook Pro in the Living Room',
      capability: 4,
      leaseSeconds: 600,
      operation: { action: { case: 'input', value: { input: { case: 'type', value: { text } } } } },
    },
  },
})

const REGULAR = { width: 460, height: 580 }
const SMALLEST = { width: 380, height: 400 }
test.use({ viewport: REGULAR })

type Open = (entry: string, parameters?: Parameters) => Promise<Page>

async function openAssistant(open: Open, parameters: Parameters = {}) {
  const page = await open('assistant.html', { theme: '', agent: 'remote', ...parameters })
  await expect(input(page)).toBeFocused()
  // 这里的系统是浅色的，也没有用参数指定：面板自己固定成深色。
  await expect(page.locator('body')).toHaveCSS('color-scheme', 'dark')
  const mock: JSHandle<MockAssistant> = await page.evaluateHandle(() => (window as unknown as { amaiMock: { assistant: MockAssistant } }).amaiMock.assistant)
  const agent: JSHandle<MockAgent> = await page.evaluateHandle(() => (window as unknown as { amaiMock: { agent: MockAgent } }).amaiMock.agent)
  return { page, mock, agent }
}

const input = (page: Page) => page.getByRole('textbox')
const answer = (page: Page) => page.getByRole('log')

async function ask(page: Page, question: string) {
  await input(page).fill(question)
  await input(page).press('Enter')
}

/** 对话滚动的位置：离顶上与离底下各多远。 */
const position = (page: Page) =>
  answer(page).evaluate((log) => {
    const { scrollTop, scrollHeight, clientHeight } = log.parentElement!
    return { top: Math.round(scrollTop), left: Math.round(scrollHeight - clientHeight - scrollTop) }
  })

/** 滚轮的动画走完之后停在哪里。 */
async function settledTop(page: Page): Promise<number> {
  let last = -1
  await expect
    .poll(async () => {
      const { top } = await position(page)
      const still = top === last
      last = top
      return still
    })
    .toBe(true)
  return last
}

const paragraphs = (count: number) => Array.from({ length: count }, (_, index) => `第 ${index + 1} 段：这一段写得足够长，在面板里至少占满一整行，好让对话一直变高。`).join('\n\n')

test.describe('an answer that is being written', () => {
  test('only ever grows, and stays in view', async ({ open }) => {
    const { page, mock } = await openAssistant(open)
    await mock.evaluate((assistant, text) => {
      assistant.pace = { sending: 0, tool: 0, thinking: 0, writing: 4 }
      assistant.next({ text, holdAt: 0 })
    }, paragraphs(20))
    await ask(page, '写得长一点')
    await expect(page.getByText('正在思考…')).toBeVisible()
    // 每次变高之后、画出来之前，记下有哪些文字、离底下还有多远。后建立的观察者在页面自己的之后得到通知。
    await answer(page).evaluate((log) => {
      const seen: { text: string; left: number }[] = []
      Object.assign(window, { seen })
      new ResizeObserver(() => {
        const { scrollHeight, clientHeight, scrollTop } = log.parentElement!
        seen.push({ text: [...log.querySelectorAll('.select-text p')].map((paragraph) => paragraph.textContent).join('\n'), left: scrollHeight - clientHeight - scrollTop })
      }).observe(log)
    })
    await mock.evaluate((assistant) => assistant.release())
    await expect(page.getByRole('button', { name: '重新生成' })).toBeVisible({ timeout: 15_000 })
    const seen = await page.evaluate(() => (window as unknown as { seen: { text: string; left: number }[] }).seen)
    expect(seen.length).toBeGreaterThan(10)
    for (const [index, { text }] of seen.slice(1).entries()) expect(text.startsWith(seen[index]!.text)).toBe(true)
    expect(Math.max(...seen.map(({ left }) => left))).toBeLessThanOrEqual(1)
  })

  test('does not pull the reader back down, and follows again when asked', async ({ open }) => {
    const { page, mock } = await openAssistant(open)
    const begun = paragraphs(20)
    await mock.evaluate(
      (assistant, { text, holdAt }) => {
        assistant.pace = { sending: 0, tool: 0, thinking: 0, writing: 8 }
        assistant.next({ text, holdAt })
      },
      { text: paragraphs(60), holdAt: begun.length },
    )
    await ask(page, '写得很长')
    await expect(answer(page)).toContainText(begun.split('\n\n').at(-1)!)
    expect((await position(page)).left).toBeLessThanOrEqual(1)

    // 翻上去停稳了才接着写，不和写的速度赛跑。
    await answer(page).hover()
    await page.mouse.wheel(0, -40)
    const top = await settledTop(page)
    await mock.evaluate((assistant) => assistant.release())
    await expect.poll(() => answer(page).evaluate((log) => log.textContent.length)).toBeGreaterThan(begun.length + 300)
    expect((await position(page)).top).toBe(top)

    await page.getByRole('button', { name: '回到最新' }).click()
    await expect(page.getByRole('button', { name: '回到最新' })).toBeHidden()
    await expect(page.getByRole('button', { name: '重新生成' })).toBeInViewport({ timeout: 15_000 })
    await expect(page.getByText('第 60 段')).toBeInViewport()
    await expect.poll(async () => (await position(page)).left).toBeLessThanOrEqual(1)
  })

  test('can be stopped; what is there stays', async ({ open }) => {
    const { page, mock } = await openAssistant(open)
    await mock.evaluate((assistant) => assistant.next({ text: '第一句已经写好了。第二句永远不会来。', holdAt: 9 }))
    await ask(page, '问题')
    await expect(page.getByText('第一句已经写好了。')).toBeVisible()
    await page.getByRole('button', { name: '停止' }).click()
    await expect(page.getByText('已停止。')).toBeVisible()
    await expect(page.getByText('第一句已经写好了。')).toBeVisible()
    await expect(page.getByRole('button', { name: '重新生成' })).toBeVisible()
  })
})

test('a conversation of two hundred turns opens at its end and stays there', async ({ open }) => {
  const { page } = await openAssistant(open, { scale: 'large' })
  await page.getByRole('button', { name: '查看历史对话' }).click()
  await page.getByRole('dialog').getByRole('button', { name: /^1\. 混合逻辑时钟/ }).first().click()
  await expect(answer(page)).toBeVisible()
  await expect.poll(() => answer(page).evaluate((log) => log.childElementCount)).toBe(200)
  expect((await position(page)).left).toBeLessThanOrEqual(1)
  await expect(answer(page).locator('> :last-child')).toBeInViewport()
})

test.describe('typing', () => {
  test('the input grows with the text up to six lines, then scrolls', async ({ open }) => {
    const { page } = await openAssistant(open)
    const height = async () => Math.round((await input(page).boundingBox())!.height)
    const line = await height()
    await page.keyboard.type('一')
    for (let lines = 2; lines <= 6; lines += 1) {
      await page.keyboard.press('Shift+Enter')
      await page.keyboard.type('一')
      expect(Math.abs((await height()) - lines * line)).toBeLessThanOrEqual(lines)
    }
    const highest = await height()
    await page.keyboard.press('Shift+Enter')
    await page.keyboard.type('最后一行')
    expect(await height()).toBe(highest)
    // 正在写的这一行看得见（WebKit 只滚到光标的下沿，差一点行距）。
    expect(await input(page).evaluate((element: HTMLTextAreaElement) => element.scrollHeight - element.clientHeight - element.scrollTop)).toBeLessThanOrEqual(3)

    await page.keyboard.press('Enter')
    await expect(input(page)).toHaveValue('')
    expect(await height()).toBe(line)
  })

  test('a word is chosen in the input method without sending anything', async ({ open, browserName }) => {
    test.skip(browserName !== 'chromium', 'only Chromium lets a test drive an input method')
    const { page, mock } = await openAssistant(open)
    const keyboard = await page.context().newCDPSession(page)
    await keyboard.send('Input.imeSetComposition', { text: 'nihao', selectionStart: 5, selectionEnd: 5 })
    await expect(input(page)).toHaveValue('nihao')
    await page.keyboard.press('Enter')
    await page.keyboard.press('Escape')
    expect(await mock.evaluate((assistant) => ({ asked: assistant.asked.length, open: assistant.panel.value.visible }))).toEqual({ asked: 0, open: true })
    await keyboard.send('Input.insertText', { text: '你好' })
    await page.keyboard.press('Enter')
    await expect.poll(() => mock.evaluate((assistant) => assistant.asked)).toEqual(['你好'])
  })

  test('goes on in the input after using a button, but leaves selected text alone', async ({ open }) => {
    const { page, mock } = await openAssistant(open)
    await mock.evaluate((assistant) => assistant.next({ text: '一段可以选中的回答。\n\n```sh\nls\n```' }))
    await ask(page, '问题')
    await expect(page.getByRole('button', { name: '重新生成' })).toBeVisible()
    await page.getByRole('button', { name: '固定面板' }).click()
    await page.keyboard.type('a')
    // 夹在回答里的按钮也一样。不碰系统的剪贴板。
    await page.evaluate(() => (navigator.clipboard.writeText = () => Promise.resolve()))
    await page.getByText('ls', { exact: true }).hover()
    await page.getByRole('button', { name: '复制代码' }).click()
    await page.keyboard.type('b')
    const text = page.getByText('一段可以选中的回答。')
    await text.click()
    await page.keyboard.type('c')
    await expect(input(page)).toHaveValue('abc')

    // 选中一段文字，在文字外面松开。
    const { x, y, width, height } = (await text.boundingBox())!
    await page.mouse.move(x + 60, y + height / 2)
    await page.mouse.down()
    await page.mouse.move(x + 1, y - 10, { steps: 5 })
    await page.mouse.up()
    expect(await page.evaluate(() => getSelection()?.toString().length)).toBeGreaterThan(2)
    await expect(input(page)).not.toBeFocused()
    // 之后按别处就回到输入框。
    await page.mouse.click(x + width - 5, y - 10)
    await page.keyboard.type('d')
    await expect(input(page)).toHaveValue('abcd')
  })
})

test.describe('the panel', () => {
  for (const pinned of [false, true]) {
    test(`closes with Escape and with its button when ${pinned ? 'pinned' : 'not pinned'}`, async ({ open }) => {
      const { page, mock } = await openAssistant(open)
      const state = () => mock.evaluate((assistant) => ({ visible: assistant.panel.value.visible, pinned: assistant.panel.value.pinned }))
      if (pinned) await page.getByRole('button', { name: '固定面板' }).click()
      await expect.poll(state).toEqual({ visible: true, pinned })
      await page.keyboard.press('Escape')
      await expect.poll(state).toEqual({ visible: false, pinned })
      await mock.evaluate((assistant) => assistant.summon())
      await expect.poll(state).toEqual({ visible: true, pinned })
      await page.getByRole('button', { name: '关闭 (esc)' }).click()
      await expect.poll(state).toEqual({ visible: false, pinned })
    })
  }

  test('Escape closes the history first', async ({ open }) => {
    const { page, mock } = await openAssistant(open)
    await page.getByRole('button', { name: '查看历史对话' }).click()
    await expect(page.getByRole('dialog').getByRole('listitem').first()).toBeVisible()
    await page.keyboard.press('Escape')
    await expect(page.getByRole('dialog')).toBeHidden()
    expect(await mock.evaluate((assistant) => assistant.panel.value.visible)).toBe(true)
    await expect(input(page)).toBeFocused()
  })

  test('the memories an answer used open in the main window', async ({ open }) => {
    const { page, mock } = await openAssistant(open)
    await mock.evaluate((assistant) => assistant.next({ text: '有来源的回答。', sources: [{ category: 'daily', date: '2026-12-03' }, { category: 'work', section: 'Lumen' }] }))
    await ask(page, '问题')
    await page.getByRole('button', { name: '工作 · Lumen' }).click()
    await expect.poll(() => mock.evaluate((assistant) => assistant.openedSources.map(({ category, section }) => ({ category, section })))).toEqual([{ category: 'work', section: 'Lumen' }])
  })
})

test.describe('an approval', () => {
  const card = (page: Page) => page.getByRole('region')

  test('is clicked only after it has been there for a moment, wherever the pointer was', async ({ open }) => {
    const { page, mock } = await openAssistant(open)
    await mock.evaluate((assistant, approval) => assistant.request(approval), command('make deploy'))
    const allow = card(page).getByRole('button', { name: '允许一次' })
    await expect(allow).toBeVisible()
    const { x, y, width, height } = (await allow.boundingBox())!
    await page.mouse.click(x + width / 2, y + height / 2)
    expect(await mock.evaluate((assistant) => assistant.decisions)).toEqual([])
    await expect(allow).toBeEnabled()
    await page.mouse.click(x + width / 2, y + height / 2)
    await expect.poll(() => mock.evaluate((assistant) => assistant.decisions)).toEqual([{ id: 'agent', choice: 2 }])
    await expect(card(page)).toBeHidden()
    await expect(input(page)).toBeFocused()
  })

  test('takes nothing typed; the keyboard reaches its text and its buttons', async ({ open }) => {
    const { page, mock } = await openAssistant(open)
    await mock.evaluate((assistant, approval) => assistant.request(approval), command(Array.from({ length: 60 }, (_, index) => `step ${index + 1}`).join('\n')))
    await expect(card(page).getByRole('button', { name: '拒绝' })).toBeEnabled()
    await page.keyboard.type('a b')
    await expect(input(page)).toHaveValue('a b')
    expect(await mock.evaluate((assistant) => assistant.decisions)).toEqual([])

    await expect(card(page).getByText('内容较长，请滚动看完再决定。')).toBeVisible()
    const detail = card(page).getByRole('group', { name: '操作的全部内容' })
    await detail.focus()
    await page.keyboard.press('End')
    await expect(detail.getByText('step 60')).toBeVisible()
    await expect.poll(() => detail.evaluate((element) => Math.round(element.scrollHeight - element.clientHeight - element.scrollTop))).toBeLessThanOrEqual(1)
    await page.keyboard.press(tabKey(page))
    await expect(card(page).getByRole('button', { name: '拒绝' })).toBeFocused()
    await page.keyboard.press('Enter')
    await expect.poll(() => mock.evaluate((assistant) => assistant.decisions)).toEqual([{ id: 'agent', choice: 1 }])
  })
})

test('formulas are set with the fonts of the app; nothing is loaded from elsewhere', async ({ open, page: tab, baseURL }) => {
  const requested: string[] = []
  tab.on('request', (request) => requested.push(request.url()))
  const { page, mock } = await openAssistant(open)
  await mock.evaluate((assistant) => assistant.next({ text: '能量是 $E = mc^2$，\n\n$$\n\\sum_{n=1}^{\\infty} \\frac{1}{n^2} = \\frac{\\pi^2}{6}\n$$\n\n图片 ![图](https://example.com/a.png) 不会加载。' }))
  await ask(page, '问题')
  await expect(page.locator('.katex')).toHaveCount(2)
  await expect.poll(() => page.evaluate(() => [...document.fonts].filter(({ family, status }) => family.startsWith('KaTeX') && status === 'loaded').length)).toBeGreaterThan(1)
  expect(requested.filter((url) => url.includes('KaTeX')).length).toBeGreaterThan(1)
  expect(requested.filter((url) => !url.startsWith(baseURL!) && !url.startsWith('data:') && !url.startsWith('blob:'))).toEqual([])
  // 复制选中的公式得到原文，不是排版用的一串碎字。用自己造的事件，不碰系统的剪贴板。
  const copied = await page.evaluate(() => {
    const formula = document.querySelector('.katex')!
    getSelection()!.selectAllChildren(formula.parentElement!)
    const event = new ClipboardEvent('copy', { clipboardData: new DataTransfer(), bubbles: true, cancelable: true })
    formula.dispatchEvent(event)
    return event.clipboardData?.getData('text/plain')
  })
  expect(copied).toBe('$E = mc^2$')
})

/** 三种语言、两个平台、平常与最小的面板：没有内容被挤出去。每一步留一张截图（test-results/），改了界面之后自己看一遍。 */
const LOOKS: { name: string; viewport: typeof REGULAR; parameters: Parameters }[] = [
  { name: 'zh-macos', viewport: REGULAR, parameters: { lang: 'zh-Hans', platform: 'macos' } },
  { name: 'zh-windows-smallest', viewport: SMALLEST, parameters: { lang: 'zh-Hans', platform: 'windows' } },
  { name: 'en-windows', viewport: REGULAR, parameters: { lang: 'en', platform: 'windows' } },
  { name: 'en-macos-smallest', viewport: SMALLEST, parameters: { lang: 'en', platform: 'macos' } },
  { name: 'ja-macos', viewport: REGULAR, parameters: { lang: 'ja', platform: 'macos' } },
  { name: 'ja-windows-smallest', viewport: SMALLEST, parameters: { lang: 'ja', platform: 'windows' } },
]

for (const { name, viewport, parameters } of LOOKS) {
  test.describe(`looks: ${name}`, () => {
    test.use({ viewport })

    test('everything fits', async ({ open }, info) => {
      const { page, mock, agent } = await openAssistant(open, parameters)
      // 弹出层刚出现时是半透明的：截图时让动画直接走完。
      const shoot = (step: string) => page.screenshot({ path: info.outputPath(`${step}.png`), animations: 'disabled' })
      const look = async (step: string) => {
        await shoot(step)
        await expectNoHorizontalOverflow(page)
      }
      const main = page.getByRole('main')
      const suggestions = main.getByRole('listitem').getByRole('button')
      await expect(suggestions).toHaveCount(3)
      await look('1-welcome')

      await mock.evaluate((assistant) => assistant.look({ appName: 'Safari', windowTitle: 'Hybrid logical clocks and causality in distributed systems', hasSelection: true }))
      await expect(suggestions).toHaveCount(4)
      // 面板很矮时可以滚动，头尾两个都够得着。
      for (const suggestion of [suggestions.first(), suggestions.last()]) {
        await suggestion.scrollIntoViewIfNeeded()
        await expect(suggestion).toBeInViewport({ ratio: 1 })
      }
      await look('2-selection')

      await input(page).fill(Array.from({ length: 8 }, () => 'Lumen'.repeat(12)).join('\n'))
      await look('3-long-draft')
      await input(page).fill('')

      for (const [step, side] of [['mode', 'first'], ['model', 'last']] as const) {
        await page.locator('[aria-haspopup="menu"]')[side]().click()
        await expect(page.getByRole('menuitemradio').first()).toBeInViewport({ ratio: 1 })
        await look(`3-${step}`)
        await page.keyboard.press('Escape')
        await expect(input(page)).toBeFocused()
      }

      await page.getByRole('banner').getByRole('button').first().click()
      const history = page.getByRole('dialog')
      await expect(history.getByRole('listitem').first()).toBeVisible()
      await page.keyboard.press('ArrowDown')
      await look('4-history')
      await page.keyboard.press('Delete')
      await expect(page.getByRole('alertdialog')).toBeVisible()
      await look('5-delete')
      await page.keyboard.press('Escape')
      await expect(history.locator('[data-session]').first()).toBeFocused()
      await page.keyboard.press('Enter')
      await expect(history).toBeHidden()
      await expect(page.locator('.katex').first()).toBeVisible()
      await shoot('6-conversation')
      // 宽的代码、表格与公式各自左右滚动，对话本身不滚。
      expect(await answer(page).evaluate((log) => log.parentElement!.scrollWidth - log.parentElement!.clientWidth)).toBe(0)

      // 下面几步都有一段长内容与等待批准的操作，看着最挤。
      const card = page.getByRole('region')
      const inView = async (target: Locator) => {
        await target.scrollIntoViewIfNeeded()
        await expect(target).toBeInViewport({ ratio: 1 })
      }
      await mock.evaluate((assistant) => {
        assistant.pace = { sending: 0, tool: 0, thinking: 0, writing: 0 }
        assistant.show()
        assistant.next({
          holdAt: 'tool',
          text: 'Done.',
          denied: ['rm -rf build && git push --force origin main'],
          tools: [
            { name: 'mcp__amai__search_memory', input: { query: 'Lumen' } },
            { name: 'mcp__amai__get_timeline', input: { date: '2026-12-03' } },
            { name: 'WebFetch', title: 'https://example.com/a/very/long/address/that/does/not/fit/on/one/line/of/the/panel' },
            { name: 'Bash', title: 'npm test', fails: true },
            { name: 'Bash', title: 'npm run build -- --configuration production --output /Users/demo/lumen/dist' },
            { name: 'Bash', title: 'git push' },
          ],
        })
      })
      await ask(page, 'Lumen')
      await expect(page.getByText('git push', { exact: true })).toBeVisible()
      await look('7-tools')
      await mock.evaluate((assistant, approval) => assistant.request(approval), command('cd /Users/demo/lumen && npm run build -- --configuration production && git push --force origin main\n'.repeat(12).trim()))
      await expect(card.getByRole('button').last()).toBeEnabled()
      for (const button of await card.getByRole('button').all()) await inView(button)
      await look('8-approval')
      await mock.evaluate((assistant) => {
        assistant.settle('agent')
        assistant.release()
      })
      await page.getByRole('log').getByRole('button').first().click()
      await expect(page.getByText('git push', { exact: true })).toBeVisible()
      await look('9-tools-used')

      await mock.evaluate((assistant, approval) => {
        const expireTime = { seconds: BigInt(Math.floor(Date.now() / 1000) + 500) }
        assistant.lease({ principal: 'external:mcp:claude-code', deviceId: 'device-1', deviceName: 'Demo MacBook Pro in the Living Room', capability: 4, expireTime })
        assistant.request(approval)
        assistant.request({ ...approval, id: 'later' })
      }, typing('hello\u202e world'))
      await expect(card.getByRole('button').last()).toBeEnabled()
      for (const button of await card.getByRole('button').all()) await inView(button)
      await inView(page.getByRole('main').locator('~ ul').getByRole('button'))
      await look('10-device-approval')
      await mock.evaluate((assistant) => {
        assistant.approvals.set({ ...assistant.approvals.value, approvals: [], leases: [] })
        assistant.next({ refused: 'withheld' })
      })

      await agent.evaluate((state, status) => state.set({ status, statusProblem: { kind: 1 } }), STATUS.offline)
      await ask(page, 'password 1234')
      await expect(page.getByRole('alert')).toBeVisible()
      await look('11-offline-withheld')
      await page.getByRole('alert').getByRole('button').click()

      await agent.evaluate((state, status) => state.set({ status, statusProblem: { kind: 3 } }), STATUS.needsPairing)
      await expect(page.getByRole('status').getByRole('button').first()).toBeVisible()
      await look('12-pair-again')

      await agent.evaluate((state, status) => state.set({ status, statusProblem: undefined }), STATUS.disabled)
      await inView(main.getByRole('status').getByRole('button').last())
      await look('13-disabled-below')
      await mock.evaluate((assistant) => assistant.show())
      await inView(main.getByRole('status').getByRole('button').last())
      await look('14-disabled')
      await agent.evaluate((state, status) => state.set({ status }), STATUS.notSetUp)
      await inView(main.getByRole('status').getByRole('button'))
      await look('15-not-set-up')

      await agent.evaluate((state, status) => state.set({ status }), STATUS.connected)
      await page.getByRole('banner').getByRole('button').first().click()
      // 以前的内置助手留下的都在后面。
      await history.locator('[data-session]').last().click()
      await expect(input(page)).toHaveCount(0)
      await expect(answer(page)).toBeVisible()
      await shoot('16-archived')
      await page.getByRole('banner').getByRole('button').nth(1).click()

      await mock.evaluate((assistant) => {
        assistant.hide()
        assistant.block()
        assistant.summon()
      })
      const notRead = page.getByRole('banner').getByRole('status')
      await expect(notRead).toBeVisible()
      // 整句都看得到，没有截短。
      expect(await notRead.evaluate((element) => element.scrollWidth <= element.clientWidth)).toBe(true)
      await look('17-blocked')
    })
  })
}
