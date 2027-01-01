/** Hub 的进程突然没了：记录不中断，界面自己恢复。 */
import { expect, showPage, test } from './node'

test.use({ nodeOptions: { record: true } })

test('the hub crashes: it is started again, and nothing recorded is lost', async ({ node }) => {
  const page = await node.open('index.html')
  await showPage(page, '屏幕记录')
  const records = page.locator('[data-record]')
  await expect(records.first()).toBeVisible({ timeout: 90_000 })

  node.killHub()
  await showPage(page, '记忆')
  await page.getByRole('radio', { name: '工作', exact: true }).click()
  // 恢复之前说明原因，恢复之后不用点什么。
  await expect(page.getByRole('main', { name: '记忆' }).getByText(/还没有/).first()).toBeVisible({ timeout: 30_000 })

  await showPage(page, '屏幕记录')
  const before = await records.count()
  await expect(async () => {
    await page.getByRole('button', { name: '刷新' }).click()
    await expect.poll(() => records.count(), { timeout: 2000 }).toBeGreaterThan(before)
  }).toPass({ timeout: 60_000 })
})
