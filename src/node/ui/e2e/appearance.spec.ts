/**
 * 三种语言、深浅色、两个平台、平常与最小的窗口：没有内容被挤出去，页面没有报错。每一项的取值都覆盖到，不逐一组合。
 *
 * 每一步留一张截图（test-results/），改了界面之后自己看一遍：排版合不合适、对比度够不够，只有眼睛看得出来。
 */
import type { Page, TestInfo } from '@playwright/test'
import { expect, expectNoHorizontalOverflow, test, type Parameters } from './app'

const REGULAR = { width: 1180, height: 780 }
const SMALLEST = { width: 760, height: 520 }

const LOOKS: { name: string; viewport: typeof REGULAR; parameters: Parameters }[] = [
  { name: 'zh-light-macos', viewport: REGULAR, parameters: { lang: 'zh-Hans', theme: 'light', platform: 'macos' } },
  { name: 'zh-dark-windows-smallest', viewport: SMALLEST, parameters: { lang: 'zh-Hans', theme: 'dark', platform: 'windows' } },
  { name: 'en-light-windows', viewport: REGULAR, parameters: { lang: 'en', theme: 'light', platform: 'windows' } },
  { name: 'en-dark-macos-smallest', viewport: SMALLEST, parameters: { lang: 'en', theme: 'dark', platform: 'macos' } },
  { name: 'ja-dark-macos', viewport: REGULAR, parameters: { lang: 'ja', theme: 'dark', platform: 'macos' } },
  { name: 'ja-light-windows-smallest', viewport: SMALLEST, parameters: { lang: 'ja', theme: 'light', platform: 'windows' } },
]

// 两个引擎随附的语言数据不同，同一个标签不一定写得一样。
test('dates and times are written as the region and the clock of the system ask', async ({ open }) => {
  for (const { lang, region, day, start, weekday } of [
    { lang: 'en', region: 'GB-u-ca-gregory-hc-h23', day: '3 Dec', start: '09:00', weekday: 'Monday' },
    { lang: 'en', region: 'US-u-ca-gregory-hc-h12', day: 'Dec 3', start: '9:00 AM', weekday: 'Sunday' },
    { lang: 'zh-Hans', region: 'US-u-ca-gregory-hc-h12', day: '12月3日', start: '上午9:00', weekday: '星期日' },
    { lang: 'ja', region: 'JP-u-ca-gregory-hc-h11', day: '12月3日', start: '午前9:00', weekday: '日曜日' },
  ]) {
    const page = await open('index.html', { lang, region, platform: 'macos' })
    await page.getByRole('radiogroup').first().getByRole('radio').first().click()
    const rows = page.locator('[data-item]')
    await expect(rows.last()).toBeVisible()
    await page.keyboard.press('Meta+ArrowLeft')
    const chooser = page.getByRole('heading', { level: 1 }).getByRole('button')
    await expect(chooser).toHaveText(day)
    // 第一行是这一天的总结。
    await expect(rows.nth(1)).toContainText(start)
    await chooser.click()
    await expect(page.getByRole('columnheader').first()).toHaveAttribute('abbr', weekday)
  }
})

/** 看一眼现在的样子：没有内容被挤出去，留一张截图。 */
function looker(page: Page, info: TestInfo) {
  return async (step: string) => {
    await expectNoHorizontalOverflow(page)
    // 正在出现、正在消失的对话框与菜单直接到最后的样子。
    await page.screenshot({ path: info.outputPath(`${step}.png`), animations: 'disabled' })
  }
}

for (const { name, viewport, parameters } of LOOKS) {
  test.describe(name, () => {
    test.use({ viewport })

    test('screen history', async ({ open }, info) => {
      const page = await open('index.html', parameters)
      const look = looker(page, info)
      await page.getByRole('radiogroup').first().getByRole('radio').nth(2).click()
      const records = page.locator('[data-record]')
      await expect(records.first()).toBeVisible()
      await look('1-timeline')

      await records.nth(1).click()
      const inspector = page.getByRole('complementary')
      await expect(inspector.getByRole('listitem').first()).toBeVisible()
      await look('2-record')

      await inspector.locator('header + div').getByRole('button').first().click()
      await expect(page.getByRole('dialog').getByRole('button').last()).toBeEnabled()
      await look('3-erase')
      await page.keyboard.press('Escape')

      await page.getByRole('searchbox').fill('lumen')
      await page.keyboard.press('Enter')
      await expect(page.locator('mark').first()).toBeVisible()
      await look('4-search')
    })

    test('people', async ({ open }, info) => {
      const page = await open('index.html', parameters)
      const look = looker(page, info)
      const main = page.getByRole('main')
      await page.getByRole('radiogroup').nth(1).getByRole('radio').nth(2).click()
      const cards = main.getByRole('listitem')
      await expect(cards).toHaveCount(7)
      // 合并建议排在没有关联人物的记忆前面。
      const suggestion = main.getByRole('heading', { level: 4 }).first()
      await expect(suggestion).toBeVisible()
      await look('1-list')
      await suggestion.locator('..').getByRole('button').first().click()
      await expect(page.getByRole('alertdialog')).toBeVisible()
      await look('2-suggestion')
      await page.keyboard.press('Escape')
      await expect(page.getByRole('alertdialog')).toBeHidden()

      // 每一部分都有内容的一位。
      await cards.nth(4).getByRole('button').click()
      const person = main.getByRole('region')
      await expect(person.locator('[data-memory-id]')).toHaveCount(5)
      await look('3-person')
      const records = person.locator('section').last().locator('button[aria-expanded="false"]')
      await expect(records).toHaveCount(2)
      await records.first().click()
      await records.first().click()
      await person.evaluate((element) => element.scrollTo(0, element.scrollHeight))
      await look('4-records')
      await person.locator('[data-memory-id]').first().click()
      const name = (await person.getByRole('heading', { level: 1 }).textContent())!
      await expect(page.getByRole('complementary').getByRole('button', { name }).first()).toBeVisible()
      await look('5-memory')
      await person.getByRole('button').first().click()
      await expect(page.getByRole('dialog').getByRole('textbox').first()).toBeFocused()
      await look('6-editor')
      await page.keyboard.press('Escape')
      await expect(page.getByRole('dialog')).toBeHidden()
      await person.getByRole('button').nth(2).click()
      await page.getByRole('menuitem').first().click()
      await page.getByRole('dialog').getByRole('listitem').first().getByRole('button').click()
      await expect(page.getByRole('dialog').getByRole('radio').first()).toBeChecked()
      await look('7-merge')
      await page.keyboard.press('Escape')

      await page.getByRole('searchbox').fill('lumen')
      await page.keyboard.press('Enter')
      await expect(person).toBeHidden()
      await expect(cards.first()).toBeVisible()
      await look('8-search')
    })

    test('activity', async ({ open }, info) => {
      const page = await open('index.html', parameters)
      const look = looker(page, info)
      await page.getByRole('radiogroup').first().getByRole('radio').first().click()
      const rows = page.locator('[data-item]')
      await expect(rows.last()).toBeVisible()
      await look('1-today')

      // 同时进行的两件事里的一件：详情里每一块都有内容。
      const inspector = page.getByRole('complementary')
      await rows.nth(3).click()
      await expect(inspector.getByRole('listitem').first()).toBeVisible()
      await look('2-details')
      await inspector.locator('.overflow-y-auto').evaluate((element) => element.scrollTo(0, element.scrollHeight))
      await look('3-facts')
      await page.keyboard.press('Escape')

      await page.keyboard.press(`${parameters.platform === 'windows' ? 'Control' : 'Meta'}+ArrowLeft`)
      await expect(rows).toHaveCount(12)
      await look('4-yesterday')
      await page.getByRole('heading', { level: 1 }).getByRole('button').click()
      await expect(page.getByRole('dialog')).toBeVisible()
      await look('5-calendar')
      await page.keyboard.press('Escape')

      // 标题最长的一条。
      await rows.nth(6).click()
      await look('6-long-title')
      await inspector.locator('header + div').getByRole('button').first().click()
      await expect(page.getByRole('dialog').getByRole('textbox').first()).toBeFocused()
      await look('7-editor')
      await page.keyboard.press('Escape')

      await page.getByRole('searchbox').fill('lumen')
      await page.keyboard.press('Enter')
      await expect(rows.first()).toBeHidden()
      await expect(page.getByRole('main').getByRole('listitem').first()).toBeVisible()
      await look('8-search')
    })

    test('memories', async ({ open }, info) => {
      const page = await open('index.html', parameters)
      const look = looker(page, info)
      const rows = page.getByRole('main').locator('[data-memory-id]')
      const inspector = page.getByRole('complementary')
      // 分类放不下时收成一个菜单，这时先关掉详情。
      const showCategory = async (index: number) => {
        await page.getByRole('radiogroup').nth(1).getByRole('radio').nth(index).click()
        await expect(rows.first()).toBeVisible()
      }
      await page.getByRole('radiogroup').first().getByRole('radio').nth(1).click()
      await expect(rows.first()).toBeVisible()
      await look('1-general')
      await showCategory(3)
      await look('2-goals')
      await showCategory(4)
      await look('3-health')

      await showCategory(1)
      await look('4-work')
      await rows.nth(4).click()
      await expect(inspector.getByRole('listitem').first()).toBeVisible()
      await look('5-details')
      await inspector.locator('.overflow-y-auto').evaluate((element) => element.scrollTo(0, element.scrollHeight))
      await look('6-facts')
      await inspector.locator('.overflow-y-auto').evaluate((element) => element.scrollTo(0, 0))
      await inspector.locator('header + div').getByRole('button').first().click()
      await expect(page.getByRole('dialog').locator('textarea')).toBeFocused()
      await page.getByRole('dialog').locator('textarea').fill('')
      await page.getByRole('dialog').locator('button[type="submit"]').click()
      await expect(page.getByRole('dialog').getByRole('alert')).toBeVisible()
      await look('7-editor')
      await page.keyboard.press('Escape')
      await page.keyboard.press('Escape')
      await expect(inspector).toBeHidden()

      await showCategory(5)
      await look('8-finance')
      await page.getByRole('searchbox').fill('lumen')
      await page.keyboard.press('Enter')
      // 几个分类各一张卡片。
      await expect(page.locator('section', { has: page.locator('[data-memory-id]') }).nth(3)).toBeVisible()
      await look('9-search')

      await page.getByRole('banner').getByRole('button', { expanded: false }).last().click()
      await page.getByRole('menuitem').first().click()
      await expect(page.getByRole('dialog').locator('footer button')).toBeEnabled()
      await look('10-exported')
    })
  })
}
