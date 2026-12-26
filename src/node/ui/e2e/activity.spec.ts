/** 活动页里要有真的排版、滚动与键盘才看得出来的部分；其余在 src/windows/main/activity/activity-page.test.tsx。 */
import type { Locator, Page } from '@playwright/test'
import { expect, test } from './app'

const rows = (page: Page) => page.locator('[data-item]')
const activities = (page: Page) => page.getByRole('list', { name: '活动' }).getByRole('button')
const row = (page: Page, title: string) => page.getByRole('button', { name: new RegExp(`^${title}, `) })
const selected = (page: Page) => page.locator('[data-item][aria-pressed="true"]')
const details = (page: Page) => page.getByRole('complementary', { name: '详情' })
const dialog = (page: Page) => page.getByRole('dialog')
const day = (page: Page) => page.locator('.overflow-y-auto', { has: page.getByRole('list', { name: '活动' }) })
/** 行右侧的缩略图；应用图标也是 `<img>`。 */
const thumbnail = (target: Locator) => target.locator('img.object-cover')
const scrollTop = (page: Page) => day(page).evaluate((element) => element.scrollTop)

/** 主修饰键加一个键。平台由浏览器的标识决定：Chromium 这一组是 Windows，WebKit 是 macOS。 */
async function command(page: Page, key: string) {
  const isWindows = (await page.locator('html').getAttribute('data-platform')) === 'windows'
  await page.keyboard.press(`${isWindows ? 'Control' : 'Meta'}+${key}`)
}

async function showToday(page: Page) {
  await page.getByRole('radio', { name: '活动' }).click()
  await expect(row(page, '回复导师邮件并更新周计划')).toBeVisible()
}

/** 今天的时间线随"现在"压缩，昨天的时刻才是整的。 */
async function showYesterday(page: Page) {
  await showToday(page)
  await command(page, 'ArrowLeft')
  await expect(row(page, '实现 Lumen 的离线同步队列')).toBeVisible()
}

/** 整行都在滚动区域里。 */
async function expectInView(page: Page, target: Locator) {
  const viewport = (await day(page).boundingBox())!
  const { y, height } = (await target.boundingBox())!
  expect(y).toBeGreaterThanOrEqual(viewport.y - 1)
  expect(y + height).toBeLessThanOrEqual(viewport.y + viewport.height + 1)
}

test('today opens at its latest activity, another day at its top', async ({ open }) => {
  const page = await open('index.html')
  await showToday(page)
  await expectInView(page, activities(page).last())
  const latest = await scrollTop(page)
  expect(latest).toBeGreaterThan(0)
  await command(page, 'ArrowLeft')
  await expect(row(page, '实现 Lumen 的离线同步队列')).toBeVisible()
  expect(await scrollTop(page)).toBe(0)
  await command(page, 't')
  await expect(row(page, '回复导师邮件并更新周计划')).toBeVisible()
  expect(await scrollTop(page)).toBe(latest)
})

test('the arrow keys walk through the day with the selection and the focus in view', async ({ open }) => {
  const page = await open('index.html')
  await showYesterday(page)
  const count = await rows(page).count()
  for (let index = 0; index < count; index += 1) {
    await page.keyboard.press('ArrowDown')
    await expect(rows(page).nth(index)).toHaveAttribute('aria-pressed', 'true')
    await expect(selected(page)).toBeFocused()
    await expectInView(page, selected(page))
  }
  // 空格针对的是选中的这一条：再按一次就收起详情，焦点留在它上面。
  await page.keyboard.press('Space')
  await expect(details(page)).toBeHidden()
  await expect(rows(page).last()).toBeFocused()
})

const DETOURS = {
  'a search': {
    leave: async (page: Page) => {
      await page.getByRole('searchbox').fill('orbit')
      await page.keyboard.press('Enter')
      await expect(page.getByText('找到 2 条活动')).toBeVisible()
    },
    back: (page: Page) => page.getByRole('button', { name: '清除关键词' }).click(),
  },
  'another page': {
    leave: (page: Page) => page.getByRole('radio', { name: '屏幕记录' }).click(),
    back: (page: Page) => page.getByRole('radio', { name: '活动' }).click(),
  },
}

for (const [detour, { leave, back }] of Object.entries(DETOURS)) {
  test(`after ${detour} the day is where it was left`, async ({ open }) => {
    const page = await open('index.html')
    await showYesterday(page)
    await row(page, '回复佐藤教授关于论文初稿的意见').click()
    await expect(details(page)).toBeVisible()
    // 选中之后又往下看了一段。
    await day(page).evaluate((element) => element.scrollBy(0, 90))
    const before = await scrollTop(page)
    expect(before).toBeGreaterThan(90)
    await leave(page)
    await expect(details(page)).toBeHidden()
    await back(page)
    await expect(selected(page)).toHaveAccessibleName(/^回复佐藤教授关于论文初稿的意见/)
    await expect(details(page)).toBeVisible()
    expect(await scrollTop(page)).toBe(before)
  })
}

test('an activity is edited from the keyboard, its time included', async ({ open }) => {
  const page = await open('index.html')
  await showYesterday(page)
  await row(page, '阅读 CRDT 资料并比较同步方案').click()
  const edit = details(page).getByRole('button', { name: '编辑', exact: true })
  await edit.focus()
  await page.keyboard.press('Enter')

  const start = dialog(page).getByLabel('开始')
  await expect(start).toHaveValue('2026-12-03T13:15')
  // 从最左边一格（月）按 Tab 走到年份，逐位输入。中间经过公元 2 年、20 年，其他几格不能跟着变。
  await start.click({ position: { x: 14, y: 12 } })
  await page.keyboard.press('Tab')
  await page.keyboard.press('Tab')
  await page.keyboard.type('2025', { delay: 30 })
  await expect(start).toHaveValue('2025-12-03T13:15')
  await start.fill('2026-12-03T13:10')

  const title = dialog(page).getByLabel('标题')
  await title.fill('读 CRDT 的入门资料')
  await title.press('Enter')
  await expect(dialog(page)).toBeHidden()
  await expect(row(page, '读 CRDT 的入门资料')).toHaveAccessibleName(/, 13:10\s?–\s?14:20$/)
  await expect(edit).toBeFocused()
})

test('closing a dialog puts the focus back where it was', async ({ open }) => {
  const page = await open('index.html')
  await showYesterday(page)
  const opened: [Locator, () => Promise<void>][] = [
    [page.getByLabel('新建笔记'), () => expect(dialog(page).getByRole('textbox')).toBeFocused()],
    [page.getByRole('heading', { level: 1 }).getByRole('button'), () => expect(dialog(page).locator('[aria-current="date"], [aria-selected="true"]').first()).toBeVisible()],
    [
      page.getByRole('button', { name: '更多' }),
      async () => {
        await page.getByRole('menuitem', { name: '删除时间段…' }).press('Enter')
        await expect(dialog(page).getByRole('button', { name: '取消' })).toBeVisible()
      },
    ],
  ]
  for (const [opener, use] of opened) {
    await opener.focus()
    await page.keyboard.press('Enter')
    await use()
    await page.keyboard.press('Escape')
    await expect(dialog(page)).toBeHidden()
    await expect(opener).toBeFocused()
  }
})

test('a busy day only fetches the pictures near what is on screen', async ({ open }) => {
  const page = await open('index.html', { scale: 'large' })
  await showToday(page)
  for (let step = 0; step < 5; step += 1) await command(page, 'ArrowLeft')
  await expect(activities(page)).toHaveCount(50)
  const pictures = thumbnail(activities(page))
  await expect(thumbnail(activities(page).first())).toBeVisible()
  expect(await pictures.count()).toBeLessThan(20)
  await day(page).evaluate((element) => element.scrollTo(0, element.scrollHeight))
  await expect(thumbnail(activities(page).last())).toBeVisible()
  expect(await pictures.count()).toBeLessThan(40)
})

test('the thumbnails make room for the text in a narrow window', async ({ open }) => {
  const page = await open('index.html')
  await showYesterday(page)
  const picture = thumbnail(row(page, '实现 Lumen 的离线同步队列'))
  await expect(picture).toBeVisible()
  await row(page, '实现 Lumen 的离线同步队列').click()
  await expect(details(page)).toBeVisible()
  await expect(picture).toBeVisible()
  await page.setViewportSize({ width: 760, height: 520 })
  await expect(picture).toBeHidden()
  await page.keyboard.press('Escape')
  await expect(picture).toBeVisible()
})

test('every search starts at its first result', async ({ open }) => {
  const page = await open('index.html', { scale: 'large' })
  await showToday(page)
  const results = page.locator('.overflow-y-auto', { has: page.getByRole('heading', { name: /^找到/ }) })
  const search = async (keywords: string, count: string) => {
    await page.getByRole('searchbox').fill(keywords)
    await page.keyboard.press('Enter')
    await expect(results.getByRole('heading', { name: `找到 ${count} 条活动` })).toBeVisible()
  }
  await search('占位', '50+')
  await search('占位 2', '33')
  await results.evaluate((element) => element.scrollTo(0, element.scrollHeight))
  expect(await results.evaluate((element) => element.scrollTop)).toBeGreaterThan(0)
  // 搜过的关键词立即有结果，中间没有"正在读取"。
  await search('占位', '50+')
  expect(await results.evaluate((element) => element.scrollTop)).toBe(0)
})

test('evidence leads from a memory to its activity, and on to the screen record, each of them in view', async ({ open }) => {
  const page = await open('index.html')
  await page.locator('[data-memory-id]').filter({ hasText: 'Lumen' }).first().click()
  await details(page).getByRole('button', { name: '查看: 实现 Lumen 的离线同步队列' }).click()
  await expect(selected(page)).toHaveAccessibleName(/^实现 Lumen 的离线同步队列/)
  await expect(page.getByRole('heading', { level: 1 })).toContainText('12月3日')
  await expectInView(page, selected(page))

  await details(page).getByRole('button', { name: /^查看: / }).last().click()
  const record = page.locator('[data-record][aria-pressed="true"]')
  await expect(record).toBeInViewport({ ratio: 1 })
  await expect(details(page).getByRole('heading', { name: '屏幕记录' })).toBeVisible()
  await expect(page.getByRole('radio', { name: '自定义' })).toBeChecked()
  // 回去时还是原来那一条。
  await page.getByRole('radio', { name: '活动' }).click()
  await expect(selected(page)).toHaveAccessibleName(/^实现 Lumen 的离线同步队列/)
})
