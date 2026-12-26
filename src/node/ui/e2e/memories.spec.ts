/** 记忆页里要有真的排版、滚动与键盘才看得出来的部分；其余在 src/windows/main/memories/ 的组件测试里。人物见 people.spec.ts。 */
import type { Locator, Page } from '@playwright/test'
import { expect, expectNoHorizontalOverflow, test } from './app'

const list = (page: Page) => page.getByRole('main', { name: '记忆' })
const rows = (page: Page) => list(page).locator('[data-memory-id]')
const memory = (page: Page, text: string) => rows(page).filter({ hasText: text })
const selected = (page: Page) => list(page).locator('[data-memory-id][aria-pressed="true"]')
const inspector = (page: Page) => page.getByRole('complementary', { name: '详情' })
/** 左边滚动的那一块；详情有自己的。 */
const board = (page: Page) => page.locator('main .overflow-y-auto', { has: page.locator('[data-memory-id]') })
const scrollTop = (page: Page) => board(page).evaluate((element) => element.scrollTop)
const y = async (target: Locator) => (await target.boundingBox())!.y
/** 卡片排成了几栏。 */
const columns = (page: Page) => rows(page).evaluateAll((elements) => new Set(elements.map((element) => element.getBoundingClientRect().x)).size)
/** 打开、关上详情之后，下一帧才按新的宽度排好。 */
const settled = (page: Page) => page.evaluate(() => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))))

async function showCategory(page: Page, name: string) {
  await page.getByRole('radio', { name: '记忆', exact: true }).click()
  await page.getByRole('radio', { name, exact: true }).click()
  await expect(rows(page).first()).toBeVisible()
}

async function expectInView(page: Page, target: Locator) {
  const viewport = (await board(page).boundingBox())!
  const { y, height } = (await target.boundingBox())!
  expect(y).toBeGreaterThanOrEqual(viewport.y)
  expect(y + height).toBeLessThanOrEqual(viewport.y + viewport.height)
}

test('opening the details keeps the memory where it was, though two columns become one', async ({ open }) => {
  const page = await open('index.html', { scale: 'large' })
  await page.setViewportSize({ width: 1000, height: 780 })
  await showCategory(page, '综合')
  const target = memory(page, '周末常去神保町逛旧书店')
  await target.scrollIntoViewIfNeeded()
  await board(page).evaluate((element) => element.scrollBy(0, 40))
  expect(await columns(page)).toBeGreaterThan(1)
  const before = await y(target)
  await target.click()
  await expect(inspector(page)).toBeVisible()
  await expect.poll(() => columns(page)).toBe(1)
  expect(Math.abs((await y(target)) - before)).toBeLessThanOrEqual(1)
  // 卡片重新分栏时那一行是新建的，焦点还在它上面。
  await expect(target).toBeFocused()
  await page.keyboard.press('Escape')
  await expect.poll(() => columns(page)).toBeGreaterThan(1)
  expect(Math.abs((await y(target)) - before)).toBeLessThanOrEqual(1)
  await expect(target).toBeFocused()
})

test('the arrow keys walk over all the cards, with the selection and the focus in view', async ({ open }) => {
  const page = await open('index.html')
  await showCategory(page, '综合')
  const count = await rows(page).count()
  expect(count).toBeGreaterThan(9)
  for (let index = 0; index < count; index += 1) {
    await page.keyboard.press('ArrowDown')
    await expect(rows(page).nth(index)).toHaveAttribute('aria-pressed', 'true')
    await expect(rows(page).nth(index)).toBeFocused()
    await settled(page)
    await expectInView(page, selected(page))
  }
  await page.keyboard.press('ArrowUp')
  await expect(rows(page).nth(count - 2)).toBeFocused()
  // 空格针对的是选中的这一条：再按一次就收起详情，焦点留在它上面。
  await page.keyboard.press('Space')
  await expect(inspector(page)).toBeHidden()
  await expect(rows(page).nth(count - 2)).toBeFocused()
})

test('another page and back finds the memories as they were; another category starts at its top', async ({ open }) => {
  const page = await open('index.html', { scale: 'large' })
  await showCategory(page, '工作')
  const more = list(page).getByRole('button', { name: /^显示全部/ }).first()
  await more.click()
  await board(page).evaluate((element) => element.scrollTo(0, 700))
  await rows(page).nth(20).click()
  await expect(inspector(page)).toBeVisible()
  await settled(page)
  // 选中之后又往下看了一段。
  await board(page).evaluate((element) => element.scrollBy(0, 300))
  const before = await scrollTop(page)
  await page.getByRole('radio', { name: '活动' }).click()
  await expect(selected(page)).toBeHidden()
  await page.getByRole('radio', { name: '记忆', exact: true }).click()
  await expect(inspector(page)).toBeVisible()
  expect(await scrollTop(page)).toBe(before)

  await page.getByRole('radio', { name: '健康' }).click()
  await expect(list(page).getByRole('heading', { name: '医学诊断' })).toBeVisible()
  expect(await scrollTop(page)).toBe(0)
  await board(page).evaluate((element) => element.scrollTo(0, 200))
  await page.getByRole('searchbox').fill('lumen')
  await page.keyboard.press('Enter')
  await expect(list(page).getByRole('heading', { name: /^找到 \d+ 条记忆$/ })).toBeVisible()
  expect(await scrollTop(page)).toBe(0)
})

test('two thousand memories are read, unfolded and scrolled without a hitch', async ({ open }) => {
  const page = await open('index.html')
  await page.waitForFunction(() => 'amaiMock' in window)
  await page.evaluate(() => {
    interface Row {
      category: string
    }
    const { memories } = (window as unknown as { amaiMock: { store: { memories: Map<string, Row> } } }).amaiMock.store
    const template = [...memories.values()].find(({ category }) => category === 'social')!
    for (let index = 0; index < 2000; index += 1) {
      const text = `占位的第 ${index} 条记忆${index % 5 === 0 ? '，这一条长一些，各行的高度才不一样：内容与平常的记忆差不多，会在卡片里折成两行甚至三行' : ''}`
      memories.set(`bulk-${index}`, Object.assign({}, template, { id: `bulk-${index}`, serial: 1e6 + index, position: 1e6 + index, text }))
    }
  })
  await showCategory(page, '社交')
  await list(page).getByRole('button', { name: /^显示全部 \d,\d{3} 条$/ }).click()
  await expect.poll(() => rows(page).count()).toBeGreaterThan(1900)
  const frames = 120
  const started = Date.now()
  await board(page).evaluate(async (element, count) => {
    const step = element.scrollHeight / count
    for (let frame = 0; frame < count; frame += 1) {
      element.scrollBy(0, step)
      await new Promise((resolve) => requestAnimationFrame(resolve))
    }
  }, frames)
  // 平时每一帧十几毫秒；机器忙的时候会慢一些，这里只拦下看得出来的卡顿。
  expect((Date.now() - started) / frames).toBeLessThan(50)
  await rows(page).nth(1900).click()
  await expect(inspector(page)).toBeVisible()
})

test('a memory is written, changed and deleted with the keyboard alone', async ({ open }) => {
  const page = await open('index.html')
  await showCategory(page, '目标')
  const command = (await page.locator('html').getAttribute('data-platform')) === 'windows' ? 'Control' : 'Meta'
  const dialog = page.getByRole('dialog')
  await page.getByRole('button', { name: '新建记忆' }).focus()
  await page.keyboard.press('Enter')
  await expect(dialog.getByRole('textbox', { name: '文字' })).toBeFocused()
  await page.keyboard.type('春天去九州徒步')
  await page.keyboard.press(`${command}+Enter`)
  await expect(dialog).toBeHidden()
  await expect(memory(page, '春天去九州徒步')).toHaveAttribute('aria-pressed', 'true')
  await expectInView(page, memory(page, '春天去九州徒步'))

  const edit = inspector(page).getByRole('button', { name: '编辑' })
  await edit.focus()
  await page.keyboard.press('Enter')
  // 光标在末尾，接着写。
  await expect(dialog.getByRole('textbox', { name: '文字' })).toBeFocused()
  await page.keyboard.type('一周')
  await page.keyboard.press(`${command}+Enter`)
  await expect(dialog).toBeHidden()
  await expect(memory(page, '春天去九州徒步一周')).toBeVisible()
  await expect(edit).toBeFocused()

  const more = inspector(page).getByRole('button', { name: '更多' })
  const prompt = page.getByRole('alertdialog')
  const askToDelete = async () => {
    await page.keyboard.press('Enter')
    await page.keyboard.press('End')
    await expect(page.getByRole('menuitem', { name: '删除…' })).toBeFocused()
    await page.keyboard.press('Enter')
    await expect(prompt.getByRole('button', { name: '取消' })).toBeFocused()
    await settled(page)
  }
  await more.focus()
  await askToDelete()
  await page.keyboard.press('Escape')
  await expect(more).toBeFocused()
  await askToDelete()
  // WebKit 里 Tab 停不停在按钮上由系统设置决定，Option+Tab 总是停。
  await page.keyboard.press(command === 'Meta' ? 'Alt+Tab' : 'Tab')
  await page.keyboard.press('Enter')
  await expect(inspector(page)).toBeHidden()
  await expect(memory(page, '春天去九州徒步一周')).toBeHidden()
  // 键盘仍然归这一页。
  await page.keyboard.press('ArrowDown')
  await expect(rows(page).first()).toBeFocused()
})

test('an export starts from the menu, says where the files are, and gives the focus back', async ({ open }) => {
  const page = await open('index.html')
  await showCategory(page, '综合')
  const more = page.getByRole('button', { name: '更多', exact: true })
  await more.focus()
  await page.keyboard.press('Enter')
  await page.keyboard.press('Enter')
  await expect(page.getByRole('dialog', { name: '正在导出…' })).toBeVisible()
  const done = page.getByRole('dialog', { name: '已导出为 Markdown' })
  await expect(done.getByRole('button', { name: '完成' })).toBeFocused()
  await page.keyboard.press('Enter')
  await expect(done).toBeHidden()
  await expect(more).toBeFocused()
})

test('the window can be taken elsewhere while something is being written', async ({ open }) => {
  const page = await open('index.html')
  await showCategory(page, '目标')
  await page.getByRole('button', { name: '新建记忆' }).click()
  const text = page.getByRole('dialog').getByRole('textbox', { name: '文字' })
  await text.fill('写了一半')
  // 助手的来源、菜单栏随时可以把主窗口带到别的页面。
  await page.evaluate(() => (window as unknown as Mocked).amaiMock.navigate(1, { case: 'activityDay', value: { day: '2026-12-03' } }))
  await expect(page.getByRole('main', { name: '活动' })).toBeVisible()
  await expect(text).toBeHidden()
  await page.getByRole('radio', { name: '屏幕记录' }).click()
  await page.getByRole('radio', { name: '记忆', exact: true }).click()
  await expect(text).toHaveValue('写了一半')
  await page.keyboard.press('Escape')
  await expect(text).toBeHidden()
  await rows(page).first().click()
  await expect(inspector(page)).toBeVisible()
})

/** 模拟的 Hub 与 Node（src/mock/world.ts）里这几个测试用到的部分。 */
interface Mocked {
  amaiMock: { navigate: (window: number, destination: object) => void; store: { memories: Map<string, { category: string; section?: string; text: string }> } }
}

for (const lang of ['zh-Hans', 'en', 'ja']) {
  test(`very long texts, sections and fields stay inside the smallest window (${lang})`, async ({ open }) => {
    const page = await open('index.html', { lang })
    await page.setViewportSize({ width: 760, height: 520 })
    await page.waitForFunction(() => 'amaiMock' in window)
    // 还没有读取工作分类，直接改数据就行。
    await page.evaluate(() => {
      const work = [...(window as unknown as Mocked).amaiMock.store.memories.values()].filter(({ category }) => category === 'work')
      Object.assign(work[0]!, { section: 'Projekt-ohne-ein-einziges-Leerzeichen'.repeat(6), text: `https://example.com/${'path'.repeat(120)}`, attributes: { ['field'.repeat(30)]: 'value'.repeat(60) } })
    })
    await page.getByRole('radiogroup').first().getByRole('radio').nth(1).click()
    await page.getByRole('radiogroup').nth(1).getByRole('radio').nth(1).click()
    const long = page.locator('[data-memory-id]').filter({ hasText: 'pathpath' })
    await expect(long).toBeVisible()
    await expectNoHorizontalOverflow(page)
    await long.click()
    await expect(page.getByRole('complementary').getByText(/^fieldfield/)).toBeVisible()
    await expectNoHorizontalOverflow(page)
    await page.getByRole('complementary').locator('header + div').getByRole('button').first().click()
    await expect(page.getByRole('dialog').locator('textarea')).toBeFocused()
    await expectNoHorizontalOverflow(page)
  })
}
