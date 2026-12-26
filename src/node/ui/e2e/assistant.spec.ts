/** 助手面板里要有真的排版、滚动、焦点与输入法才看得出来的部分；其余在 src/windows/assistant/*.test.tsx。 */
import type { JSHandle, Page } from '@playwright/test'
import { expect, expectNoHorizontalOverflow, test, type Parameters } from './app'

/** 页面里 `amaiMock.assistant` 用到的部分，见 src/mock/assistant.ts。 */
interface MockAssistant {
  panel: { value: { visible: boolean; pinned: boolean } }
  pace: { searching: number; thinking: number; writing: number }
  problem: { readiness: number; failureKind?: string } | undefined
  asked: { question: string }[]
  openedSources: { category: string; section: string }[]
  next: (reply: { text?: string; holdAt?: number; fails?: { at: string; how: string }; sources?: { category: string; section?: string; date?: string }[] }) => void
  release: () => void
  hide: () => void
  summon: () => void
  block: () => void
  look: (focus: { appName: string; windowTitle?: string; hasSelection?: boolean; accessibilityMissing?: boolean }) => void
}

const REGULAR = { width: 460, height: 580 }
const SMALLEST = { width: 380, height: 400 }
test.use({ viewport: REGULAR })

type Open = (entry: string, parameters?: Parameters) => Promise<Page>

async function openAssistant(open: Open, parameters: Parameters = {}) {
  const page = await open('assistant.html', { theme: '', ...parameters })
  await expect(input(page)).toBeFocused()
  // 这里的系统是浅色的，也没有用参数指定：面板自己固定成深色。
  await expect(page.locator('body')).toHaveCSS('color-scheme', 'dark')
  const mock: JSHandle<MockAssistant> = await page.evaluateHandle(() => (window as unknown as { amaiMock: { assistant: MockAssistant } }).amaiMock.assistant)
  return { page, mock }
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
      assistant.pace = { searching: 0, thinking: 0, writing: 4 }
      assistant.next({ text, holdAt: 0 })
    }, paragraphs(20))
    await ask(page, '写得长一点')
    await expect(page.getByText('正在整理回答…')).toBeVisible()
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
        assistant.pace = { searching: 0, thinking: 0, writing: 8 }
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
    await expect(page.getByText('已停止')).toBeVisible()
    await expect(page.getByText('第一句已经写好了。')).toBeVisible()
    await expect(page.getByRole('button', { name: '重新生成' })).toBeHidden()
    await expect(page.getByRole('button', { name: '重试' })).toBeVisible()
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
    await expect.poll(() => mock.evaluate((assistant) => assistant.asked.map(({ question }) => question))).toEqual(['你好'])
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
    await page.mouse.move(x + 1, y + height / 2)
    await page.mouse.down()
    await page.mouse.move(x + 60, y - 10, { steps: 5 })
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
      const { page, mock } = await openAssistant(open, parameters)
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

      await mock.evaluate((assistant) => {
        // ASSISTANT_READINESS_UNAVAILABLE
        assistant.problem = { readiness: 5, failureKind: 'missing_api_key' }
        assistant.hide()
        assistant.summon()
      })
      await expect(page.getByRole('status').getByRole('button')).toBeVisible()
      await shoot('7-notice')
      await page.getByRole('banner').getByRole('button').nth(1).click()
      await expect(main.getByRole('status').getByRole('button')).toBeInViewport({ ratio: 1 })
      await look('8-unavailable')

      await mock.evaluate((assistant) => {
        assistant.problem = undefined
        assistant.hide()
        assistant.block()
        assistant.summon()
      })
      const notRead = page.getByRole('banner').getByRole('status')
      await expect(notRead).toBeVisible()
      // 整句都看得到，没有截短。
      expect(await notRead.evaluate((element) => element.scrollWidth <= element.clientWidth)).toBe(true)
      await look('9-blocked')
    })
  })
}
