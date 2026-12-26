/**
 * 设置里「模型」与「助手」两页要有真的排版、焦点与键盘才看得出来的部分；其余在两页旁边的组件测试里。
 *
 * 设置窗口的大小是固定的，测试就用那个大小。
 */
import type { Locator, Page, TestInfo } from '@playwright/test'
import { expect, expectNoHorizontalOverflow, test, type Parameters } from './app'

test.use({ viewport: { width: 620, height: 560 } })

/** 每种语言、深浅色、平台、Hub 在哪里都覆盖到，不逐一组合。 */
const LOOKS: Parameters[] = [
  { lang: 'zh-Hans', theme: 'light', platform: 'macos' },
  { lang: 'zh-Hans', theme: 'dark', platform: 'windows', remote: '1' },
  { lang: 'en', theme: 'light', platform: 'windows' },
  { lang: 'en', theme: 'dark', platform: 'macos', remote: '1' },
  { lang: 'ja', theme: 'light', platform: 'windows', remote: '1' },
  { lang: 'ja', theme: 'dark', platform: 'macos' },
]
const nameOf = ({ lang, theme, platform, remote }: Parameters) => [lang, theme, platform, ...(remote ? ['remote'] : [])].join('-')

/** 标签与下拉选择里各项的位置与语言无关。 */
const MODEL_TAB = 2
const ASSISTANT_TAB = 3
const SOURCES = { apiKey: 0, chatGPT: 1, claudeCode: 2 }
const OPENAI = 1

const panel = (page: Page) => page.getByRole('tabpanel')
const select = (page: Page, index: number) => panel(page).getByRole('combobox').nth(index)
const dialog = (page: Page) => page.getByRole('alertdialog')
const submit = (page: Page) => panel(page).locator('button[type="submit"]').first()
const button = (page: Page, name: string) => page.getByRole('button', { name, exact: true })

async function showTab(page: Page, index: number) {
  await page.getByRole('tab').nth(index).click()
  await expect(select(page, 0)).toBeVisible()
}

async function pick(page: Page, index: number, option: number) {
  await select(page, index).click()
  await page.getByRole('option').nth(option).click()
  await expect(page.getByRole('listbox')).toHaveCount(0)
  // 焦点回到按钮上要再等一会儿：不等的话，接着按的回车会重新打开列表。
  await expect(select(page, index)).toBeFocused()
}

/** 从上到下看一遍这一页，或看一眼打开的对话框：没有内容被挤出去，每一屏留一张截图。 */
function looker(page: Page, info: TestInfo) {
  const shoot = (name: string) => page.screenshot({ path: info.outputPath(`${name}.png`), animations: 'disabled' })
  return async (name: string) => {
    await expect(page.locator('.animate-spin')).toHaveCount(0)
    await expectNoHorizontalOverflow(page)
    if (await dialog(page).isVisible()) {
      await expect(dialog(page)).toBeInViewport({ ratio: 1 })
      return shoot(name)
    }
    const scrolling = panel(page).locator('.overflow-y-auto').first()
    const [height, visible] = await scrolling.evaluate(({ scrollHeight, clientHeight }) => [scrollHeight, clientHeight] as const)
    for (let top = 0, screen = 1; screen === 1 || top + 40 < height; top += visible - 40, screen += 1) {
      await scrolling.evaluate((element, to) => element.scrollTo(0, to), top)
      await shoot(`${name}-${screen}`)
    }
    await scrolling.evaluate((element) => element.scrollTo(0, 0))
  }
}

for (const parameters of LOOKS) {
  test(`the model page fits its window: ${nameOf(parameters)}`, async ({ open }, info) => {
    const page = await open('settings.html', parameters)
    const look = looker(page, info)
    await showTab(page, MODEL_TAB)
    await expect(select(page, 1)).toBeVisible()
    await look('chatgpt')

    await pick(page, 0, SOURCES.apiKey)
    await look('anthropic')
    await pick(page, 1, OPENAI)
    await panel(page).getByRole('textbox').first().fill('example-model-with-a-rather-long-name-missing')
    await panel(page).getByRole('textbox').nth(1).fill('https://models.a-rather-long-host-name.example.com/openai/v1')
    await panel(page).locator('input[type="password"]').fill('synthetic-key-0000')
    await page.keyboard.press('Enter')
    await expect(panel(page).getByText('••••0000')).toBeVisible()
    await panel(page).locator('button:has(+ button[type="submit"])').click()
    await expect(panel(page).getByRole('alert')).toBeVisible()
    await look('service')
    await submit(page).click()
    await expect(dialog(page)).toBeVisible()
    await look('confirm')
    await page.keyboard.press('Escape')

    await pick(page, 0, SOURCES.claudeCode)
    await panel(page).getByRole('textbox').fill('/opt/a-rather-long-folder-name/with-another-folder/api-key/bin/claude')
    const claudeCode = panel(page).getByRole('region').last()
    await claudeCode.getByRole('button').first().click()
    await expect(claudeCode.locator('.text-warning')).toBeVisible()
    await look('claude-code')
    await claudeCode.getByRole('button').last().click()
    await expect(page.getByRole('dialog')).toBeInViewport({ ratio: 1 })
    await page.screenshot({ path: info.outputPath('details.png'), animations: 'disabled' })
  })

  test(`the assistant page fits its window: ${nameOf(parameters)}`, async ({ open }, info) => {
    const page = await open('settings.html', parameters)
    const look = looker(page, info)
    await showTab(page, ASSISTANT_TAB)
    await expect(select(page, 2)).toBeVisible()
    await panel(page).getByRole('button', { expanded: false }).last().click()
    await look('assistant')

    // 换一个服务、同时开放两个 L2 的主题：确认的说明最长的时候。
    await pick(page, 0, 1)
    await pick(page, 5, 3)
    await pick(page, 6, 3)
    await submit(page).click()
    await expect(dialog(page)).toBeVisible()
    await look('confirm')
  })
}

/** WebKit 与 macOS 的其他应用一样，缺省时 Tab 只停在输入框上；按住 Option 才经过每一个控件。 */
const tabKey = (page: Page) => (page.context().browser()?.browserType().name() === 'webkit' ? 'Alt+Tab' : 'Tab')

/** 按 Tab 直到焦点落在要找的控件上，中间有几个不管。 */
async function tabTo(page: Page, target: Locator) {
  for (let presses = 0; presses < 60; presses += 1) {
    if (await target.evaluate((element) => element === document.activeElement)) return
    await page.keyboard.press(tabKey(page))
  }
  throw new Error(`Tab never reached ${target.toString()}`)
}

test('a model is set up with the keyboard alone', async ({ open }) => {
  const page = await open('settings.html', { platform: 'macos' })
  await showTab(page, MODEL_TAB)
  const source = page.getByRole('combobox', { name: '来源' })
  await tabTo(page, source)
  await page.keyboard.press('Enter')
  await expect(page.getByRole('option', { name: 'ChatGPT 订阅' })).toBeFocused()
  await page.keyboard.press('ArrowUp')
  await expect(page.getByRole('option').first()).toBeFocused()
  await page.keyboard.press('Enter')
  await expect(source).toBeFocused()

  // 在密钥框里按回车只保存密钥，不提交整个表单；焦点留在框里。
  const key = page.locator('input[type="password"]')
  await tabTo(page, key)
  await page.keyboard.type('synthetic-key-0000')
  await page.keyboard.press('Enter')
  await expect(page.getByText('••••0000')).toBeVisible()
  await expect(key).toBeFocused()
  await expect(key).toHaveValue('')
  await expect(dialog(page)).toHaveCount(0)

  // 在其他输入框里按回车是保存：先确认发送范围，不同意就回到原来的地方。
  const model = page.getByRole('textbox', { name: '模型' })
  await tabTo(page, model)
  await page.keyboard.press('ControlOrMeta+a')
  await page.keyboard.type('example-small')
  await page.keyboard.press('Enter')
  await expect(button(page, '取消')).toBeFocused()
  await page.keyboard.press('Escape')
  await expect(dialog(page)).toHaveCount(0)
  await expect(model).toBeFocused()
  await page.keyboard.press('Enter')
  await tabTo(page, button(page, '确认并应用'))
  await page.keyboard.press('Enter')
  await expect(page.getByText('已应用：API Key · Anthropic · example-small')).toBeVisible()
})

test('more access for the assistant is confirmed with the keyboard alone', async ({ open }) => {
  const page = await open('settings.html', { platform: 'macos' })
  await showTab(page, ASSISTANT_TAB)
  const health = page.getByRole('combobox', { name: '健康' })
  await expect(health).toBeVisible()
  await tabTo(page, health)
  await page.keyboard.press('Enter')
  await expect(page.getByRole('option', { name: '禁止访问' })).toBeFocused()
  await page.keyboard.press('End')
  await expect(page.getByRole('option').last()).toBeFocused()
  await page.keyboard.press('Enter')
  await tabTo(page, button(page, '保存并应用'))
  await page.keyboard.press('Enter')
  await expect(dialog(page)).toContainText('「健康」里标为 L2 的内容')
  await expect(button(page, '取消')).toBeFocused()
  await tabTo(page, button(page, '确认并应用'))
  await page.keyboard.press('Enter')
  await expect(dialog(page)).toHaveCount(0)
  await expect(page.getByText('已启用 · 云端 · Using ChatGPT plan · example-large')).toBeVisible()
  await expect(button(page, '保存并应用')).toBeDisabled()
})
