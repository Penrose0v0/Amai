/** 屏幕记录页里要有真的排版与滚动才看得出来的部分；其余在 src/windows/main/screen/screen-page.test.tsx。 */
import type { Page } from '@playwright/test'
import { expect, tabTo, test } from './app'

const records = (page: Page) => page.locator('[data-record]')
const inspector = (page: Page) => page.getByRole('complementary', { name: '详情' })
const list = (page: Page) => page.locator('.overflow-y-auto', { has: records(page) })
const record = (page: Page, id: string) => page.locator(`[data-record="${id}"]`)
const scrollTop = (page: Page) => list(page).evaluate((element) => element.scrollTop)
const y = async (page: Page, id: string) => (await record(page, id).boundingBox())!.y
/** 打开检查器之后，下一帧才按新的宽度排好。 */
const settled = (page: Page) => page.evaluate(() => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))))

async function showScreenHistory(page: Page) {
  await page.getByRole('radio', { name: '屏幕记录' }).click()
  await expect(records(page).first()).toBeVisible()
}

/** 往下滚到这一条在中间为止。看不见的记录不在页面里，不能直接找到它。 */
async function scrollToRecord(page: Page, id: string) {
  const viewport = (await list(page).boundingBox())!
  await list(page).hover()
  await expect(async () => {
    const found = (await record(page, id).count()) > 0 ? await record(page, id).boundingBox() : null
    const centred = found !== null && found.y + found.height / 2 < viewport.y + viewport.height / 2
    if (!centred) await page.mouse.wheel(0, 120)
    expect(centred).toBe(true)
  }).toPass({ intervals: [50] })
}

test('scrolling through a thousand records keeps the page small', async ({ open }) => {
  const page = await open('index.html', { scale: 'large' })
  await showScreenHistory(page)
  await page.getByRole('radio', { name: '最近 7 天' }).click()
  await expect(page.getByRole('heading', { name: /^今天/ })).toBeVisible()
  await list(page).hover()
  const counts: number[] = []
  const end = page.getByText(/^已显示全部/)
  while (!(await end.isVisible())) {
    await page.mouse.wheel(0, 4000)
    counts.push(await records(page).count())
  }
  await expect(end).toHaveText(/^已显示全部 1,\d{3} 条结果$/)
  expect(Math.max(...counts)).toBeLessThanOrEqual(60)
  // 停下来之后，看得见的位置上都有内容，画面也取到了。
  const viewport = (await list(page).boundingBox())!
  const last = (await records(page).last().boundingBox())!
  expect(last.y + last.height).toBeGreaterThan(viewport.y + viewport.height - 120)
  const pictures = list(page).locator('img[decoding]')
  await expect.poll(() => pictures.evaluateAll((images) => images.every((image) => (image as HTMLImageElement).naturalWidth > 0))).toBe(true)
})

test('opening a record keeps it where it was, though the columns change', async ({ open }) => {
  const page = await open('index.html')
  await showScreenHistory(page)
  await scrollToRecord(page, 'preview-repeat-4')
  const before = await y(page, 'preview-repeat-4')
  const columns = () => records(page).evaluateAll((elements) => new Set(elements.map((element) => element.getBoundingClientRect().x)).size)
  expect(await columns()).toBe(4)
  await record(page, 'preview-repeat-4').click()
  await expect.poll(columns).toBe(3)
  expect(Math.abs((await y(page, 'preview-repeat-4')) - before)).toBeLessThanOrEqual(1)
})

test('the arrow keys move by row and by record, and keep the selection in view', async ({ open }) => {
  const page = await open('index.html')
  await showScreenHistory(page)
  await page.keyboard.press('ArrowDown')
  const viewport = (await list(page).boundingBox())!
  for (const key of ['ArrowDown', 'ArrowDown', 'ArrowRight', 'ArrowDown', 'ArrowDown', 'ArrowDown', 'ArrowUp', 'ArrowLeft']) {
    await page.keyboard.press(key)
    const selected = page.locator('[data-record][aria-pressed="true"]')
    await expect(selected).toBeFocused()
    const { y, height } = (await selected.boundingBox())!
    expect(y).toBeGreaterThanOrEqual(viewport.y)
    expect(y + height).toBeLessThanOrEqual(viewport.y + viewport.height)
  }
})

test('leaving the page and coming back finds it as it was', async ({ open }) => {
  const page = await open('index.html')
  await showScreenHistory(page)
  await scrollToRecord(page, 'preview-repeat-4')
  await record(page, 'preview-repeat-4').click()
  await expect(inspector(page)).toBeVisible()
  await settled(page)
  const before = await scrollTop(page)
  expect(before).toBeGreaterThan(0)
  await page.getByRole('radio', { name: '活动' }).click()
  await expect(records(page).first()).toBeHidden()
  await page.getByRole('radio', { name: '屏幕记录' }).click()
  await expect(inspector(page)).toBeVisible()
  expect(await scrollTop(page)).toBe(before)
})

test('the picture opens large and closes again', async ({ open }) => {
  const page = await open('index.html')
  await showScreenHistory(page)
  await scrollToRecord(page, 'preview-repeat-4')
  await record(page, 'preview-repeat-4').click()
  await inspector(page).getByRole('button', { name: '点击放大' }).click()
  const picture = page.getByRole('dialog').getByRole('img')
  await expect(picture).toBeVisible()
  const { width } = (await picture.boundingBox())!
  expect(width).toBeGreaterThan(900)
  await page.keyboard.press('Escape')
  await expect(page.getByRole('dialog')).toBeHidden()
  await expect(inspector(page)).toBeVisible()
})

/** 没有画面的原因、列表里的几个字、详情里的说明。认不出的原因只说显示不出来。 */
const MISSING = [
  ['none', '未保存截图', '这一条没有保存截图。'],
  ['withheld', '截图未保存', '这张截图没能完成脱敏，所以没有保存。'],
  ['expired', '截图已过期', '截图已超过保留期限，已删除。'],
  ['unreadable', '截图已损坏', '截图文件损坏，无法显示。'],
  ['something new', '无法显示截图', '无法显示截图。'],
] as const

test('every reason why there is no picture is told apart, in the list and in the details', async ({ open }) => {
  let page = await open('index.html')
  await showScreenHistory(page)
  const ids = await records(page).evaluateAll((elements) => elements.map((element) => (element as HTMLElement).dataset.record!))
  const missing = MISSING.map(([reason, short, full], index) => ({ id: ids[index]!, reason, short, full }))
  // 问过的原因会记住：重新打开，在显示这一页之前改好。
  page = await open('index.html')
  await expect(page.getByRole('radio', { name: '屏幕记录' })).toBeVisible()
  await page.evaluate((changes) => {
    const { observations } = (window as unknown as { amaiMock: { store: { observations: Map<string, { image: string }> } } }).amaiMock.store
    for (const { id, reason } of changes) observations.get(id)!.image = reason
  }, missing)
  await showScreenHistory(page)
  for (const { id, short, full } of missing) {
    await expect(record(page, id)).toContainText(short)
    await record(page, id).click()
    await expect(inspector(page)).toContainText(full)
  }
})

test('the inspector is resized by dragging, within its limits, and remembers its width', async ({ open }) => {
  const page = await open('index.html')
  await showScreenHistory(page)
  await records(page).first().click()
  const width = async () => (await inspector(page).boundingBox())!.width
  expect(await width()).toBe(400)
  const handle = (await page.getByRole('separator', { name: '调整详情的宽度' }).boundingBox())!
  await page.mouse.move(handle.x + handle.width / 2, 400)
  await page.mouse.down()
  await page.mouse.move(handle.x - 100, 400, { steps: 5 })
  expect(await width()).toBeGreaterThan(480)
  await page.mouse.move(10, 400, { steps: 5 })
  await page.mouse.up()
  expect(await width()).toBe(560)
  await page.reload()
  await showScreenHistory(page)
  await records(page).first().click()
  expect(await width()).toBe(560)
  // 拖到最右边就是收起，与点关闭按钮一样。
  const right = page.viewportSize()!.width
  await page.mouse.move(right - 560, 400)
  await page.mouse.down()
  await page.mouse.move(right - 20, 400, { steps: 5 })
  await page.mouse.up()
  await expect(inspector(page)).toBeHidden()
  await expect(page.locator('[data-record][aria-pressed="true"]')).toHaveCount(0)
})

test('erasing the last hour takes its records off the page', async ({ open }) => {
  const page = await open('index.html')
  await showScreenHistory(page)
  const before = await records(page).evaluateAll((elements) => elements.map((element) => (element as HTMLElement).dataset.record))
  expect(before).toContain('preview-no-image-3')
  await page.getByRole('button', { name: '更多' }).click()
  await page.getByRole('menuitem', { name: '删除时间段…' }).click()
  await page.getByRole('dialog').getByRole('button', { name: '删除…' }).click()
  await page.getByRole('alertdialog').getByRole('button', { name: '永久删除' }).click()
  await expect(page.getByRole('dialog').getByRole('status')).toHaveText(/^已删除 \d+ 条屏幕记录/)
  await page.getByRole('dialog').getByRole('button', { name: '完成' }).click()
  await expect(record(page, 'preview-no-image-3')).toBeHidden()
  await expect(records(page).first()).toBeVisible()
})

test('a period is erased with the keyboard alone, and never by Return on its own', async ({ open }) => {
  const page = await open('index.html')
  await expect(page.getByRole('radio', { name: '屏幕记录' })).toBeVisible()
  const isWindows = (await page.locator('html').getAttribute('data-platform')) === 'windows'
  await page.keyboard.press(`${isWindows ? 'Control' : 'Meta'}+3`)
  await expect(record(page, 'preview-no-image-3')).toBeVisible()
  const more = page.getByRole('button', { name: '更多' })
  await tabTo(page, more)
  await page.keyboard.press('Enter')
  const item = page.getByRole('menuitem', { name: '删除时间段…' })
  await expect(async () => {
    await page.keyboard.press('ArrowDown')
    await expect(item).toBeFocused({ timeout: 100 })
  }).toPass()
  await page.keyboard.press('Enter')

  // 刚打开、按钮已经能按时回车什么也不做。
  const dialog = page.getByRole('dialog')
  const proceed = dialog.getByRole('button', { name: '删除…' })
  await expect(proceed).toBeEnabled()
  await page.keyboard.press('Enter')
  const confirmation = page.getByRole('alertdialog')
  await expect(confirmation).toHaveCount(0)
  await tabTo(page, proceed)
  await page.keyboard.press('Enter')

  // 最后问的那一次，焦点先在「取消」上。
  await expect(confirmation.getByRole('button', { name: '取消' })).toBeFocused()
  await page.keyboard.press('Enter')
  await expect(confirmation).toHaveCount(0)
  await expect(proceed).toBeFocused()
  await page.keyboard.press('Enter')
  await tabTo(page, confirmation.getByRole('button', { name: '永久删除' }))
  await page.keyboard.press('Enter')
  await expect(dialog.getByRole('status')).toHaveText(/^已删除 \d+ 条屏幕记录/)
  await expect(dialog.getByRole('button', { name: '完成' })).toBeFocused()
  await page.keyboard.press('Enter')
  await expect(dialog).toHaveCount(0)
  await expect(more).toBeFocused()
  await expect(record(page, 'preview-no-image-3')).toBeHidden()
})
