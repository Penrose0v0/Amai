/**
 * 三种语言、深浅色、两个平台、平常与最小的窗口：没有内容被挤出去，页面没有报错。每一项的取值都覆盖到，不逐一组合。
 *
 * 每一步留一张截图（test-results/），改了界面之后自己看一遍：排版合不合适、对比度够不够，只有眼睛看得出来。
 */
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

for (const { name, viewport, parameters } of LOOKS) {
  test.describe(name, () => {
    test.use({ viewport })

    test('screen history', async ({ open }, info) => {
      const page = await open('index.html', parameters)
      const look = async (step: string) => {
        await expectNoHorizontalOverflow(page)
        await page.screenshot({ path: info.outputPath(`${step}.png`) })
      }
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
  })
}
