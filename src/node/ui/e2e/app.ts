/**
 * 浏览器测试的起点：打开一个窗口，"现在"固定在 2026-12-04 18:00（东京），与组件测试相同。
 *
 * 页面在过程中报了错（控制台的错误、没有接住的异常），测试就算失败：界面看上去正常时，这是唯一能发现它们的地方。
 */
import { expect, test as base, type JSHandle, type Locator, type Page } from '@playwright/test'

export const NOW = new Date('2026-12-04T18:00:00+09:00')

export type Parameters = Partial<Record<'lang' | 'region' | 'theme' | 'platform' | 'scale' | 'delay' | 'offline' | 'remote' | 'onboarding' | 'agent', string>>

interface Fixtures {
  /** 打开一个入口，例如 `open('index.html', { lang: 'ja' })`。语言缺省是中文、浅色。 */
  open: (entry: string, parameters?: Parameters) => Promise<Page>
}

export const test = base.extend<Fixtures>({
  open: async ({ page }, use) => {
    const problems: string[] = []
    const report = (problem: string) => {
      // 拖动检查器时，一帧里宽度可能变两次：第二次留到下一帧再排版，浏览器把它当成错误报出来，结果是对的。
      if (!problem.includes('ResizeObserver loop')) problems.push(problem)
    }
    page.on('pageerror', (error) => report(String(error)))
    page.on('console', (message) => {
      if (message.type() === 'error') report(message.text())
    })
    await use(async (entry, parameters = {}) => {
      await page.clock.setFixedTime(NOW)
      await page.goto(`/${entry}?${new URLSearchParams({ lang: 'zh-Hans', theme: 'light', ...parameters }).toString()}`)
      return page
    })
    expect(problems, 'errors reported by the page').toEqual([])
  },
})

export { expect }

/** 等画出下一帧。按宽度排版的内容在画之前才照新的宽度排好，机器慢的时候测试会抢在它前面。 */
export const painted = (page: Page) => page.evaluate(() => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))))

/** 窗口里没有哪一处撑出横向滚动，也没有内容跑到窗口外面。 */
export async function expectNoHorizontalOverflow(page: Page) {
  await painted(page)
  const overflowing = await page.evaluate(() => {
    const visible = (element: Element) => element.checkVisibility({ visibilityProperty: true })
    return [...document.querySelectorAll('body, body *')]
      .filter((element) => {
        const style = getComputedStyle(element)
        if (!visible(element) || element.closest('svg, [inert]')) return false
        const scrolls = ['auto', 'scroll'].includes(style.overflowX) && element.scrollWidth > element.clientWidth + 1
        const box = element.getBoundingClientRect()
        return scrolls || (box.width > 0 && box.right > innerWidth + 1 && style.position !== 'absolute')
      })
      .map((element) => `${element.tagName.toLowerCase()}.${[...element.classList].slice(0, 4).join('.')} «${element.textContent.slice(0, 30)}»`)
  })
  expect(overflowing).toEqual([])
}

/** WebKit 与 macOS 的其他应用一样，缺省时 Tab 只停在输入框上；按住 Option 才经过每一个控件。 */
export const tabKey = (page: Page) => (page.context().browser()?.browserType().name() === 'webkit' ? 'Alt+Tab' : 'Tab')

/** 按 Tab 直到焦点落在要找的控件上：不靠鼠标，也不假设中间有几个。 */
export async function tabTo(page: Page, target: Locator) {
  // 控件在读到设置之前是停用的，太早按会跳过它。
  await expect(target).toBeEnabled()
  for (let presses = 0; presses < 60; presses += 1) {
    await page.keyboard.press(tabKey(page))
    if (await target.evaluate((element) => element === document.activeElement)) return
  }
  throw new Error(`Tab never reached ${target.toString()}`)
}

/** 页面里 `amaiMock.agent` 用到的部分，见 src/mock/agent.ts。 */
export interface MockAgent {
  readonly state: { readonly value: { readonly canInstall: boolean; readonly settings?: object } }
  become: (scenario: string) => void
  set: (change: object) => void
  linkMemory: (link: object) => void
}

export const mockAgent = (page: Page): Promise<JSHandle<MockAgent>> =>
  page.evaluateHandle(() => (window as unknown as { amaiMock: { agent: MockAgent } }).amaiMock.agent)
