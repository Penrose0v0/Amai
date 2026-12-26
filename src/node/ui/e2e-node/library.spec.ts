/** 用户自己写下、修改、删除与导出的内容：都在 Hub 的数据库里，重新启动之后还是那样。 */
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import type { Page } from '@playwright/test'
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

test('the interface language is changed in the settings and kept', async ({ node }) => {
  let page = await node.open('settings.html')
  const language = page.getByRole('combobox', { name: '界面语言' })
  await language.click()
  await page.getByRole('option', { name: 'English' }).click()
  await expect(page.getByRole('tab', { name: 'General' })).toBeVisible()
  await node.quit()
  await node.start()
  page = await node.open('index.html')
  await expect(page.getByRole('radio', { name: 'Memory', exact: true })).toBeVisible()
})
