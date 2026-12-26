/**
 * 设置窗口与首次使用引导里要有真的排版、焦点与键盘才看得出来的部分；行为的细节在各页旁边的组件测试里。
 *
 * 两个窗口的大小都是固定的，测试就用那个大小。
 */
import type { Page } from '@playwright/test'
import { HubPhase, IssueAction, IssueKind } from '../src/gen/amai/node/v1/node_pb'
import { expect, expectNoHorizontalOverflow, test, type Parameters } from './app'

const SETTINGS = { width: 620, height: 560 }
const ONBOARDING = { width: 600, height: 560 }

/** 每种语言、深浅色、平台、Hub 在哪里都覆盖到，不逐一组合。 */
const LOOKS: Parameters[] = [
  { lang: 'zh-Hans', theme: 'light', platform: 'macos' },
  { lang: 'zh-Hans', theme: 'dark', platform: 'windows', remote: '1' },
  { lang: 'en', theme: 'light', platform: 'windows' },
  { lang: 'en', theme: 'dark', platform: 'macos', remote: '1' },
  { lang: 'ja', theme: 'light', platform: 'windows', remote: '1' },
  { lang: 'ja', theme: 'dark', platform: 'macos' },
]
/** 不写的话按浏览器自称的系统：测试里的 Chromium 自称 Windows。 */
const MACOS: Parameters = { platform: 'macos' }
const nameOf = (parameters: Parameters) => Object.keys(parameters).map((key) => (key === 'remote' ? 'remote' : parameters[key as 'lang'])).join('-')

/** 标签的位置与语言无关。模型、助手、设备三页不在这里。 */
const PAGES = { general: 0, perception: 1, privacy: 4, status: 6, advanced: 7 }

/** WebKit 与 macOS 的其他应用一样，缺省时 Tab 只停在输入框上；按住 Option 才经过每一个控件。 */
const tabKey = (page: Page) => (page.context().browser()?.browserType().name() === 'webkit' ? 'Alt+Tab' : 'Tab')

const panel = (page: Page) => page.getByRole('tabpanel')
const settled = (page: Page) => expect(page.locator('.animate-spin')).toHaveCount(0)
const scroll = (page: Page, to: 'top' | 'bottom') =>
  panel(page).evaluate((element, end) => {
    const area = element.querySelector('.overflow-y-auto')
    area?.scrollTo(0, end === 'top' ? 0 : area.scrollHeight)
  }, to)

/** 按 Tab 直到焦点落在要找的控件上：不靠鼠标，也不假设中间有几个。 */
async function tabTo(page: Page, name: string) {
  const focused = () => page.evaluate(() => document.activeElement?.getAttribute('aria-label') ?? document.activeElement?.textContent ?? '')
  for (let presses = 0; presses < 60; presses += 1) {
    await page.keyboard.press(tabKey(page))
    if ((await focused()) === name) return
  }
  throw new Error(`Tab never reached «${name}»`)
}

test.describe('settings', () => {
  test.use({ viewport: SETTINGS })

  for (const parameters of LOOKS) {
    test(`fit their window: ${nameOf(parameters)}`, async ({ open }, info) => {
      const page = await open('settings.html', parameters)
      const look = async (step: string) => {
        await settled(page)
        await expectNoHorizontalOverflow(page)
        await page.screenshot({ path: info.outputPath(`${step}.png`), animations: 'disabled' })
      }
      for (const [name, index] of Object.entries(PAGES)) {
        await page.getByRole('tab').nth(index).click()
        await expect(panel(page).getByRole('region').first()).toBeVisible()
        await look(name)
        await scroll(page, 'bottom')
        await look(`${name}-end`)
      }

      // 问题的文字最长、按钮最多的时候。
      await page.getByRole('tab').nth(PAGES.status).click()
      await page.evaluate(
        ([kind, connection, reveal, relaunch, devices, phase]) => {
          const report = { issues: [{ kind, detail: 'exclusions.windowTitlePatterns', actions: [reveal, relaunch] }, { kind: connection, actions: [devices] }], hub: { phase, remote: true, name: 'Demo Hub on a Mac with a rather long name in the study', address: '[2001:db8:85a3::8a2e:370:7334]:47800' } }
          ;(window as unknown as { amaiMock: { report: (status: object) => void } }).amaiMock.report(report)
        },
        [IssueKind.CONFIG, IssueKind.HUB_CONNECTION, IssueAction.REVEAL_CONFIG, IssueAction.RELAUNCH, IssueAction.OPEN_DEVICES, HubPhase.UNREACHABLE] as const,
      )
      await expect(panel(page).getByRole('region').first().getByRole('button')).toHaveCount(3)
      await scroll(page, 'top')
      await look('status-issues')

      await page.getByRole('tab').nth(PAGES.privacy).click()
      await panel(page).getByRole('region').first().getByRole('button').click()
      await expect(page.getByRole('dialog')).toBeVisible()
      await look('privacy-levels')
      await page.keyboard.press('Escape')
      await expect(page.getByRole('dialog')).toHaveCount(0)
    })
  }

  test('can be used with the keyboard alone', async ({ open }) => {
    const page = await open('settings.html', MACOS)
    // 标签是一组：Tab 只停一次，方向键换页。
    await expect(panel(page)).toBeVisible()
    await page.keyboard.press(tabKey(page))
    await expect(page.getByRole('tab', { name: '通用' })).toBeFocused()
    for (const name of ['感知', '模型', '助手', '隐私']) {
      await page.keyboard.press('ArrowRight')
      await expect(page.getByRole('tab', { name })).toBeFocused()
    }
    await expect(page.getByRole('tab', { name: '隐私' })).toHaveAttribute('aria-selected', 'true')
    await expect(panel(page).getByRole('region', { name: '隐私等级' })).toBeVisible()

    // 新增一项授权：名称填错了先说明，改好之后保存，焦点回到打开它的按钮。
    await tabTo(page, '添加授权…')
    await page.keyboard.press('Enter')
    const editor = page.getByRole('dialog', { name: '添加授权' })
    await expect(editor.getByRole('textbox', { name: '名称' })).toBeFocused()
    await page.keyboard.press('Enter')
    await expect(editor.getByRole('alert')).toBeVisible()
    await page.keyboard.type('example-agent')
    await page.keyboard.press(tabKey(page))
    await expect(editor.getByRole('combobox', { name: '范围' })).toBeFocused()
    await page.keyboard.press('Enter')
    await expect(page.getByRole('listbox')).toBeVisible()
    await page.keyboard.press('ArrowDown')
    await page.keyboard.press('Enter')
    await expect(page.getByRole('listbox')).toHaveCount(0)
    await expect(editor.getByRole('combobox', { name: '范围' })).toBeFocused()
    await tabTo(page, '保存')
    await page.keyboard.press('Enter')
    await expect(editor).toHaveCount(0)
    await expect(page.getByRole('button', { name: '添加授权…' })).toBeFocused()
    const granted = page.getByRole('region', { name: /^example-agent/ })
    await expect(granted).toBeVisible()

    // Esc 只关掉对话框，什么也没有改。
    await page.keyboard.press('Enter')
    await expect(editor).toBeVisible()
    await page.keyboard.press('Escape')
    await expect(editor).toHaveCount(0)
    await expect(page.getByRole('button', { name: '添加授权…' })).toBeFocused()
  })

  test('go straight to the other page when an action leads there', async ({ open }) => {
    const page = await open('settings.html', { ...MACOS, remote: '1' })
    await page.getByRole('tab', { name: '运行状态' }).click()
    // 用鼠标时标签上没有焦点的边框。
    await expect(page.locator(':focus-visible')).toHaveCount(0)
    await page.evaluate(() => (window as unknown as { amaiMock: { setReachable: (reachable: boolean) => void } }).amaiMock.setReachable(false))
    await panel(page).getByRole('button', { name: '打开设备设置…' }).click()
    await expect(page.getByRole('tab', { name: '设备' })).toHaveAttribute('aria-selected', 'true')
  })

  test('show dialogs without animation when the system asks for less motion', async ({ open, page: window }) => {
    await window.emulateMedia({ reducedMotion: 'reduce' })
    const page = await open('settings.html', MACOS)
    await page.getByRole('tab', { name: '隐私' }).click()
    await page.getByRole('button', { name: '查看: 等级说明' }).click()
    const dialog = page.getByRole('dialog')
    await expect(dialog).toBeVisible()
    const duration = await dialog.evaluate((element) => Math.max(0, ...element.getAnimations({ subtree: true }).map((animation) => Number(animation.effect?.getComputedTiming().duration))))
    expect(duration).toBeLessThanOrEqual(1)
  })
})

test.describe('onboarding', () => {
  test.use({ viewport: ONBOARDING })

  const footer = (page: Page) => page.locator('footer').getByRole('button')

  for (const parameters of LOOKS) {
    test(`fits its window: ${nameOf(parameters)}`, async ({ open }, info) => {
      const page = await open('onboarding.html', { onboarding: '1', ...parameters })
      const progress = page.getByRole('progressbar')
      await expect(progress).toBeVisible()
      const steps = Number(await progress.getAttribute('aria-valuemax'))
      expect(steps).toBe((parameters.platform === 'windows' ? 5 : 6) - (parameters.remote ? 2 : 0))
      for (let step = 1; step <= steps; step += 1) {
        await expect(progress).toHaveAttribute('aria-valuenow', String(step))
        await expect(page.getByRole('heading', { level: 1 })).toBeInViewport()
        await settled(page)
        await expectNoHorizontalOverflow(page)
        // 不管内容多长，按钮总在窗口里。
        for (const button of await footer(page).all()) await expect(button).toBeInViewport({ ratio: 1 })
        await page.screenshot({ path: info.outputPath(`${step}.png`) })
        if (step === steps) break
        // 记忆模型这一步什么都没选时，「下一步」是灰的，左边是「稍后设置」。
        const next = footer(page).last()
        if (await next.isEnabled()) await next.click()
        else await footer(page).nth(-2).click()
      }
    })
  }

  test('can go on with the memory of another device', async ({ open }, info) => {
    const page = await open('onboarding.html', { ...MACOS, onboarding: '1' })
    const steps = page.getByRole('progressbar')
    await expect(steps).toHaveAttribute('aria-valuemax', '6')
    await tabTo(page, '连接…')
    await page.keyboard.press('Enter')
    const dialog = page.getByRole('dialog')
    await expect(dialog.getByRole('textbox', { name: '地址' })).toBeFocused()
    await page.screenshot({ path: info.outputPath('address.png'), animations: 'disabled' })
    await page.keyboard.press('Escape')
    await expect(dialog).toHaveCount(0)
    await expect(page.getByRole('button', { name: '连接…' })).toBeFocused()

    // 对话框里的回车归它自己，引导停在这一步。
    await page.keyboard.press('Enter')
    await expect(dialog.getByRole('textbox', { name: '地址' })).toBeFocused()
    await page.keyboard.type('192.0.2.10')
    await page.keyboard.press('Enter')
    await expect(dialog.getByRole('textbox', { name: '验证码' })).toBeFocused()
    await page.keyboard.type('K7QM-3XPD')
    await page.keyboard.press('Enter')
    await expect(dialog.getByRole('button', { name: '重新启动 Amai' })).toBeFocused()
    await page.screenshot({ path: info.outputPath('paired.png'), animations: 'disabled' })
    await page.keyboard.press('Enter')
    await expect(dialog).toHaveCount(0)

    // 重新启动之后还在第一步，少了在那台设备上设置的两步。
    await expect(page.getByRole('heading', { level: 1, name: '欢迎使用 Amai' })).toBeVisible()
    await expect(page.getByText('已连接到')).toBeVisible()
    await expect(steps).toHaveAttribute('aria-valuemax', '4')
    await page.screenshot({ path: info.outputPath('connected.png') })
  })

  test('can be finished with the keyboard alone, and goes on after a restart', async ({ open }) => {
    const page = await open('onboarding.html', { ...MACOS, onboarding: '1' })
    const title = (name: string) => page.getByRole('heading', { level: 1, name })
    await expect(title('欢迎使用 Amai')).toBeFocused()
    // 焦点在下拉选择上时回车是打开它，在列表里是选定，都不往下走。
    await tabTo(page, '简体中文')
    await page.keyboard.press('Enter')
    await expect(page.getByRole('option', { name: '简体中文' })).toBeFocused()
    await page.keyboard.press('Enter')
    await expect(page.getByRole('combobox', { name: '界面语言' })).toBeFocused()
    await expect(title('欢迎使用 Amai')).toBeVisible()
    await tabTo(page, '下一步')
    await page.keyboard.press('Enter')
    await expect(title('Amai 会记录什么')).toBeFocused()
    await page.keyboard.press('Enter')
    await expect(title('权限')).toBeFocused()

    await page.reload()
    await expect(title('权限')).toBeFocused()
    await tabTo(page, '授权')
    await page.keyboard.press('Enter')
    await expect(page.getByRole('region', { name: '必需' })).toContainText('已授权')
    await tabTo(page, '下一步')
    await page.keyboard.press('Enter')

    await expect(title('选择记忆模型')).toBeFocused()
    await tabTo(page, '稍后设置')
    await page.keyboard.press('Enter')
    await expect(title('设置助手（可选）')).toBeFocused()
    await tabTo(page, '下一步')
    await page.keyboard.press('Enter')
    await expect(title('准备好了')).toBeFocused()
    await page.keyboard.press('Enter')
    await expect(page.getByRole('button', { name: '正在重新启动…' })).toBeDisabled()
  })
})
