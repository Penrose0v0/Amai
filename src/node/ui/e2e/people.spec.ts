/** 人物里要有真的排版、焦点与键盘才看得出来的部分；其余在 src/windows/main/memories/people/ 的组件测试里。 */
import type { Page } from '@playwright/test'
import { expect, expectNoHorizontalOverflow, test } from './app'

const list = (page: Page) => page.getByRole('main', { name: '记忆' })
/** 名片，靠上面的文字认：同名的人有不止一张。 */
const card = (page: Page, text: RegExp) => list(page).getByRole('listitem').filter({ hasText: text }).getByRole('button')
const person = (page: Page, name: string) => page.getByRole('region', { name, exact: true })
const inspector = (page: Page) => page.getByRole('complementary', { name: '详情' })

/** 模拟的 Hub（src/mock/world.ts）里这几个测试用到的部分。 */
interface Mocked {
  amaiMock: { identifyPeople: () => Promise<number>; store: { people: Map<string, object> } }
  finishIdentifying: () => void
}
const mockReady = (page: Page) => page.waitForFunction(() => 'amaiMock' in window)

async function showPeople(page: Page) {
  await page.getByRole('radio', { name: '社交' }).click()
  await expect(list(page).getByRole('heading', { name: '人物', exact: true })).toBeVisible()
}

test('a profile is created with the keyboard alone', async ({ open }) => {
  const page = await open('index.html')
  await showPeople(page)
  await page.getByRole('button', { name: '新建' }).focus()
  await page.keyboard.press('Enter')
  await expect(page.getByRole('menuitem', { name: '新建记忆' })).toBeFocused()
  await page.keyboard.press('ArrowDown')
  await expect(page.getByRole('menuitem', { name: '新建人物' })).toBeFocused()
  await page.keyboard.press('Enter')
  await expect(page.getByRole('textbox', { name: '名称' })).toBeFocused()
  await page.keyboard.type('周 然')
  await page.keyboard.press('Enter')
  await expect(person(page, '周 然')).toBeFocused()
  await expect(page.getByRole('dialog')).toBeHidden()
  await page.keyboard.press('Escape')
  await expect(card(page, /周 然/)).toBeFocused()
})

test('closing a person finds the list where it was, with the focus on the card', async ({ open }) => {
  const page = await open('index.html', { scale: 'large' })
  await showPeople(page)
  await list(page).getByRole('button', { name: '显示全部 47 位' }).click()
  const opener = card(page, /占位人物 25 /)
  await opener.scrollIntoViewIfNeeded()
  const before = (await opener.boundingBox())!.y
  await opener.click()
  await expect(person(page, '占位人物 25')).toBeFocused()
  await expect(opener).toBeHidden()
  await page.keyboard.press('Escape')
  await expect(opener).toBeFocused()
  expect((await opener.boundingBox())!.y).toBe(before)
})

test('the arrow keys walk through the memories of a person, and escape goes back one step at a time', async ({ open }) => {
  const page = await open('index.html')
  await showPeople(page)
  await card(page, /佐藤 诚/).click()
  const profile = person(page, '佐藤 诚')
  const rows = profile.locator('[data-memory-id]')
  await expect(rows).toHaveCount(5)
  const viewport = (await profile.boundingBox())!
  for (let index = 0; index < 5; index += 1) {
    await page.keyboard.press('ArrowDown')
    await expect(rows.nth(index)).toBeFocused()
    await expect(rows.nth(index)).toHaveAttribute('aria-pressed', 'true')
    const { y, height } = (await rows.nth(index).boundingBox())!
    expect(y).toBeGreaterThanOrEqual(viewport.y)
    expect(y + height).toBeLessThanOrEqual(viewport.y + viewport.height)
  }
  await expect(inspector(page).getByRole('button', { name: /^佐藤 诚/ })).toBeVisible()
  await page.keyboard.press('Escape')
  await expect(inspector(page)).toBeHidden()
  await expect(rows.nth(4)).toBeFocused()
  await page.keyboard.press('Escape')
  await expect(profile).toBeHidden()
  await expect(card(page, /佐藤 诚/)).toBeFocused()
})

test('two profiles are merged with the keyboard, and separated again', async ({ open }) => {
  const page = await open('index.html')
  await showPeople(page)
  await card(page, /米娅.*合作者/).click()
  await person(page, '米娅').getByRole('button', { name: '更多操作' }).press('Enter')
  await page.keyboard.press('Enter')
  const picker = page.getByRole('dialog', { name: '合并其他人物' })
  await expect(picker.getByRole('textbox', { name: '筛选' })).toBeFocused()
  await page.keyboard.type('mia chen')
  await page.keyboard.press('ArrowDown')
  await expect(picker.getByRole('button', { name: 'Mia Chen' })).toBeFocused()
  await page.keyboard.press('Enter')
  await expect(picker.getByRole('button', { name: '合并', exact: true })).toBeFocused()
  await page.keyboard.press('Enter')
  await expect(picker).toBeHidden()

  const profile = person(page, '米娅')
  await expect(profile.getByText('又名 Mia Chen')).toBeVisible()
  // 焦点回到打开菜单的按钮，不必从头找起。
  await expect(profile.getByRole('button', { name: '更多操作' })).toBeFocused()
  await profile.getByRole('button', { name: '撤销合并…' }).press('Enter')
  await page.getByRole('alertdialog').getByRole('button', { name: '撤销合并' }).press('Enter')
  await expect(profile.getByText('又名 Mia Chen')).toBeHidden()
})

test('a field grows with its text up to four lines, and return saves', async ({ open }) => {
  const page = await open('index.html')
  await showPeople(page)
  await card(page, /佐藤 诚/).click()
  await person(page, '佐藤 诚').getByRole('button', { name: '编辑' }).click()
  const form = page.getByRole('dialog', { name: '编辑人物' })
  const height = async (name: string) => (await form.getByRole('textbox', { name, exact: true }).boundingBox())!.height
  expect(await height('职务')).toBe(28)
  expect(await height('备注')).toBeGreaterThan(40)
  await form.getByRole('textbox', { name: '职务', exact: true }).fill('教授\n副院长')
  const two = await height('职务')
  await form.getByRole('textbox', { name: '职务', exact: true }).fill('教授\n副院长\n一\n二\n三\n四\n五')
  const most = await height('职务')
  expect(two).toBeGreaterThan(40)
  expect(most).toBeGreaterThan(two)
  expect(most).toBeLessThan(90)

  await form.getByRole('textbox', { name: '职务', exact: true }).fill('副院长')
  await page.keyboard.press('Enter')
  await expect(form).toBeHidden()
  await expect(person(page, '佐藤 诚').getByText('副院长')).toBeVisible()
})

test('identifying people goes on while the user looks at something else', async ({ open }) => {
  const page = await open('index.html')
  await mockReady(page)
  await page.evaluate(() => {
    const { promise, resolve } = Promise.withResolvers<number>()
    const mocked = window as unknown as Mocked
    mocked.amaiMock.identifyPeople = () => promise
    mocked.finishIdentifying = () => resolve(1)
  })
  await showPeople(page)
  await list(page).getByRole('button', { name: '识别人物…' }).click()
  await page.getByRole('alertdialog').getByRole('button', { name: '开始识别' }).click()
  const running = list(page).getByText('正在从已有的记忆里识别人物…')
  await expect(running).toBeVisible()
  await page.getByRole('radio', { name: '活动' }).click()
  await expect(running).toBeHidden()
  await page.getByRole('radio', { name: '记忆', exact: true }).click()
  await expect(running).toBeVisible()
  await page.getByRole('radio', { name: '财务' }).click()
  await page.evaluate(() => (window as unknown as Mocked).finishIdentifying())
  await page.getByRole('radio', { name: '社交' }).click()
  await expect(list(page).getByText('识别完成，没有找到可以关联的人物。')).toBeVisible()
})

test('the information stands beside the memories when there is room, and above them when there is not', async ({ open }) => {
  const page = await open('index.html')
  await showPeople(page)
  await card(page, /佐藤 诚/).click()
  const profile = person(page, '佐藤 诚')
  const boxes = async () => {
    const [basics, memories] = await Promise.all(['基本信息', '与你的关系'].map((name) => profile.getByRole('heading', { name }).boundingBox()))
    return { basics: basics!, memories: memories! }
  }
  await page.setViewportSize({ width: 1000, height: 780 })
  const wide = await boxes()
  expect(wide.basics.y).toBe(wide.memories.y)
  expect(wide.basics.x).toBeLessThan(wide.memories.x)
  await profile.locator('[data-memory-id]').first().click()
  await expect(inspector(page)).toBeVisible()
  await expect(async () => {
    const narrow = await boxes()
    expect(narrow.basics.y).toBeLessThan(narrow.memories.y)
    expect(narrow.basics.x).toBe(narrow.memories.x)
  }).toPass()
})

for (const lang of ['zh-Hans', 'en', 'ja']) {
  test(`very long names, aliases and values stay inside the smallest window (${lang})`, async ({ open }) => {
    const page = await open('index.html', { lang })
    await page.setViewportSize({ width: 760, height: 520 })
    await mockReady(page)
    // 还没有读取社交分类，直接改数据就行。
    await page.evaluate(() => {
      const [first] = (window as unknown as Mocked).amaiMock.store.people.values()
      Object.assign(first!, {
        displayName: 'Maximilian-Alexander von Hohenzollern-Sigmaringen'.repeat(2),
        aliases: Array.from({ length: 8 }, (_, index) => `とても長い別名その${index}・ロングエイリアス${'x'.repeat(60)}`),
        attributes: { relationship: '关系'.repeat(60), note: '这是一段很长的备注。'.repeat(30), 'a-very-long-custom-attribute-key-without-a-break': `https://example.com/${'path'.repeat(60)}` },
      })
    })
    const category = page.getByRole('radiogroup').nth(1).getByRole('radio').nth(2)
    await category.click()
    const main = page.getByRole('main')
    const long = main.getByRole('listitem').filter({ hasText: 'Maximilian' }).getByRole('button')
    await expect(long).toBeVisible()
    await expectNoHorizontalOverflow(page)
    await long.click()
    const profile = main.getByRole('region', { name: /^Maximilian/ })
    await expect(profile.locator('[data-memory-id]').first()).toBeVisible()
    await expectNoHorizontalOverflow(page)
    await profile.locator('[data-memory-id]').first().click()
    await expect(page.getByRole('complementary').getByRole('button', { name: /^Maximilian/ })).toBeVisible()
    await expectNoHorizontalOverflow(page)
    // 编辑、合并的对话框。
    await profile.getByRole('button').first().click()
    await expect(page.getByRole('dialog').getByRole('textbox').first()).toBeFocused()
    await expectNoHorizontalOverflow(page)
    await page.keyboard.press('Escape')
    await expect(page.getByRole('dialog')).toBeHidden()
    await profile.getByRole('button').nth(2).click()
    await page.getByRole('menuitem').first().click()
    await page.getByRole('dialog').getByRole('listitem').first().getByRole('button').click()
    await expect(page.getByRole('dialog').getByRole('radio').first()).toBeChecked()
    await expectNoHorizontalOverflow(page)
  })
}
