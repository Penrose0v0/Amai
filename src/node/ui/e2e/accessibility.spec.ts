/**
 * 每个窗口、每一页与主要的对话框都用 axe 查一遍：控件有名称，角色与状态合乎规定，要滚动的地方键盘到得了，浅色与深色里文字都
 * 看得清。它查不出名称好不好懂、读出来的顺序对不对，这些要用 VoiceOver 与讲述人听。
 */
import type { Locator, Page } from '@playwright/test'
import axe from 'axe-core'
import { expect, mockAgent, tabKey, tabTo, test } from './app'

const SETTINGS = { width: 620, height: 560 }
/** 标签的位置。 */
const TABS = { assistant: 3, privacy: 4, devices: 5, status: 6 }
/** 「隐私」页里打开等级说明的按钮。 */
const LEVELS = '查看: 等级说明'

const OPTIONS: axe.RunOptions = {
  runOnly: { type: 'tag', values: ['wcag2a', 'wcag2aa', 'wcag21a', 'wcag21aa', 'wcag22aa'] },
  // 列表里的一行以标题为名，其余的文字是它的描述，两样都会读出来。
  rules: { 'label-content-name-mismatch': { enabled: false } },
}
/** 深色里不同的只有颜色。 */
const DARK: axe.RunOptions = { runOnly: ['color-contrast'] }

/** `within`：打开的菜单只查它自己。那时焦点只在菜单里移动，盖住的内容不读出、但仍然是控件。`spinning`：内容齐了以后仍在转的有几个。 */
async function expectAccessible(page: Page, within = 'html', spinning = 0) {
  await expect(page.locator('.animate-spin')).toHaveCount(spinning)
  await page.evaluate(axe.source)
  const problems = await page.evaluate(
    async ([selector, options, dark]) => {
      const { axe: checker } = window as unknown as { axe: typeof axe }
      const { dataset } = document.documentElement
      const check = async (options: axe.RunOptions) => {
        // 减弱动态效果时每个元素仍有一段极短的过渡，换了深浅色之后颜色一层一层传下去：等它们都停下来。
        do await new Promise(requestAnimationFrame)
        while (document.getAnimations().length > 0)
        const { violations } = await checker.run(selector, options)
        return violations.flatMap(({ id, nodes }) => nodes.map(({ html, failureSummary }) => `${dataset.theme}, ${id}: ${html.slice(0, 200)}\n${failureSummary ?? ''}`))
      }
      const problems = await check(options)
      // 助手面板只有深色。
      if (dataset.theme === 'light') {
        dataset.theme = 'dark'
        problems.push(...(await check(dark)))
        dataset.theme = 'light'
      }
      return problems
    },
    [within, OPTIONS, DARK] as const,
  )
  expect(problems).toEqual([])
}

const choices = (page: Page, group: number) => page.getByRole('radiogroup').nth(group).getByRole('radio')
const inspector = (page: Page) => page.getByRole('complementary')

// 画面停稳了再查：正在收起的对话框还在页面里。
test.use({ contextOptions: { reducedMotion: 'reduce' } })

test.describe('controls have names, roles and states', () => {
  test('activity', async ({ open }) => {
    const page = await open('index.html')
    await choices(page, 0).first().click()
    const items = page.locator('[data-item]')
    await expect(items.first()).toBeVisible()
    await expectAccessible(page)
    await items.nth(3).click()
    await expect(inspector(page)).toBeVisible()
    await expectAccessible(page)
    await page.keyboard.press('Escape')
    await page.getByRole('heading', { level: 1 }).getByRole('button').click()
    await expect(page.getByRole('grid')).toBeVisible()
    await expectAccessible(page)
    await page.keyboard.press('Escape')
    await page.getByRole('searchbox').fill('lumen')
    await page.keyboard.press('Enter')
    await expect(page.getByRole('main').getByRole('listitem').first()).toBeVisible()
    await expectAccessible(page)
  })

  test('memories and people', async ({ open }) => {
    const page = await open('index.html')
    await choices(page, 0).nth(1).click()
    const memories = page.locator('[data-memory-id]')
    await expect(memories.first()).toBeVisible()
    await expectAccessible(page)
    await choices(page, 1).nth(1).click()
    await memories.nth(4).click()
    await expect(inspector(page)).toBeVisible()
    await expectAccessible(page)
    await inspector(page).locator('header + div').getByRole('button').first().click()
    await expect(page.getByRole('dialog')).toBeVisible()
    await expectAccessible(page)
    await page.keyboard.press('Escape')
    await page.keyboard.press('Escape')

    await choices(page, 1).nth(2).click()
    const people = page.getByRole('main').getByRole('listitem')
    await expect(people.first()).toBeVisible()
    await expectAccessible(page)
    await people.nth(4).getByRole('button').click()
    await expect(page.getByRole('main').getByRole('region').first()).toBeVisible()
    await expectAccessible(page)
    await page.getByRole('main').getByRole('region').getByRole('button').nth(2).click()
    await expect(page.getByRole('menu')).toBeVisible()
    await expectAccessible(page, '[role="menu"]')
  })

  test('screen records', async ({ open }) => {
    const page = await open('index.html')
    await choices(page, 0).nth(2).click()
    const records = page.locator('[data-record]')
    await expect(records.first()).toBeVisible()
    await expectAccessible(page)
    await records.nth(1).click()
    await expect(inspector(page).getByRole('listitem').first()).toBeVisible()
    await expectAccessible(page)
    await inspector(page).locator('header + div').getByRole('button').first().click()
    await expect(page.getByRole('dialog')).toBeVisible()
    await expectAccessible(page)
    await page.keyboard.press('Escape')
    await page.getByRole('searchbox').fill('lumen')
    await page.keyboard.press('Enter')
    await expect(page.locator('mark').first()).toBeVisible()
    await expectAccessible(page)
  })

  test('assistant', async ({ open }) => {
    const page = await open('assistant.html', { theme: 'dark', agent: 'remote' })
    // 窗口后面的材质由外壳放，网页里没有：用一种比深色的亚克力更亮的灰代替。macOS 的底是渐变，axe 算不出来，看图判断。
    await page.addStyleTag({ content: 'html { background: #505050 }' })
    await expect(page.getByRole('textbox')).toBeVisible()
    await expectAccessible(page)
    await page.getByRole('banner').getByRole('button').first().click()
    await expect(page.getByRole('dialog').getByRole('listitem').first()).toBeVisible()
    await expectAccessible(page)
    await page.keyboard.press('ArrowDown')
    await page.keyboard.press('Enter')
    await expect(page.getByRole('log').locator('pre')).toBeVisible()
    await expectAccessible(page)
  })

  test('assistant: tools, approvals and what is in the way', async ({ open }) => {
    const page = await open('assistant.html', { theme: 'dark', agent: 'remote' })
    await page.addStyleTag({ content: 'html { background: #505050 }' })
    const input = page.getByRole('textbox')
    await expect(input).toBeVisible()
    await page.evaluate(() => {
      const { assistant, agent } = (window as unknown as { amaiMock: { assistant: Record<string, (value?: object) => void>; agent: { set: (state: object) => void } } }).amaiMock
      assistant.next!({
        text: 'Done.',
        denied: ['rm -rf build'],
        tools: [{ name: 'Bash', title: 'npm test', fails: true }, { name: 'mcp__amai__search_memory', input: { query: 'Lumen' } }],
      })
      assistant.next!({ refused: 'withheld' })
      agent.set({ status: 5, statusProblem: { kind: 1 } })
    })
    await input.fill('Lumen')
    await input.press('Enter')
    // 每一步在执行时就能点开：等这一轮结束、收成一行。
    await page.getByRole('log').getByRole('button', { name: '用了 2 次工具' }).click()
    await input.fill('password')
    await input.press('Enter')
    await expect(page.getByRole('alert')).toBeVisible()
    await page.evaluate(() => {
      const { assistant } = (window as unknown as { amaiMock: { assistant: Record<string, (value?: object) => void> } }).amaiMock
      const device = { principal: 'external:mcp:claude-code', deviceId: 'device-1', deviceName: 'Demo MacBook', capability: 4 }
      assistant.lease!({ ...device, expireTime: { seconds: BigInt(Math.floor(Date.now() / 1000) + 500) } })
      const title = Array.from({ length: 40 }, (_, index) => `step ${index}`).join('\n')
      for (const id of ['1', '2']) assistant.request!({ id, source: { case: 'agent', value: { kind: 'execute', machine: 'Demo Studio', title, grant: 'using WebFetch' } } })
    })
    const card = page.getByRole('region')
    await expect(card.getByRole('button').last()).toBeEnabled()
    await expectAccessible(page)

    await page.evaluate(() => {
      const { assistant, agent } = (window as unknown as { amaiMock: { assistant: Record<string, (value?: unknown) => void>; agent: { set: (state: object) => void } } }).amaiMock
      for (const id of ['1', '2']) assistant.settle!(id)
      agent.set({ status: 2 })
    })
    await expect(card).toBeHidden()
    await expect(page.getByRole('main').getByRole('status')).toBeVisible()
    await expectAccessible(page)
    await page.getByRole('banner').getByRole('button').nth(1).click()
    await expect(page.getByRole('log')).toBeHidden()
    await expect(page.getByRole('main').getByRole('status')).toBeVisible()
    await expectAccessible(page)
  })

  test.describe('settings', () => {
    test.use({ viewport: SETTINGS })

    test('every page and its dialogs', async ({ open }) => {
      const page = await open('settings.html')
      const tabs = page.getByRole('tab')
      await expect(tabs).toHaveCount(8)
      for (let index = 0; index < 8; index += 1) {
        await tabs.nth(index).click()
        await expect(page.getByRole('tabpanel').getByRole('region').first()).toBeVisible()
        await expectAccessible(page)
      }
      for (const [index, name] of [
        [TABS.privacy, '添加授权…'],
        [TABS.privacy, LEVELS],
        [TABS.devices, '连接…'],
        [TABS.assistant, '连接…'],
      ] as const) {
        await tabs.nth(index).click()
        if (index === TABS.assistant) {
          await expect(page.getByRole('switch').first()).toBeVisible()
          await (await mockAgent(page)).evaluate((agent) => agent.become('none'))
        }
        await page.getByRole('button', { name, exact: true }).click()
        await expect(page.getByRole('dialog')).toBeVisible()
        await expectAccessible(page)
        await page.keyboard.press('Escape')
        await expect(page.getByRole('dialog')).toHaveCount(0)
      }
    })
  })

  test.describe('the assistant settings', () => {
    test.use({ viewport: SETTINGS })

    test('in every state of the agent', async ({ open }) => {
      const page = await open('settings.html', { agent: 'none' })
      await page.getByRole('tab').nth(TABS.assistant).click()
      await expect(page.getByRole('switch').first()).toBeVisible()
      const agent = await mockAgent(page)
      await expectAccessible(page)
      for (const scenario of ['local', 'remote', 'disabled', 'offline', 'unpaired'] as const) {
        await agent.evaluate((agent, scenario) => agent.become(scenario), scenario)
        await expect(page.getByRole('switch')).toHaveCount(scenario === 'local' ? 4 : 3)
        await expectAccessible(page)
      }
      // 正在登录执行层，要把页面给出的码交回来。
      await agent.evaluate((agent) => {
        agent.become('local')
        agent.set({ backendSetup: { backend: 'claude', pageUrl: 'https://example.com/login', pageCode: 'WXYZ-1234', asksForCode: true } })
      })
      await expect(page.getByRole('link')).toBeVisible()
      await expectAccessible(page, '[role="tabpanel"] section:nth-of-type(2)', 1)
    })
  })

  test.describe('onboarding', () => {
    test.use({ viewport: { width: 600, height: 560 } })

    test('every step', async ({ open }) => {
      const page = await open('onboarding.html', { onboarding: '1' })
      const progress = page.getByRole('progressbar')
      const buttons = page.locator('footer').getByRole('button')
      const steps = Number(await progress.getAttribute('aria-valuemax'))
      for (let step = 1; step <= steps; step += 1) {
        await expect(progress).toHaveAttribute('aria-valuenow', String(step))
        await expectAccessible(page)
        // 记忆模型这一步什么都没选时，「下一步」是灰的，左边是「稍后设置」。
        if (step < steps) await ((await buttons.last().isEnabled()) ? buttons.last() : buttons.nth(-2)).click()
      }
    })
  })

  test.describe('pairing', () => {
    test.use({ viewport: { width: 380, height: 270 } })

    test('from the question to the new device', async ({ open }) => {
      const page = await open('pairing.html')
      const buttons = page.getByRole('button')
      await expect(buttons).toHaveCount(2)
      await expectAccessible(page)
      await buttons.last().click()
      await expect(buttons).toHaveCount(0)
      await expectAccessible(page)
      // 模拟的新设备过几秒输入验证码。
      await expect(buttons).toHaveCount(1, { timeout: 10_000 })
      await expectAccessible(page)
    })
  })
})

test.describe('what is only there to be read', () => {
  test.use({ viewport: SETTINGS })

  test('can be scrolled with the keyboard', async ({ open }) => {
    const page = await open('settings.html')
    /** 焦点停在滚动区上，按 End 能翻到底。 */
    const expectScrollable = async (within: Locator) => {
      const area = within.locator('.overflow-y-auto')
      await expect(area).toBeFocused()
      await page.keyboard.press('End')
      await expect.poll(() => area.evaluate(({ scrollTop, scrollHeight, clientHeight }) => scrollHeight - clientHeight - scrollTop)).toBeLessThanOrEqual(1)
    }

    // 一页里只有文字：从标签再按一次 Tab 就到。
    await page.getByRole('tab').nth(TABS.status).click()
    const reading = page.getByRole('tabpanel')
    // 各组分别取回来。取齐之前页面还在变长，也可能还不用滚动，滚动区就还不是 Tab 的一站。
    for (const group of ['Amai Hub', '感知数据', '记忆生成', 'Markdown 导出']) {
      await expect(reading.getByRole('region', { name: group, exact: true })).toBeVisible()
    }
    await expect(reading.getByText('正在启动…')).toHaveCount(0)
    await expect(reading.getByText('本次启动累计')).toBeVisible()
    await expect(reading.locator('.overflow-y-auto')).toHaveAttribute('tabindex', '0')
    await page.keyboard.press(tabKey(page))
    await expectScrollable(reading)

    // 对话框里只有文字：打开之后就能翻，下一站是「关闭」。
    await page.getByRole('tab').nth(TABS.privacy).click()
    await tabTo(page, page.getByRole('button', { name: LEVELS, exact: true }))
    await page.keyboard.press('Enter')
    const dialog = page.getByRole('dialog')
    await expectScrollable(dialog)
    await page.keyboard.press(tabKey(page))
    await expect(dialog.getByRole('button')).toBeFocused()
  })
})
