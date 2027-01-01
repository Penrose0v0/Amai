/** 从第一次打开，到找回、删除屏幕上出现过的内容。合成的桌面见 src/node/probe/src/desktop.rs。 */
import type { Page } from '@playwright/test'
import { button, expect, inspector, showPage, test } from './node'

const step = (page: Page, name: string) => page.getByRole('heading', { level: 1, name })
const records = (page: Page) => page.locator('[data-record]')
const pictures = (page: Page) => records(page).locator('img[decoding]')

async function search(page: Page, text: string) {
  await page.getByRole('searchbox').fill(text)
  await page.getByRole('searchbox').press('Enter')
}

test('a new user records, finds, and erases what was on the screen', async ({ node }) => {
  let page = await node.open('onboarding.html')
  await expect(step(page, '欢迎使用 Amai')).toBeVisible()
  await button(page, '下一步').click()
  await expect(step(page, 'Amai 会记录什么')).toBeVisible()
  await button(page, '下一步').click()
  await expect(step(page, '权限')).toBeVisible()
  await expect(page.getByRole('region', { name: '必需' })).toContainText('已授权')
  await button(page, '下一步').click()
  await expect(step(page, '选择记忆模型')).toBeVisible()
  await button(page, '稍后设置').click()
  await expect(step(page, 'Amai Agent（可选）')).toBeVisible()
  await button(page, '下一步').click()
  await expect(step(page, '准备好了')).toBeVisible()
  // 在应用里由外壳等到完成再关掉窗口；这里自己等。
  await Promise.all([page.waitForResponse(/FinishOnboarding/), button(page, '开始记录').click()])

  // 一直开着这一页：第一条记录到了会自己显示出来。第一次识别文字之前系统要加载模型。
  page = await node.open('index.html')
  await showPage(page, '屏幕记录')
  await expect(records(page).first()).toBeVisible({ timeout: 90_000 })
  await expect
    .poll(() => pictures(page).evaluateAll((images) => images.some((image) => (image as HTMLImageElement).naturalWidth > 0)), { timeout: 30_000 })
    .toBe(true)

  // 屏幕上出现过的文字找得到，打开之后有逐行的文字。这一行在开头几秒之后才出现。
  await expect(async () => {
    await search(page, '网站的首页')
    await expect(records(page).first()).toContainText('网站的首页', { timeout: 1000 })
  }).toPass({ timeout: 60_000 })
  await records(page).first().click()
  const line = inspector(page).getByRole('listitem').filter({ hasText: '网站的首页下周三之前改完' }).first()
  await expect(line).toBeVisible()
  // 等级写进 Hub 之后重新读出来才显示：先改这一行，再改整条。
  await line.getByRole('button').click()
  await page.getByRole('menuitemradio', { name: 'L4 受保护' }).click()
  await expect(line).toContainText('L4 受保护')
  await expect(line).toContainText('用户设定')
  await button(inspector(page), '整条设为').click()
  await page.getByRole('menuitemradio', { name: 'L3 极高' }).click()
  await expect(line).toContainText('L3 极高')
  await expect(button(inspector(page), '窗口标题: L3 极高')).toBeVisible()
  // 被排除的应用一直露着一角，它的内容哪里都没有。
  await search(page, 'NEVER-CAPTURED')
  await expect(page.getByText('没有找到符合条件的屏幕记录')).toBeVisible()

  // 暂停之后删掉这一小时：不留下任何内容，重新启动之后也不会回来。
  page = await node.open('settings.html')
  await button(page, '暂停').click()
  await expect(page.getByRole('status').filter({ hasText: '已暂停' })).toBeVisible()
  page = await node.open('index.html')
  await showPage(page, '屏幕记录')
  await expect(records(page).first()).toBeVisible()
  await button(page, '更多').click()
  await page.getByRole('menuitem', { name: '删除时间段…' }).click()
  await page.getByRole('dialog').getByRole('button', { name: '删除…' }).click()
  await page.getByRole('alertdialog').getByRole('button', { name: '永久删除' }).click()
  await expect(page.getByRole('dialog').getByRole('status')).toHaveText(/^已删除 \d+ 条屏幕记录/)
  await page.getByRole('dialog').getByRole('button', { name: '完成' }).click()
  await expect(page.getByText('这段时间没有屏幕记录')).toBeVisible()

  await node.quit()
  await node.start()
  page = await node.open('index.html')
  await showPage(page, '屏幕记录')
  await expect(page.getByText('这段时间没有屏幕记录')).toBeVisible()
  page = await node.open('settings.html')
  await expect(page.getByRole('status').filter({ hasText: '已暂停' })).toBeVisible()
})
