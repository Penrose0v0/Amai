/** 用户自己写下、修改、删除与导出的内容：都在 Hub 的数据库里，重新启动之后还是那样。 */
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import type { Locator, Page } from '@playwright/test'
import { button, expect, inspector, showPage, test } from './node'

const list = (page: Page) => page.getByRole('main', { name: '记忆' })
const memory = (page: Page, text: string) => list(page).locator('[data-memory-id]').filter({ hasText: text })
const note = (page: Page, text: string) => page.getByRole('main', { name: '活动' }).getByRole('button', { name: text })
const person = (page: Page, name: string) => page.getByRole('region', { name, exact: true })
const dialog = (page: Page) => page.getByRole('dialog')

async function showCategory(page: Page, name: string) {
  await showPage(page, '记忆')
  await page.getByRole('radio', { name, exact: true }).click()
}

async function write(page: Page, text: string) {
  await button(page, '新建记忆').click()
  await dialog(page).getByRole('textbox', { name: '文字' }).fill(text)
  await button(dialog(page), '保存').click()
  await expect(dialog(page)).toBeHidden()
}

// 引导不影响主窗口，这里不走它。
test('memories, people and notes are written, changed, erased and exported', async ({ node }) => {
  let page = await node.open('index.html')
  await showCategory(page, '目标')
  await write(page, '春天去九州徒步')
  await button(inspector(page), '编辑').click()
  await dialog(page).getByRole('textbox', { name: '文字' }).fill('春天去九州徒步一周')
  await button(dialog(page), '保存').click()
  await expect(memory(page, '春天去九州徒步一周')).toBeVisible()
  await button(inspector(page), '查看历史版本').click()
  await expect(inspector(page).getByText('春天去九州徒步', { exact: true })).toBeVisible()
  await write(page, '这一条马上删掉')
  await button(inspector(page), '更多').click()
  await page.getByRole('menuitem', { name: '删除…' }).click()
  await page.getByRole('alertdialog').getByRole('button', { name: '删除' }).click()
  await expect(memory(page, '这一条马上删掉')).toBeHidden()

  await showCategory(page, '社交')
  await button(page, '新建').click()
  await page.getByRole('menuitem', { name: '新建人物' }).click()
  await page.getByRole('textbox', { name: '名称' }).fill('周 然')
  await page.keyboard.press('Enter')
  await expect(person(page, '周 然')).toBeVisible()

  await showPage(page, '活动')
  await page.getByLabel('新建笔记').click()
  await dialog(page).getByRole('textbox').first().fill('今天去看了新家的采光')
  await button(dialog(page), '保存').click()
  await expect(note(page, '今天去看了新家的采光')).toBeVisible()

  await node.quit()
  await node.start()
  page = await node.open('index.html')
  await expect(page.getByRole('main', { name: '记忆' })).toBeVisible()
  await showCategory(page, '目标')
  await expect(memory(page, '春天去九州徒步一周')).toBeVisible()
  await expect(memory(page, '这一条马上删掉')).toBeHidden()
  await showCategory(page, '社交')
  await expect(list(page).getByRole('listitem').filter({ hasText: '周 然' })).toBeVisible()
  await showPage(page, '活动')
  await expect(note(page, '今天去看了新家的采光')).toBeVisible()

  // 导出的 Markdown 真的写在用户选的文件夹里。
  await showCategory(page, '目标')
  await page.getByRole('button', { name: '更多', exact: true }).click()
  await page.getByRole('menuitem', { name: /Markdown/ }).click()
  await expect(page.getByRole('dialog', { name: '已导出为 Markdown' })).toBeVisible()
  expect(readFileSync(join(node.documents, 'goals.md'), 'utf8')).toContain('春天去九州徒步一周')
})

test('a memory is confirmed, classified and retired', async ({ node }) => {
  let page = await node.open('index.html')
  await showCategory(page, '健康')
  await write(page, '每天走一万步')
  await button(inspector(page), '确认').click()
  await expect(inspector(page).getByText('受你的保护（你写的、你确认过）')).toBeVisible()
  await inspector(page).getByRole('button', { name: /^隐私等级: L1/ }).click()
  await page.getByRole('menuitemradio', { name: /^L3/ }).click()
  await expect(memory(page, '每天走一万步')).toContainText('L3 极高')
  await button(inspector(page), '更多').click()
  await page.getByRole('menuitem', { name: '撤下' }).click()
  await expect(inspector(page).getByText('已撤下', { exact: true })).toBeVisible()

  await node.quit()
  await node.start()
  page = await node.open('index.html')
  await showCategory(page, '健康')
  await button(list(page), '历史 · 已撤下 1 条').click()
  await memory(page, '每天走一万步').click()
  // 改隐私等级也算用户改过。
  await expect(inspector(page).getByText('受你的保护（你写的、你改过、你确认过）')).toBeVisible()
  await expect(inspector(page).getByRole('button', { name: /^隐私等级: L3/ })).toBeVisible()
  await expect(button(inspector(page), '确认')).toBeDisabled()
})

test('people are described, linked, merged, separated and deleted', async ({ node }) => {
  let page = await node.open('index.html')
  const profile = (name: string) => person(page, name)
  const create = async (name: string, relationship: string) => {
    await button(page, '新建').click()
    await page.getByRole('menuitem', { name: '新建人物' }).click()
    await dialog(page).getByRole('textbox', { name: '名称' }).fill(name)
    await dialog(page).getByRole('textbox', { name: '关系' }).fill(relationship)
    await button(dialog(page), '保存').click()
    await expect(profile(name)).toBeVisible()
    await button(page, '回到人物列表').click()
  }
  const choose = async (scope: Locator, menu: string, item: string) => {
    await button(scope, menu).click()
    await page.getByRole('menuitem', { name: item }).click()
  }
  await showCategory(page, '社交')
  await create('周 然', '朋友')
  await create('Zhou Ran', '同事')

  await showCategory(page, '目标')
  await write(page, '和周然一起跑一次半程马拉松')
  await choose(inspector(page), '添加人物', '周 然（朋友）')
  await inspector(page).getByRole('button', { name: /^周 然/ }).click()
  await expect(profile('周 然').getByRole('button', { name: '和周然一起跑一次半程马拉松' })).toBeVisible()

  await button(profile('周 然'), '编辑').click()
  await button(dialog(page), '添加别名').click()
  await dialog(page).getByRole('textbox', { name: '别名' }).fill('小周')
  await dialog(page).getByRole('textbox', { name: '所在地' }).fill('横滨')
  await button(dialog(page), '保存').click()
  await expect(profile('周 然').getByText('横滨')).toBeVisible()

  await choose(profile('周 然'), '更多操作', '合并其他人物…')
  await dialog(page).getByRole('button', { name: /^Zhou Ran/ }).click()
  await button(dialog(page), '合并').click()
  await expect(profile('周 然').getByText('又名 小周、Zhou Ran')).toBeVisible()

  await node.quit()
  await node.start()
  page = await node.open('index.html')
  await showCategory(page, '社交')
  await expect(page.getByText('1 位', { exact: true })).toBeVisible()
  await list(page).getByRole('button', { name: /^周 然/ }).click()
  const memoryRow = profile('周 然').getByRole('button', { name: '和周然一起跑一次半程马拉松' })
  await expect(memoryRow).toBeVisible()
  await expect(profile('周 然').getByText('横滨')).toBeVisible()

  await button(profile('周 然'), '撤销合并…').click()
  await button(page.getByRole('alertdialog'), '撤销合并').click()
  await expect(profile('周 然').getByText('又名 小周', { exact: true })).toBeVisible()
  await memoryRow.click({ button: 'right' })
  await page.getByRole('menuitem', { name: '解除关联…' }).click()
  await button(page.getByRole('alertdialog'), '解除关联').click()
  await expect(profile('周 然').getByText(/^还没有关联的记忆。/)).toBeVisible()
  await choose(profile('周 然'), '更多操作', '删除…')
  await button(page.getByRole('alertdialog'), '删除').click()
  await expect(page.getByText('1 位', { exact: true })).toBeVisible()
  await expect(list(page).getByRole('button', { name: /^Zhou Ran.*同事/ })).toBeVisible()
  await showCategory(page, '目标')
  await expect(memory(page, '和周然一起跑一次半程马拉松')).toBeVisible()
})

// 活动由记忆生成写下，这里没有模型：先写好一条，再像用户那样修改。
test('an activity is changed, classified and deleted', async ({ node }) => {
  let page = await node.open('index.html')
  const yesterday = new Date()
  yesterday.setDate(yesterday.getDate() - 1)
  const at = (hour: number) => new Date(yesterday.getFullYear(), yesterday.getMonth(), yesterday.getDate(), hour)
  const local = (date: Date) => new Date(date.getTime() - date.getTimezoneOffset() * 60_000).toISOString()
  await showPage(page, '活动')
  await expect(page.getByLabel('新建笔记')).toBeEnabled()
  await node.call('amai.v1.ActivityService/SaveActivity', {
    activity: {
      day: local(at(10)).slice(0, 10),
      startTime: at(10).toISOString(),
      endTime: at(11).toISOString(),
      title: '挑选旅行照片',
      summary: '从九州的照片里选出要打印的一组。',
      category: 'personal',
      apps: ['com.apple.Photos'],
      privacyLevel: 'PRIVACY_LEVEL_L1',
    },
  })
  // 时间段的连接号两边有没有空格，各个引擎不同。
  const activity = (title: string, hours: string) => page.getByRole('main', { name: '活动' }).getByRole('button', { name: new RegExp(`^${title}, ${hours.replace('–', '\\s?–\\s?')}$`) })
  const details = () => inspector(page)

  await page.getByRole('button', { name: '前一天' }).click()
  await activity('挑选旅行照片', '10:00–11:00').click()
  await button(details(), '编辑').click()
  await dialog(page).getByLabel('标题').fill('整理旅行相册')
  await dialog(page).getByLabel('结束').fill(local(at(12)).slice(0, 16))
  await button(dialog(page), '保存').click()
  await expect(activity('整理旅行相册', '10:00–12:00')).toHaveAttribute('aria-pressed', 'true')
  await details().getByRole('button', { name: /^隐私等级: L1/ }).click()
  await page.getByRole('menuitemradio', { name: /^L3/ }).click()
  await expect(details().getByRole('button', { name: /^隐私等级: L3/ })).toBeVisible()
  await button(details(), '涉及类别: 尚未判断').click()
  await page.getByRole('menuitemcheckbox', { name: '财务' }).click()
  await expect(details().getByText('由你设定')).toBeVisible()

  await node.quit()
  await node.start()
  page = await node.open('index.html')
  await showPage(page, '活动')
  await page.getByRole('button', { name: '前一天' }).click()
  await activity('整理旅行相册', '10:00–12:00').click()
  await expect(details().getByText('从九州的照片里选出要打印的一组。')).toBeVisible()
  await expect(details().getByRole('button', { name: /^隐私等级: L3/ })).toBeVisible()
  await expect(button(details(), '涉及类别: 财务')).toBeVisible()

  await button(details(), '删除…').click()
  await page.getByRole('alertdialog').getByRole('button', { name: '删除' }).click()
  await expect(details()).toBeHidden()
  await expect(activity('整理旅行相册', '10:00–12:00')).toBeHidden()
})

test('the interface language is changed in the settings and kept, with the dates of the region', async ({ startNode }) => {
  const node = await startNode({ region: ['GB', 'HH:mm'] })
  let page = await node.open('settings.html')
  const language = page.getByRole('combobox', { name: '界面语言' })
  await language.click()
  await page.getByRole('option', { name: 'English' }).click()
  await expect(page.getByRole('tab', { name: 'General' })).toBeVisible()
  await node.quit()
  await node.start()
  page = await node.open('index.html')
  await expect(page.getByRole('radio', { name: 'Memory', exact: true })).toBeVisible()
  await page.getByRole('radio', { name: 'Activity', exact: true }).click()
  await expect(page.getByRole('heading', { level: 1 })).toHaveText(/^\d{1,2} [A-Z][a-z]+$/)
})
