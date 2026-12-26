/** 助手面板与 Hub 里的助手：回答由测试用的 Hub 按脚本给出（"Scripted answer to: …"），不调用任何模型。 */
import type { Page } from '@playwright/test'
import { button, expect, showTab, test, type RunningNode } from './node'

const answers = (page: Page) => page.getByRole('log')
const input = (page: Page) => page.getByRole('textbox')

async function ask(page: Page, question: string) {
  await input(page).fill(question)
  await input(page).press('Enter')
}

/** 有了模型助手才可用。地址在本机，不用确认发送范围；测试用的 Hub 不会真的去连它。 */
async function chooseModel(node: RunningNode) {
  const page = await node.open('settings.html')
  await showTab(page, '助手')
  await page.getByRole('combobox', { name: '来源' }).first().click()
  await page.getByRole('option', { name: 'OpenAI 兼容接口或模型服务' }).click()
  await page.getByRole('textbox', { name: '模型' }).first().fill('scripted')
  await page.getByRole('textbox', { name: '接口地址' }).first().fill('http://127.0.0.1:9/v1')
  await button(page, '保存并应用').first().click()
  await expect(page.getByText(/有未保存的修改|正在保存/)).toBeHidden()
  await expect(page.getByText(/^助手已|助手可用|已启用/).first()).toBeVisible()
}

test.use({ nodeOptions: { record: true } })

test('a question is answered with what is on the screen, stopped, found again and deleted', async ({ node }) => {
  await chooseModel(node)
  let page = await node.summonAssistant()
  // 打开之前正在看的窗口与选中的文字。
  await expect(page.getByText(/正在看 .+ · 已选中文字/)).toBeVisible()
  await expect(page.getByRole('group', { name: '处理选中的文字' }).or(page.getByRole('button', { name: '翻译所选内容' })).first()).toBeVisible()
  await ask(page, '这一页在说什么？')
  await expect(answers(page)).toContainText('Scripted answer to: 这一页在说什么？')

  await ask(page, '[hold] 说到一半')
  await expect(button(page, '停止')).toBeVisible()
  await button(page, '停止').click()
  await expect(answers(page)).toContainText('已停止')

  // 重新启动之后，对话还在历史里。
  await node.quit()
  await node.start()
  page = await node.summonAssistant()
  await button(page, '查看历史对话').click()
  const history = page.getByRole('dialog', { name: '对话历史' }).or(page.getByLabel('对话历史')).first()
  const session = history.getByRole('button', { name: /这一页在说什么/ }).first()
  await expect(session).toBeVisible()
  await session.click()
  await expect(answers(page)).toContainText('Scripted answer to: 这一页在说什么？')
  await button(page, '查看历史对话').click()
  await history.getByRole('button', { name: /^删除「这一页在说什么/ }).click()
  await page.getByRole('alertdialog').getByRole('button', { name: '删除' }).click()
  // 正在看的就是这一个：面板回到空白的对话。
  await expect(page.getByText('有什么想问的？')).toBeVisible()
  await button(page, '查看历史对话').click()
  await expect(page.getByText('还没有对话')).toBeVisible()
})

test('the record keeps the latest answer only, and nothing of one that was stopped or cut off', async ({ node }) => {
  await chooseModel(node)
  let page = await node.summonAssistant()
  const answer = 'Scripted answer to: 今天的计划'
  await ask(page, '今天的计划')
  await expect(answers(page)).toContainText(answer)
  await button(page, '重新生成').click()
  await expect(button(page, '停止')).toBeVisible()
  await expect(button(page, '重新生成')).toBeVisible()

  await ask(page, '[hold] 停在一半')
  await expect(answers(page).getByText('Scripted', { exact: true })).toBeVisible()
  await button(page, '停止').click()
  await expect(answers(page)).toContainText('已停止')

  await ask(page, '[hold] 断在一半')
  await expect(answers(page).getByText('Scripted', { exact: true })).toHaveCount(2)
  node.killHub()
  await expect(answers(page).getByText('连不上 Amai Hub。')).toBeVisible()

  // 页面里的都忘掉，只看 Hub 记下的。
  await node.quit()
  await node.start()
  page = await node.summonAssistant()
  await button(page, '查看历史对话').click()
  const history = page.getByLabel('对话历史')
  await expect(history.getByRole('button', { name: /^删除「/ })).toHaveCount(1)
  await history.getByRole('button', { name: /今天的计划/ }).first().click()
  await expect(answers(page)).toContainText('[hold] 断在一半')
  await expect(answers(page)).toContainText('[hold] 停在一半')
  await expect(answers(page).getByText(answer)).toHaveCount(1)
  await expect(answers(page).getByText('Scripted', { exact: true })).toHaveCount(0)

  page = await node.open('settings.html')
  await showTab(page, '助手')
  await button(page, '全部删除…').click()
  await page.getByRole('alertdialog').getByRole('button', { name: '删除' }).click()
  await expect(page.getByRole('alertdialog')).toBeHidden()
  page = await node.summonAssistant()
  await button(page, '查看历史对话').click()
  await expect(page.getByText('还没有对话')).toBeVisible()
})

test('without a model the panel says so and leads to the settings', async ({ node }) => {
  const page = await node.summonAssistant()
  await expect(button(page, '打开设置…')).toBeVisible()
})
